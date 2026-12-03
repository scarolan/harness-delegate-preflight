#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Not an official Harness tool: provided as is, and not supported by Harness.
# harness-gitops-agent-preflight.sh: check that a Kubernetes cluster can run the Harness
# GitOps agent (with its Harness-managed Argo CD), and explain what to fix when it can't.
#
# Runs on macOS (bash 3.2 and later) and Linux. Needs curl, and kubectl for the cluster
# checks. Uses helm when it's there. It installs nothing and changes nothing, except that
# it starts one short-lived pod to test the cluster's own network path (skip that with
# --no-in-cluster).
#
#   ./harness-gitops-agent-preflight.sh -n harness-gitops
#   ./harness-gitops-agent-preflight.sh -n harness-gitops --git-url https://bitbucket.org/acme/app.git
#   ./harness-gitops-agent-preflight.sh -n harness-gitops --namespaced
#
# Run with --help for every option.
# HGPF_SCRIPT_MARKER: the in-cluster check looks for this word in the script file.

VERSION="0.1.0"
HARNESS_URL_DEFAULT="https://app.harness.io"
GITOPS_CHART_REPO="https://harness.github.io/gitops-helm"
GITOPS_CHART="gitops-helm"
# Used only when helm isn't installed, so the image check still has something to test.
# These are the images chart 1.3.0 renders.
FALLBACK_IMAGES="docker.io/harness/gitops-agent:v0.128.0 docker.io/harness/argocd:v3.5.3 docker.io/harness/redis:7.4.8 docker.io/harness/gitops-agent-installer-helper:v0.3.0 docker.io/harness/upgrader:latest"
SAAS_MANAGERS="https://app.harness.io https://app.harness.io/gratis https://app3.harness.io https://accounts.harness.io https://accounts.eu.harness.io"

# ---------------------------------------------------------------------------------------
# Options
# ---------------------------------------------------------------------------------------
URL=""; ACCOUNT_ID=""; NAMESPACE="harness-gitops"; KCONTEXT=""; AS_USER=""
IN_CLUSTER="auto"; IMAGES_CLI=""; IMAGE_PULL_SECRET=""; POD_LABELS=""; POD_TIMEOUT=300
PROXY_OPT=""; NOPROXY_OPT=""; KUBE_PROXY_OPT=""; POD_PROXY_OPT=""; TOLERATIONS=""; NODE_SELECTORS=""; DIRECT_ONLY=0; EXTRA_CHECKS=""; REPORT=""; NO_REPORT=0
T=8; COLOR="auto"; SYMBOLS="auto"; INTERACTIVE="auto"; IN_POD=0; VERBOSE=0
WRONG_CLUSTER=""; NAMESPACED=0; HA=0; GIT_URLS=""; GIT_HOSTS=""; GIT_SSH=0; GIT_USER=""; GIT_TOKEN_ENV=""
HELM_SETS=(); HELM_CHART=""; HELM_CHART_VERSION=""; PROBE_IMAGES=""; PROBE_IMAGE_OPT=""

# ---------------------------------------------------------------------------------------
# Words the shared code uses (lib/common.sh): what this script checks for, and how to fix it
# ---------------------------------------------------------------------------------------
TOOL="harness-gitops-agent-preflight"; THING="agent"; REC_TAG="HGPF"
PROXY_ENV_VARS=""
PROXY_CRED_FIX="put them in the proxy URL in your Helm values (agent.proxy.httpsProxy)."
PROXY_PORT_HINT=""
CA_FIX_LABEL="For the agent:"; CA_FIX_DOCKER=""; CA_HELM_HINT=" (Helm: agent.existingSecrets.caBundle)"
PULL_SECRET_HINT="make sure the cluster has a pull secret for it (--image-pull-secret)."
DH_FIX="Log in to Docker Hub, or mirror the images to your own registry."
LAYERS_PER_IMAGE=1               # several images: one layer line each, under the image
CF_IMAGES="agent, Argo CD and Redis"
CF_IMAGE_HELM="set the images in your Helm values"
CF_PSA_WHY="check the agent and Argo CD pods against it"; CF_PSA_FIX="ask for an exception for the agent pods"
CF_QUOTA_SIZE=""
CF_QUOTA_FIX="Raise it. The agent and Argo CD together need about 1 CPU and 2 GB."
CF_TAIL="the real pods the same way: the Argo CD and agent pods would not start."

# >>> lib/common.sh (generated: edit lib/common.sh, then run ./build.sh)
# lib/common.sh: the code both preflights share. Each script carries a copy between its
# ">>> lib/common.sh" and "<<< lib/common.sh" lines, so each stays one file to download.
# Edit it here, then run ./build.sh to update the copies (./build.sh --check says if they drift).
#
# Each script sets these before the copy:
#   TOOL       its name, for messages and the curl user agent
#   THING      what it checks for: delegate or agent
#   REC_TAG    the prefix of the records the probe pod sends back (HDPF, HGPF); the outer
#              run forwards its proxy to the pod as ${REC_TAG}_FWD_PROXY and _FWD_NOPROXY
# and the wording below, which differs by what gets installed (see "Words the shared code
# uses" in each script): PROXY_CRED_FIX CA_HELM_HINT CA_FIX_K8S CA_FIX_LABEL CA_FIX_DOCKER
# PROXY_PORT_HINT PROXY_ENV_VARS PULL_SECRET_HINT DH_FIX LAYERS_PER_IMAGE CF_IMAGES
# CF_IMAGE_HELM CF_PSA_WHY CF_PSA_FIX CF_QUOTA_SIZE CF_QUOTA_FIX CF_TAIL

usage_err() { printf '%s: %s (try --help)\n' "$TOOL" "$1" >&2; exit 2; }

getval() {   # called with the remaining "$@"; reads arg, val, has_val from the loop
  if [ "$has_val" = 1 ]; then OPTVAL=$val; SHIFT=1
  elif [ $# -ge 2 ]; then OPTVAL=$2; SHIFT=2
  else usage_err "$arg needs a value"; fi
}

strip_ansi() { sed "s/${ESC}\[[0-9;]*[A-Za-z]//g"; }

# out LINE: to the terminal, and without colour to the report
# Hide credentials in URLs: https://user:TOKEN@host -> https://user:****@host, and a token
# used as the user name (https://ghp_xxxx@host, 20+ characters) -> https://****@host
redact_urls() {
  sed -E 's#([A-Za-z][A-Za-z0-9+.-]*://)([^/@:[:space:]]+):[^/@[:space:]]+@#\1\2:****@#g; s#([A-Za-z][A-Za-z0-9+.-]*://)[^/@:[:space:]]{20,}@#\1****@#g'
}

safe_url() { printf '%s' "$1" | redact_urls; }

# Everything on screen and in the report goes through out() or rep(), so a token in a
# --git-url (or in git's own error output) never reaches either
out() {
  local l=$1
  case $l in *://*@*) l=$(printf '%s' "$l" | redact_urls) ;; esac
  printf '%s\n' "$l"
  if [ -n "${REPORT_OPEN:-}" ]; then printf '%s\n' "$l" | strip_ansi >&3; fi
}

rep() {   # report only
  local l=$1
  case $l in *://*@*) l=$(printf '%s' "$l" | redact_urls) ;; esac
  [ -n "${REPORT_OPEN:-}" ] && printf '%s\n' "$l" >&3; return 0
}

rule() { local n=$1 s=""; while [ "$n" -gt 0 ]; do s="$s$S_RULE"; n=$((n-1)); done; printf '%s' "$s"; }

section() {
  spin_stop
  LAST_HINT=""
  SECTION=$1
  local t=" $1 "
  [ "$IN_POD" = 1 ] && t=" Pod: $1 "
  local n=$((64 - ${#t})); [ "$n" -lt 3 ] && n=3
  out ""
  out "${C_B}${C_CYN}$(rule 2)${t}$(rule "$n")${C_R}"
}

spin_start() {
  CUR_LABEL=$1
  [ "$IS_TTY" = 1 ] || return 0
  spin_stop
  (
    trap 'exit 0' TERM INT
    i=0; n=${#SPIN_FRAMES[@]}
    while :; do
      printf '\r  %s%s%s %s%s' "$C_CYN" "${SPIN_FRAMES[$((i % n))]}" "$C_R" "$1" "$(printf '\033[K')"
      i=$((i + 1)); sleep 0.1
    done
  ) &
  SPIN_PID=$!
}

spin_stop() {
  if [ -n "$SPIN_PID" ]; then
    kill "$SPIN_PID" 2>/dev/null; wait "$SPIN_PID" 2>/dev/null; SPIN_PID=""
    printf '\r\033[K'
  fi
}

# Records for the summary. Hints can have several lines; \037 stands for a newline in transit.
record() {
  REC_KIND[${#REC_KIND[@]}]=$1; REC_LABEL[${#REC_LABEL[@]}]=$2
  REC_MSG[${#REC_MSG[@]}]=$3; REC_HINT[${#REC_HINT[@]}]=$4
  if [ "$IN_POD" = 1 ]; then
    printf '##%s|%s|%s|%s|%s\n' "$REC_TAG" "$1" "$2" "$3" "$(printf '%s' "$4" | tr '\n' '\037')"
  fi
}

_result() {
  spin_stop
  local kind=$1 label=$2 detail=${3-} sym col pad
  case $kind in
    pass) sym=$S_PASS; col=$C_GRN; N_PASS=$((N_PASS + 1)) ;;
    warn) sym=$S_WARN; col=$C_YEL; N_WARN=$((N_WARN + 1)) ;;
    fail) sym=$S_FAIL; col=$C_RED; N_FAIL=$((N_FAIL + 1)) ;;
    info) sym=$S_INFO; col=$C_BLU ;;
    skip) sym=$S_SKIP; col=$C_D ;;
  esac
  pad=$(printf "%-${LABEL_W}s" "$label")
  if [ "$kind" = fail ]; then
    out "  ${col}${sym}${C_R} ${C_B}${pad}${C_R} ${detail}"
  else
    out "  ${col}${sym}${C_R} ${pad} ${C_D}${detail}${C_R}"
  fi
  [ "$IN_POD" = 1 ] && [ "$kind" = pass ] && printf '##%s|pass|%s||\n' "$REC_TAG" "$label"
  return 0
}

hint() {
  local first=1 line
  if [ "$1" = "$LAST_HINT" ]; then out "      ${C_YEL}${S_HINT}${C_R} ${C_D}same fix as above${C_R}"; return; fi
  LAST_HINT=$1
  while IFS= read -r line; do
    if [ "$first" = 1 ]; then out "      ${C_YEL}${S_HINT}${C_R} ${line}"; first=0
    else out "        ${line}"; fi
  done <<EOF
$1
EOF
}

pass() { _result pass "$1" "${2-}"; }

info() { _result info "$1" "${2-}"; }

skip() { _result skip "$1" "${2-}"; }

warn() { _result warn "$1" "${2-}"; [ -n "${3-}" ] && hint "$3"; record warn "$1" "${2-}" "${3-}"; }

fail() { _result fail "$1" "${2-}"; [ -n "${3-}" ] && hint "$3"; record fail "$1" "${2-}" "${3-}"; }

verbose() { [ "$VERBOSE" = 1 ] && out "      ${C_D}$1${C_R}"; rep "      [raw] $1"; }

have() { command -v "$1" >/dev/null 2>&1; }

# with_timeout SECS CMD...: run an external command with a time limit (macOS has no timeout(1))
with_timeout() {
  local secs=$1; shift
  if have timeout; then timeout "$secs" "$@"; return $?; fi
  if have gtimeout; then gtimeout "$secs" "$@"; return $?; fi
  "$@" &
  local pid=$!
  ( sleep "$secs"; kill -TERM "$pid" 2>/dev/null; sleep 1; kill -KILL "$pid" 2>/dev/null ) >/dev/null 2>&1 &
  local w=$!
  wait "$pid"; local rc=$?
  kill "$w" 2>/dev/null; wait "$w" 2>/dev/null
  return $rc
}

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# A host that means "this machine": a proxy there is out of a pod's reach
is_local_host() { case $(lower "$1") in localhost|localhost.*|127.*|::1|\[::1\]|0.0.0.0) return 0 ;; esac; return 1; }

# parse_manager_url URL: sets MGR_BASE, MGR_HOST, MGR_PORT, MGR_SCHEME; may set ACCOUNT_ID
parse_manager_url() {
  local u=$1 rest hostport path acct
  case $u in *://*) ;; *) u="https://$u" ;; esac
  MGR_SCHEME=$(lower "${u%%://*}")
  rest=${u#*://}
  hostport=${rest%%[/#?]*}
  path=${rest#"$hostport"}
  # A browser URL carries the account ID: .../account/<ID>/...
  acct=$(printf '%s' "$path" | sed -n 's#.*/account/\([A-Za-z0-9_-]\{6,\}\).*#\1#p' | head -1)
  if [ -n "$acct" ] && [ -z "$ACCOUNT_ID" ]; then ACCOUNT_ID=$acct; URL_GAVE_ACCOUNT=1; fi
  # Keep only a cluster prefix (prod-2 uses /gratis); drop /ng/..., /gateway, #/... and the rest
  case $path in /gratis|/gratis/*|/gratis#*|/gratis\?*) path=/gratis ;; *) path="" ;; esac
  MGR_HOST=$(lower "${hostport%%:*}")
  case $hostport in *:*) MGR_PORT=${hostport##*:} ;; *) if [ "$MGR_SCHEME" = http ]; then MGR_PORT=80; else MGR_PORT=443; fi ;; esac
  MGR_BASE="$MGR_SCHEME://$hostport$path"
}

# parse_proxy URL: sets PX_URL PX_SCHEME PX_HOST PX_PORT PX_USER PX_DISPLAY
parse_proxy() {
  local u=$1 rest cred hostport
  case $u in *://*) ;; *) u="http://$u" ;; esac
  PX_SCHEME=$(lower "${u%%://*}")
  rest=${u#*://}; rest=${rest%%/*}
  PX_USER=""; cred=""
  case $rest in *@*) cred=${rest%@*}; hostport=${rest##*@}; PX_USER=${cred%%:*} ;; *) hostport=$rest ;; esac
  PX_HOST=${hostport%%:*}
  case $hostport in *:*) PX_PORT=${hostport##*:} ;; *) PX_PORT="" ;; esac
  PX_URL="$PX_SCHEME://${cred:+$cred@}$PX_HOST${PX_PORT:+:$PX_PORT}"
  if [ -n "$cred" ]; then
    case $cred in *:*) PX_DISPLAY="$PX_SCHEME://$PX_USER:****@$PX_HOST${PX_PORT:+:$PX_PORT}" ;;
                  *) PX_DISPLAY="$PX_SCHEME://$PX_USER@$PX_HOST${PX_PORT:+:$PX_PORT}" ;; esac
  else PX_DISPLAY=$PX_URL; fi
}

# in_no_proxy HOST: true if HOST matches an entry in NOPROXY_LIST
in_no_proxy() {
  local h e
  h=$(lower "$1")
  for e in $(printf '%s' "$NOPROXY_LIST" | tr ',' ' '); do
    e=$(lower "$e"); e=${e%%:*}
    [ -z "$e" ] && continue
    [ "$e" = "*" ] && return 0
    case $e in .*) e=${e#.} ;; esac
    case $e in \*.*) e=${e#\*.} ;; esac
    [ "$h" = "$e" ] && return 0
    case $h in *".$e") return 0 ;; esac
  done
  return 1
}

cfg_quote() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

# Curl reads its proxy from a config file (mode 600), so a proxy password never shows in ps.
write_curl_configs() {
  umask 077
  {
    printf 'noproxy = "*"\n'
    [ -n "${CUSTOM_CA:-}" ] && printf 'cacert = "%s"\n' "$CUSTOM_CA"
    printf 'user-agent = "%s/%s"\n' "$TOOL" "$VERSION"
  } > "$WORK/direct.cfg"
  if [ -n "$PROXY_URL" ]; then
    {
      printf 'proxy = "%s"\n' "$(cfg_quote "$PROXY_URL")"
      [ -n "${CUSTOM_CA:-}" ] && printf 'cacert = "%s"\n' "$CUSTOM_CA"
      printf 'user-agent = "%s/%s"\n' "$TOOL" "$VERSION"
    } > "$WORK/proxy.cfg"
  fi
}

# path_for HOST: "proxy" if the $THING would reach HOST through the proxy, else "direct"
path_for() {
  if [ -n "$PROXY_URL" ] && ! in_no_proxy "$1"; then echo proxy; else echo direct; fi
}

# http_probe MODE URL [curl args...]
# Sets P_RC P_CODE P_PCODE P_IP P_TCONN P_TTLS P_TTOTAL P_REDIRS P_EFF P_ERR.
# The response is in $WORK/body, headers in $WORK/hdrs, curl -v output in $WORK/verbose.
http_probe() {
  local mode=$1 url=$2 cfg w; shift 2
  cfg="$WORK/direct.cfg"; [ "$mode" = proxy ] && cfg="$WORK/proxy.cfg"
  : > "$WORK/body"; : > "$WORK/hdrs"
  w=$(curl -K "$cfg" -sS -v -o "$WORK/body" -D "$WORK/hdrs" --connect-timeout "$T" -m "$((T * 2))" \
        -w '%{http_code}|%{http_connect}|%{remote_ip}|%{time_connect}|%{time_appconnect}|%{time_total}|%{num_redirects}|%{url_effective}' \
        "$@" "$url" 2>"$WORK/verbose")
  P_RC=$?
  IFS='|' read -r P_CODE P_PCODE P_IP P_TCONN P_TTLS P_TTOTAL P_REDIRS P_EFF <<EOF
$w
EOF
  P_ERR=$(grep '^curl: (' "$WORK/verbose" | tail -1 | sed 's/^curl: ([0-9]*) //')
  [ "$P_RC" != 0 ] && verbose "curl exit $P_RC: $P_ERR"
  return 0
}

hdr() { grep -i "^$1:" "$WORK/hdrs" | tail -1 | cut -d: -f2- | sed 's/^ *//' | tr -d '\r'; }

ms() { awk -v s="${1:-0}" 'BEGIN{printf "%d", s * 1000}'; }

html_title() { tr -d '\r\n' < "$WORK/body" | sed -n 's/.*<[Tt][Ii][Tt][Ll][Ee][^>]*>\([^<]*\)<.*/\1/p' | cut -c1-80; }

# resolve HOST: print its IP addresses, one per line
resolve() {
  local h=$1
  case $h in *[!0-9.]*) ;; *) echo "$h"; return 0 ;; esac
  if have getent; then
    with_timeout "$T" getent ahosts "$h" 2>/dev/null | awk '{print $1}' | awk '!seen[$0]++'
  elif have dscacheutil; then
    with_timeout "$T" dscacheutil -q host -a name "$h" 2>/dev/null | awk '/^ipv?6?_?address:/{print $2}' | awk '!seen[$0]++'
  elif have python3; then
    with_timeout "$T" python3 -c 'import socket,sys
for a in dict.fromkeys(i[4][0] for i in socket.getaddrinfo(sys.argv[1], 443)): print(a)' "$h" 2>/dev/null
  elif have nslookup; then
    with_timeout "$T" nslookup "$h" 2>/dev/null | awk '/^Address/ && !/#/{print $2}'
  fi
}

# tcp_probe HOST PORT: 0 open, 1 refused or unreachable, 2 timed out
tcp_probe() {
  with_timeout "$T" bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$1" "$2" >/dev/null 2>&1
  local rc=$?
  [ $rc = 0 ] && return 0
  [ $rc -ge 124 ] && return 2
  return 1
}

# classify_issuer "ISSUER": prints public, intercept:<vendor> or unknown
classify_issuer() {
  local s v
  s=$(lower "$1")
  for v in zscaler netskope "palo alto" paloalto fortinet fortigate "blue coat" bluecoat symantec \
           broadcom "cisco umbrella" umbrella opendns forcepoint websense sophos "check point" checkpoint \
           mcafee skyhigh barracuda iboss menlo squid mitmproxy charles fiddler do_not_trust kaspersky \
           eset avast bitdefender untangle lightspeed "cato networks" "gateway ca" "trend micro" \
           contentkeeper smoothwall securly "ssl inspection" "ssl-inspection" inspection decrypt \
           firewall "proxy"; do
    case $s in *"$v"*) echo "intercept:$v"; return ;; esac
  done
  for v in digicert "google trust services" "let's encrypt" isrg amazon sectigo comodo usertrust \
           globalsign entrust godaddy starfield microsoft cloudflare identrust zerossl "ssl.com" \
           quovadis buypass baltimore geotrust rapidssl thawte certum harica actalis certainly; do
    case $s in *"$v"*) echo public; return ;; esac
  done
  echo unknown
}

tls_issuer() { grep -E '^\*[[:space:]]+issuer:' "$WORK/verbose" | head -1 | sed 's/^\*[[:space:]]*issuer:[[:space:]]*//'; }

tls_version() {   # from "SSL connection using TLSv1.3 / ..."; curl also logs record-layer versions
  grep -E 'SSL connection using|TLS connection using' "$WORK/verbose" | grep -oE 'TLSv1(\.[0-3])?' | head -1
}

issuer_short() {
  local o cn
  o=$(printf '%s' "$1" | sed -n 's/.*O[[:space:]]*=[[:space:]]*\([^;,/]*\).*/\1/p')
  cn=$(printf '%s' "$1" | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^;,/]*\).*/\1/p')
  if [ -n "$o" ] && [ -n "$cn" ]; then printf '%s (%s)' "$o" "$cn"; elif [ -n "$o$cn" ]; then printf '%s' "$o$cn"; else printf '%s' "$1"; fi
}

http_date_epoch() {
  LC_ALL=C date -u -d "$1" +%s 2>/dev/null && return
  LC_ALL=C date -j -u -f '%a, %d %b %Y %H:%M:%S %Z' "$1" +%s 2>/dev/null
}

human_bytes() { awk -v b="${1:-0}" 'BEGIN{ if (b>=1073741824) printf "%.1f GB", b/1073741824; else if (b>=1048576) printf "%.0f MB", b/1048576; else printf "%d KB", b/1024 }'; }

cloud_hint() {
  case ${CLOUD:-} in
    aws) printf 'On AWS: check the security group outbound rules and the subnet network ACL, and that a private subnet routes 0.0.0.0/0 to a NAT gateway.' ;;
    azure) printf 'On Azure: check the NSG outbound rules, and any route table that sends traffic to Azure Firewall or an NVA. Allow the host there.' ;;
    gcp) printf 'On GCP: check the VPC firewall egress rules, and that a VM without an external IP has Cloud NAT.' ;;
    *) printf 'Allow outbound TCP %s on your firewall, or route the traffic through a proxy (--proxy http://host:port).' "${1:-443}" ;;
  esac
}

