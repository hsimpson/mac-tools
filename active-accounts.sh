#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 [--gh-account <login>] [--claude-account <email>]" >&2
  exit 1
}

expected_gh=""
expected_claude=""
while [ $# -gt 0 ]; do
  case "$1" in
    --gh-account) [ $# -ge 2 ] || usage; expected_gh="$2"; shift 2 ;;
    --claude-account) [ $# -ge 2 ] || usage; expected_claude="$2"; shift 2 ;;
    *) usage ;;
  esac
done

# no expected value: no mark
mark() {
  local expected="$1" actual="$2"
  [ -z "$expected" ] && return
  [ "$expected" = "$actual" ] && printf ' ✅' || printf ' ❗ (expected %s)' "$expected"
}

gh_login=$(gh auth status --json hosts --jq '.hosts[][] | select(.active) | .login' 2>/dev/null || true)
claude_status=$(claude auth status 2>/dev/null || true)
claude_email=$(jq -r 'select(.loggedIn) | .email // empty' <<<"$claude_status" 2>/dev/null || true)
claude_org=$(jq -r '"\(.orgName // "no org"), \(.authMethod)"' <<<"$claude_status" 2>/dev/null || true)

echo "GitHub: ${gh_login:-not logged in}$(mark "$expected_gh" "$gh_login")"
echo "Claude: ${claude_email:-not logged in}${claude_email:+ ($claude_org)}$(mark "$expected_claude" "$claude_email")"
