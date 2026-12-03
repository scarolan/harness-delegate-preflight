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
# deletes the ones it made. The taint scenario taints every node for a minute or two
# (NoSchedule, so nothing running moves). The tunnel scenario needs python3.

HERE=$(cd "$(dirname "$0")/.." && pwd)
S="$HERE/harness-gitops-agent-preflight.sh"
NS=${NS:-hgpf-test}
OUT=${OUT:-/tmp/hgpf-k8s}
CONTEXT=${CONTEXT:-$(kubectl config current-context)}
GIT_URL=${GIT_URL:-https://github.com/alexsoto-harness/spring-boot-hello-world}
# The scenarios' own kubectl calls use the real kubeconfig and no proxy, even inside a run
# that sets KUBECONFIG or HTTPS_PROXY for the preflight
K=(env -u HTTPS_PROXY -u https_proxy KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}" kubectl --context "$CONTEXT")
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
  "$S" -n "$NS" --context "${RUN_CONTEXT:-$CONTEXT}" --no-report --no-color --timeout 5 "$@" > "$OUT/$name.txt" 2>&1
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

sc_tunnel() {   # the API server is only reachable through a tunnel on localhost (SSM, SSH), as on EKS
  local port=18214 kc="$OUT/tunnel-kubeconfig" server host arn
  server=$("${K[@]}" config view --minify --raw -o jsonpath='{.clusters[0].cluster.server}')
  host=${server#https://}; host=${host%%/*}; host=${host%:*}
  # A kubeconfig for the same cluster under a name only the proxy resolves, in an EKS-style context
  arn=arn:aws:eks:us-west-2:123456789012:cluster/hgpf-tunnel
  # It holds the cluster's credentials: owner-only, and deleted at the end
  (umask 077; "${K[@]}" config view --minify --raw | sed "s#server: https://$host#server: https://kube.invalid#" > "$kc")
  KUBECONFIG=$kc kubectl config set-cluster "$(KUBECONFIG=$kc kubectl config view -o jsonpath='{.clusters[0].name}')" \
    --tls-server-name="$host" >/dev/null
  KUBECONFIG=$kc kubectl config rename-context "$(KUBECONFIG=$kc kubectl config current-context)" "$arn" >/dev/null
  # A CONNECT proxy on localhost that sends kube.invalid to the API server, and anything else on
  python3 - "$port" "$host" <<'PY' &
import socket, sys, threading
port, kube = int(sys.argv[1]), sys.argv[2]
def pipe(a, b):
    try:
        while (d := a.recv(65536)): b.sendall(d)
    except OSError: pass
    for x in (a, b):
        try: x.shutdown(socket.SHUT_RDWR)
        except OSError: pass
def handle(c):
    try:
        req = b""
        while b"\r\n\r\n" not in req:
            d = c.recv(4096)
            if not d: return
            req += d
        meth, target = req.split(b"\r\n")[0].decode().split()[:2]
        if meth != "CONNECT": c.sendall(b"HTTP/1.1 405 Only CONNECT\r\n\r\n"); return c.close()
        h, p = target.rsplit(":", 1)
        u = socket.create_connection((kube if h == "kube.invalid" else h, int(p)), timeout=10); u.settimeout(None)
        c.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
        threading.Thread(target=pipe, args=(u, c), daemon=True).start(); pipe(c, u)
    except Exception:
        c.close()
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port)); s.listen(64)
while True:
    c, _ = s.accept(); threading.Thread(target=handle, args=(c,), daemon=True).start()
PY
  TUNNEL_PID=$!; sleep 1
  # (KUBECONFIG and HTTPS_PROXY reach the preflight. The leftover check uses K, which resets both)
  KUBECONFIG=$kc RUN_CONTEXT=hgpf-tunnel HTTPS_PROXY=http://localhost:$port \
    run tunnel_env 0 'matched from --context hgpf-tunnel' "kubectl proxy +http://localhost:$port \(HTTPS_PROXY" \
    'API server +Kubernetes' 'Probe pod proxy +none: localhost is this machine' 'No proxy below: localhost' \
    -- --proxy "http://localhost:$port"
  grep -q 'agent.proxy.enabled' "$OUT/tunnel_env.txt" && { printf '\033[31mSCENARIO FAILED\033[0m tunnel_env: localhost proxy in the install settings\n'; FAILED=$((FAILED+1)); FAILED_NAMES="$FAILED_NAMES tunnel_env"; }
  KUBECONFIG=$kc RUN_CONTEXT=hgpf-tunnel run tunnel_flag 0 "kubectl proxy +http://localhost:$port \(--kube-proxy\)" 'API server +Kubernetes' \
    -- --kube-proxy "http://localhost:$port" --no-in-cluster
  KUBECONFIG=$kc RUN_CONTEXT=hgpf-tunnel run tunnel_none 1 'API server .*kube.invalid' '--kube-proxy http://localhost:PORT' \
    -- --no-in-cluster
  KUBECONFIG=$kc kubectl config set-context "${arn/us-west-2/us-east-1}" \
    --cluster "$(KUBECONFIG=$kc kubectl config view -o jsonpath='{.clusters[0].name}')" \
    --user "$(KUBECONFIG=$kc kubectl config view -o jsonpath='{.users[0].name}')" >/dev/null
  KUBECONFIG=$kc RUN_CONTEXT=hgpf-tunnel run context_ambiguous 1 'Did you mean one of these' "$arn" \
    -- --kube-proxy "http://localhost:$port" --no-in-cluster
  kill "$TUNNEL_PID" 2>/dev/null; TUNNEL_PID=""; rm -f "$kc"
}