diagnose_egress() {
  [ -n "$EGRESS_STATE" ] && return
  http_probe direct "https://www.google.com/generate_204"
  if [ "$P_RC" = 0 ] && [ -n "$P_CODE" ] && [ "$P_CODE" != 000 ]; then EGRESS_STATE=ok; return; fi
  if tcp_probe 1.1.1.1 443; then EGRESS_STATE=ok; else EGRESS_STATE=blocked; fi
}

# explain MODE HOST: sets WHY (short reason) and FIX (what to do) from the last http_probe
explain() {
  local mode=$1 host=$2 port=${3:-443}
  WHY=""; FIX=""
  local via="direct"; [ "$mode" = proxy ] && via="through the proxy"
  if [ "$P_RC" = 28 ] && printf '%s' "$P_ERR" | grep -qi 'resolv'; then
    if [ "$mode" = proxy ]; then P_RC=5; else P_RC=6; fi
  fi
  # The proxy answered CONNECT with an error. Older curl exits 56 here, curl 8 exits 7.
  local pc=$P_PCODE
  case $pc in ''|000) pc=$(printf '%s' "$P_ERR" | sed -n 's/.*CONNECT tunnel failed, response \([0-9][0-9][0-9]\).*/\1/p') ;; esac
  if [ "$mode" = proxy ] && [ "$P_RC" != 0 ]; then
    case $pc in
      407) WHY="the proxy wants credentials (HTTP 407)"
           FIX="Pass them: --proxy http://USER:PASSWORD@$PX_HOST:$PX_PORT. The $THING needs them too: $PROXY_CRED_FIX"
           return ;;
      403) WHY="the proxy blocked $host (HTTP 403 to CONNECT)"; FIX="Ask your proxy team to allow $host on port $port."; return ;;
      [45][0-9][0-9]) WHY="the proxy refused the tunnel (HTTP $pc)"; FIX="Ask your proxy team to allow CONNECT to $host:$port."; return ;;
    esac
  fi
  case $P_RC in
    5) WHY="can't resolve the proxy host"; FIX="Check the proxy host name: $PX_DISPLAY" ;;
    6) WHY="DNS lookup for $host failed"
       FIX="This machine can't resolve $host. See the DNS section above: check /etc/resolv.conf or your VPC/VNet
DNS settings, or ask whether a DNS filter blocks it." ;;
    7)
      # curl 8 says only "Could not connect to server"; the reason is in the -v log
      local why7; why7="$P_ERR $(grep -iE 'connect to .* failed|Connection refused|unreachable|No route' "$WORK/verbose" | tail -2)"
      if [ "$mode" = proxy ] && [ "$P_PCODE" = 000 ] && printf '%s' "$why7" | grep -q "$PX_HOST port $PX_PORT"; then
        WHY="can't connect to the proxy"; FIX="Nothing is listening at $PX_DISPLAY, or a firewall blocks it. Check the proxy host and port."
      else
        case $why7 in
          *[Rr]efused*) WHY="connection refused on port $port (a firewall is rejecting it)"
                        FIX="Something between here and $host actively rejects TCP $port. $(cloud_hint "$port")" ;;
          *[Uu]nreachable*|*"No route"*) WHY="no network route to $host"
                        FIX="This machine has no route for that address. $(cloud_hint "$port")" ;;
          *) WHY="couldn't connect ($P_ERR)"; FIX=$(cloud_hint "$port") ;;
        esac
      fi ;;
    28)
      if [ "$(ms "$P_TCONN")" = 0 ]; then
        if [ "$mode" = proxy ]; then WHY="timed out connecting to the proxy"; FIX="Can this machine reach $PX_HOST:$PX_PORT? Check the proxy address and any firewall in between."
        else
          WHY="timed out connecting on port $port (a firewall is silently dropping it)"
          diagnose_egress
          if [ "$EGRESS_STATE" = blocked ]; then
            FIX="This ${WHERE_WORD:-machine} has no outbound internet access at all, not just to Harness. $(cloud_hint "$port")
If your network requires a proxy, rerun with --proxy http://host:port."
          else
            FIX="Other HTTPS sites work, so $host is blocked specifically. Add $host to your firewall or egress allowlist (TCP $port)."
          fi
        fi
      else
        WHY="connected, but the response timed out"; FIX="Something in the path accepts the connection and then stalls it: often a TLS-inspecting firewall or IPS. Exempt $host from inspection."
      fi ;;
    35) WHY="TLS handshake failed ${via}"; FIX="A firewall or proxy is breaking TLS to $host (often SNI filtering or TLS inspection). Allow $host without inspection." ;;
    51|58|60|77|83) WHY="TLS certificate not trusted"; FIX="" ;;   # handled by the caller, which looks up the issuer
    52) WHY="the server closed the connection without a reply"; FIX="Usually a firewall or IPS cutting the connection. Allow $host." ;;
    56|97)
      case $P_PCODE in
        407) WHY="the proxy wants credentials (HTTP 407)"
             FIX="Pass them: --proxy http://USER:PASSWORD@$PX_HOST:$PX_PORT. The $THING needs them too: $PROXY_CRED_FIX" ;;
        403) WHY="the proxy blocked $host (HTTP 403 to CONNECT)"; FIX="Ask your proxy team to allow $host on port $port." ;;
        000|"") WHY="connection reset ${via}"; FIX="A firewall, IPS or proxy reset the connection, often because of an SNI or URL-category filter. Allow $host." ;;
        *) WHY="the proxy refused the tunnel (HTTP $P_PCODE)"; FIX="Ask your proxy team to allow CONNECT to $host:$port." ;;
      esac ;;
    0) WHY="HTTP $P_CODE"; FIX="" ;;
    *) WHY="curl error $P_RC: $P_ERR"; FIX="" ;;
  esac
}

ca_fix() {
  local k8s
  k8s=$(printf '%s' "$CA_FIX_K8S" | sed "s/NAMESPACE/$NAMESPACE/")
  printf 'Or ask your security team to exempt *.harness.io from TLS inspection.\n%s\n  %s' \
    "$CA_FIX_LABEL" "$(printf '%s' "$k8s" | sed '2s/^/  /')"
  [ -n "${CA_FIX_DOCKER:-}" ] && printf '\nDocker:\n  %s' "$CA_FIX_DOCKER"
  return 0
}

check_tls() {   # check_tls LABEL MODE HOST, after a successful probe
  local label=$1 mode=$2 host=$3 iss cls ver
  iss=$(tls_issuer); ver=$(tls_version)
  [ -z "$iss" ] && { info "$label" "${ver:-TLS} (couldn't read the certificate issuer)"; return; }
  cls=$(classify_issuer "$iss")
  if [ "$cls" != public ] && [ -n "${CUSTOM_CA:-}" ]; then
    INTERCEPT_SEEN=1; INTERCEPT_ISSUER=$(issuer_short "$iss")
    pass "$label" "${ver:+$ver, }issued by $(issuer_short "$iss") (TLS inspection), trusted through the $THING's custom CA"
    return
  fi
  case $cls in
    public) pass "$label" "${ver:+$ver, }issued by $(issuer_short "$iss")" ;;
    intercept:*)
      INTERCEPT_SEEN=1; INTERCEPT_ISSUER=$(issuer_short "$iss")
      warn "$label" "intercepted: issued by $(issuer_short "$iss"), not a public CA" \
        "Your network inspects TLS to $host. This machine trusts that CA, but the $THING
container has its own trust store and won't. Add the inspecting proxy's root CA to the $THING$CA_HELM_HINT.
$(ca_fix)" ;;
    *)
      INTERCEPT_SEEN=1; INTERCEPT_ISSUER=$(issuer_short "$iss")
      warn "$label" "issued by $(issuer_short "$iss"), which isn't a public CA I recognize" \
        "This looks like TLS inspection. If it is, the $THING needs that root CA too$CA_HELM_HINT.
$(ca_fix)" ;;
  esac
}

# After a certificate failure: retry without verification just to read who issued the certificate
explain_cert_failure() {
  local label=$1 mode=$2 url=$3 host=$4 iss
  http_probe "$mode" "$url" -k
  iss=$(tls_issuer)
  INTERCEPT_SEEN=1; INTERCEPT_ISSUER=$(issuer_short "${iss:-unknown}")
  fail "$label" "certificate not trusted: issued by $(issuer_short "${iss:-an unknown CA}")" \
    "Something between here and $host re-signs TLS with its own CA (TLS inspection). Neither this
machine nor the $THING trusts it. Add that root CA to the $THING$CA_HELM_HINT:
$(ca_fix)"
}

