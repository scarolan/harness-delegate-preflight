#!/usr/bin/env bash
# build.sh: copy lib/common.sh into each preflight script, between its
#   # >>> lib/common.sh ...
#   # <<< lib/common.sh
# lines, so each script stays a single file to download.
#
#   ./build.sh           update the copies
#   ./build.sh --check   change nothing; exit 1 if a copy differs from lib/common.sh (for CI)
set -eu
cd "$(dirname "$0")"

LIB=lib/common.sh
SCRIPTS="harness-delegate-preflight.sh harness-gitops-agent-preflight.sh"
CHECK=0
case "${1:-}" in
  --check) CHECK=1 ;;
  "") ;;
  *) echo "usage: $0 [--check]" >&2; exit 2 ;;
esac

stale=0
for f in $SCRIPTS; do
  n_open=$(grep -c '^# >>> lib/common.sh' "$f" || true)
  n_close=$(grep -c '^# <<< lib/common.sh' "$f" || true)
  if [ "$n_open" != 1 ] || [ "$n_close" != 1 ]; then
    echo "$f: needs exactly one '# >>> lib/common.sh' and one '# <<< lib/common.sh' line" >&2
    exit 1
  fi
  tmp=$(mktemp)
  awk -v lib="$LIB" '
    /^# >>> lib\/common.sh/ { print; while ((getline l < lib) > 0) print l; skip = 1; next }
    /^# <<< lib\/common.sh/ { skip = 0 }
    !skip
  ' "$f" > "$tmp"
  if cmp -s "$tmp" "$f"; then
    rm -f "$tmp"
  elif [ "$CHECK" = 1 ]; then
    echo "$f: its copy of $LIB is out of date. Run ./build.sh" >&2
    rm -f "$tmp"; stale=1
  else
    cat "$tmp" > "$f"; rm -f "$tmp"   # cat keeps the file's mode
    echo "updated $f"
  fi
done
exit "$stale"
