#!/usr/bin/env bash
# Add-ons: what a cluster needs beyond what kinc installs, applied from the host
# once the cluster has converged, by deploy.sh and by apply-addons.sh.
#
#   KINC_ADDONS_DIR  an absolute path to a directory of add-ons
#   KINC_ADDONS      the names to apply, in order, space-separated
#
# Each name is a directory under KINC_ADDONS_DIR holding an executable apply.sh.
# It runs on the host, not in the node, because add-ons need what lives there:
# helm, chart repositories, the caller's credentials. It is given:
#
#   KUBECONFIG         a kubeconfig for this cluster that reaches it from the host
#   ADDON_DIR          its own directory, so it can find what sits beside it
#   KINC_CLUSTER_NAME  the cluster's name
#
# and every other variable of the caller's environment, which is how credentials
# reach it without kinc ever holding them. It must be idempotent: deploy.sh runs
# it on every deploy, a resume included, and apply-addons.sh runs it again
# whenever asked. Order is the caller's: an add-on whose CRDs another needs goes
# first. The first failure stops the run and fails the deploy, naming the add-on,
# because a cluster missing one of them is not the cluster that was asked for.
#
# Both variables or neither: a list with nowhere to find it, or a directory with
# nothing named from it, is refused rather than taken to mean "none".

# Refuse a bad configuration before anything is created. Prints why, returns 1.
validate_addons() {
    local names="${KINC_ADDONS:-}" dir="${KINC_ADDONS_DIR:-}" a
    [ -z "$names" ] && [ -z "$dir" ] && return 0
    if [ -z "$names" ] || [ -z "$dir" ]; then
        echo "❌ KINC_ADDONS and KINC_ADDONS_DIR are set together or not at all" >&2
        return 1
    fi
    if [[ "$dir" != /* ]] || [ ! -d "$dir" ]; then
        echo "❌ KINC_ADDONS_DIR: '$dir' is not an absolute path to a directory" >&2
        return 1
    fi
    for a in $names; do
        if [[ ! "$a" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
            echo "❌ KINC_ADDONS: '$a' is not an add-on name (a directory name, no slashes)" >&2
            return 1
        fi
        if [ ! -x "$dir/$a/apply.sh" ]; then
            echo "❌ KINC_ADDONS: $dir/$a/apply.sh does not exist or is not executable" >&2
            return 1
        fi
    done
}

# Write a kubeconfig that reaches the cluster from this host to FILE.
#   host_kubeconfig CLUSTER_NAME API_BIND PORT FILE
# The API is published on API_BIND (KINC_API_BIND, loopback by default), so that
# is the address to dial: loopback answers nothing when the API is bound to one
# particular address. A wildcard bind is reached on loopback.
host_kubeconfig() {
    local cluster="$1" bind="$2" port="$3" file="$4" addr
    case "$bind" in ""|0.0.0.0|"::"|"[::]") addr=127.0.0.1 ;; *) addr="$bind" ;; esac
    podman exec "kinc-${cluster}-control-plane" cat /etc/kubernetes/admin.conf > "$file" 2>/dev/null \
        && grep -q 'server: https://' "$file" || return 1
    sed -i "s|server: https://.*|server: https://${addr}:${port}|" "$file"
}

# Apply KINC_ADDONS in order against the cluster KUBECONFIG_FILE reaches.
#   apply_addons CLUSTER_NAME KUBECONFIG_FILE
apply_addons() {
    local cluster="$1" kc="$2" dir="${KINC_ADDONS_DIR:-}" a
    [ -n "${KINC_ADDONS:-}" ] || return 0
    validate_addons || return 1
    echo "🧩 Applying add-ons from ${dir}: ${KINC_ADDONS}"
    for a in $KINC_ADDONS; do
        echo "  ▶ ${a}"
        if ! KUBECONFIG="$kc" ADDON_DIR="$dir/$a" KINC_CLUSTER_NAME="$cluster" "$dir/$a/apply.sh"; then
            echo "❌ Add-on '${a}' failed (${dir}/${a}/apply.sh)" >&2
            return 1
        fi
    done
    echo "✅ Add-ons applied: ${KINC_ADDONS}"
}