detect_cloud() {
  CLOUD=""; CLOUD_NAME=""
  local v p b
  v=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null); p=$(cat /sys/class/dmi/id/product_name 2>/dev/null)
  b=$(cat /sys/class/dmi/id/bios_version 2>/dev/null)
  case "$v $p $b" in
    *[Aa]mazon*) CLOUD=aws; CLOUD_NAME="AWS EC2" ;;
    *Google*) CLOUD=gcp; CLOUD_NAME="Google Compute Engine" ;;
    *"Microsoft Corporation"*"Virtual Machine"*) CLOUD=azure; CLOUD_NAME="Azure VM" ;;
    *[Oo]racle*|*OracleCloud*) CLOUD=oci; CLOUD_NAME="Oracle Cloud" ;;
  esac
  [ -z "$CLOUD" ] && [ -r /sys/hypervisor/uuid ] && case $(cat /sys/hypervisor/uuid) in ec2*) CLOUD=aws; CLOUD_NAME="AWS EC2" ;; esac
}

section_proxy() {
  section "Proxy"
  local src="" fwd_px fwd_np
  fwd_px=${REC_TAG}_FWD_PROXY; fwd_px=${!fwd_px:-}
  fwd_np=${REC_TAG}_FWD_NOPROXY; fwd_np=${!fwd_np:-}
  PROXY_URL=""; NOPROXY_LIST=""
  if [ "$DIRECT_ONLY" = 1 ]; then src=""
  elif [ -n "$PROXY_OPT" ]; then PROXY_URL=$PROXY_OPT; src="--proxy"
  elif [ -n "${fwd_px:-}" ]; then PROXY_URL=$fwd_px; src="the machine that started this pod"
  elif [ -n "${PROXY_ENV_VARS:-}" ] && [ -n "${PROXY_HOST:-}" ]; then   # the delegate's own variables
    PROXY_URL="$(lower "${PROXY_SCHEME:-http}")://${PROXY_HOST}${PROXY_PORT:+:$PROXY_PORT}"; src="PROXY_HOST"
    if [ -n "${PROXY_USER:-}" ]; then
      PROXY_URL="$(lower "${PROXY_SCHEME:-http}")://${PROXY_USER}:${PROXY_PASSWORD:-}@${PROXY_HOST}${PROXY_PORT:+:$PROXY_PORT}"
    fi
  elif [ -n "${https_proxy:-}" ]; then PROXY_URL=$https_proxy; src="https_proxy"
  elif [ -n "${HTTPS_PROXY:-}" ]; then PROXY_URL=$HTTPS_PROXY; src="HTTPS_PROXY"
  elif [ -n "${all_proxy:-}${ALL_PROXY:-}" ]; then PROXY_URL=${all_proxy:-$ALL_PROXY}; src="ALL_PROXY"
  elif [ -n "${http_proxy:-}${HTTP_PROXY:-}" ]; then PROXY_URL=${http_proxy:-$HTTP_PROXY}; src="http_proxy"
  fi
  if [ -n "$NOPROXY_OPT" ]; then NOPROXY_LIST=$NOPROXY_OPT
  elif [ -n "$fwd_np" ]; then NOPROXY_LIST=$fwd_np
  else NOPROXY_LIST=${NO_PROXY:-${no_proxy:-}}; fi
  # kubectl keeps reaching the API server the way it does in this shell: through its proxy
  # settings (often an SSM or SSH tunnel on localhost), or --kube-proxy.
  KUBE_ENV=(); KUBE_PROXY_SHOW=""
  local v
  if [ -n "$KUBE_PROXY_OPT" ]; then
    KUBE_ENV=("HTTPS_PROXY=$KUBE_PROXY_OPT" "https_proxy=$KUBE_PROXY_OPT")
    [ -n "${NO_PROXY:-${no_proxy:-}}" ] && KUBE_ENV[${#KUBE_ENV[@]}]="NO_PROXY=${NO_PROXY:-$no_proxy}"
    KUBE_PROXY_SHOW="$(safe_url "$KUBE_PROXY_OPT") (--kube-proxy)"
  else
    for v in HTTPS_PROXY https_proxy HTTP_PROXY http_proxy ALL_PROXY all_proxy NO_PROXY no_proxy; do
      [ -n "${!v:-}" ] && KUBE_ENV[${#KUBE_ENV[@]}]="$v=${!v}"
    done
    for v in HTTPS_PROXY https_proxy; do
      [ -n "${!v:-}" ] && { KUBE_PROXY_SHOW="$(safe_url "${!v}") ($v from your shell)"; break; }
    done
  fi
  # From here on curl gets its proxy only from our config files.
  unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY all_proxy NO_PROXY no_proxy

  if [ -n "$PROXY_URL" ]; then
    parse_proxy "$PROXY_URL"; PROXY_URL=$PX_URL
    if [ -z "$PX_PORT" ]; then
      fail "Proxy" "$PX_DISPLAY has no port" "Give the port: http://$PX_HOST:3128, for example.$PROXY_PORT_HINT"
      PROXY_URL=""
    else
      info "Proxy" "$PX_DISPLAY (from $src)"
      spin_start "Connecting to the proxy"
      if tcp_probe "$PX_HOST" "$PX_PORT"; then pass "Proxy reachable" "$PX_HOST:$PX_PORT accepts connections"
      else
        local rc=$?
        if [ $rc = 2 ]; then fail "Proxy reachable" "timed out connecting to $PX_HOST:$PX_PORT" "Check the proxy address, and any firewall between this machine and the proxy."
        else fail "Proxy reachable" "can't connect to $PX_HOST:$PX_PORT" "Nothing is listening there, or the name doesn't resolve. Check the proxy host and port."; fi
      fi
      [ -n "$NOPROXY_LIST" ] && info "No proxy for" "$NOPROXY_LIST"
    fi
  else
    if [ "$DIRECT_ONLY" = 1 ]; then info "Proxy" "none (--direct)"; else info "Proxy" "none set; connecting directly"; fi
  fi
  if [ "$OS" = Darwin ] && [ "$IN_POD" = 0 ] && have scutil; then
    local sc; sc=$(scutil --proxy 2>/dev/null)
    if printf '%s' "$sc" | grep -q 'ProxyAutoConfigEnable : 1' && [ -n "$PROXY_OPT" ]; then
      info "macOS proxy" "System Settings uses a PAC file; testing --proxy instead"
    elif printf '%s' "$sc" | grep -q 'ProxyAutoConfigEnable : 1'; then
      warn "macOS proxy" "a PAC file is set in System Settings" \
        "The $THING can't use a PAC file. Ask your network team for the explicit proxy host and port, and test it with --proxy."
    elif printf '%s' "$sc" | grep -q 'HTTPSEnable : 1' && [ -z "$PROXY_URL" ]; then
      local h p; h=$(printf '%s' "$sc" | awk '/HTTPSProxy :/{print $3}'); p=$(printf '%s' "$sc" | awk '/HTTPSPort :/{print $3}')
      warn "macOS proxy" "System Settings uses $h:$p, but this shell has no proxy" \
        "If the $THING's network needs that proxy too, rerun with --proxy http://$h:$p."
    fi
  fi
  write_curl_configs
}

section_dns() {
  section "DNS"
  local ns ips h
  if [ "$OS" = Darwin ] && have scutil; then
    ns=$(scutil --dns 2>/dev/null | awk '/nameserver\[[0-9]+\]/{print $3}' | awk '!s[$0]++' | head -3 | tr '\n' ' ' | sed 's/ *$//')
  else
    ns=$(awk '/^nameserver/{print $2}' /etc/resolv.conf 2>/dev/null | head -3 | tr '\n' ' ' | sed 's/ *$//')
  fi
  info "Resolvers" "${ns:-none found}"
  DNS_HOSTS=${DNS_HOSTS:-$MGR_HOST}
  for h in $DNS_HOSTS; do
    spin_start "Resolving $h"
    ips=$(resolve "$h" | head -4 | paste -sd ' ' -)
    if [ -n "$ips" ]; then pass "Resolve $h" "$ips"
    elif [ "$(path_for "$h")" = proxy ]; then
      warn "Resolve $h" "doesn't resolve here; the proxy will resolve it" "Fine if the proxy handles DNS. If the manager checks below fail, check DNS."
    else
      local other; other=$(resolve www.google.com | head -1)
      if [ -n "$other" ]; then
        fail "Resolve $h" "no answer (other names resolve)" "Your DNS answers for other domains but not $h: a DNS filter or split-horizon zone is blocking it. Allow *.harness.io in DNS."
      else
        fail "Resolve $h" "no answer, and no other names resolve either" "This machine's DNS isn't working. Check the resolvers above (/etc/resolv.conf, or your VPC/VNet DNS settings)."
      fi
    fi
  done
}

# Discover which SaaS cluster an account lives on. Sets FOUND_BASE.
discover_cluster() {
  FOUND_BASE=""
  local b m h
  for b in $SAAS_MANAGERS; do
    h=${b#https://}; h=${h%%/*}
    m=$(path_for "$h")
    http_probe "$m" "$b/api/account/$ACCOUNT_ID/status" -m "$T"
    if [ "$P_RC" = 0 ] && grep -q '"resource":"ACTIVE"' "$WORK/body"; then FOUND_BASE=$b; return 0; fi
  done
  return 1
}

# json_objects DEPTH < file: print each JSON object/array that starts at nesting DEPTH, one per line
json_objects() {
  awk -v want="$1" 'BEGIN{RS="\001"} {
    s=$0; d=0; buf=""; ins=0; esc=0; n=length(s)
    for (i=1; i<=n; i++) {
      c=substr(s,i,1)
      if (ins) { if (d>=want) buf=buf c; if (esc) esc=0; else if (c=="\\") esc=1; else if (c=="\"") ins=0; continue }
      if (c=="\"") { ins=1; if (d>=want) buf=buf c; continue }
      if (c=="{" || c=="[") { d++; if (d>=want) buf=buf c; continue }
      if (c=="}" || c=="]") { if (d>=want) buf=buf c; if (d==want) { print buf; buf="" } d--; continue }
      if (d>=want && c!=" " && c!="\n" && c!="\r" && c!="\t") buf=buf c
    }
  }'
}

jfield() { grep -oE "\"$1\":(\"[^\"]*\"|[0-9]+)" | head -1 | cut -d: -f2- | tr -d '"'; }

# parse_image REF: sets IMG_REG (API host), IMG_REPO, IMG_TAG
parse_image() {
  local ref=$1 first rest
  IMG_TAG="latest"
  case $ref in *@sha256:*) IMG_TAG=${ref#*@}; ref=${ref%@*} ;; esac
  first=${ref%%/*}
  case $first in
    *.*|*:*|localhost) IMG_REG=$first; rest=${ref#*/} ;;
    *) IMG_REG=docker.io; rest=$ref ;;
  esac
  case $rest in *:*) [ "$IMG_TAG" = latest ] && IMG_TAG=${rest##*:}; rest=${rest%:*} ;; esac
  IMG_REPO=$rest
  if [ "$IMG_REG" = docker.io ] || [ "$IMG_REG" = index.docker.io ]; then
    IMG_REG=registry-1.docker.io
    case $IMG_REPO in */*) ;; *) IMG_REPO="library/$IMG_REPO" ;; esac
  fi
}

# registry_auth: get an anonymous pull token if the registry wants one. Sets AUTH_HDR (a file) or AUTH_STATE
registry_auth() {
  local reg=$1 repo=$2 mode=$3 www realm service tok
  AUTH_HDR=""; AUTH_STATE=""
  http_probe "$mode" "https://$reg/v2/"
  REG_RC=$P_RC; REG_CODE=$P_CODE
  [ "$P_RC" = 0 ] || return 1
  [ "$P_CODE" = 200 ] && { AUTH_STATE=open; return 0; }
  www=$(hdr www-authenticate)
  case $(lower "$www") in
    bearer*)
      realm=$(printf '%s' "$www" | sed -n 's/.*realm="\([^"]*\)".*/\1/p')
      service=$(printf '%s' "$www" | sed -n 's/.*service="\([^"]*\)".*/\1/p')
      local th; th=${realm#https://}; th=${th%%/*}
      http_probe "$(path_for "$th")" "$realm?scope=repository:$repo:pull${service:+&service=$service}" -G
      if [ "$P_RC" != 0 ]; then AUTH_STATE=tokenfail; return 1; fi
      tok=$(grep -oE '"(token|access_token)":"[^"]*"' "$WORK/body" | head -1 | cut -d'"' -f4)
      if [ -z "$tok" ]; then AUTH_STATE=private; return 0; fi
      umask 077; printf 'Authorization: Bearer %s\n' "$tok" > "$WORK/auth.hdr"; AUTH_HDR="$WORK/auth.hdr"
      AUTH_STATE=token ;;
    basic*) AUTH_STATE=private ;;
    *) AUTH_STATE=open ;;
  esac
  return 0
}

reg_get() {   # reg_get MODE URL [curl args]
  local mode=$1 url=$2; shift 2
  if [ -n "$AUTH_HDR" ]; then http_probe "$mode" "$url" -H "@$AUTH_HDR" "$@"; else http_probe "$mode" "$url" "$@"; fi
}

# check_image LABEL IMAGE ARCH: registry API, manifest, and a sample of the biggest layer
check_image() {
  local label=$1 image=$2 arch=$3 mode digest objs o man size big bigsize total=0
  parse_image "$image"
  mode=$(path_for "$IMG_REG")
  local via=""; [ "$mode" = proxy ] && via=" via proxy"
  spin_start "Contacting $IMG_REG$via"
  if ! registry_auth "$IMG_REG" "$IMG_REPO" "$mode"; then
    if [ "${AUTH_STATE:-}" = tokenfail ]; then
      explain "$mode" "auth server"; fail "$label" "can't get a pull token: $WHY" "${FIX:-The registry token server is blocked. Allow it too.}"
    else
      case $REG_RC in 51|58|60|77|83) explain_cert_failure "$label" "$mode" "https://$IMG_REG/v2/" "$IMG_REG" ;;
        *) explain "$mode" "$IMG_REG"; fail "$label" "can't reach $IMG_REG$via: $WHY" "$FIX" ;; esac
    fi
    return 1
  fi
  if [ "$AUTH_STATE" = private ]; then
    warn "$label" "$IMG_REG wants credentials; can't test the pull anonymously" \
      "If this is your own mirror, $PULL_SECRET_HINT"
    return 0
  fi
  if [ "$IMG_TAG" = "@@latest" ]; then   # the delegate script's default: its newest tag
    IMG_TAG=$(latest_delegate_tag "$mode")
    [ -n "$IMG_TAG" ] || IMG_TAG=$FALLBACK_TAG
    # shellcheck disable=SC2034  # the delegate script's summary reads it
    RESOLVED_TAG=$IMG_TAG
  fi
  spin_start "Fetching the $IMG_REPO:$IMG_TAG manifest"
  if [ "$IMG_REG" = registry-1.docker.io ]; then   # HEAD doesn't count against Docker Hub's pull limit
    reg_get "$mode" "https://$IMG_REG/v2/$IMG_REPO/manifests/$IMG_TAG" -I -H "$ACCEPT_MANIFEST"
    local rl; rl=$(hdr ratelimit-remaining); rl=${rl%%;*}
    if [ -n "$rl" ] && [ -z "${RL_SHOWN:-}" ]; then   # once, however many images come from Docker Hub
      RL_SHOWN=1
      if [ "$rl" -lt 10 ]; then
        warn "Docker Hub pull limit" "$rl pulls left this window for this IP" "Anonymous pulls are rate-limited per IP. $DH_FIX"
      else info "Docker Hub pull limit" "$rl pulls left this window (anonymous, per IP)"; fi
    fi
  fi
  reg_get "$mode" "https://$IMG_REG/v2/$IMG_REPO/manifests/$IMG_TAG" -H "$ACCEPT_MANIFEST"
  if [ "$P_RC" != 0 ]; then explain "$mode" "$IMG_REG"; fail "$label" "manifest: $WHY" "$FIX"; return 1; fi
  case $P_CODE in
    200) ;;
    404) fail "$label" "$IMG_REPO:$IMG_TAG not found on $IMG_REG" "Check the image name and tag."; return 1 ;;
    401|403) warn "$label" "$IMG_REG refused an anonymous pull (HTTP $P_CODE)" "The $THING needs a pull secret for this registry."; return 0 ;;
    429) fail "$label" "rate-limited by $IMG_REG (HTTP 429)" "Docker Hub limits anonymous pulls per IP. $DH_FIX"; return 1 ;;
    *) fail "$label" "manifest request: HTTP $P_CODE" ""; return 1 ;;
  esac
  cp "$WORK/body" "$WORK/manifest.json"
  if grep -q '"manifests"' "$WORK/manifest.json"; then
    digest=""
    while IFS= read -r o; do
      case $o in *"\"architecture\":\"$arch\""*'"os":"linux"'*|*'"os":"linux"'*"\"architecture\":\"$arch\""*)
        digest=$(printf '%s' "$o" | jfield digest); break ;; esac
    done <<EOF
