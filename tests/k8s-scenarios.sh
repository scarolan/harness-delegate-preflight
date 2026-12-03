#!/usr/bin/env bash
# Run the preflight's Helm mode (-f values.yaml) against a disposable Kubernetes cluster in
# the ways a customer's values and cluster go wrong, and check the diagnosis.
#
# Needs: kubectl, helm, openssl, and a cluster that enforces NetworkPolicies (k3s, Rancher
# Desktop and Calico do; kind's default CNI doesn't).
#
#   export ACCOUNT=<account ID> URL=<its Harness URL, e.g. https://app.harness.io>
#   tests/k8s-scenarios.sh                        # every scenario, current context
#   CONTEXT=rancher-desktop tests/k8s-scenarios.sh netpol ca
#
# It creates the namespace $NS (hdpf-test), and deletes it at the end. The taint scenario
# taints every node for a minute (NoSchedule, so nothing running moves); tunnel needs python3.

HERE=$(cd "$(dirname "$0")/.." && pwd)
S="$HERE/harness-delegate-preflight.sh"
ACCOUNT=${ACCOUNT:?set ACCOUNT to a Harness account ID to test against}
URL=${URL:?set URL to the Harness URL of that account, e.g. https://app.harness.io}
NS=${NS:-hdpf-test}
OUT=${OUT:-/tmp/hdpf-k8s}
CONTEXT=${CONTEXT:-$(kubectl config current-context)}
K=(kubectl --context "$CONTEXT")
mkdir -p "$OUT"
PASSED=0; FAILED=0; FAILED_NAMES=""

say() { printf '\n\033[1;35m=== %s\033[0m\n' "$*"; }

# values FILE [extra yaml lines...]: the base values plus extras
values() {
  local f="$OUT/$1.yaml"; shift
  { printf 'accountId: %s\nmanagerEndpoint: %s\ndelegateName: preflight-test\n' "$ACCOUNT" "$URL"
    for l in "$@"; do printf '%s\n' "$l"; done; } > "$f"
  printf '%s' "$f"
}

# run NAME EXPECT_RC "grep pattern" ... -- preflight args...
run() {
  local name=$1 want=$2; shift 2
  local pats=() a
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do pats+=("$1"); shift; done
  shift
  say "$name"
  "$S" -n "$NS" --context "${RUN_CONTEXT:-$CONTEXT}" --no-report --timeout 5 "$@" > "$OUT/$name.txt" 2>&1
  local rc=$? ok=1 missing=""
  [ "$rc" = "$want" ] || { ok=0; missing="exit $rc (wanted $want)"; }
  for a in "${pats[@]}"; do grep -qE -- "$a" "$OUT/$name.txt" || { ok=0; missing="$missing | missing: $a"; }; done
  sed -n '/^── \(Helm values\|From inside\|Pod: Harness manager\|Summary\)/,/^$/p' "$OUT/$name.txt" | grep -E '✖|⚠|↳|✔|ℹ|^    [a-zA-Z]|^      [a-zA-Z]' | head -24
  # Nothing of ours may be left behind (the probe pod is deleted without waiting, so skip pods)
  sleep 2
  local left; left=$("${K[@]}" get secret,cm,sa -n "$NS" -o name 2>/dev/null | grep -E '/hdpf-')
  [ -z "$left" ] || { ok=0; missing="$missing | left behind: $(printf '%s' "$left" | tr '\n' ' ')"; }
  if [ "$ok" = 1 ]; then printf '\033[32mSCENARIO PASSED\033[0m %s\n' "$name"; PASSED=$((PASSED+1))
  else printf '\033[31mSCENARIO FAILED\033[0m %s: %s\n' "$name" "$missing"; FAILED=$((FAILED+1)); FAILED_NAMES="$FAILED_NAMES $name"; fi
}

# ------------------------------------------------------------------------------------------
sc_baseline() {
  run baseline 0 'Chart +harness-delegate-ng-.* renders' 'the delegate pod from your values' \
    'Pod: Harness manager' 'Your values work on this network as they are' -- -f "$(values baseline)"
}

sc_values() {   # mistakes in the values themselves
  run no_account 1 'accountId +not in your values' 'Add to your values:' '^      accountId: ' \
    -- -f "$(values no_account)" --set accountId=null
  run set_override 0 'Proxy +none \(proxyHost\)' -- -f "$(values set_override 'proxyHost: proxy.invalid' 'proxyPort: "3128"')" --set proxyHost=
  # The chart defaults managerEndpoint to app.harness.io, which is only wrong for other clusters
  if [ "${URL%/}" = https://app.harness.io ]; then
    say "default_manager: skipped (the account is on app.harness.io, the chart's default)"; return
  fi
  printf 'accountId: %s\ndelegateName: preflight-test\n' "$ACCOUNT" > "$OUT/default_mgr.yaml"
  run default_manager 1 "managerEndpoint +account .* isn't on https://app.harness.io" '^      managerEndpoint: https://' \
    -- -f "$OUT/default_mgr.yaml"
}

sc_proxy() {   # a proxy in the values that pods can't use (on an open network they get out without it)
  run bad_proxy 1 'from PROXY_HOST' "The proxy in your values doesn't get pods out|Pods get out of the cluster directly, but not through the proxy" \
    -- -f "$(values bad_proxy 'proxyHost: 10.255.255.1' 'proxyPort: "3128"' 'proxyScheme: http')"
}

sc_ca() {   # delegateCustomCa: a missing secret, then a real one
  run ca_missing 1 'needs secret/no-such-ca' 'Testing with a plain probe pod' \
    -- -f "$(values ca_missing 'delegateCustomCa:' '  secretName: no-such-ca')"
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$OUT/ca.key" -out "$OUT/ca.pem" -days 2 -subj /CN=hdpf-test-ca >/dev/null 2>&1
  "${K[@]}" -n "$NS" create secret generic test-ca --from-file=ca.pem="$OUT/ca.pem" >/dev/null
  run ca_loaded 0 'Custom CA +.*1 certificate|Custom CA +.*ca-bundle' 'the delegate pod from your values' \
    -- -f "$(values ca_loaded 'delegateCustomCa:' '  secretName: test-ca')"
  "${K[@]}" -n "$NS" delete secret test-ca >/dev/null
}

sc_netpol() {   # egress only for the delegate's labels: the values' pod gets out, others don't
  "${K[@]}" -n "$NS" apply -f - >/dev/null <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: deny-egress}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress: [{ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]}]
EOF
  run netpol_deny 1 "pods in the cluster can't" 'harness.io/name: preflight-test' -- -f "$(values netpol_deny)"
  "${K[@]}" -n "$NS" apply -f - >/dev/null <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-delegate}
