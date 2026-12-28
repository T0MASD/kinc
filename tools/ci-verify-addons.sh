#!/usr/bin/env bash
# The add-on hook (lib-addons.sh): what it refuses before a cluster exists, the
# order and environment it runs add-ons in, that the first failure stops the run,
# and which address the host-side kubeconfig dials.
#
# Needs no cluster: podman is stubbed for the kubeconfig. That a deploy really
# applies add-ons is checked against a live cluster in the baked-in CI job.
#
# Usage: ci-verify-addons.sh
set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=tools/lib-addons.sh
. tools/lib-addons.sh

fail=0
ok()  { echo "✅ $*"; }
bad() { echo "❌ $*"; fail=1; }

d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
mk() {  # mk NAME EXIT_STATUS: an add-on that records how it was called
    mkdir -p "$d/addons/$1"
    cat > "$d/addons/$1/apply.sh" <<SH
#!/usr/bin/env bash
echo "\$(basename "\$ADDON_DIR") kc=\$KUBECONFIG cluster=\$KINC_CLUSTER_NAME secret=\${SECRET_FROM_CALLER:-}" >> "$d/calls"
exit $2
SH
    chmod +x "$d/addons/$1/apply.sh"
}
mk first 0; mk second 0; mk broken 1; mk after 0
mkdir -p "$d/addons/noexec"; printf '#!/bin/sh\n' > "$d/addons/noexec/apply.sh"

v() { ( KINC_ADDONS="$1" KINC_ADDONS_DIR="$2" validate_addons ) 2>"$d/err"; }

v "" "" && ok "neither variable set: nothing to validate" || bad "an unset configuration was refused"
v "first" "" ; [ $? -ne 0 ] && grep -q "together" "$d/err" \
    && ok "KINC_ADDONS without KINC_ADDONS_DIR is refused" || bad "a list with no directory got through"
v "" "$d/addons"; [ $? -ne 0 ] && grep -q "together" "$d/err" \
    && ok "KINC_ADDONS_DIR without KINC_ADDONS is refused" || bad "a directory with no list got through"
v "first" "addons"; [ $? -ne 0 ] && grep -q "absolute path" "$d/err" \
    && ok "a relative directory is refused" || bad "a relative directory got through"
v "first" "$d/nowhere"; [ $? -ne 0 ] && grep -q "absolute path" "$d/err" \
    && ok "a missing directory is refused" || bad "a missing directory got through"
v "first missing" "$d/addons"; [ $? -ne 0 ] && grep -q "missing/apply.sh" "$d/err" \
    && ok "an add-on with no apply.sh is refused, named" || bad "a missing add-on got through"
v "noexec" "$d/addons"; [ $? -ne 0 ] && grep -q "noexec/apply.sh" "$d/err" \
    && ok "an apply.sh that is not executable is refused, named" || bad "a non-executable apply.sh got through"
v "../first" "$d/addons"; [ $? -ne 0 ] && grep -q "not an add-on name" "$d/err" \
    && ok "a name with a path in it is refused" || bad "a name with a path in it got through"
v "first second" "$d/addons" && ok "a valid configuration passes" || bad "a valid configuration was refused"

: > "$d/calls"
( KINC_ADDONS="second first" KINC_ADDONS_DIR="$d/addons" SECRET_FROM_CALLER=s3 \
    apply_addons demo /tmp/kc.demo ) >/dev/null 2>&1 \
    || bad "a run of passing add-ons failed"
[ "$(cat "$d/calls")" = "second kc=/tmp/kc.demo cluster=demo secret=s3
first kc=/tmp/kc.demo cluster=demo secret=s3" ] \
    && ok "add-ons run in the order named, with KUBECONFIG, ADDON_DIR, KINC_CLUSTER_NAME and the caller's environment" \
    || { bad "order or environment wrong:"; sed 's/^/    /' "$d/calls"; }

: > "$d/calls"
( KINC_ADDONS="first broken after" KINC_ADDONS_DIR="$d/addons" apply_addons demo /tmp/kc ) >/dev/null 2>"$d/err"
rc=$?
[ $rc -ne 0 ] && grep -q "'broken' failed" "$d/err" && ! grep -q "^after" "$d/calls" \
    && ok "the first failure stops the run, fails it, and names the add-on" \
    || bad "a failing add-on did not stop the run (rc=$rc)"

( KINC_ADDONS="" apply_addons demo /tmp/kc ) >/dev/null 2>&1 \
    && ok "no add-ons: nothing runs, and that is not a failure" || bad "an empty list failed"

# host_kubeconfig with podman stubbed: the address follows the API bind.
podman() { printf 'apiVersion: v1\nclusters:\n- cluster:\n    server: https://kinc-x-control-plane:6443\n'; }
export -f podman 2>/dev/null || true
for case in "127.0.0.1 127.0.0.1" "192.0.2.10 192.0.2.10" "0.0.0.0 127.0.0.1" ":: 127.0.0.1"; do
    read -r bind want <<< "$case"
    host_kubeconfig x "$bind" 6450 "$d/kc" && grep -q "server: https://${want}:6450$" "$d/kc" \
        && ok "API bound to ${bind}: the kubeconfig dials ${want}:6450" \
        || { bad "API bound to ${bind}: wrong server"; grep server "$d/kc" | sed 's/^/    /'; }
done
unset -f podman

exit $fail