$(json_objects 3 < "$WORK/manifest.json")
EOF
    if [ -z "$digest" ]; then
      fail "$label" "no linux/$arch build of $IMG_REPO:$IMG_TAG" "The image doesn't support this CPU architecture."
      return 1
    fi
    reg_get "$mode" "https://$IMG_REG/v2/$IMG_REPO/manifests/$digest" -H "$ACCEPT_MANIFEST"
    [ "$P_RC" = 0 ] && [ "$P_CODE" = 200 ] || { fail "$label" "couldn't fetch the linux/$arch manifest (HTTP $P_CODE)" ""; return 1; }
    cp "$WORK/body" "$WORK/manifest.json"
  fi
  # Layers: the objects at depth 3 that have a digest and a size
  big=""; bigsize=0
  while IFS= read -r o; do
    size=$(printf '%s' "$o" | jfield size); digest=$(printf '%s' "$o" | jfield digest)
    [ -n "$size" ] && [ -n "$digest" ] || continue
    total=$((total + size))
    [ "$size" -gt "$bigsize" ] && { bigsize=$size; big=$digest; }
  done <<EOF
$(json_objects 3 < "$WORK/manifest.json")
EOF
  pass "$label" "$IMG_REG/$IMG_REPO:$IMG_TAG, linux/$arch, $(human_bytes "$total") to pull"
  # Fetch the first KB of the biggest layer. Registries often redirect to a CDN on another host.
  if [ -n "$big" ]; then
    spin_start "Downloading a sample of a layer"
    reg_get "$mode" "https://$IMG_REG/v2/$IMG_REPO/blobs/$big" -L -r 0-1023
    local eh ll="Layer download" lw="works; layers come from"
    [ -n "${LAYERS_PER_IMAGE:-}" ] && { ll="  Layers (${IMG_REPO#harness/})"; lw="download works. They come from"; }
    eh=${P_EFF#*://}; eh=${eh%%/*}
    if [ "$P_RC" = 0 ] && { [ "$P_CODE" = 206 ] || [ "$P_CODE" = 200 ]; }; then
      if [ "$eh" != "$IMG_REG" ]; then pass "$ll" "$lw $eh"
      else pass "$ll" "${lw%%;*}"; fi
    else
      explain "$mode" "${eh:-$IMG_REG}"
      fail "$ll" "layers come from ${eh:-another host}: ${WHY:-HTTP $P_CODE}" \
        "The registry API works, but the layer download host ${eh:-} is blocked. Allow it too.${FIX:+
$FIX}"
      return 1
    fi
  fi
  return 0
}

section_extra() {
  [ -n "$EXTRA_CHECKS" ] || return 0
  section "Your other endpoints"
  local e host port mode
  for e in $EXTRA_CHECKS; do
    e=${e#*://}; e=${e%%/*}
    host=${e%%:*}; port=443; case $e in *:*) port=${e##*:} ;; esac
    if [ "$port" = 443 ]; then
      mode=$(path_for "$host")
      spin_start "Connecting to $host"
      http_probe "$mode" "https://$host/" -m "$T"
      if [ "$P_RC" = 0 ]; then pass "$host:443" "reachable (HTTP $P_CODE)$( [ "$mode" = proxy ] && printf ' via proxy')"
        check_tls "  TLS ($host)" "$mode" "$host"
      else
        case $P_RC in 51|58|60|77|83) explain_cert_failure "$host:443" "$mode" "https://$host/" "$host" ;;
          *) explain "$mode" "$host" 443; fail "$host:443" "$WHY" "$FIX" ;; esac
      fi
    else
      spin_start "Connecting to $host:$port"
      tcp_probe "$host" "$port"
      case $? in
        0) pass "$host:$port" "TCP connect works (direct)" ;;
        2) fail "$host:$port" "timed out (direct)" "A firewall is dropping TCP $port to $host. $(cloud_hint "$port")" ;;
        *) if [ -z "$(resolve "$host" | head -1)" ]; then fail "$host:$port" "doesn't resolve" "Check the name, and DNS."
           else fail "$host:$port" "refused (direct)" "Nothing listens there, or a firewall rejects TCP $port."; fi ;;
      esac
    fi
  done
}

to_mib() {   # Kubernetes quantity to MiB
  awk -v q="$1" 'BEGIN{
    n=q; sub(/[A-Za-z]+$/,"",n); u=substr(q, length(n)+1)
    f["Ki"]=1/1024; f["Mi"]=1; f["Gi"]=1024; f["Ti"]=1048576; f["k"]=1000/1048576; f["M"]=1000000/1048576; f["G"]=1000000000/1048576; f[""]=1/1048576
    printf "%d", n * f[u] }'
}

# create_fail OUTPUT NAMESPACE IMAGE: report a probe pod the API server refused to create,
# naming what refused it (Binary Authorization, Gatekeeper, Kyverno, Pod Security, a quota,
# a LimitRange, RBAC, ...) and what to change. Admission rejects the pod before anything
# runs, so the real pods would never start, even though helm says "deployed".
create_fail() {
  local raw=$1 ns=$2 img=$3 msg l who fix name prefix
  msg=$(printf '%s' "$raw" | tr '\n' ' ' | sed -e 's/^Error from server ([^)]*): //' \
    -e 's/^error when creating "[^"]*": //' -e 's/  */ /g' -e 's/ $//')
  l=$(lower "$msg")
  case $img in */*) prefix=${img%/*}/ ;; *) prefix=$img ;; esac
  case $l in
    *"binary authorization"*|*violates_policy*|*"image policy webhook"*|*imagepolicywebhook*)
      who="Binary Authorization (GKE)"
      fix="The cluster's Binary Authorization policy doesn't allow $img.
Ask its owner to allow the Harness images, e.g. an allowlist pattern ${prefix}*
(gcloud container binauthz policy export shows the policy), or mirror the $CF_IMAGES
images to a registry the policy allows and pass --image ($CF_IMAGE_HELM)." ;;
    *gatekeeper*)
      name=$(printf '%s' "$msg" | sed -n 's/.*denied the request: \[\([^]]*\)\].*/\1/p')
      who="Gatekeeper${name:+ constraint $name} (Policy Controller on GKE)"
      fix="kubectl get constraints shows it. If it's an allowed-registries rule (K8sAllowedRepos), add $prefix
to its repos or exclude $ns from it; otherwise change what it objects to. Or mirror the
$CF_IMAGES images to an allowed registry and pass --image." ;;
    *kyverno*)
      name=$(printf '%s' "$msg" | sed -n 's/.*following polic[a-z]* \([A-Za-z0-9._-]*\).*/\1/p')
      who="Kyverno${name:+ policy $name}"
      fix="kubectl get clusterpolicy,policy -A shows it. Ask its owner for a PolicyException for the $THING in $ns,
or change what it objects to (an image registry rule: mirror the images and pass --image)." ;;
    *"violates podsecurity"*)
      who="Pod Security"
      fix="$ns enforces a Pod Security level the $THING doesn't meet ($CF_PSA_WHY).
Label it pod-security.kubernetes.io/enforce=baseline, or $CF_PSA_FIX." ;;
    *"exceeded quota"*|*"failed quota"*)
      who="a ResourceQuota"
      fix="The quota in $ns has no room for the $THING$CF_QUOTA_SIZE: kubectl describe quota -n $ns.
$CF_QUOTA_FIX" ;;
    *"maximum cpu usage"*|*"maximum memory usage"*|*"minimum cpu usage"*|*"minimum memory usage"*|*"limit to request ratio"*)
      who="a LimitRange"
      fix="The $THING's requests and limits are outside what $ns allows: kubectl describe limitrange -n $ns.
Set cpu and memory in your Helm values within it, or ask for the LimitRange to be widened." ;;
    *"cannot create resource"*)
      who="your Kubernetes permissions"
      fix="Your kubectl user can't create pods in $ns. That's your access, not the $THING's: ask for it, or have
someone who can create pods in $ns run this." ;;
    *"service account"*"not found"*|*serviceaccount*"not found"*)
      who="a missing service account"
      fix="The pod's service account doesn't exist in $ns. Create it, or let the chart create it (serviceAccount.create)." ;;
    *"admission webhook"*)
      name=$(printf '%s' "$msg" | sed -n 's/.*admission webhook "\([^"]*\)".*/\1/p')
      who="admission webhook ${name:-(unnamed)}"
      fix="kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations shows which tool owns it.
Ask its owner what it objects to." ;;
    *) who="the API server"
       fix="An admission policy (Binary Authorization, Gatekeeper, Kyverno, Pod Security) or a quota may be rejecting it." ;;
  esac
  fail "Probe pod" "rejected by $who: $(printf '%s' "$msg" | cut -c1-300)" "$fix
It would reject $CF_TAIL"
}
# <<< lib/common.sh

usage() {
  cat <<'EOF'
Harness GitOps agent preflight: checks the network, the images, your Git server and the
Kubernetes cluster before you install the GitOps agent and its Argo CD, then says what to fix.

Usage: harness-gitops-agent-preflight.sh [options]

Where is the agent going?
  -n, --namespace NS      Namespace for the agent [harness-gitops]. It must exist: the
                          install doesn't create it
      --context CTX       kubectl context [the current one]. For EKS, the cluster name alone
                          works: it matches arn:aws:eks:...:cluster/NAME
      --as USER           Run the kubectl checks as this user, to test the permissions of
                          the account that will install the agent
      --namespaced        The agent is installed with the "Namespaced" option, so skip the
                          checks for cluster-wide permissions and CRDs
      --ha                You will install in High Availability mode (more CPU and memory)
      --no-in-cluster     Don't start the probe pod that tests the cluster's own network
      --pod-timeout SECS  How long to wait for the probe pod to start [300]
      --pod-label K=V     Extra label on the probe pod (repeat), to match a NetworkPolicy
      --probe-image IMAGE Image for the probe pod, if the agent image has no bash or curl
      --image-pull-secret NAME   Pull secret for the probe pod, if you mirror the images
      --toleration KEY[=VALUE]:EFFECT   Toleration for the probe pod (repeat), e.g.
                          CriticalAddonsOnly:NoSchedule when every node is tainted
      --node-selector K=V Node label the probe pod must run on (repeat)
      --pod-proxy URL     Proxy for the probe pod, if the cluster's differs from --proxy, or
                          none. A proxy on localhost isn't passed in: the pod can't reach it

Your Harness account (optional; with it, the check says if the account is found)
  -a, --account-id ID     Your account ID
  -u, --url URL           Your Harness URL [https://app.harness.io]

Your Git server
      --git-url URL       A repository the agent will read (repeat). Tests that the Git
                          host works and that the credentials work
      --git-host HOST     Git host to test [bitbucket.org and api.bitbucket.org]
      --git-ssh           Also test SSH (port 22) to the Git host
      --git-user NAME     User name for the token. For a Bitbucket Cloud API token, use
                          the account's Bitbucket user name (not the email). Without it:
                          x-bitbucket-api-token-auth for bitbucket.org, which works only
                          for repository or workspace access tokens. Otherwise git
      --git-token-env VAR The name of an environment variable that holds an access token
                          for --git-url. The token is never printed or stored

Images
      --image IMAGE       An image to test instead of the chart's own list (repeat). Use
                          this when you mirror the images to your own registry
      --chart REF         The GitOps chart, if you mirror it [gitops-helm from Harness]
      --chart-version V   Chart version [latest]
      --set KEY=VALUE     A chart --set value used to render the image list (repeat)

Network
      --proxy URL         Proxy to test: http://host:port or http://user:pass@host:port.
                          Default: HTTPS_PROXY from your shell
      --no-proxy LIST     Hosts that bypass the proxy [NO_PROXY from your shell]
      --kube-proxy URL    Proxy for kubectl to reach the API server [HTTPS_PROXY from your
                          shell, as kubectl uses it], e.g. an SSM or SSH tunnel on localhost
      --direct            Ignore proxy settings in the environment
      --check HOST[:PORT] Also test another host the agent will need (repeat)
      --timeout SECS      Timeout for each network check [8]

Output
      --report FILE       Where to save the report [./harness-gitops-agent-preflight-<time>.txt]
      --no-report         Don't save a report
      --no-color          Plain output
      --yes               Don't ask questions; use defaults
  -v, --verbose           Show raw curl errors
  -h, --help              This help
      --version           Print the version

Exit status: 0 if nothing failed (warnings are OK), 1 if a check failed, 2 for bad usage.
EOF
}

while [ $# -gt 0 ]; do
  arg=$1; val=""; has_val=0; SHIFT=1
  case $arg in --*=*) val=${arg#*=}; arg=${arg%%=*}; has_val=1 ;; esac
  case $arg in
    -a|--account-id) getval "$@"; ACCOUNT_ID=$OPTVAL ;;
    -u|--url) getval "$@"; URL=$OPTVAL ;;
    -n|--namespace) getval "$@"; NAMESPACE=$OPTVAL ;;
    --context) getval "$@"; KCONTEXT=$OPTVAL ;;
    --as) getval "$@"; AS_USER=$OPTVAL ;;
    --namespaced) NAMESPACED=1 ;;
    --ha) HA=1 ;;
    --no-in-cluster) IN_CLUSTER=0 ;;
    --in-cluster) IN_CLUSTER=1 ;;
    --image) getval "$@"; IMAGES_CLI="$IMAGES_CLI $OPTVAL" ;;
    --probe-images) getval "$@"; PROBE_IMAGES=$OPTVAL ;;
    --probe-image) getval "$@"; PROBE_IMAGE_OPT=$OPTVAL ;;
    --image-pull-secret) getval "$@"; IMAGE_PULL_SECRET=$OPTVAL ;;
    --pod-label) getval "$@"; POD_LABELS="$POD_LABELS $OPTVAL" ;;
    --pod-timeout) getval "$@"; POD_TIMEOUT=$OPTVAL ;;
    --toleration) getval "$@"; TOLERATIONS="$TOLERATIONS $OPTVAL" ;;
    --node-selector) getval "$@"; NODE_SELECTORS="$NODE_SELECTORS $OPTVAL" ;;
    --pod-proxy) getval "$@"; POD_PROXY_OPT=$OPTVAL ;;
    --kube-proxy) getval "$@"; KUBE_PROXY_OPT=$OPTVAL ;;
    --chart) getval "$@"; HELM_CHART=$OPTVAL ;;
    --chart-version) getval "$@"; HELM_CHART_VERSION=$OPTVAL ;;
    --set) getval "$@"; HELM_SETS+=("$OPTVAL") ;;
    --git-url) getval "$@"; GIT_URLS="$GIT_URLS $OPTVAL" ;;
    --git-host) getval "$@"; GIT_HOSTS="$GIT_HOSTS $OPTVAL" ;;
    --git-ssh) GIT_SSH=1 ;;
    --git-user) getval "$@"; GIT_USER=$OPTVAL ;;
    --git-token-env) getval "$@"; GIT_TOKEN_ENV=$OPTVAL ;;
    --proxy) getval "$@"; PROXY_OPT=$OPTVAL ;;
    --no-proxy) getval "$@"; NOPROXY_OPT=$OPTVAL ;;
    --direct) DIRECT_ONLY=1 ;;
    --check) getval "$@"; EXTRA_CHECKS="$EXTRA_CHECKS $OPTVAL" ;;
    --timeout) getval "$@"; T=$OPTVAL ;;
    --report) getval "$@"; REPORT=$OPTVAL ;;
    --no-report) NO_REPORT=1 ;;
    --no-color) COLOR="never" ;;
    --color) getval "$@"; COLOR=$OPTVAL ;;
    --symbols) getval "$@"; SYMBOLS=$OPTVAL ;;
    --yes|-y|--non-interactive) INTERACTIVE=0 ;;
    --in-pod) IN_POD=1; WHERE_WORD=pod; INTERACTIVE=0; NO_REPORT=1 ;;
    -v|--verbose) VERBOSE=1 ;;
    -h|--help) usage; exit 0 ;;
    --version) echo "harness-gitops-agent-preflight $VERSION"; exit 0 ;;
    *) usage_err "unknown option: $1" ;;
  esac
  shift "$SHIFT"
