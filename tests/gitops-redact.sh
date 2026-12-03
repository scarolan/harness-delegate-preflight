#!/usr/bin/env bash
# Check that the GitOps preflight hides credentials in URLs before they reach the screen or
# the report, without a cluster or network: feed redact_urls() the forms a --git-url (or
# git's own error output) takes.
#
#   tests/gitops-redact.sh

HERE=$(cd "$(dirname "$0")/.." && pwd)
S="$HERE/harness-gitops-agent-preflight.sh"
PASSED=0; FAILED=0
eval "$(sed -n '/^redact_urls() {/,/^}/p' "$S")"

check() {   # check "input" "expected output"
  local got; got=$(printf '%s' "$1" | redact_urls)
  if [ "$got" = "$2" ]; then printf '\033[32mPASSED\033[0m %s\n' "$2"; PASSED=$((PASSED+1))
  else printf '\033[31mFAILED\033[0m %s\n  got:  %s\n  want: %s\n' "$1" "$got" "$2"; FAILED=$((FAILED+1)); fi
}

T=ghp_FAKEtoken0123456789abcdef
check "https://jdoe:$T@github.com/org/repo.git"            "https://jdoe:****@github.com/org/repo.git"
check "https://x-token-auth:$T@bitbucket.org/ws/repo.git"  "https://x-token-auth:****@bitbucket.org/ws/repo.git"
check "https://$T@github.com/org/repo.git"                 "https://****@github.com/org/repo.git"
check "http://proxyuser:p%40ss@proxy.corp:3128"            "http://proxyuser:****@proxy.corp:3128"
check "repository not found: https://u:$T@example.com/x.git, and https://v:$T@example.org/y.git" \
      "repository not found: https://u:****@example.com/x.git, and https://v:****@example.org/y.git"
# Left alone: no credentials, a short user name, SSH
check "https://github.com/org/repo.git"                    "https://github.com/org/repo.git"
check "https://jdoe@bitbucket.org/ws/repo.git"             "https://jdoe@bitbucket.org/ws/repo.git"
check "git@github.com:org/repo.git"                        "git@github.com:org/repo.git"

printf '\n%s passed, %s failed\n' "$PASSED" "$FAILED"
[ "$FAILED" = 0 ]