spec:
  podSelector: {matchLabels: {harness.io/name: preflight-test}}
  policyTypes: [Egress]
  egress: [{ports: [{port: 443, protocol: TCP}]}]
EOF
  run netpol_allow 0 'Pod: Harness manager' 'HTTPS to .* healthy' -- -f "$(values netpol_allow)"
  "${K[@]}" -n "$NS" delete netpol --all >/dev/null
}

sc_admission() {   # the API server refuses the delegate's pod: helm says "deployed", no pods
  "${K[@]}" -n "$NS" create quota hdpf-tiny --hard=requests.cpu=100m >/dev/null
  run quota 1 'Quotas and limits +resourcequota/hdpf-tiny' \
    'rejected by a ResourceQuota: pods "harness-delegate-preflight-[a-z0-9]+" is forbidden: exceeded quota: hdpf-tiny' \
    'kubectl describe quota -n '"$NS" 'helm would still say "deployed"' -- -f "$(values quota)"
  "${K[@]}" -n "$NS" delete quota hdpf-tiny >/dev/null

  # An allowed-registries rule, if the cluster runs Gatekeeper (Binary Authorization needs GKE;
  # tests/create-fail.sh covers it and the other controllers offline)
  if ! "${K[@]}" get crd constrainttemplates.templates.gatekeeper.sh >/dev/null 2>&1; then
    say "gatekeeper: skipped (Gatekeeper isn't installed)"; return
  fi
  "${K[@]}" apply -f - >/dev/null <<'EOF'
apiVersion: templates.gatekeeper.sh/v1
kind: ConstraintTemplate
metadata: {name: hdpfallowedrepos}
spec:
  crd:
    spec:
      names: {kind: HdpfAllowedRepos}
      validation:
        openAPIV3Schema:
          type: object
          properties:
            repos: {type: array, items: {type: string}}
  targets:
  - target: admission.k8s.gatekeeper.sh
    rego: |
      package hdpfallowedrepos
      violation[{"msg": msg}] {
        container := input.review.object.spec.containers[_]
        satisfied := [good | repo = input.parameters.repos[_]; good = startswith(container.image, repo)]
        not any(satisfied)
        msg := sprintf("container <%v> has an invalid image repo <%v>, allowed repos are %v", [container.name, container.image, input.parameters.repos])
      }
EOF
  local i=0
  until "${K[@]}" apply -f - >/dev/null 2>&1 <<EOF
apiVersion: constraints.gatekeeper.sh/v1beta1
kind: HdpfAllowedRepos
metadata: {name: hdpf-allowed-repos}
spec:
  match: {kinds: [{apiGroups: [""], kinds: [Pod]}], namespaces: [$NS]}
  parameters: {repos: ["registry.invalid/"]}
EOF
  do i=$((i+1)); [ $i -gt 30 ] && break; sleep 2; done
  # Wait until Gatekeeper enforces it
  i=0
  while "${K[@]}" run hdpf-gk-check -n "$NS" --image=busybox --restart=Never --dry-run=server >/dev/null 2>&1; do
    i=$((i+1)); [ $i -gt 30 ] && break; sleep 2
  done
  run gatekeeper 1 'rejected by Gatekeeper constraint hdpf-allowed-repos' 'add us-docker\.pkg\.dev/' \
    -- -f "$(values gatekeeper)"
  "${K[@]}" delete hdpfallowedrepos hdpf-allowed-repos >/dev/null 2>&1
  "${K[@]}" delete constrainttemplate hdpfallowedrepos >/dev/null 2>&1
}

