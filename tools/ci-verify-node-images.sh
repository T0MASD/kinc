#!/usr/bin/env bash
# Asserts that every node of a kinc cluster runs the image it was deployed with.
#
# Usage: ci-verify-node-images.sh <cluster> <image> <expected-node-count>
#
# Compared by name, not by image ID. The case this exists for is a worker
# quadlet that kept the template's Image= line (#82): on a host that has
# built kinc, that name resolves to a local build, so the worker starts and
# joins on an image other than the one asked for, and nothing fails. Where the
# two names are tags of one image, only the name tells them apart - which is
# also how CI exercises it without pulling anything.
#
# The count matters as much as the names: a node that never started has no
# container, and a check over whatever containers exist would pass without it.
set -euo pipefail

CLUSTER="$1"
IMAGE="$2"
EXPECTED="$3"

echo "=== Verifying every node of '${CLUSTER}' runs ${IMAGE} ==="

mapfile -t nodes < <(podman ps -a --filter "name=^kinc-${CLUSTER}-" --format '{{.Names}}' | sort)

fail=0
for n in "${nodes[@]}"; do
    got=$(podman inspect --format '{{.ImageName}}' "$n")
    if [ "$got" = "$IMAGE" ]; then
        echo "✅ ${n} runs ${got}"
    else
        echo "❌ ${n} runs ${got}, not ${IMAGE}"
        fail=1
    fi
done

if [ "${#nodes[@]}" -ne "$EXPECTED" ]; then
    echo "❌ found ${#nodes[@]} node container(s), expected ${EXPECTED}: ${nodes[*]:-none}"
    fail=1
fi

exit $fail
