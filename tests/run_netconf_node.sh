#!/usr/bin/env bash
# NETCONF request-builder test (macOS port of the node half of upstream's
# tests/run_netconf_test.sh): renders the sample modules the way the panel
# gets them and runs the upstream netconf_test.js model/request checks.
# The upstream yanglint validation half is not run here (it needs yanglint
# and downloads IETF models); it ran upstream against the same generator.
#   tests/run_netconf_node.sh <yang2html binary>
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
bin="$1"
node="$(command -v node)" || { echo "SKIP: node not found"; exit 0; }
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail=0
run_set() {  # <case-set> <module file> <search dirs...>
  local set="$1" mod="$2"; shift 2
  local dirs=()
  for d in "$@"; do dirs+=(-p "$d"); done
  echo "== $set"
  "$bin" "$mod" "${dirs[@]}" -o "$work/$set.html" >/dev/null
  "$node" "$here/netconf_test.js" "$work/$set.html" "$work/$set" "$set" || fail=1
}

run_set acme-olt "$here/sample/acme-olt.yang" "$here/sample"
run_set acme-types "$here/netconf/acme-types.yang" "$here/netconf" "$here/sample"

[ $fail = 0 ] && echo "NETCONF NODE TEST PASSED" || { echo "NETCONF NODE TEST FAILED"; exit 1; }