done

PROBE_ID=$(LC_ALL=C tr -dc 'a-z0-9' </dev/urandom 2>/dev/null | head -c 5); PROBE_ID=${PROBE_ID:-probe}
case $T in ''|*[!0-9]*) usage_err "--timeout must be a number of seconds" ;; esac
case $POD_TIMEOUT in ''|*[!0-9]*) usage_err "--pod-timeout must be a number of seconds" ;; esac
for o in $TOLERATIONS; do
  case $o in *:NoSchedule|*:PreferNoSchedule|*:NoExecute) ;;
    *) usage_err "--toleration must be KEY[=VALUE]:EFFECT, with EFFECT NoSchedule, PreferNoSchedule or NoExecute" ;; esac
  case ${o%:*} in ''|=*) usage_err "--toleration needs a key: $o" ;; esac
done
for o in $NODE_SELECTORS; do case $o in ?*=*) ;; *) usage_err "--node-selector must be KEY=VALUE" ;; esac; done
if [ -n "$GIT_TOKEN_ENV" ]; then
  case $GIT_TOKEN_ENV in *[!A-Za-z0-9_]*|'') usage_err "--git-token-env takes the NAME of an environment variable, not the token" ;; esac
  [ -n "$(eval "printf '%s' \"\${$GIT_TOKEN_ENV:-}\"")" ] || usage_err "the environment variable $GIT_TOKEN_ENV is empty or not set"
fi
if [ -z "$GIT_HOSTS" ]; then
  if [ -n "$GIT_URLS" ]; then
    for u in $GIT_URLS; do
      h=${u#*://}; h=${h#*@}; h=${h%%/*}; h=${h%%:*}
      case " $GIT_HOSTS " in *" $h "*) ;; *) GIT_HOSTS="$GIT_HOSTS $h" ;; esac
    done
  else GIT_HOSTS="bitbucket.org api.bitbucket.org"; fi
fi

# ---------------------------------------------------------------------------------------
# Terminal UI
# ---------------------------------------------------------------------------------------
IS_TTY=0; [ -t 1 ] && IS_TTY=1
if [ "$COLOR" = auto ]; then
  if [ "$IS_TTY" = 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != dumb ]; then COLOR=always; else COLOR=never; fi
fi
if [ "$SYMBOLS" = auto ]; then
  case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) SYMBOLS=utf8 ;; *) SYMBOLS=ascii ;; esac
fi
if [ "$COLOR" = always ]; then
  C_R=$'\033[0m'; C_B=$'\033[1m'; C_D=$'\033[2m'; C_RED=$'\033[31m'; C_GRN=$'\033[32m'
  C_YEL=$'\033[33m'; C_BLU=$'\033[34m'; C_CYN=$'\033[36m'; C_MAG=$'\033[35m'
else
  C_R=""; C_B=""; C_D=""; C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_CYN=""; C_MAG=""
fi
if [ "$SYMBOLS" = utf8 ]; then
  S_PASS="✔"; S_FAIL="✖"; S_WARN="⚠"; S_INFO="ℹ"; S_SKIP="○"; S_HINT="↳"; S_RULE="─"
  SPIN_FRAMES=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
else
  S_PASS="[ OK ]"; S_FAIL="[FAIL]"; S_WARN="[WARN]"; S_INFO="[INFO]"; S_SKIP="[SKIP]"; S_HINT="->"; S_RULE="-"
  SPIN_FRAMES=('|' '/' '-' '\')
fi
ESC=$(printf '\033')
LABEL_W=30
N_PASS=0; N_WARN=0; N_FAIL=0
REC_KIND=(); REC_LABEL=(); REC_MSG=(); REC_HINT=()
SPIN_PID=""; SECTION=""; POD=""; KUBECTL=(kubectl)

LAST_HINT=""
# ---------------------------------------------------------------------------------------
# Workspace and cleanup
# ---------------------------------------------------------------------------------------
WORK=$(mktemp -d "${TMPDIR:-/tmp}/hgpf.XXXXXX") || { echo "can't create a temp directory" >&2; exit 1; }
chmod 700 "$WORK"
cleanup() {
  spin_stop
  if [ -n "$POD" ]; then
    kctl delete pod "$POD" -n "${POD_NS:-$NAMESPACE}" --grace-period=0 --wait=false >/dev/null 2>&1
    POD=""
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'cleanup; printf "\nInterrupted.\n"; exit 130' INT TERM

# ---------------------------------------------------------------------------------------
# Helpers: URLs, proxies, DNS, TCP, HTTP
# ---------------------------------------------------------------------------------------
# ---------------------------------------------------------------------------------------
# Diagnosis: turn a failed probe into a reason and a fix
# ---------------------------------------------------------------------------------------
EGRESS_STATE=""   # cached: ok, blocked

# Harness's own CA bundle for the agent: a secret with one key, ca.bundle
CA_FIX_K8S='kubectl create secret generic harness-agent-ca -n NAMESPACE --from-file=ca.bundle=/path/to/your-root-ca.pem
helm install ... --set agent.existingSecrets.caBundle=harness-agent-ca'

section_environment() {
  section "This machine"
  local os arch kern
  OS=$(uname -s); arch=$(uname -m); kern=$(uname -r)
  case $arch in x86_64|amd64) HOST_ARCH=amd64 ;; aarch64|arm64) HOST_ARCH=arm64 ;; *) HOST_ARCH=$arch ;; esac
  if [ "$OS" = Darwin ]; then os="macOS $(sw_vers -productVersion 2>/dev/null)"
  elif [ -r /etc/os-release ]; then os=$(. /etc/os-release; printf '%s' "${PRETTY_NAME:-$NAME}")
  else os="$OS $kern"; fi
  detect_cloud
  info "Host" "$(hostname 2>/dev/null) - $os, $arch${CLOUD_NAME:+, $CLOUD_NAME}"
  local cv; cv=$(curl --version | awk 'NR==1{print $2}')
  [ "$IN_POD" = 0 ] && info "Tools" "bash ${BASH_VERSION%%(*}, curl $cv$(have kubectl && printf ', kubectl')$(have helm && printf ', helm')$(have git && printf ', git')"
  if [ "$IN_POD" = 0 ]; then
    if ! have kubectl; then warn "kubectl" "not installed" "The cluster checks need kubectl: https://kubernetes.io/docs/tasks/tools/"; fi
    have helm || info "helm" "not installed: the image list comes from the built-in list for chart 1.3.0 instead of a render"
    if [ -n "$GIT_URLS" ] && ! have git; then info "git" "not installed: the repository check is skipped"; fi
  fi
}


# Check 2 and 3: the Harness account and the endpoints the agent uses
section_harness() {
  section "Harness account and endpoints"
  local mode via url title
  URL_GAVE_ACCOUNT=0
  parse_manager_url "${URL:-$HARNESS_URL_DEFAULT}"
  [ "$URL_GAVE_ACCOUNT" = 1 ] && info "Account ID" "$ACCOUNT_ID (from the URL)"
  mode=$(path_for "$MGR_HOST"); MGR_MODE=$mode
  via=""; [ "$mode" = proxy ] && via=" via proxy"
  info "Harness URL" "$MGR_BASE"

  # The platform answers
  spin_start "Connecting to $MGR_HOST$via"
  http_probe "$mode" "$MGR_BASE/api/health"
  MGR_OK=0
  if [ "$P_RC" = 0 ] && [ "$P_CODE" = 200 ] && grep -q healthy "$WORK/body"; then
    MGR_OK=1
    pass "HTTPS to $MGR_HOST$via" "healthy, $(ms "$P_TTOTAL") ms${P_IP:+ ($P_IP)}"
    [ "$MGR_SCHEME" = https ] && check_tls "TLS certificate" "$mode" "$MGR_HOST"
    local srv now skew age
    srv=$(http_date_epoch "$(hdr date)"); now=$(date -u +%s)
    if [ -n "$srv" ]; then
      skew=$((now - srv)); age=${skew#-}
      if [ "$age" -le 60 ]; then pass "Clock" "within ${age}s of Harness"
      elif [ "$age" -le 300 ]; then warn "Clock" "${skew}s off Harness's clock" "Turn on time sync (chrony, or the cloud's NTP). The agent's token checks use time."
      else fail "Clock" "${skew}s off Harness's clock" "The agent authenticates with time-limited tokens, so a clock this far off gets rejected. Turn on time sync."; fi
    fi
  elif [ "$P_RC" = 0 ]; then
    title=$(html_title)
    fail "HTTPS to $MGR_HOST$via" "HTTP $P_CODE, and the reply isn't from Harness${title:+: \"$title\"}" \
      "Something in between answered instead of Harness: usually a proxy or web filter block page. Ask for $MGR_HOST to be allowed."
  else
    case $P_RC in
      51|58|60|77|83) explain_cert_failure "HTTPS to $MGR_HOST$via" "$mode" "$MGR_BASE/api/health" "$MGR_HOST" ;;
      *) explain "$mode" "$MGR_HOST" "$MGR_PORT"; fail "HTTPS to $MGR_HOST$via" "$WHY" "$FIX" ;;
    esac
  fi

  # The account, if we know it
  if [ "$MGR_OK" = 1 ] && [ -n "$ACCOUNT_ID" ] && [ "$IN_POD" = 0 ]; then
    spin_start "Looking up account $ACCOUNT_ID"
    http_probe "$mode" "$MGR_BASE/api/account/$ACCOUNT_ID/status"
    local res; res=$(grep -o '"resource":"[A-Z_]*"' "$WORK/body" | cut -d'"' -f4)
    if [ "$res" = ACTIVE ]; then pass "Account" "$ACCOUNT_ID is active on $MGR_BASE"
    elif grep -q ACCOUNT_DOES_NOT_EXIST "$WORK/body"; then
      spin_start "Account not here; looking for it on the other Harness clusters"
      if discover_cluster && [ "$FOUND_BASE" != "$MGR_BASE" ]; then
        fail "Account" "$ACCOUNT_ID isn't on $MGR_BASE. It's on $FOUND_BASE" \
          "Use that URL: the agent's endpoint is $FOUND_BASE/gitops (the install values from Harness have it right)."
        WRONG_CLUSTER=$FOUND_BASE
      else
        fail "Account" "$ACCOUNT_ID wasn't found on any Harness SaaS cluster" "Check the account ID: it's in your browser's address bar after /account/."
      fi
    elif [ -n "$res" ]; then fail "Account" "$ACCOUNT_ID is $res" "The account isn't active. Talk to your Harness account team."
    else warn "Account" "couldn't confirm (HTTP $P_CODE)" ""; fi
  elif [ "$IN_POD" = 0 ] && [ -z "$ACCOUNT_ID" ]; then
    skip "Account" "pass --account-id to confirm the account is on this Harness cluster"
  fi

  # The endpoint the agent really uses. It polls over HTTPS (no WebSocket), and answers 401
  # to a caller with no token. A block page answers with something else.
  local gbase=${WRONG_CLUSTER:-$MGR_BASE}
  spin_start "Checking $gbase/gitops"
  http_probe "$mode" "$gbase/gitops" -m "$T"
  if [ "$P_RC" = 0 ]; then
    title=$(html_title)
    case $P_CODE in
      200|401|403|404|405)
        case $title in
          *[Hh]arness*|"") pass "GitOps endpoint" "$gbase/gitops answers (HTTP $P_CODE: the agent's token does the login)" ;;
          *) fail "GitOps endpoint" "HTTP $P_CODE, and the reply isn't from Harness: \"$title\"" "A proxy or web filter answered for $MGR_HOST/gitops. Ask for it to be allowed." ;;
        esac ;;
      407) fail "GitOps endpoint" "the proxy wants credentials (HTTP 407)" "The agent needs the proxy's user name and password in agent.proxy.httpsProxy: http://user:pass@host:port" ;;
      *) fail "GitOps endpoint" "HTTP $P_CODE from $gbase/gitops" "The agent polls this address. Allow it through your proxy or firewall." ;;
    esac
  else
    case $P_RC in
      51|58|60|77|83) explain_cert_failure "GitOps endpoint" "$mode" "$gbase/gitops" "$MGR_HOST" ;;
      *) explain "$mode" "$MGR_HOST" "$MGR_PORT"; fail "GitOps endpoint" "$WHY" "$FIX" ;;
    esac
  fi
}


# ---------------------------------------------------------------------------------------
ACCEPT_MANIFEST='Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'


# Work out which images the chart installs. Sets IMAGES (space separated) and ARGO_VERSION.
IMAGES=""; ARGO_VERSION=""; CHART_LABEL=""; CHART_NETPOLS=""; IMAGES_FROM=""
prepare_images() {
  local ref a
  if [ -n "$PROBE_IMAGES" ]; then IMAGES=$(printf "%s" "$PROBE_IMAGES" | tr "," " "); IMAGES_FROM="the workstation's list"
  elif [ -n "$IMAGES_CLI" ]; then IMAGES=$IMAGES_CLI; IMAGES_FROM="--image"
  elif have helm; then
    local args=(template hgpf-render)
    if [ -n "$HELM_CHART" ]; then args+=("$HELM_CHART"); else args+=("$GITOPS_CHART" --repo "$GITOPS_CHART_REPO"); fi
    [ -n "$HELM_CHART_VERSION" ] && args+=(--version "$HELM_CHART_VERSION")
    args+=(--set agent.name=preflight --set "harness.identity.accountIdentifier=${ACCOUNT_ID:-preflightaccount}"
           --set harness.identity.agentIdentifier=preflight)
    for a in "${HELM_SETS[@]}"; do args+=(--set "$a"); done
    # The shell's proxy variables are unset by now, so give helm the proxy under test
    spin_start "Rendering the GitOps chart with helm template"
    if ( if [ -n "$PROXY_URL" ]; then
           export HTTPS_PROXY="$PROXY_URL" https_proxy="$PROXY_URL"
           [ -n "$NOPROXY_LIST" ] && export NO_PROXY="$NOPROXY_LIST" no_proxy="$NOPROXY_LIST"
         fi
         with_timeout 60 helm "${args[@]}" ) > "$WORK/render.yaml" 2> "$WORK/render.err"; then
      IMAGES=$(grep -E '^[[:space:]]*-?[[:space:]]*image:[[:space:]]' "$WORK/render.yaml" | sed 's/.*image:[[:space:]]*//; s/["'"'"']//g; s/[[:space:]]*$//' | sort -u | paste -sd ' ' -)
      CHART_LABEL=$(grep -o 'helm.sh/chart: *[^ ]*' "$WORK/render.yaml" | head -1 | sed 's/.*: *//; s/"//g')
      CHART_NETPOLS=$(grep -c '^kind: NetworkPolicy' "$WORK/render.yaml")
      IMAGES_FROM="helm template (${CHART_LABEL:-the chart})"
    else
      IMAGES_FROM="built-in list"; RENDER_ERR=$(tail -1 "$WORK/render.err" | cut -c1-160)
    fi
  fi
  if [ -z "$IMAGES" ]; then IMAGES=$FALLBACK_IMAGES; [ -n "$IMAGES_FROM" ] || IMAGES_FROM="built-in list"; fi
  ARGO_VERSION=$(printf '%s\n' $IMAGES | sed -n 's#.*/argocd:v\{0,1\}\([0-9][0-9.]*\).*#\1#p' | head -1)
  PROBE_IMAGE=$(printf '%s\n' $IMAGES | grep -E '/gitops-agent:' | head -1)
  [ -n "$PROBE_IMAGE" ] || PROBE_IMAGE=$(printf '%s\n' $IMAGES | head -1)
  REG_HOSTS=""
  local i h
  for i in $IMAGES; do h=$(parse_image "$i"; printf '%s' "$IMG_REG"); case " $REG_HOSTS " in *" $h "*) ;; *) REG_HOSTS="$REG_HOSTS $h" ;; esac; done
  spin_stop
}


