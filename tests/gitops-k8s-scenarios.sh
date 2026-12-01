#!/usr/bin/env bash
# Run harness-gitops-agent-preflight.sh against a disposable Kubernetes cluster in the ways
# a customer's cluster goes wrong, and check the diagnosis.
#
# Needs: kubectl, helm, git, curl, and a cluster that enforces NetworkPolicies (EKS with the
# VPC CNI policy engine, k3s, Rancher Desktop and Calico do. kind's default CNI doesn't).
# The identity you run it as must be a cluster admin (it creates a namespace, CRDs and RBAC
# objects, and uses `kubectl --as`).
#
#   CONTEXT=my-cluster tests/gitops-k8s-scenarios.sh              # every scenario
#   CONTEXT=my-cluster tests/gitops-k8s-scenarios.sh netpol rbac  # some
#
#   GIT_URL   a public repository for the Git checks (default: a public GitHub repo)
#
# It creates the namespace $NS (hgpf-test) and deletes it at the end. The existing_crds
# scenario creates three empty Argo CD CRDs. It refuses to run if they already exist, and it
# deletes the ones it made.

HERE=$(cd "$(dirname "$0")/.." && pwd)
S="$HERE/harness-gitops-agent-preflight.sh"
NS=${NS:-hgpf-test}
OUT=${OUT:-/tmp/hgpf-k8s}
CONTEXT=${CONTEXT:-$(kubectl config current-context)}
GIT_URL=${GIT_URL:-https://github.com/alexsoto-harness/spring-boot-hello-world}
K=(kubectl --context "$CONTEXT")
mkdir -p "$OUT"
PASSED=0; FAILED=0; FAILED_NAMES=""

say() { printf '\n\033[1;35m=== %s\033[0m\n' "$*"; }

# run NAME EXPECT_RC "grep pattern" ... -- preflight args...
run() {
  local name=$1 want=$2; shift 2
  local pats=() a
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do pats+=("$1"); shift; done
  shift
  say "$name"
  "$S" -n "$NS" --context "$CONTEXT" --no-report --no-color --timeout 5 "$@" > "$OUT/$name.txt" 2>&1
  local rc=$? ok=1 missing=""
  [ "$rc" = "$want" ] || { ok=0; missing="exit $rc (wanted $want)"; }
  for a in "${pats[@]}"; do grep -qE -- "$a" "$OUT/$name.txt" || { ok=0; missing="$missing | missing: $a"; }; done
  grep -E '^ +(✖|⚠|✘|!|x) |^      ' "$OUT/$name.txt" | head -16
  # Nothing of ours may be left behind (the probe pod is deleted without waiting, so skip pods)
  sleep 2
  local left; left=$("${K[@]}" get secret,cm,sa -n "$NS" -o name 2>/dev/null | grep -E '/hgpf-')
  local pods; pods=$("${K[@]}" get pods -n "$NS" -l app.kubernetes.io/name=hgpf-probe -o name 2>/dev/null)
  local n=0; while [ -n "$pods" ] && [ $n -lt 10 ]; do sleep 2; n=$((n+1)); pods=$("${K[@]}" get pods -n "$NS" -l app.kubernetes.io/name=hgpf-probe -o name 2>/dev/null); done
  [ -z "$pods" ] || left="$left $pods"
  [ -z "$left" ] || { ok=0; missing="$missing | left behind: $(printf '%s' "$left" | tr '\n' ' ')"; }
  if [ "$ok" = 1 ]; then printf '\033[32mSCENARIO PASSED\033[0m %s\n' "$name"; PASSED=$((PASSED+1))
  else printf '\033[31mSCENARIO FAILED\033[0m %s: %s (output: %s)\n' "$name" "$missing" "$OUT/$name.txt"; FAILED=$((FAILED+1)); FAILED_NAMES="$FAILED_NAMES $name"; fi
}

# ------------------------------------------------------------------------------------------
sc_baseline() {   # a ready namespace on an open network
  run baseline 0 'Namespace +hgpf-test|Namespace hgpf-test' 'GitOps endpoint' '0 failed' \
    -- --git-url "$GIT_URL"
}

sc_no_namespace() {   # the Harness install doesn't create the namespace
  run no_namespace 1 "doesn't exist" 'kubectl create namespace hgpf-missing' \
    -- --no-in-cluster -n hgpf-missing
}

sc_existing_crds() {   # Argo CD CRDs already on the cluster: warn, and say how to skip them
  local c made=""
  for c in applications applicationsets appprojects; do
    if "${K[@]}" get crd "$c.argoproj.io" >/dev/null 2>&1; then
      say "existing_crds: skipped (the cluster already has $c.argoproj.io, and this test won't touch it)"; return
    fi
  done
  for c in "applications:Application" "applicationsets:ApplicationSet" "appprojects:AppProject"; do
    "${K[@]}" apply -f - >/dev/null <<EOF && made="$made ${c%%:*}"
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: ${c%%:*}.argoproj.io}
spec:
  group: argoproj.io
  scope: Namespaced
  names: {plural: ${c%%:*}, kind: ${c##*:}}
  versions:
  - {name: v1alpha1, served: true, storage: true, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}
EOF
  done
  run existing_crds 0 'Argo CD CRDs +already installed' '--set argo-cd\.crds\.install=false' \
    'deletes every|deleting a CRD' -- --no-in-cluster
  for c in $made; do "${K[@]}" delete crd "$c.argoproj.io" >/dev/null 2>&1; done
}

sc_netpol() {   # egress denied except DNS: this machine is fine, the pod is not
  "${K[@]}" -n "$NS" apply -f - >/dev/null <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: deny-egress}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress: [{ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]}]
EOF
  run netpol 1 'deny-egress' "pods in the cluster can't" '\[pod\]' 'harness-gitops-egress'
  "${K[@]}" -n "$NS" delete networkpolicy --all >/dev/null
}