sc_tunnel() {   # the API server is only reachable through a tunnel on localhost (SSM, SSH), as on EKS
  local port=18213 kc="$OUT/tunnel-kubeconfig" server host arn
  server=$("${K[@]}" config view --minify --raw -o jsonpath='{.clusters[0].cluster.server}')
  host=${server#https://}; host=${host%%/*}; host=${host%:*}
  # A kubeconfig for the same cluster under a name only the proxy resolves, in an EKS-style context
  arn=arn:aws:eks:us-west-2:123456789012:cluster/hdpf-tunnel
  "${K[@]}" config view --minify --raw | sed "s#server: https://$host#server: https://kube.invalid#" > "$kc"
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
  # (KUBECONFIG only for the preflight: the leftover check after each run uses the real one)
  KUBECONFIG=$kc RUN_CONTEXT=hdpf-tunnel HTTPS_PROXY=http://localhost:$port \
    run tunnel_env 0 'matched from --context hdpf-tunnel' "kubectl proxy +http://localhost:$port \(HTTPS_PROXY" \
    'API server +Kubernetes' "Probe pod proxy +none: localhost is this machine" 'No proxy below: localhost' \
    -- -a "$ACCOUNT" -t k8s --proxy "http://localhost:$port"
  KUBECONFIG=$kc RUN_CONTEXT=hdpf-tunnel run tunnel_flag 0 "kubectl proxy +http://localhost:$port \(--kube-proxy\)" 'API server +Kubernetes' \
    -- -a "$ACCOUNT" -t k8s --kube-proxy "http://localhost:$port" --no-in-cluster
  KUBECONFIG=$kc RUN_CONTEXT=hdpf-tunnel run tunnel_none 1 "API server .*kube.invalid" '--kube-proxy http://localhost:PORT' \
    -- -a "$ACCOUNT" -t k8s --no-in-cluster
  KUBECONFIG=$kc kubectl config set-context "${arn/us-west-2/us-east-1}" \
    --cluster "$(KUBECONFIG=$kc kubectl config view -o jsonpath='{.clusters[0].name}')" \
    --user "$(KUBECONFIG=$kc kubectl config view -o jsonpath='{.users[0].name}')" >/dev/null
  KUBECONFIG=$kc RUN_CONTEXT=hdpf-tunnel run context_ambiguous 1 'Did you mean one of these' "$arn" \
    -- -a "$ACCOUNT" -t k8s --kube-proxy "http://localhost:$port" --no-in-cluster
  kill "$TUNNEL_PID" 2>/dev/null; TUNNEL_PID=""
}

sc_pod_proxy() {   # --pod-proxy: a proxy pods can't reach, when they get out without one
  run pod_proxy_bad 1 'Probe pod proxy +http://u:\*\*\*\*@10\.255\.255\.1:3128 \(--pod-proxy\)' \
    'Pods get out of the cluster directly, but not through the proxy' '--pod-proxy none' \
    -- -a "$ACCOUNT" -t k8s --pod-proxy http://u:hdpf-secret@10.255.255.1:3128
  grep -q hdpf-secret "$OUT/pod_proxy_bad.txt" && { printf '\033[31mSCENARIO FAILED\033[0m pod_proxy_bad: password shown\n'; FAILED=$((FAILED+1)); }
  run pod_proxy_none 0 'Probe pod proxy +none \(--pod-proxy\)' -- -a "$ACCOUNT" -t k8s --pod-proxy none
}

TAINTED=""; TUNNEL_PID=""
untaint() { [ -n "$TAINTED" ] && "${K[@]}" taint nodes --all hdpf-test- >/dev/null 2>&1; TAINTED=""; }
sc_taint() {   # every node tainted (like EKS's CriticalAddonsOnly): the probe needs --toleration
  "${K[@]}" taint nodes --all hdpf-test=probe:NoSchedule >/dev/null || return; TAINTED=1
  run taint_untolerated 1 "can't be scheduled: .*untolerated taint" '--toleration hdpf-test=probe:NoSchedule' \
    -- -a "$ACCOUNT" -t k8s
  run taint_tolerated 0 'Pod: Harness manager' "--set-string 'tolerations\[0\]\.key=hdpf-test,tolerations\[0\]\.operator=Equal,tolerations\[0\]\.value=probe,tolerations\[0\]\.effect=NoSchedule'" \
    -- -a "$ACCOUNT" -t k8s --toleration hdpf-test=probe:NoSchedule
  run taint_exists 0 'Pod: Harness manager' "nodeSelector\.kubernetes\\\\\.io/os=linux" \
    -- -a "$ACCOUNT" -t k8s --toleration hdpf-test:NoSchedule --node-selector kubernetes.io/os=linux
  run node_selector_miss 1 'No node has the labels --node-selector asks for \(hdpf=nowhere\)' \
    -- -a "$ACCOUNT" -t k8s --toleration hdpf-test:NoSchedule --node-selector hdpf=nowhere
  untaint
}

ALL="baseline values proxy ca netpol admission tunnel pod_proxy taint"
"${K[@]}" create namespace "$NS" >/dev/null 2>&1
trap 'untaint; [ -n "$TUNNEL_PID" ] && kill "$TUNNEL_PID"; "${K[@]}" delete namespace "$NS" --wait=false >/dev/null 2>&1' EXIT INT TERM
for s in ${*:-$ALL}; do "sc_$s"; done
printf '\n%s passed, %s failed%s\n' "$PASSED" "$FAILED" "${FAILED_NAMES:+:$FAILED_NAMES}"
[ "$FAILED" = 0 ]