# Check 4: every image the chart installs
section_images() {
  section "Images"
  local arch=${NODE_ARCH:-$HOST_ARCH} im
  info "Image list" "$(printf '%s\n' $IMAGES | wc -l | tr -d ' ') images from $IMAGES_FROM"
  [ -n "${RENDER_ERR:-}" ] && warn "helm template" "failed: $RENDER_ERR" "Using the built-in list for chart 1.3.0. Check the chart repo is reachable: $GITOPS_CHART_REPO"
  [ -n "$ARGO_VERSION" ] && info "Argo CD" "v$ARGO_VERSION (bundled)"
  IMG_FAILED=0
  for im in $IMAGES; do
    parse_image "$im"
    check_image "$(printf '%s' "$IMG_REPO:$IMG_TAG" | sed 's#^harness/##' | cut -c1-28)" "$im" "$arch" || IMG_FAILED=1
  done
}


# Check 5: the Git server
git_cfg() {   # git_cfg HOST: a private git config, so the token never reaches a command line
  : > "$WORK/.gitconfig"; chmod 600 "$WORK/.gitconfig"
  {
    printf '[credential]\n\thelper =\n'
    [ -n "$PROXY_URL" ] && printf '[http]\n\tproxy = %s\n' "$PROXY_URL"
    if [ -n "$GIT_TOKEN_ENV" ]; then
      local user tok b64
      user=$GIT_USER; [ -n "$user" ] || { case $1 in *bitbucket.org) user=x-bitbucket-api-token-auth ;; *) user=git ;; esac; }
      tok=$(eval "printf '%s' \"\${$GIT_TOKEN_ENV}\"")
      b64=$(printf '%s:%s' "$user" "$tok" | base64 | tr -d '\n')
      printf '[http "https://%s/"]\n\textraHeader = Authorization: Basic %s\n' "$1" "$b64"
    fi
  } >> "$WORK/.gitconfig"
}

section_git() {
  section "Git server"
  local h mode via u
  for h in $GIT_HOSTS; do
    mode=$(path_for "$h"); via=""; [ "$mode" = proxy ] && via=" via proxy"
    spin_start "Connecting to $h$via"
    http_probe "$mode" "https://$h/" -m "$T"
    if [ "$P_RC" = 0 ]; then
      pass "HTTPS to $h$via" "reachable (HTTP $P_CODE), $(ms "$P_TTOTAL") ms"
      check_tls "  TLS ($h)" "$mode" "$h"
    else
      case $P_RC in
        51|58|60|77|83) explain_cert_failure "HTTPS to $h" "$mode" "https://$h/" "$h" ;;
        *) explain "$mode" "$h" 443; fail "HTTPS to $h$via" "$WHY" "$FIX" ;;
      esac
    fi
    if [ "$GIT_SSH" = 1 ]; then
      case $h in api.*) ;; *)
        spin_start "Connecting to $h:22"
        tcp_probe "$h" 22
        case $? in
          0) pass "SSH to $h" "port 22 is open" ;;
          2) fail "SSH to $h" "port 22 timed out" "A firewall is dropping TCP 22 to $h. Open it, or use HTTPS: Harness pulls from Bitbucket over HTTPS. $(cloud_hint 22)" ;;
          *) fail "SSH to $h" "port 22 refused" "Nothing answers on port 22, or a firewall rejects it. Open it, or use HTTPS." ;;
        esac ;;
      esac
    fi
  done
  if [ "$IN_POD" = 1 ]; then
    [ -n "${HGPF_GIT_READ:-}" ] && info "Repository read" "runs on the workstation only, so the token never goes into the cluster"
    return 0
  fi
  [ -n "$GIT_URLS" ] || { [ -z "$GIT_TOKEN_ENV" ] || info "Git credentials" "--git-token-env needs a --git-url to test"; return 0; }
  have git || { info "git" "not installed: can't test the repository"; return 0; }
  local su
  for u in $GIT_URLS; do
    h=${u#*://}; h=${h#*@}; h=${h%%/*}; h=${h%%:*}
    su=$(safe_url "$u")
    [ "$su" != "$u" ] && info "Git credentials" "$su has a token in it, hidden here and in the report. --git-token-env VAR keeps it out of your shell history too"
    git_cfg "$h"
    spin_start "Reading $su"
    local out rc
    out=$(GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/usr/bin/true GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$WORK/.gitconfig" HOME="$WORK" \
          with_timeout 40 git ls-remote --heads "$u" 2>&1 >/dev/null; printf '\n%s' "$?")
    rc=${out##*$'\n'}; out=$(printf '%s' "${out%$'\n'*}" | head -5)
    local lc bb_hint=""; lc=$(lower "$out")
    case $h in *bitbucket.org) if [ -n "$GIT_USER" ]; then bb_hint=" Bitbucket Cloud: check that $GIT_USER is the account's Bitbucket user name, not its email."
      else bb_hint=" Bitbucket Cloud: an API token needs --git-user <Bitbucket user name>. Without it the check uses x-bitbucket-api-token-auth, which works only for access tokens."; fi ;; esac
    if [ "$rc" = 0 ]; then
      if [ -n "$GIT_TOKEN_ENV" ]; then pass "Repository $(basename "$u")" "auth OK: the token can read $su"
      else pass "Repository $(basename "$u")" "readable without credentials (a public repository)"; fi
      continue
    fi
    case $lc in
      *"repository not found"*|*"not found"*|*"does not exist"*|*"404"*)
        fail "Repository $(basename "$u")" "repository not found: $su" \
          "Check the URL. Git hosts also answer 'not found' for a private repository when the token can't see it, so check the token's access too." ;;
      *"authentication failed"*|*"invalid username or token"*|*"invalid credentials"*|*"401"*|*"403"*|*"access denied"*|*"permission"*)
        if [ -n "$GIT_TOKEN_ENV" ]; then
          fail "Repository $(basename "$u")" "auth failed: $h refused the token in \$$GIT_TOKEN_ENV" \
            "Check the token is current and can read this repository.$bb_hint"
        else
          fail "Repository $(basename "$u")" "auth failed: $h refused the request" "Pass --git-token-env VAR to test with a token."
        fi ;;
      *"could not read username"*|*"terminal prompts disabled"*)
        if [ -n "$GIT_TOKEN_ENV" ]; then fail "Repository $(basename "$u")" "auth failed: $h still asked for a login" "The token didn't work, or it isn't for this host."
        else warn "Repository $(basename "$u")" "needs credentials (or doesn't exist: Git hosts hide private repositories)" "Rerun with --git-token-env VAR to test the service account's token."; fi ;;
      *"resolve host"*|*"timed out"*|*"failed to connect"*|*"connection refused"*|*"could not connect"*)
        fail "Repository $(basename "$u")" "can't reach $h: $(printf '%s' "$out" | head -1 | cut -c1-100)" "See the HTTPS check above." ;;
      *"ssl certificate"*|*"self-signed"*|*"unable to access"*certificate*)
        fail "Repository $(basename "$u")" "certificate not trusted: $(printf '%s' "$out" | head -1 | cut -c1-100)" "TLS inspection in the way. $(ca_fix)" ;;
      *) fail "Repository $(basename "$u")" "git said: $(printf '%s' "$out" | head -1 | cut -c1-120)" "Run: git ls-remote $su" ;;
    esac
  done
}

# kubectl with the proxy captured before the script unset it (exported, so it stays out of ps)
kenv() { [ "${#KUBE_ENV[@]}" -gt 0 ] && export "${KUBE_ENV[@]}"; return 0; }
kctl() { ( kenv; exec "${KUBECTL[@]}" "$@" ); }
k() { ( kenv; with_timeout 25 "${KUBECTL[@]}" --request-timeout=15s "$@" ); }

to_mcpu() { awk -v q="$1" 'BEGIN{ if (q ~ /m$/) { sub(/m$/,"",q); printf "%d", q } else printf "%d", q * 1000 }'; }

# Kubernetes minors each bundled Argo CD was tested on (from the Argo CD project's CI). Only
# versions checked by hand are here. For any other version the script says to read the docs.
argo_k8s_range() {   # argo_k8s_range VERSION -> "MIN MAX" or nothing
  case $1 in
    3.3.*) echo "32 35" ;;
    3.5.*) echo "33 36" ;;
  esac
}

# Checks 6 to 10: the cluster itself
section_k8s() {
  section "Kubernetes cluster"
  if ! have kubectl; then
    fail "kubectl" "not installed" "Install kubectl and point it at the cluster: https://kubernetes.io/docs/tasks/tools/"
    return 1
  fi
  KUBECTL=(kubectl)
  local ctx server ver outp cnote=""
  if [ -n "$KCONTEXT" ]; then
    # EKS names contexts by ARN (arn:aws:eks:REGION:ACCOUNT:cluster/NAME): take NAME when it's unique
    local all m close
    all=$(kubectl config get-contexts -o name 2>/dev/null)
    if ! printf '%s\n' "$all" | grep -qxF -- "$KCONTEXT"; then
      m=$(printf '%s\n' "$all" | awk -v n="/$KCONTEXT" 'length($0) > length(n) && substr($0, length($0) - length(n) + 1) == n')
      if [ -n "$m" ] && [ "$(printf '%s\n' "$m" | wc -l | tr -d ' ')" = 1 ]; then
        cnote=", matched from --context $KCONTEXT"; KCONTEXT=$m
      else
        close=${m:-$(printf '%s\n' "$all" | grep -iF -- "$KCONTEXT")}
        if [ -n "$close" ]; then
          fail "kubectl context" "no context named $KCONTEXT" "Did you mean one of these? Pass it to --context:
$(printf '%s\n' "$close" | head -8 | sed 's/^/  /')"
        else
          fail "kubectl context" "no context named $KCONTEXT" "Your contexts (kubectl config get-contexts):
$(printf '%s\n' "$all" | head -8 | sed 's/^/  /')"
        fi
        return 1
      fi
    fi
    KUBECTL+=(--context "$KCONTEXT")
  fi
  [ -n "$AS_USER" ] && KUBECTL+=(--as "$AS_USER")
  ctx=$(kctl config current-context 2>/dev/null); [ -n "$KCONTEXT" ] && ctx=$KCONTEXT
  if [ -z "$ctx" ]; then fail "kubectl context" "none set" "Pick the cluster: kubectl config use-context <name>, or pass --context."; return 1; fi
  server=$(kctl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null)
  info "Context" "$ctx ($server$cnote)"
  [ -n "$KUBE_PROXY_SHOW" ] && info "kubectl proxy" "$KUBE_PROXY_SHOW"
  spin_start "Contacting the API server"
  outp=$(k get --raw /version 2>&1)
  if [ $? != 0 ]; then
    local kfix="kubectl can't reach the cluster. Check your VPN, kubeconfig and credentials."
    if [ -n "$KUBE_PROXY_SHOW" ]; then kfix="$kfix kubectl went through $KUBE_PROXY_SHOW: check that it's up."
    else kfix="$kfix If the API server is only reachable through a tunnel or proxy (an SSM bastion, say),
pass it: --kube-proxy http://localhost:PORT"; fi
    fail "API server" "$(printf '%s' "$outp" | tail -1 | cut -c1-140)" "$kfix"
    return 1
  fi
  ver=$(printf '%s' "$outp" | grep -o '"gitVersion": *"[^"]*"' | cut -d'"' -f4)
  local dist=""
  case $ver in *-eks-*) dist="EKS" ;; *-gke.*) dist="GKE" ;; *+k3s*) dist="k3s" ;; *+rke2*) dist="RKE2" ;; esac
  if k get --raw /apis/security.openshift.io/v1 >/dev/null 2>&1; then dist="OpenShift"; fi
  pass "API server" "Kubernetes $ver${dist:+ ($dist)}"
  local minor range rmin rmax
  minor=$(printf '%s' "$ver" | sed -n 's/^v1\.\([0-9]*\).*/\1/p')
  range=$(argo_k8s_range "$ARGO_VERSION")
  if [ -n "$minor" ] && [ -n "$ARGO_VERSION" ]; then
    if [ -n "$range" ]; then
      rmin=${range% *}; rmax=${range#* }
      if [ "$minor" -ge "$rmin" ] && [ "$minor" -le "$rmax" ]; then
        pass "Kubernetes vs Argo CD" "Argo CD v$ARGO_VERSION is tested on Kubernetes 1.$rmin to 1.$rmax"
      else
        warn "Kubernetes vs Argo CD" "Argo CD v$ARGO_VERSION is tested on Kubernetes 1.$rmin to 1.$rmax, and this is 1.$minor" \
          "Argo CD may still work. For a supported pair, change the Kubernetes version, or pick another chart version with --chart-version."
      fi
    else
      info "Kubernetes vs Argo CD" "Argo CD v$ARGO_VERSION on Kubernetes 1.$minor: check the Argo CD docs for the tested range (this script has it for 3.3 and 3.5)"
    fi
  fi
  if [ "$dist" = OpenShift ]; then
    warn "OpenShift" "the agent and Argo CD pods may need extra security settings" "If pods fail to start, check the SCC for the service accounts in $NAMESPACE."
  fi

  # Nodes (check 10)
  spin_start "Listing nodes"
  outp=$(k get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.nodeInfo.architecture}{"\t"}{.status.allocatable.memory}{"\t"}{.status.allocatable.cpu}{"\t"}{range .status.conditions[?(@.type=="Ready")]}{.status}{end}{"\t"}{.status.allocatable.ephemeral-storage}{"\t"}{.spec.unschedulable}{"\n"}{end}' 2>&1)
  if [ $? != 0 ]; then
    warn "Nodes" "can't list nodes ($(printf '%s' "$outp" | tail -1 | cut -c1-80))" "Your account may be namespace-scoped. The capacity checks are skipped. The probe pod below still tests the network."
  else
    local total=0 ready=0 big=0 archs="" name a mem cpu rdy unsched eph tcpu=0 tmem=0 maxeph=0 m c e
    while IFS="$(printf '\t')" read -r name a mem cpu rdy eph unsched; do
      [ -z "$name" ] && continue
      total=$((total + 1))
      if [ "$rdy" = True ] && [ "$unsched" != true ]; then
        ready=$((ready + 1))
        m=$(to_mib "$mem"); c=$(to_mcpu "$cpu"); e=$(to_mib "${eph:-0}")
        tmem=$((tmem + m)); tcpu=$((tcpu + c))
        [ "$m" -ge 2048 ] && big=$((big + 1))
        [ "$e" -gt "$maxeph" ] && maxeph=$e
      fi
      case " $archs " in *" $a "*) ;; *) archs="$archs $a" ;; esac
    done <<EOF
