#!/usr/bin/env bash
#
# Assert that KubeVirt device passthrough is off unless asked for, passes all
# three devices when it is, and refuses a host that cannot work before anything
# is deployed.
#
# Usage: ./tools/ci-verify-kubevirt-devices.sh
#
# Needs no cluster and no /dev/kvm - a CI runner has neither reliably, and the
# point of the checks is what they say when a host is NOT ready. The device and
# module lists are overridable for exactly this reason.
set -euo pipefail

cd "$(dirname "$0")/.."
status=0
fail() { printf '❌ %s\n' "$*"; status=1; }
ok()   { printf '✅ %s\n' "$*"; }

# shellcheck source=tools/lib-virt-devices.sh
. tools/lib-virt-devices.sh

echo "── off unless asked for ──"
unset KINC_ENABLE_KUBEVIRT
[ -z "$(virt_devices_args)" ] && ok "unset: no --device arguments" \
                              || fail "unset: emitted '$(virt_devices_args)'"
KINC_ENABLE_KUBEVIRT=false
[ -z "$(virt_devices_args)" ] && ok "false: no --device arguments" \
                              || fail "false: emitted '$(virt_devices_args)'"

echo "── all three devices, not just /dev/kvm ──"
KINC_ENABLE_KUBEVIRT=true
args="$(virt_devices_args)"
echo "     ${args}"
for d in /dev/kvm /dev/net/tun /dev/vhost-net; do
    grep -qF -- "--device ${d}" <<<"$args" || fail "missing --device ${d}"
done
# Passing only /dev/kvm gives an accelerated CPU and an emulated NIC, and the
# VM starts - so this is the assertion that catches the silent half-fix.
[ "$(grep -o -- '--device' <<<"$args" | wc -l)" -eq 3 ] \
    && ok "exactly three devices" || fail "expected three --device arguments"

echo "── the node template carries the placeholder, and it substitutes away ──"
for q in runtime/quadlet/kinc-node.container; do
    grep -q 'VIRT_DEVICES_PLACEHOLDER' "$q" || fail "${q}: no VIRT_DEVICES_PLACEHOLDER"
    # Rendered with the flag off, the line must be a clean PodmanArgs with no
    # placeholder left behind - a leftover would reach podman as a literal
    # argument and the node would not start.
    rendered=$(sed -e "s|VIRT_DEVICES_PLACEHOLDER||g" -e "s|IPV6_SYSCTLS_PLACEHOLDER||g" "$q" | grep '^PodmanArgs=')
    grep -q 'PLACEHOLDER' <<<"$rendered" && fail "${q}: placeholder survived substitution"
    grep -q -- '--device /dev/fuse' <<<"$rendered" || fail "${q}: lost --device /dev/fuse"
    rendered_on=$(sed -e "s|VIRT_DEVICES_PLACEHOLDER|${args}|g" -e "s|IPV6_SYSCTLS_PLACEHOLDER||g" "$q" | grep '^PodmanArgs=')
    grep -q -- '--device /dev/kvm' <<<"$rendered_on" || fail "${q}: devices did not substitute in"
done
ok "the node template substitutes cleanly on and off"

# The bug this exists to catch, found the expensive way: deploy.sh renders the
# worker quadlet in a DIFFERENT sed block from the control plane, and adding
# the substitution to one of them left VIRT_DEVICES_PLACEHOLDER in the worker
# unit, where podman took it as a literal argument. Every job that deployed a
# worker failed; the three that did not, passed.
#
# Every node is now rendered from one template by tools/lib-render.sh, which
# refuses to write a unit with a placeholder left in it, so that failure cannot
# reach podman any more. This still checks every render site passes the
# devices, and that none renders anything but the one template - a second
# template is how the two renders drifted in the first place.
echo "── every node rendering site uses the one template and passes the devices ──"
sites=0; covered=0
while IFS=: read -r f line _; do
    [ -n "${f:-}" ] || continue
    sites=$(( sites + 1 ))
    if sed -n "${line},$(( line + 40 ))p" "$f" | grep -q 'VIRT_DEVICES_PLACEHOLDER='; then
        covered=$(( covered + 1 ))
    else
        fail "${f}:${line} renders a node without passing VIRT_DEVICES_PLACEHOLDER"
    fi
done < <(grep -n 'runtime/quadlet/kinc-node\.container' tools/deploy.sh tools/join-host.sh)
others=$(grep -n 'runtime/quadlet/kinc-[a-z-]*\.container' tools/deploy.sh tools/join-host.sh \
         | grep -v 'kinc-node\.container' || true)
[ -z "$others" ] || fail "a node rendered from another template: ${others}"
[ "$sites" -gt 0 ] || fail "found no quadlet rendering sites - has the layout changed?"
[ "$sites" -eq "$covered" ] && ok "all ${sites} rendering sites substitute" \
                            || fail "only ${covered} of ${sites} rendering sites substitute"

echo "── a host without the devices is refused, with the remedy ──"
out=$(virt_devices_check /definitely/not/a/device 2>&1) && fail "accepted a missing device" \
    || ok "missing device refused"
grep -q 'does not exist' <<<"$out" || fail "refusal did not say the device is missing"

echo "── a device this user does not own is refused ──"
# /dev/null is root-owned on any runner, and is exactly the shape of the real
# fault: present, mode 0666, and unusable from a rootless container because the
# owner is outside the user namespace mapping.
if [ "$(stat -c %u /dev/null)" = "$(id -u)" ]; then
    echo "     (skipped: running as the owner of /dev/null)"
else
    out=$(virt_devices_check /dev/null 2>&1) && fail "accepted a device owned by another user" \
        || ok "mis-owned device refused"
    grep -q 'Mode 0666 does not help' <<<"$out" \
        || fail "refusal did not explain that mode is not the problem"
    grep -q 'setup-kubevirt-host.sh' <<<"$out" || fail "refusal did not name the remedy"
fi

echo "── a device this user does own is accepted ──"
tmp=$(mktemp); trap 'rm -f "$tmp"' EXIT
virt_devices_check "$tmp" >/dev/null 2>&1 && ok "own device accepted" \
                                          || fail "refused a device this user owns"

echo "── an unloaded module is reported, and a loaded one is not ──"
virt_modules_check kinc_no_such_module >/dev/null 2>&1 && fail "accepted an absent module" \
                                                       || ok "absent module reported"
# sed, not head: head exits after one line, and a listing of /sys/module is
# over 4 KiB, so ls is still writing - it takes SIGPIPE and, under pipefail,
# set -e ends the test here. Measured: 29 in 5000 runs failed with head -1,
# none with sed -n 1p, which reads to the end.
present=$(ls /sys/module 2>/dev/null | sed -n 1p)
if [ -n "$present" ]; then
    virt_modules_check "$present" >/dev/null 2>&1 && ok "loaded module (${present}) accepted" \
                                                  || fail "reported a loaded module as absent"
fi

echo "── the host setup script is syntactically sound and refuses non-root ──"
bash -n tools/setup-kubevirt-host.sh || fail "setup-kubevirt-host.sh does not parse"
if [ "$(id -u)" -ne 0 ]; then
    out=$(./tools/setup-kubevirt-host.sh 2>&1) && fail "setup ran without root" \
        || ok "setup refuses without root"
fi

exit "$status"
