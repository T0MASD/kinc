#!/usr/bin/env bash
# Renders kinc's templates, and refuses to write one with anything left unfilled.
#
# Shared by deploy.sh and join-host.sh so that every node is rendered by the same
# code from the same template. Each tool used to render its own copy with its own
# sed, and the copies drifted: deploy.sh's worker render never set Image=, so a
# worker ran the template's image beside a control plane on KINC_IMAGE, and
# nothing failed (#82).
#
# Values are substituted with bash, not sed, so a value can carry any character
# - a path with |, a list with &, several lines - without being read as syntax.
#
# shellcheck shell=bash

# render <template> <output> NAME=value...
#
# Every NAME is substituted everywhere it appears, longest name first so one is
# never replaced inside another. Nothing is written, and the cause is named,
# when a NAME is not in the template or a *_PLACEHOLDER is left over afterwards:
# a placeholder written out verbatim is not valid in any unit, and fails far
# from the render that missed it.
render() {
    local tpl="$1" out="$2" s kv name left
    shift 2
    local -A val=()
    for kv in "$@"; do val["${kv%%=*}"]="${kv#*=}"; done
    s=$(<"$tpl") || return 1
    # A value for a name the template does not carry is dropped without a word:
    # whatever it held - a mount, a port, a limit - is simply absent from the
    # unit. That is the quieter failure, so it is refused like a leftover.
    for name in "${!val[@]}"; do
        [[ "$s" == *"$name"* ]] && continue
        echo "❌ $(basename "$tpl") has no ${name} - ${out} not written" >&2
        return 1
    done
    while IFS= read -r name; do
        s=${s//"$name"/"${val[$name]}"}
    done < <(for name in "${!val[@]}"; do printf '%s %s\n' "${#name}" "$name"; done \
             | sort -k1,1nr | cut -d' ' -f2)
    left=$(grep -oE '[A-Z][A-Z0-9_]*_PLACEHOLDER' <<<"$s" | sort -u | tr '\n' ' ')
    if [ -n "$left" ]; then
        echo "❌ $(basename "$tpl"): nothing filled in ${left}- ${out} not written" >&2
        return 1
    fi
    printf '%s\n' "$s" > "$out"
}

# render_node <record> <template> <output> NAME=value...
#
# Renders a node's unit as render does, and records what it was rendered from -
# the template, the output and every value - in <record>. A unit is host state
# that nothing else owns: a later fix to the template reaches new nodes only,
# and a node keeps the file it was born with (#87). tools/node-refresh.sh reads
# the record to render the same node from the current template, and says which
# nodes are behind.
render_node() {
    local record="$1"
    shift
    render "$@" || return 1
    mkdir -p "$(dirname "$record")"
    printf '%s\0' "$@" > "$record"
}

# The node's IPv6 sysctls (IPV6_SYSCTLS_PLACEHOLDER), only where the host has IPv6.
# A kernel booted with ipv6.disable=1 has no /proc/sys/net/ipv6, and crun will not
# start a container asked to set a key that does not exist. kinc clusters are
# IPv4, so there nothing is lost by not asking.
node_ipv6_sysctls() {
    [ -d "${KINC_PROC_NET:-/proc/sys/net}/ipv6" ] || return 0
    echo "--sysctl net.ipv6.conf.all.disable_ipv6=0 --sysctl net.ipv6.conf.all.keep_addr_on_down=1"
}

# The node's registries.conf(5) drop-in (REGISTRIES_CONF_VOLUME_PLACEHOLDER), from
# KINC_REGISTRIES_CONF: a mount line, or nothing when it is unset. Refused, not
# rendered, when the file is missing or not absolute - podman would create an
# empty directory in its place and CRI-O would read no mirrors without a word.
registries_conf_volume() {
    local f="${KINC_REGISTRIES_CONF:-}"
    [ -n "$f" ] || return 0
    if [[ "$f" != /* ]] || [ ! -f "$f" ]; then
        echo "❌ KINC_REGISTRIES_CONF: '$f' is not an absolute path to a file" >&2
        return 1
    fi
    echo "Volume=${f}:/etc/containers/registries.conf.d/50-kinc.conf:ro,Z"
}