$outp
EOF
    case $archs in *amd64*) NODE_ARCH=amd64 ;; *arm64*) NODE_ARCH=arm64 ;; esac
    if [ "$ready" -eq 0 ]; then fail "Nodes" "$total nodes, none Ready and schedulable" "The agent pods have nowhere to run."
    else pass "Nodes" "$ready of $total Ready, arch:$archs"; fi
    if [ "$ready" -gt 0 ]; then
      # Estimates: the agent asks for 1 CPU and 2 GB. Argo CD, Redis and the helpers need about as much again.
      local needc=2000 needm=4096 lab="non-HA"
      [ "$HA" = 1 ] && { needc=4000; needm=8192; lab="HA"; }
      if [ "$big" -eq 0 ]; then
        fail "Node memory" "no node has 2 GB of memory to give the agent (it asks for 2 GB)" "Add a bigger node pool."
      else pass "Node memory" "$big nodes can fit the agent's 2 GB request"; fi
      if [ "$tcpu" -lt "$needc" ] || [ "$tmem" -lt "$needm" ]; then
        warn "Capacity ($lab)" "$((tcpu / 1000)) vCPU and $((tmem / 1024)) GB allocatable. The agent plus Argo CD need about $((needc / 1000)) vCPU and $((needm / 1024)) GB" \
          "These totals are estimates and ignore what else runs on the nodes. Add nodes if pods stay Pending."
      else
        pass "Capacity ($lab)" "$((tcpu / 1000)) vCPU and $((tmem / 1024)) GB allocatable (need about $((needc / 1000)) vCPU and $((needm / 1024)) GB: an estimate)"
      fi
      if [ "$maxeph" -gt 0 ] && [ "$maxeph" -lt 20480 ]; then
        warn "Node disk" "the largest node has $((maxeph / 1024)) GB of ephemeral storage" "Plan for 20 GB: images and Argo CD's repo cache use it."
      fi
    fi
  fi

  # Namespace (check 7)
  spin_start "Checking namespace $NAMESPACE"
  NS_EXISTS=0
  local nsout nsrc
  nsout=$(k get namespace "$NAMESPACE" 2>&1); nsrc=$?
  if [ $nsrc != 0 ]; then
    case $nsout in
      *[Ff]orbidden*) # no right to read namespaces: a namespace-scoped user. Look inside it instead.
        if k get serviceaccount default -n "$NAMESPACE" >/dev/null 2>&1; then nsrc=0
          info "Namespace $NAMESPACE" "you can't read Namespace objects, but you can read inside it, so it exists" ; fi ;;
    esac
  fi
  if [ $nsrc = 0 ]; then
    NS_EXISTS=1
    local psa; psa=$(k get namespace "$NAMESPACE" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}' 2>/dev/null)
    if [ "$psa" = restricted ]; then
      warn "Namespace $NAMESPACE" "exists, and Pod Security is 'restricted'" "Check that the agent and Argo CD pods run under it. If they are refused, use 'baseline'."
    else pass "Namespace $NAMESPACE" "exists${psa:+, Pod Security '$psa'}"; fi
    local np; np=$(k get networkpolicy -n "$NAMESPACE" -o name 2>/dev/null | sed 's#.*/##' | paste -sd ' ' -)
    if [ -n "$np" ]; then
      NETPOLS=$np
      warn "NetworkPolicies" "$np" "Policies in $NAMESPACE can block the agent's egress (443 to Harness, 443 to Git, DNS on 53). The probe pod below tests it."
    else pass "NetworkPolicies" "none in $NAMESPACE"; fi
    local q; q=$(k get resourcequota,limitrange -n "$NAMESPACE" -o name 2>/dev/null | paste -sd ' ' -)
    [ -n "$q" ] && info "Quotas and limits" "$q (the agent needs 1 CPU and 2 GB, and Argo CD about the same)"
  else
    fail "Namespace $NAMESPACE" "doesn't exist" "The Harness install doesn't create it. Create it first:
  kubectl create namespace $NAMESPACE"
  fi

  # RBAC (check 8). A fast yes for admins, else one background job per resource.
  spin_start "Checking your permissions"
  local ns_res="deployments.apps services statefulsets.apps networkpolicies.networking.k8s.io serviceaccounts roles.rbac.authorization.k8s.io rolebindings.rbac.authorization.k8s.io configmaps secrets"
  local cl_res="clusterroles.rbac.authorization.k8s.io clusterrolebindings.rbac.authorization.k8s.io customresourcedefinitions.apiextensions.k8s.io"
  local verbs="create get list patch delete" r missing="" admin=0
  if [ "$NAMESPACED" = 1 ]; then
    [ "$(k auth can-i '*' '*' -n "$NAMESPACE" 2>/dev/null)" = yes ] && admin=1
  else
    [ "$(k auth can-i '*' '*' --all-namespaces 2>/dev/null)" = yes ] && admin=1
  fi
  if [ "$admin" = 1 ]; then
    pass "Install permissions" "cluster admin: every resource the chart creates is allowed"
  else
    mkdir -p "$WORK/rbac"; rm -f "$WORK/rbac"/*
    for r in $ns_res; do
      ( miss=""; for v in $verbs; do [ "$(k auth can-i "$v" "$r" -n "$NAMESPACE" 2>/dev/null)" = yes ] || miss="$miss $v"; done
        [ -n "$miss" ] && printf '%s:%s\n' "${r%%.*}" "$miss" > "$WORK/rbac/ns-$r" ) &
    done
    if [ "$NAMESPACED" != 1 ]; then
      for r in $cl_res; do
        ( miss=""; for v in $verbs; do [ "$(k auth can-i "$v" "$r" 2>/dev/null)" = yes ] || miss="$miss $v"; done
          [ -n "$miss" ] && printf '%s:%s\n' "${r%%.*}" "$miss" > "$WORK/rbac/cl-$r" ) &
      done
    fi
    wait
    missing=$(cat "$WORK/rbac"/* 2>/dev/null | sed 's/:/ (/; s/$/)/' | paste -sd ',' - | sed 's/,/, /g')
    if [ -n "$missing" ]; then
      if [ "$NAMESPACED" = 1 ]; then
        fail "Install permissions" "missing in $NAMESPACE: $missing" "The install creates these. Ask for admin rights on the namespace, or have a cluster admin install it."
      else
        fail "Install permissions" "missing: $missing" "The install creates these, and the cluster-wide ones (ClusterRole, ClusterRoleBinding, CRD) need a cluster admin.
Ask a cluster admin to install, or choose the \"Namespaced\" option in the wizard and rerun this script with --namespaced."
      fi
    else
      pass "Install permissions" "you can create every resource the chart installs"
    fi
  fi
  [ "$NAMESPACED" = 1 ] && skip "Cluster-wide permissions" "skipped (--namespaced): ClusterRole, ClusterRoleBinding and CRD aren't needed"

  # An Argo CD that is already here (check 9)
  spin_start "Looking for an existing Argo CD"
  SKIP_CRDS=0
  if [ "$NAMESPACED" = 1 ]; then
    skip "Argo CD CRDs" "skipped (--namespaced): CRDs are cluster-wide, so a cluster admin owns them"
  else
    local crds="" c
    for c in applications applicationsets appprojects; do
      k get crd "$c.argoproj.io" >/dev/null 2>&1 && crds="$crds $c.argoproj.io"
    done
    if [ -n "$crds" ]; then
      SKIP_CRDS=1
      warn "Argo CD CRDs" "already installed:$crds" "Installing the agent's Argo CD would take over or clash with these CRDs. Add this to the helm install:
  --set argo-cd.crds.install=false
Never delete these CRDs to make room: deleting a CRD deletes every Argo CD Application and project of that kind."
    else pass "Argo CD CRDs" "none installed"; fi
  fi
  local pods
  if [ "$NAMESPACED" = 1 ]; then pods=$(k get pods -n "$NAMESPACE" -l app.kubernetes.io/part-of=argocd -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>/dev/null)
  else pods=$(k get pods -A -l app.kubernetes.io/part-of=argocd -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>/dev/null); fi
  if [ -n "$pods" ]; then
    warn "Argo CD pods" "found: $(printf '%s' "$pods" | head -3 | paste -sd ' ' -)$([ "$(printf '%s\n' "$pods" | wc -l)" -gt 3 ] && printf ' ...')" \
      "Another Argo CD runs here. A second one is fine in its own namespace, but watch for clashing CRDs and cluster roles."
  else pass "Argo CD pods" "none running"; fi
  if have helm; then
    local hv; hv=$(helm version --template '{{.Version}}' 2>/dev/null)
    case $hv in v3*|v4*) pass "Helm" "$hv" ;; *) warn "Helm" "${hv:-unknown version}" "The GitOps chart needs Helm 3." ;; esac
  fi
  return 0
}


# Check 11: run the network checks again from a pod in the cluster. Nodes and pods can have a
# different path out (NAT, NetworkPolicies, node proxies) and a pod is where the agent runs.
section_in_cluster() {
  section "From inside the cluster"
  local script=${BASH_SOURCE[0]:-$0}
  if [ ! -f "$script" ] || ! grep -q HGPF_SCRIPT_MARKER "$script" 2>/dev/null; then
    skip "Probe pod" "save this script to a file and run it from there to test from inside the cluster"
    return
  fi
  local ns=$NAMESPACE
  if [ "${NS_EXISTS:-0}" != 1 ]; then
    ns=default
    info "Probe namespace" "$NAMESPACE doesn't exist yet, so the probe runs in 'default' (policies scoped to $NAMESPACE aren't tested)"
  fi
  local name="hgpf-probe-$PROBE_ID" image=${PROBE_IMAGE_OPT:-$PROBE_IMAGE}
  POD_CONTAINER=$name
  local labels="app.kubernetes.io/name=hgpf-probe" l
  for l in $POD_LABELS; do labels="$labels,$l"; done
  local ips=""; [ -n "$IMAGE_PULL_SECRET" ] && ips=",\"imagePullSecrets\":[{\"name\":\"$IMAGE_PULL_SECRET\"}]"
  # --toleration KEY[=VALUE]:EFFECT and --node-selector K=V, so the probe lands where the agent will
  local o tk tv tj="" nj=""
  for o in $TOLERATIONS; do
    tk=${o%:*}; tv=""
    case $tk in *=*) tv=${tk#*=}; tk=${tk%%=*} ;; esac
    if [ -n "$tv" ]; then tj="$tj,{\"key\":\"$tk\",\"operator\":\"Equal\",\"value\":\"$tv\",\"effect\":\"${o##*:}\"}"
    else tj="$tj,{\"key\":\"$tk\",\"operator\":\"Exists\",\"effect\":\"${o##*:}\"}"; fi
  done
  for o in $NODE_SELECTORS; do nj="$nj,\"${o%%=*}\":\"${o#*=}\""; done
  [ -n "$tj" ] && ips="$ips,\"tolerations\":[${tj#,}]"
  [ -n "$nj" ] && ips="$ips,\"nodeSelector\":{${nj#,}}"
  local overrides="{\"apiVersion\":\"v1\",\"spec\":{\"terminationGracePeriodSeconds\":0,\"automountServiceAccountToken\":false${ips},\"containers\":[{\"name\":\"$name\",\"image\":\"$image\",\"command\":[\"sleep\",\"900\"],\"resources\":{\"requests\":{\"cpu\":\"50m\",\"memory\":\"128Mi\"},\"limits\":{\"memory\":\"512Mi\"}}}]}}"
  local outp
  info "Probe pod" "$ns/$name, image $image (deleted when done)"
  if ! outp=$(k run "$name" -n "$ns" --image="$image" --restart=Never --labels="$labels" --overrides="$overrides" 2>&1); then
    create_fail "$outp" "$ns" "$image"
    return
  fi
  POD=$name; POD_NS=$ns   # cleanup() deletes $POD in $POD_NS
  local t0 now st phase reason msg sreason smsg ready waited
  t0=$(date +%s)
  while :; do
    now=$(date +%s); waited=$((now - t0))
    st=$(k get pod "$POD" -n "$ns" -o jsonpath='{.status.phase}|{.status.containerStatuses[0].state.waiting.reason}|{.status.containerStatuses[0].state.waiting.message}|{.status.conditions[?(@.type=="PodScheduled")].reason}|{.status.conditions[?(@.type=="PodScheduled")].message}|{.status.containerStatuses[0].ready}' 2>/dev/null)
    IFS='|' read -r phase reason msg sreason smsg ready <<EOF
$st
EOF
    if [ "$phase" = Running ] && [ "$ready" = true ]; then break; fi
    case $reason in
      ErrImagePull|ImagePullBackOff|InvalidImageName|ErrImageNeverPull|RegistryUnavailable)
        local ev reg why fix
        ev=$(k get events -n "$ns" --field-selector "involvedObject.name=$POD,reason=Failed" -o jsonpath='{range .items[*]}{.message}{"\n"}{end}' 2>/dev/null | grep -v '^Error: ' | tail -1)
        [ -n "$ev" ] && msg=$ev
        reg=$(parse_image "$image"; printf '%s' "$IMG_REG")
        case $(lower "$msg") in
          *"not found"*|*"manifest unknown"*|*"name unknown"*|*"does not exist"*)
            why="the node says the image doesn't exist"
            fix="Check the image name and tag: $image" ;;
          *unauthorized*|*denied*|*forbidden*|*"authentication required"*|*" 401"*|*" 403"*|*"toomanyrequests"*|*"rate limit"*)
            why="the registry refused the node's pull (auth or rate limit)"
            fix="Docker Hub limits anonymous pulls. Create a pull secret for $reg in $ns and pass it: --image-pull-secret <name>.
The agent install needs the same access, so mirror the images or add a pull secret there too." ;;
          *"x509"*|*certificate*)
            why="the node doesn't trust the registry's TLS certificate"
            fix="TLS inspection on the nodes' path to $reg. Add the inspecting CA to the nodes' container runtime
(containerd: /etc/containerd/certs.d/$reg/), or exempt $reg from inspection." ;;
          *"i/o timeout"*|*"timeout"*|*"connection refused"*|*"no route"*|*"dial tcp"*|*"no such host"*|*"connection reset"*|*eof*)
            why="the node can't reach $reg"
            if [ "${IMG_FAILED:-0}" = 0 ]; then
              fix="This machine reaches $reg, but the nodes pull images over their own network path (node egress
or NAT, a containerd proxy, a registry mirror). Allow the nodes to reach $reg and its layer host,
or mirror the images to a registry they can reach and pass --image."
            else
              fix="Neither this machine nor the nodes can reach $reg. Allow it, or mirror the images to a registry
the nodes can reach."
            fi ;;
          *) why="the node couldn't pull the image"
             fix="kubectl describe pod $POD -n $ns shows the node's error." ;;
        esac
        fail "Image pull on the node" "$why" "$(printf '%s' "$msg" | sed 's/^Failed to pull image "[^"]*": //' | cut -c1-200)
$fix"
        return ;;
      CreateContainerConfigError|CreateContainerError|RunContainerError)
        fail "Probe pod" "$reason: $(printf '%s' "$msg" | cut -c1-160)" ""; return ;;
    esac
    if [ "$sreason" = Unschedulable ] && [ "$waited" -gt 20 ]; then
      local sfix="The agent and Argo CD won't schedule either. Check node capacity, taints and quotas."
      # A selector miss can also name tainted control-plane nodes. Give the selector advice first
      local skey=$smsg
      [ -n "$NODE_SELECTORS" ] && case $smsg in *"node affinity/selector"*) skey="node affinity/selector" ;; esac
      case $skey in
        *"untolerated taint"*)
          local taints
          taints=$(k get nodes -o jsonpath='{range .items[*]}{range .spec.taints[*]}{.key}{"="}{.value}{":"}{.effect}{"\n"}{end}{end}' 2>/dev/null \
            | sed 's/=:/:/' | grep -v '^node\.kubernetes\.io/' | sort -u | head -5)
          sfix="The nodes have taints the probe doesn't tolerate. If the agent will tolerate them (Helm: global.tolerations),
rerun with the same: $(printf '%s\n' "${taints:-KEY[=VALUE]:EFFECT}" | sed 's/^/--toleration /' | paste -sd ' ' -)" ;;
        *"node affinity/selector"*)
          sfix="No node has the labels --node-selector asks for${NODE_SELECTORS:+ ($(echo $NODE_SELECTORS))}.
Compare with: kubectl get nodes --show-labels" ;;
      esac
      fail "Probe pod" "can't be scheduled: $(printf '%s' "$smsg" | cut -c1-200)" "$sfix"
      return
    fi
    case $phase in Failed|Succeeded) fail "Probe pod" "exited ($phase) before the checks ran" "The image needs sleep."; return ;; esac
    if [ "$waited" -ge "$POD_TIMEOUT" ]; then
      fail "Probe pod" "not running after ${POD_TIMEOUT}s (${phase:-Pending}${reason:+, $reason})" "Check: kubectl describe pod $POD -n $ns"; return
    fi
    if [ "$IS_TTY" = 1 ]; then spin_start "Starting the probe pod: ${reason:-${phase:-Pending}} (${waited}s; pulling an image can take a few minutes)"; fi
    sleep 2
  done
  local pulled; pulled=$(k get events -n "$ns" --field-selector "involvedObject.name=$POD" -o jsonpath='{range .items[?(@.reason=="Pulled")]}{.message}{"\n"}{end}' 2>/dev/null | tail -1)
  local pt psz
  pt=$(printf '%s' "$pulled" | sed -n 's/.* in \([0-9.]*[a-z]*\) (.*/\1/p')
  psz=$(printf '%s' "$pulled" | sed -n 's/.*Image size: \([0-9]*\) bytes.*/\1/p')
  if [ -n "$pt" ]; then pass "Image pull on the node" "pulled in $pt${psz:+ ($(human_bytes "$psz") unpacked)}"
  else pass "Image pull on the node" "image was already on the node (pod started in $(( $(date +%s) - t0 ))s)"; fi

  # The probe uses the agent image. It needs bash and curl to run the checks.
  if ! k exec -n "$ns" "$POD" -c "$POD_CONTAINER" -- sh -c 'command -v bash >/dev/null && command -v curl >/dev/null' >/dev/null 2>&1; then
    warn "Probe pod" "the image has no bash or curl, so the network checks can't run in the pod" \
      "Rerun with --probe-image <an image with bash and curl>, for example a mirrored curl image your cluster can pull."
    kctl delete pod "$POD" -n "$ns" --grace-period=0 --wait=false >/dev/null 2>&1
    POD=""
    return
  fi
  # The VPC CNI and similar plugins take a few seconds to apply NetworkPolicies to a new pod
  sleep 20

  # Stream this script into the pod and run the network checks there
  local fwd="" a podpx=""
  # A proxy on this machine (an SSM or SSH tunnel on localhost) isn't passed in: the pod can't reach it
  POD_PX_SET=1
  if [ -n "$POD_PROXY_OPT" ]; then
    [ "$POD_PROXY_OPT" != none ] && podpx=$POD_PROXY_OPT
    info "Probe pod proxy" "$([ -n "$podpx" ] && safe_url "$podpx" || printf none) (--pod-proxy)"
  elif [ -n "$PROXY_URL" ] && is_local_host "$PX_HOST"; then
    info "Probe pod proxy" "none: $PX_HOST is this machine, which the pod can't reach. Testing the pod's own way out (--pod-proxy URL if the cluster has a proxy)"
  else podpx=$PROXY_URL; fi
  POD_PX_URL=$podpx
  [ -n "$podpx" ] && fwd="HGPF_FWD_PROXY=$(printf '%q' "$podpx")"
  [ -n "$NOPROXY_LIST" ] && fwd="$fwd
