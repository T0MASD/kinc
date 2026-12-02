#!/usr/bin/env bash
#
# Assert that a static pod memory limit above allocatable is refused, and that
# one below it is not.
#
# Usage: ./tools/ci-verify-pod-resources.sh [image]
#
# This runs the check INSIDE the built image rather than on the runner, which
# is the only part that proves anything. The check reads manifests with yq, and
# yq is two different programs with two different filter languages depending on
# who packaged it - so a filter that works on a developer's machine is not
# evidence that it works on a node. Running it against the image's own yq is.
#
# It also needs no cluster, so it fails in seconds on a syntax or filter error
# instead of thirty minutes into a deploy.
set -euo pipefail

IMAGE="${1:-localhost/kinc/node:v1.37.3}"
CHECK=/etc/kinc/scripts/kinc-check-pod-resources.sh
status=0

say()  { printf '   %s\n' "$*"; }
fail() { printf '❌ %s\n' "$*"; status=1; }
ok()   { printf '✅ %s\n' "$*"; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# A control plane as kubeadm writes it, plus a limit a downstream patch added.
# 2Gi is the allocatable this is checked against below.
mkdir -p "$WORK/fits" "$WORK/exceeds" "$WORK/none"

cat > "$WORK/fits/kube-apiserver.yaml" <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: kube-apiserver
  namespace: kube-system
spec:
  containers:
  - name: kube-apiserver
    image: registry.k8s.io/kube-apiserver:v1.37.3
    resources:
      requests:
        cpu: 250m
        memory: 512Mi
      limits:
        memory: 1Gi
EOF

# No resources block at all - the shape kubeadm actually ships, and the one
# that must not be read as a limit of zero or as the string "null".
cat > "$WORK/fits/etcd.yaml" <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: etcd
  namespace: kube-system
spec:
  containers:
  - name: etcd
    image: registry.k8s.io/etcd:3.7.0-0
    resources:
      requests:
        cpu: 100m
EOF

cp "$WORK/fits/etcd.yaml" "$WORK/exceeds/etcd.yaml"

# Written out, not derived from the one above with sed. A fixture built by
# substituting text into YAML is a fixture that can drift into something else
# while still matching the pattern it was cut from - and the thing under test
# here is precisely how a manifest is READ, so the input should be stated, not
# computed. The only difference from fits/ is the limit.
cat > "$WORK/exceeds/kube-apiserver.yaml" <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: kube-apiserver
  namespace: kube-system
spec:
  containers:
  - name: kube-apiserver
    image: registry.k8s.io/kube-apiserver:v1.37.3
    resources:
      requests:
        cpu: 250m
        memory: 512Mi
      limits:
        memory: 3Gi
EOF

ALLOC=$(( 2 * 1024 * 1024 * 1024 ))

run() { # run <manifest-subdir> [extra args...]
    local dir="$1"; shift
    podman run --rm --entrypoint /bin/bash \
        -v "$WORK/$dir:/fixtures:ro,Z" "$IMAGE" \
        "$CHECK" --manifests /fixtures --allocatable-bytes "$ALLOC" "$@" 2>&1
}

echo "── a limit inside allocatable is accepted ──"
if out=$(run fits); then ok "fits: accepted"; else fail "fits: refused a 1Gi limit against 2Gi allocatable"; fi
printf '%s\n' "$out" | sed 's/^/     /'

echo "── a limit above allocatable is refused ──"
if out=$(run exceeds); then
    fail "exceeds: accepted a 3Gi limit against 2Gi allocatable"
else
    ok "exceeds: refused"
fi
printf '%s\n' "$out" | sed 's/^/     /'
printf '%s\n' "$out" | grep -q "exceeds allocatable" \
    || fail "exceeds: refusal did not name the limit against allocatable"

echo "── --warn reports the same fault without failing ──"
if out=$(run exceeds --warn); then ok "warn: exit 0"; else fail "warn: exited non-zero"; fi
printf '%s\n' "$out" | grep -q "not failing on this path" \
    || fail "warn: did not say it was not failing"

echo "── an empty manifest directory is not a fault ──"
if run none >/dev/null; then ok "empty: accepted"; else fail "empty: refused an empty directory"; fi

# The units matter: Kubernetes 1G is 10^9 and 1Gi is 2^30, and reading a
# manifest with systemd's all-binary units would under-read every limit by 7%
# - precisely the margin this check exists to find.
echo "── G and Gi are not the same quantity ──"
mkdir -p "$WORK/units"
cat > "$WORK/units/p.yaml" <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: units
spec:
  containers:
  - name: decimal
    resources: {limits: {memory: 2G}}
EOF
# 2G is 1907Mi, so it fits inside 2Gi (2048Mi) and does not fit inside 1900Mi.
if podman run --rm --entrypoint /bin/bash -v "$WORK/units:/fixtures:ro,Z" "$IMAGE" \
     "$CHECK" --manifests /fixtures --allocatable-bytes "$ALLOC" >/dev/null 2>&1; then
    ok "2G fits inside 2Gi allocatable"
else
    fail "2G was read as larger than 2Gi - decimal suffix treated as binary"
fi
if podman run --rm --entrypoint /bin/bash -v "$WORK/units:/fixtures:ro,Z" "$IMAGE" \
     "$CHECK" --manifests /fixtures --allocatable-bytes $(( 1900 * 1024 * 1024 )) >/dev/null 2>&1; then
    fail "2G was accepted against 1900Mi allocatable - suffix ignored entirely"
else
    ok "2G does not fit inside 1900Mi allocatable"
fi

exit "$status"
