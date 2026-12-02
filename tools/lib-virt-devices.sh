#!/usr/bin/env bash
# The devices a node needs to back a KubeVirt VM, and the check that they will
# actually work once it has them.
#
# Shared by deploy.sh and join-host.sh so a control plane and a worker cannot
# disagree about what was passed through.
#
# OPT-IN, because --device on a device that does not exist fails the unit at
# start rather than degrading, and not every host has /dev/kvm. KINC_ENABLE_KUBEVIRT
# is the flag; unset, nothing below changes anything.

# /dev/kvm alone is the trap: you get an accelerated CPU and an emulated
# network, and the VM starts, so it reads as working until something measures
# throughput. virt-launcher builds each VM's NIC from a tap device
# (/dev/net/tun) and the in-kernel virtio-net datapath is /dev/vhost-net.
KINC_VIRT_DEVICES="${KINC_VIRT_DEVICES:-/dev/kvm /dev/net/tun /dev/vhost-net}"

virt_devices_enabled() {
    [ "${KINC_ENABLE_KUBEVIRT:-false}" = "true" ]
}

# The --device arguments for the quadlet, or nothing at all.
virt_devices_args() {
    virt_devices_enabled || { printf ''; return 0; }
    local d out=""
    for d in $KINC_VIRT_DEVICES; do out="${out}--device ${d} "; done
    printf '%s' "${out% }"
}

# Refuse at deploy time rather than as an opaque chown error hours later.
#
# WHY OWNERSHIP IS THE WHOLE PROBLEM, and why mode 0666 does not help.
#
# The node container is rootless. Podman maps container uid 0 to the invoking
# user on the host and leaves host uid 0 outside the mapping entirely, so a
# device left owned by root appears inside the container as `nobody`. The
# kernel refuses to chown a file whose CURRENT OWNER IS UNMAPPED whatever
# capabilities the caller holds - the node already runs --cap-add=all and still
# cannot do it.
#
# That is exactly where KubeVirt stops: virt-handler hands each VM's devices to
# the non-root qemu identity (uid 107) and has no switch to skip it, so VM
# start fails with `chown /dev/kvm: operation not permitted`.
#
# BOTH uid and gid must map. Fixing only the owner is not enough - a device
# owned <uid>:kvm reads inside the container as 0:65534, because group 36 is
# still outside the mapping, and the chown still fails:
#
#   owner-only:  /dev/kvm 0:65534   chown 107:107 -> EPERM
#   both:        /dev/kvm 0:0       chown 107:107 -> OK
#
# Owning them as the invoking user's uid AND primary gid makes them read as
# root:root inside the container, so virt-handler's chown is between two ids
# the namespace knows. Owning them as 107 up front does NOT work: with a user
# namespace, host 107 maps to a subuid rather than to 107 inside.
#
# $@ overrides the device list, which is what lets this be tested without a
# real /dev/kvm.
virt_devices_check() {
    local devs=("$@") d owner want_u want_g status=0
    [ ${#devs[@]} -gt 0 ] || read -r -a devs <<< "$KINC_VIRT_DEVICES"
    want_u=$(id -u); want_g=$(id -g)

    for d in "${devs[@]}"; do
        if [ ! -e "$d" ]; then
            echo "❌ KINC_ENABLE_KUBEVIRT=true but ${d} does not exist on this host." >&2
            case "$d" in
                */vhost-net) echo "   Load it: sudo modprobe vhost_net" >&2 ;;
                */tun)       echo "   Load it: sudo modprobe tun" >&2 ;;
                */kvm)       echo "   This host has no KVM. Nested virtualisation is not available." >&2 ;;
            esac
            echo "   --device on a missing device fails the unit at start rather than degrading," >&2
            echo "   so the node would not come up at all." >&2
            status=1; continue
        fi
        owner=$(stat -c '%u:%g' "$d" 2>/dev/null || echo "?:?")
        if [ "$owner" != "${want_u}:${want_g}" ]; then
            echo "❌ ${d} is owned ${owner}; it must be ${want_u}:${want_g} (this user's uid AND primary gid)." >&2
            echo "   Rootless podman leaves host uid 0 out of the mapping, so a root-owned device" >&2
            echo "   reads as 'nobody' inside the node and virt-handler's chown to 107:107 fails" >&2
            echo "   with EPERM. Mode 0666 does not help - the owner is what is unmapped." >&2
            echo "   Fix it with: sudo ./tools/setup-kubevirt-host.sh" >&2
            status=1
        fi
    done
    return "$status"
}

# The module behind /dev/vhost-net. Reported separately because the device node
# is declared static_node by udev: it exists from boot whether or not the module
# is loaded, so --device will NOT fail on it and the fault surfaces much later.
#
# The container cannot load it either. Opening a static node to trigger autoload
# is a request_module() on behalf of the caller, which needs CAP_SYS_MODULE
# against the HOST kernel - something a rootless user namespace never grants.
# So the host has to do it.
# $@ overrides the module list, for the same reason virt_devices_check takes
# one: a CI runner's loaded modules are not something a test can assume.
virt_modules_check() {
    local mods=("$@") m status=0
    [ ${#mods[@]} -gt 0 ] || mods=(vhost_net tun)
    for m in "${mods[@]}"; do
        [ -d "/sys/module/${m}" ] && continue
        echo "❌ kernel module ${m} is not loaded on this host." >&2
        echo "   /dev/vhost-net and /dev/net/tun are static nodes - they exist whether or not" >&2
        echo "   the module is loaded, so passing them through succeeds and the VM fails later." >&2
        echo "   The node container cannot load it: autoload needs CAP_SYS_MODULE against the" >&2
        echo "   host kernel, which a rootless user namespace never grants." >&2
        echo "   Load it: sudo modprobe ${m}   (persist in /etc/modules-load.d/)" >&2
        status=1
    done
    return "$status"
}