HGPF_FWD_NOPROXY=$(printf '%q' "$NOPROXY_LIST")"
  [ -n "$GIT_URLS" ] && fwd="$fwd
HGPF_GIT_READ=1"
  local args="--in-pod --color $COLOR --symbols $SYMBOLS --timeout $T --url ${WRONG_CLUSTER:-$MGR_BASE} --probe-images $(printf '%s' "$IMAGES" | tr ' ' ',')"
  [ -n "$ACCOUNT_ID" ] && args="$args --account-id $ACCOUNT_ID"
  [ "$DIRECT_ONLY" = 1 ] && [ -z "$podpx" ] && args="$args --direct"
  [ "$VERBOSE" = 1 ] && args="$args --verbose"
  [ "$GIT_SSH" = 1 ] && args="$args --git-ssh"
  for a in $GIT_HOSTS; do args="$args --git-host $a"; done
  for a in $EXTRA_CHECKS; do args="$args --check $a"; done
  : > "$WORK/pod-records"
  spin_start "Running the checks in the pod"
  # shellcheck disable=SC2086
  { printf '%s\n' "$fwd"; cat "$script"; } | kctl exec -i -n "$ns" "$POD" -c "$POD_CONTAINER" -- bash -s -- $args 2>&1 | {
    first=1
    while IFS= read -r line; do
      [ "$first" = 1 ] && { spin_stop; first=0; }
      case $line in
        '##HGPF|'*) printf '%s\n' "$line" >> "$WORK/pod-records" ;;
        *) out "$line" ;;
      esac
    done
  }
  # Fold the pod's results into ours
  pod_flags() {
    case $msg2 in *"certificate not trusted"*) INTERCEPT_SEEN=1 ;; esac
    case $label in "TLS certificate") INTERCEPT_SEEN=1 ;; esac
    # Only the network checks say anything about the cluster's egress
    if [ "$kind" = fail ]; then
      case $label in
        *"via proxy"*) POD_NET_FAILED=1; POD_PROXY_FAILED=1 ;;
        "Resolve "*|"HTTPS to "*|"GitOps endpoint") POD_NET_FAILED=1 ;;
      esac
    fi
  }
  local kind label msg2 hnt
  while IFS='|' read -r _ kind label msg2 hnt; do
    case $kind in
      pass) N_PASS=$((N_PASS + 1)) ;;
      warn) N_WARN=$((N_WARN + 1)); pod_flags; record warn "[pod] $label" "$msg2" "$(printf '%s' "$hnt" | tr '\037' '\n')" ;;
      fail) N_FAIL=$((N_FAIL + 1)); POD_FAILED=1; pod_flags; record fail "[pod] $label" "$msg2" "$(printf '%s' "$hnt" | tr '\037' '\n')" ;;
      DONE) POD_DONE=1 ;;
    esac
  done < "$WORK/pod-records"
  if [ "${POD_DONE:-0}" != 1 ]; then
    fail "Probe pod" "the checks in the pod didn't finish" "Run with --verbose, or check: kubectl logs $POD -n $ns"
  fi
  if [ "${POD_NET_FAILED:-0}" = 1 ] && [ "${MGR_OK:-0}" = 1 ]; then
    out ""
    if [ "${POD_PROXY_FAILED:-0}" = 1 ]; then
      out "  ${C_YEL}${S_WARN}${C_R} ${C_B}The proxy doesn't get pods out of the cluster.${C_R}"
      hint "Pods must reach $(safe_url "$POD_PX_URL") (a NetworkPolicy or the nodes' firewall may block it), and the proxy must allow the hosts above."
    else
      out "  ${C_YEL}${S_WARN}${C_R} ${C_B}This machine reaches Harness, but pods in the cluster can't.${C_R}"
      if [ -n "${NETPOLS:-}" ]; then
        hint "The NetworkPolicies in $ns ($NETPOLS) are the likely cause. The agent's pods must reach Harness and Git on 443, and DNS on 53:
  kubectl apply -n $ns -f - <<'YAML'
  apiVersion: networking.k8s.io/v1
  kind: NetworkPolicy
  metadata: {name: harness-gitops-egress}
  spec:
    podSelector: {}
    policyTypes: [Egress]
    egress: [{ports: [{port: 443, protocol: TCP}, {port: 53, protocol: UDP}, {port: 53, protocol: TCP}]}]
  YAML
If it still fails, look at the nodes' egress too. $(cloud_hint 443)"
      else
        hint "Pods leave the cluster through the nodes' network: NAT gateway, firewall, egress rules, or a
node-level proxy that this machine doesn't use. $(cloud_hint 443)"
      fi
    fi
  fi
  kctl delete pod "$POD" -n "$ns" --grace-period=0 --wait=false >/dev/null 2>&1
  POD=""
}

# ---------------------------------------------------------------------------------------
# Start
# ---------------------------------------------------------------------------------------
if ! have curl; then echo "harness-gitops-agent-preflight needs curl. Install it, then run this again." >&2; exit 1; fi

if [ "$IN_POD" = 0 ]; then
  if [ "$NO_REPORT" = 0 ]; then
    [ -n "$REPORT" ] || REPORT="./harness-gitops-agent-preflight-$(date +%Y%m%d-%H%M%S).txt"
    if ! { exec 3>"$REPORT"; } 2>/dev/null; then REPORT="${TMPDIR:-/tmp}/$(basename "$REPORT")"; exec 3>"$REPORT"; fi
    REPORT_OPEN=1
  fi
  out ""
  out "  ${C_B}${C_MAG}Harness GitOps agent preflight${C_R} ${C_D}v$VERSION${C_R}"
  out "  ${C_D}Checks what the GitOps agent and its Argo CD need here, and says what to fix.${C_R}"
  rep "  Run: $(date -u '+%Y-%m-%d %H:%M:%S UTC') by $(id -un 2>/dev/null)@$(hostname 2>/dev/null)"
  rep "  Args: url=${URL:-} account=${ACCOUNT_ID:-} namespace=$NAMESPACE namespaced=$NAMESPACED ha=$HA"
fi
[ "$IN_CLUSTER" = auto ] && IN_CLUSTER=1

section_environment
section_proxy
parse_manager_url "${URL:-$HARNESS_URL_DEFAULT}"
prepare_images
K8S_OK=0
if [ "$IN_POD" = 0 ]; then section_k8s && K8S_OK=1; fi   # first, so the image check uses the nodes' arch
DNS_HOSTS="$MGR_HOST $GIT_HOSTS $REG_HOSTS"
section_dns
section_harness
section_images
section_git
section_extra
if [ "$K8S_OK" = 1 ] && [ "$IN_CLUSTER" = 1 ]; then section_in_cluster; fi

# ---------------------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------------------
if [ "$IN_POD" = 1 ]; then
  printf '##HGPF|DONE|||\n'
  exit 0
fi

section "Summary"
out "  ${C_GRN}${S_PASS} $N_PASS passed${C_R}   ${C_YEL}${S_WARN} $N_WARN warnings${C_R}   ${C_RED}${S_FAIL} $N_FAIL failed${C_R}"
i=0
if [ "$N_FAIL" -gt 0 ]; then
  out ""; out "  ${C_B}Fix these first:${C_R}"
  while [ $i -lt ${#REC_KIND[@]} ]; do
    if [ "${REC_KIND[$i]}" = fail ]; then
      out "  ${C_RED}${S_FAIL}${C_R} ${C_B}${REC_LABEL[$i]}${C_R}: ${REC_MSG[$i]}"
      [ -n "${REC_HINT[$i]}" ] && printf '%s\n' "${REC_HINT[$i]}" | head -3 | while IFS= read -r hl; do out "      ${C_D}$hl${C_R}"; done
    fi
    i=$((i + 1))
  done
fi
i=0
if [ "$N_WARN" -gt 0 ]; then
  out ""; out "  ${C_B}Worth a look:${C_R}"
  while [ $i -lt ${#REC_KIND[@]} ]; do
    [ "${REC_KIND[$i]}" = warn ] && out "  ${C_YEL}${S_WARN}${C_R} ${REC_LABEL[$i]}: ${REC_MSG[$i]}"
    i=$((i + 1))
  done
fi

# The install command, with the settings this network needs
out ""
out "  ${C_B}Install settings for this network${C_R}"
# The agent needs the proxy the probe pod used, not a tunnel on this machine
SUM_PROXY=$PROXY_URL; LOCAL_PX=""
[ -n "$PROXY_URL" ] && is_local_host "$PX_HOST" && LOCAL_PX=$PX_HOST
if [ "${POD_PX_SET:-0}" = 1 ]; then SUM_PROXY=$POD_PX_URL
elif [ "$POD_PROXY_OPT" = none ]; then SUM_PROXY=""
elif [ -n "$POD_PROXY_OPT" ]; then SUM_PROXY=$POD_PROXY_OPT
elif [ -n "$LOCAL_PX" ]; then SUM_PROXY=""; fi
[ -n "$SUM_PROXY" ] && [ "$SUM_PROXY" != "$PROXY_URL" ] && parse_proxy "$SUM_PROXY"
[ -n "$LOCAL_PX" ] && [ -z "$SUM_PROXY" ] && \
  out "    ${C_D}No proxy below: $LOCAL_PX is this machine. If the cluster's pods need a proxy, give it with --pod-proxy.${C_R}"
out "    ${C_D}helm repo add harness-gitops $GITOPS_CHART_REPO${C_R}"
out "    ${C_D}helm install <agent-name> harness-gitops/$GITOPS_CHART --namespace $NAMESPACE -f <values.yaml from the Harness wizard> \\${C_R}"
[ "${SKIP_CRDS:-0}" = 1 ] && out "      --set argo-cd.crds.install=false \\"
if [ -n "$SUM_PROXY" ] && [ "${DIRECT_OK:-0}" != 1 ]; then
  pxs="$PX_SCHEME://${PX_USER:+<user>:<password>@}$PX_HOST:$PX_PORT"
  out "      --set agent.proxy.enabled=true --set agent.proxy.httpProxy=$pxs --set agent.proxy.httpsProxy=$pxs \\"
fi
[ -n "$INTERCEPT_SEEN" ] && out "      --set agent.existingSecrets.caBundle=harness-agent-ca \\"
# The probe's placement, so the agent and Argo CD land where the probe did. global.* reaches the
# agent and every Argo CD pod. Quoted: zsh globs [ ]. --set-string keeps "true" a string.
_i=0
for _o in $TOLERATIONS; do
  _kv=${_o%:*}; _t="global.tolerations[$_i]"
  case $_kv in
    *=*) _s="$_t.key=${_kv%%=*},$_t.operator=Equal,$_t.value=${_kv#*=}" ;;
    *) _s="$_t.key=$_kv,$_t.operator=Exists" ;;
  esac
  out "      --set-string '$_s,$_t.effect=${_o##*:}' \\"; _i=$((_i + 1))
done
for _o in $NODE_SELECTORS; do
  out "      --set-string 'global.nodeSelector.$(printf '%s' "${_o%%=*}" | sed 's/\./\\./g')=${_o#*=}' \\"
done
out "      --wait"
[ -n "$INTERCEPT_SEEN" ] && out "    ${C_D}First: kubectl create secret generic harness-agent-ca -n $NAMESPACE --from-file=ca.bundle=<root CA, PEM>${C_R}"
[ "$NAMESPACED" = 1 ] && out "    ${C_D}Choose \"Namespaced\" in the wizard before you copy the values.${C_R}"
[ -n "$TOLERATIONS$NODE_SELECTORS" ] && out "    ${C_D}The upgrader CronJob takes no tolerations or nodeSelector (chart 1.3.0), so it may not schedule.${C_R}"

if [ -n "${REPORT_OPEN:-}" ]; then
  # The report gets every hint in full
  rep ""; rep "  Details"
  i=0
  while [ $i -lt ${#REC_KIND[@]} ]; do
    rep "  [$(printf '%s' "${REC_KIND[$i]}" | tr '[:lower:]' '[:upper:]')] ${REC_LABEL[$i]}: ${REC_MSG[$i]}"
    [ -n "${REC_HINT[$i]}" ] && printf '%s\n' "${REC_HINT[$i]}" | redact_urls | sed 's/^/      /' >&3
    i=$((i + 1))
  done
  exec 3>&-
  REPORT_OPEN=""
  printf '\n  %sReport saved to %s. Send it to Harness Support if you need help.%s\n\n' "$C_D" "$REPORT" "$C_R"
else
  printf '\n'
fi
[ "$N_FAIL" -gt 0 ] && exit 1
exit 0
