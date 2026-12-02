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

# The second fault: requests that do not fit. Deliberately with no limits at
# all, so the limit check cannot fire and only the request path is under test.
echo "── requests above allocatable are refused ──"
mkdir -p "$WORK/req-over" "$WORK/req-tight"
cat > "$WORK/req-over/kube-apiserver.yaml" <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: kube-apiserver
spec:
  containers:
  - name: kube-apiserver
    resources:
      requests:
        memory: 2Gi
EOF
cat > "$WORK/req-over/etcd.yaml" <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: etcd
spec:
  containers:
  - name: etcd
    resources:
      requests:
        memory: 1Gi
EOF
if out=$(run req-over); then
    fail "req-over: accepted 3Gi of requests against 2Gi allocatable"
else
    ok "req-over: refused"
fi
printf '%s\n' "$out" | sed 's/^/     /'
printf '%s\n' "$out" | grep -q "too small to host a control plane" \
    || fail "req-over: refusal did not say the node is too small"
# The two faults must stay distinguishable: this one is not an OOM story, and
# saying "never honoured, only OOM-killed" here would send the reader to the
# wrong page.
if printf '%s\n' "$out" | grep -q "OOM-killed"; then
    fail "req-over: refusal borrowed the limit check's OOM wording"
fi

echo "── --warn reports the request fault without failing ──"
if out=$(run req-over --warn); then ok "req-over --warn: exit 0"; else fail "req-over --warn: exited non-zero"; fi
printf '%s\n' "$out" | grep -q "requests exceed allocatable - not failing" \
    || fail "req-over --warn: did not name the request fault"

# A control plane sized to be exactly a control plane sits just under
# allocatable. That is the common case on a small node and must not refuse.
echo "── requests just under allocatable are accepted ──"
cat > "$WORK/req-tight/kube-apiserver.yaml" <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: kube-apiserver
spec:
  containers:
  - name: kube-apiserver
    resources:
      requests:
        memory: 2000Mi
EOF
if out=$(run req-tight); then ok "req-tight: accepted 2000Mi against 2048Mi"; else fail "req-tight: refused a tight but valid fit"; fi

# The patches the image ships, read from the image. Two things are asserted:
# that kubeadm will recognise each filename as one of its targets, and that the
# defaults stay small enough to fit a node far smaller than any this is likely
# to run on. A default that cannot pass the check in the same image would be an
# image that refuses its own control plane.
echo "── the shipped control-plane patches ──"
PATCHDIR=/etc/kinc/patches
out=$(podman run --rm --entrypoint /bin/bash "$IMAGE" -c "ls -1 $PATCHDIR")
printf '%s\n' "$out" | sed 's/^/     /'
for want in etcd kube-apiserver kube-controller-manager kube-scheduler; do
    printf '%s\n' "$out" | grep -qx "${want}+strategic.yaml" \
        || fail "patches: ${want}+strategic.yaml is not shipped"
done
# kubeadm only knows these targets. Anything else in the directory is either
# ignored or an error depending on the version, and both are silent failures of
# intent, so the directory holds these four and nothing else.
while read -r f; do
    [[ -n "$f" ]] || continue
    case "$f" in
        etcd+strategic.yaml|kube-apiserver+strategic.yaml) ;;
        kube-controller-manager+strategic.yaml|kube-scheduler+strategic.yaml) ;;
        *) fail "patches: ${f} is not a kubeadm patch target" ;;
    esac
done <<< "$out"

# Read with the image's own yq, for the reason at the top of this file.
sum=$(podman run --rm --entrypoint /bin/bash "$IMAGE" -c \
    "yq eval '.spec.containers[0].resources.requests.memory' $PATCHDIR/*+strategic.yaml \
     | awk '/Mi\$/ { gsub(/Mi/, \"\"); t += \$1 } END { print t + 0 }'")
say "shipped requests total ${sum}Mi"
if [[ ! "$sum" =~ ^[0-9]+$ ]] || (( sum == 0 )); then
    fail "patches: could not read the shipped requests (got '${sum}')"
elif (( sum > 1024 )); then
    fail "patches: defaults total ${sum}Mi, too large to be floors"
fi

# No limits. The defaults are requests on purpose; a limit kinc guessed would
# be the exact fault this whole check exists to catch.
lim=$(podman run --rm --entrypoint /bin/bash "$IMAGE" -c \
    "yq eval '.spec.containers[0].resources | has(\"limits\")' $PATCHDIR/*+strategic.yaml | grep -c '^true$' || true")