sc_pod_proxy() {   # --pod-proxy: a proxy pods can't reach, with the password hidden
  run pod_proxy_bad 1 'Probe pod proxy +http://u:\*\*\*\*@10\.255\.255\.1:3128 \(--pod-proxy\)' \
    "The proxy doesn't get pods out of the cluster" 'Pods must reach http://u:\*\*\*\*@10\.255\.255\.1:3128' \
    -- --pod-proxy http://u:hgpf-secret@10.255.255.1:3128
  grep -q hgpf-secret "$OUT/pod_proxy_bad.txt" && { printf '\033[31mSCENARIO FAILED\033[0m pod_proxy_bad: password shown\n'; FAILED=$((FAILED+1)); FAILED_NAMES="$FAILED_NAMES pod_proxy_bad"; }
  run pod_proxy_none 0 'Probe pod proxy +none \(--pod-proxy\)' -- --pod-proxy none
}

TAINTED=""; TUNNEL_PID=""
untaint() { [ -n "$TAINTED" ] && "${K[@]}" taint nodes --all hgpf-test- >/dev/null 2>&1; TAINTED=""; }
sc_taint() {   # every node tainted (like EKS's CriticalAddonsOnly): the probe needs --toleration
  "${K[@]}" taint nodes --all hgpf-test=probe:NoSchedule >/dev/null || return; TAINTED=1
  run taint_untolerated 1 "can't be scheduled: .*untolerated taint" '--toleration hgpf-test=probe:NoSchedule' \
    -- --git-url "$GIT_URL"
  run taint_tolerated 0 'Image pull on the node' \
    "--set-string 'global\.tolerations\[0\]\.key=hgpf-test,global\.tolerations\[0\]\.operator=Equal,global\.tolerations\[0\]\.value=probe,global\.tolerations\[0\]\.effect=NoSchedule'" \
    -- --toleration hgpf-test=probe:NoSchedule
  run taint_exists 0 'Image pull on the node' "global\.nodeSelector\.kubernetes\\\\\.io/os=linux" \
    -- --toleration hgpf-test:NoSchedule --node-selector kubernetes.io/os=linux
  run node_selector_miss 1 'No node has the labels --node-selector asks for \(hgpf=nowhere\)' \
    -- --toleration hgpf-test:NoSchedule --node-selector hgpf=nowhere
  untaint
}

ALL="baseline no_namespace existing_crds netpol rbac bad_git_token namespaced tunnel pod_proxy taint"
"${K[@]}" create namespace "$NS" >/dev/null 2>&1
trap 'untaint; [ -n "$TUNNEL_PID" ] && kill "$TUNNEL_PID"; rm -f "$OUT/tunnel-kubeconfig"; "${K[@]}" delete namespace "$NS" --wait=false >/dev/null 2>&1' EXIT INT TERM
for s in ${*:-$ALL}; do "sc_$s"; done
printf '\n%s passed, %s failed%s\n' "$PASSED" "$FAILED" "${FAILED_NAMES:+:$FAILED_NAMES}"
[ "$FAILED" = 0 ]
