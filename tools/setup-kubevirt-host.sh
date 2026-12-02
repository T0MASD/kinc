#!/usr/bin/env bash
#
# Prepare a host so a rootless kinc node can back a KubeVirt VM.
#
# Usage: sudo ./tools/setup-kubevirt-host.sh [user]
#
# Does the three things a node cannot do for itself:
#   1. loads vhost_net and tun, and persists that across reboots
#   2. owns /dev/kvm, /dev/net/tun and /dev/vhost-net as the kinc user's uid
#      AND primary gid, by udev rule so it survives a reboot and a module
#      reload
#   3. checks the result the only way that proves anything - by attempting the
#      chown virt-handler will attempt
#
# Run it once per host, before deploying with KINC_ENABLE_KUBEVIRT=true.
set -euo pipefail

RULES=/etc/udev/rules.d/99-kinc-kubevirt.rules
MODULES=/etc/modules-load.d/kinc-kubevirt.conf

[ "$(id -u)" -eq 0 ] || { echo "❌ run this with sudo - it writes udev rules and loads modules" >&2; exit 1; }

# The user podman runs as, not root. SUDO_USER is the usual answer.
TARGET_USER="${1:-${SUDO_USER:-}}"
[ -n "$TARGET_USER" ] || { echo "❌ which user runs the kinc containers? pass it: sudo $0 <user>" >&2; exit 1; }
id "$TARGET_USER" >/dev/null 2>&1 || { echo "❌ no such user: ${TARGET_USER}" >&2; exit 1; }

UID_N=$(id -u "$TARGET_USER")
GID_N=$(id -g "$TARGET_USER")
echo "   kinc runs as ${TARGET_USER} (${UID_N}:${GID_N})"

echo "── modules ──"
for m in vhost_net tun; do
    if [ -d "/sys/module/${m}" ]; then
        echo "   ${m} already loaded"
    else
        modprobe "$m" && echo "   loaded ${m}"
    fi
done
printf '# kinc: /dev/vhost-net and /dev/net/tun are static nodes, so they exist\n# whether or not the module is loaded. A rootless container cannot autoload\n# them - request_module() needs CAP_SYS_MODULE against the host kernel.\nvhost_net\ntun\n' > "$MODULES"
echo "   persisted in ${MODULES}"

echo "── device ownership ──"
# NUMERIC ids on purpose. udev resolves OWNER=/GROUP= through NSS at rule time,
# and these rules fire on early-boot module loads - before NSS is necessarily
# able to answer. A name that cannot be resolved leaves the device root-owned,
# which is the exact failure this is meant to prevent, and it would appear only
# after a reboot.
#
# Both uid and gid, because fixing only the owner is not enough: a device owned
# <uid>:kvm reads inside the rootless container as 0:65534, since group 36 is
# outside the user namespace mapping, and virt-handler's chown still fails.
cat > "$RULES" <<EOF
# Written by kinc tools/setup-kubevirt-host.sh for user ${TARGET_USER}.
#
# Rootless podman maps container uid 0 to ${UID_N} on the host and leaves host
# uid 0 out of the mapping, so a root-owned device reads as 'nobody' inside the
# node. The kernel refuses to chown a file whose current owner is unmapped
# whatever capabilities the caller holds - and virt-handler chowns these to
# 107:107 for qemu with no option to skip it. Owning them as ${UID_N}:${GID_N}
# makes them read as root:root inside the namespace, so that chown is between
# two ids it knows.
#
# Mode 0666 is already correct upstream and is not what is at issue.
KERNEL=="kvm",       OWNER="${UID_N}", GROUP="${GID_N}", MODE="0666"
KERNEL=="tun",       OWNER="${UID_N}", GROUP="${GID_N}", MODE="0666"
KERNEL=="vhost-net", OWNER="${UID_N}", GROUP="${GID_N}", MODE="0666"
EOF
echo "   wrote ${RULES}"
udevadm control --reload-rules
udevadm trigger --name-match=kvm --name-match=tun --name-match=vhost-net
# udev applies asynchronously; give it a moment before asserting below.
udevadm settle --timeout=10 || true

echo "── verifying ──"
status=0
for d in /dev/kvm /dev/net/tun /dev/vhost-net; do
    if [ ! -e "$d" ]; then
        printf '   ❌ %-16s missing\n' "$d"; status=1; continue
    fi
    owner=$(stat -c '%u:%g' "$d")
    if [ "$owner" != "${UID_N}:${GID_N}" ]; then
        printf '   ❌ %-16s owned %s, wanted %s\n' "$d" "$owner" "${UID_N}:${GID_N}"; status=1; continue
    fi
    # Inspection is not sufficient - the device can look right and still fail.
    # The check that matters is whether the chown virt-handler performs
    # succeeds, so do exactly that and put it back.
    if chown 107:107 "$d" 2>/dev/null; then
        chown "${UID_N}:${GID_N}" "$d"
        printf '   ✅ %-16s %s, and chown to qemu succeeds\n' "$d" "$owner"
    else
        printf '   ❌ %-16s %s, but chown to 107:107 was refused\n' "$d" "$owner"; status=1
    fi
done

if [ "$status" -eq 0 ]; then
    echo "✅ this host can back KubeVirt VMs. Deploy with KINC_ENABLE_KUBEVIRT=true"
else
    echo "❌ not ready - see above" >&2
fi
exit "$status"