if [[ "$lim" != "0" ]]; then
    fail "patches: ${lim} shipped default(s) set a memory limit"
else
    ok "patches: four targets, requests only, ${sum}Mi total"
fi

# And that kubeadm is actually pointed at them. Shipping the files without the
# stanza, or the stanza without the files, both look fine in a diff.
dir=$(podman run --rm --entrypoint /bin/bash "$IMAGE" -c \
    "yq eval 'select(.kind == \"InitConfiguration\") | .patches.directory' /etc/kinc/kubeadm.conf")
if [[ "$dir" == "$PATCHDIR" ]]; then
    ok "kubeadm.conf points init at ${dir}"
else
    fail "kubeadm.conf InitConfiguration patches.directory is '${dir}', want ${PATCHDIR}"
fi

# The end-to-end one: let kubeadm itself read the config, find the patches and
# render the manifests, then read what it produced.
#
# Everything above this asserts a piece - the files exist, the stanza names
# them, the numbers are small. None of that proves kubeadm agrees. It has its
# own idea of which filenames are targets it recognises (it silently IGNORES
# the ones it does not), and a strategic merge on `resources` could as easily
# have replaced the block as merged into it, which would drop the CPU requests
# kubeadm sets and nothing else here would notice.
echo "── kubeadm renders the manifests with the patches applied ──"
cat > "$WORK/render.sh" <<'INNER'
set -uo pipefail
sed -e 's/CONTAINER_IP_PLACEHOLDER/10.244.0.5/g' \
    -e 's/CONTROL_PLANE_NAME_PLACEHOLDER/cp1/g' \
    -e 's|CONTROL_PLANE_ENDPOINT_PLACEHOLDER|10.244.0.5:6443|g' \
    /etc/kinc/kubeadm.conf > /tmp/k.conf
kubeadm config validate --config /tmp/k.conf >/dev/null || { echo "VALIDATE_FAILED"; exit 1; }
mkdir -p /etc/kubernetes/manifests && rm -f /etc/kubernetes/manifests/*.yaml
# The [patches] lines are the only place kubeadm says what it did with the
# directory, including which files it ignored, so they are kept.
{ kubeadm init phase control-plane all --config /tmp/k.conf 2>&1
  kubeadm init phase etcd local --config /tmp/k.conf 2>&1
} | grep -E '^\[patches\]' | sort -u
for m in /etc/kubernetes/manifests/*.yaml; do
    printf '%s %s\n' "$(basename "$m" .yaml)" \
        "$(yq eval -o=json -I=0 '.spec.containers[0].resources' "$m")"
done
INNER
rendered=$(podman run --rm --entrypoint /bin/bash -v "$WORK/render.sh:/render.sh:ro,Z" "$IMAGE" /render.sh 2>&1)
printf '%s\n' "$rendered" | sed 's/^/     /'

if printf '%s\n' "$rendered" | grep -q VALIDATE_FAILED; then
    fail "kubeadm config validate rejected the shipped kubeadm.conf"
fi
check_rendered() { # <component> <memory> <cpu>
    local line
    line=$(printf '%s\n' "$rendered" | grep "^$1 ") || { fail "render: $1 produced no manifest"; return; }
    printf '%s\n' "$line" | grep -q "\"memory\":\"$2\"" \
        || fail "render: $1 did not take the patched memory request $2"
    # kubeadm's own CPU request must survive. A strategic merge that replaced
    # the resources block instead of merging into it would lose this, and the
    # memory assertion above would still pass.
    printf '%s\n' "$line" | grep -q "\"cpu\":\"$3\"" \
        || fail "render: $1 lost kubeadm's cpu request $3 - the patch replaced the block"
}
check_rendered kube-apiserver          512Mi 250m
check_rendered etcd                    128Mi 100m
check_rendered kube-controller-manager 128Mi 200m
check_rendered kube-scheduler          64Mi  100m
# kubeadm prints this for a file whose name is not one of its targets, and says
# nothing else about it. A patch that is silently ignored is indistinguishable
# from one that did nothing, so the directory must hold no such file.
if printf '%s\n' "$rendered" | grep -q 'Ignored the following files'; then
    fail "render: kubeadm ignored a file in the patches directory"
fi
ok "kubeadm applied all four patches and kept its own CPU requests"

exit "$status"