sc_rbac() {   # a user who can read a ConfigMap and nothing else
  "${K[@]}" -n "$NS" create serviceaccount rbac-limited >/dev/null
  "${K[@]}" -n "$NS" create role rbac-limited --verb=get --resource=configmaps >/dev/null
  "${K[@]}" -n "$NS" create rolebinding rbac-limited --role=rbac-limited --serviceaccount="$NS:rbac-limited" >/dev/null
  run rbac 1 'Install permissions' 'missing' 'deployments' 'create' \
    -- --no-in-cluster --as "system:serviceaccount:$NS:rbac-limited"
  "${K[@]}" -n "$NS" delete rolebinding,role,serviceaccount rbac-limited >/dev/null 2>&1
}

sc_bad_git_token() {   # the Git host refuses the token
  HGPF_TEST_TOKEN=not-a-real-token run bad_git_token 1 'auth failed' 'HGPF_TEST_TOKEN' \
    -- --no-in-cluster --git-url "$GIT_URL" --git-token-env HGPF_TEST_TOKEN
}

sc_namespaced() {   # "Namespaced" install: a user with admin in this namespace only
  "${K[@]}" -n "$NS" create serviceaccount ns-admin >/dev/null
  "${K[@]}" -n "$NS" create rolebinding ns-admin --clusterrole=admin --serviceaccount="$NS:ns-admin" >/dev/null
  run namespaced 0 'skipped \(--namespaced\)' '0 failed' \
    -- --no-in-cluster --namespaced --as "system:serviceaccount:$NS:ns-admin"
  "${K[@]}" -n "$NS" delete rolebinding,serviceaccount ns-admin >/dev/null 2>&1
}

ALL="baseline no_namespace existing_crds netpol rbac bad_git_token namespaced"
"${K[@]}" create namespace "$NS" >/dev/null 2>&1
trap '"${K[@]}" delete namespace "$NS" --wait=false >/dev/null 2>&1' EXIT INT TERM
for s in ${*:-$ALL}; do "sc_$s"; done
printf '\n%s passed, %s failed%s\n' "$PASSED" "$FAILED" "${FAILED_NAMES:+:$FAILED_NAMES}"
[ "$FAILED" = 0 ]
