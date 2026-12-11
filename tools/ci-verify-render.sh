#!/usr/bin/env bash
# The renderer every node unit goes through (lib-render.sh): that it refuses a
# unit with a placeholder left in it, refuses a value for a name the template
# does not carry, and writes any value exactly as given.
#
# Needs no cluster. Those refusals are what stop a node being rendered with less
# than was asked for (#82), so they are checked on their own rather than trusted
# to show up as a failed deploy.
#
# Usage: ci-verify-render.sh
set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=tools/lib-render.sh
. tools/lib-render.sh

fail=0
ok()  { echo "✅ $*"; }
bad() { echo "❌ $*"; fail=1; }

d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
printf 'a=A_PLACEHOLDER\nb=AB_PLACEHOLDER\n' > "$d/t"

render "$d/t" "$d/o" "A_PLACEHOLDER=1 & \\1 | /x/" "AB_PLACEHOLDER=one
two" 2>/dev/null || bad "a complete render was refused"
[ "$(cat "$d/o")" = "a=1 & \\1 | /x/
b=one
two" ] && ok "values are written exactly - &, \\, |, / and newlines included - and the longer name first" \
       || { bad "a value was altered:"; sed 's/^/    /' "$d/o"; }

render "$d/t" "$d/left" "A_PLACEHOLDER=1" 2>"$d/err"
[ $? -ne 0 ] && [ ! -e "$d/left" ] && grep -q AB_PLACEHOLDER "$d/err" \
    && ok "a placeholder left unfilled is refused, named, and nothing is written" \
    || bad "a placeholder left unfilled got through"

render "$d/t" "$d/extra" "A_PLACEHOLDER=1" "AB_PLACEHOLDER=2" "GONE_PLACEHOLDER=3" 2>"$d/err"
[ $? -ne 0 ] && [ ! -e "$d/extra" ] && grep -q GONE_PLACEHOLDER "$d/err" \
    && ok "a value for a name the template lacks is refused, named, and nothing is written" \
    || bad "a value for a name the template lacks was dropped silently"

exit $fail
