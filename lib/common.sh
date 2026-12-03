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
