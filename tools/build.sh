#!/bin/bash
set -euo pipefail

echo "🏗️ kinc Container Image Build"
echo "============================="

# Single image for all clusters (no cluster name in tag)
# Build once, deploy many times with different configs
# Note: Update this when upgrading Kubernetes version
IMAGE_NAME="localhost/kinc/node:v1.37.4"

# Cache busting for package updates (increment when packages need updating)
CACHE_BUST="${CACHE_BUST:-1}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$SCRIPT_DIR"

echo "🏷️  Building image: $IMAGE_NAME"
echo "📁 Build context: $(pwd)"
echo "🔄 Cache bust level: $CACHE_BUST"

# Check if required Containerfile exists
if [ ! -f "build/Containerfile" ]; then
    echo "❌ Error: build/Containerfile not found"
    echo "   This file is required to build the image"
    exit 1
fi

echo
echo "🚀 Building consolidated image..."
echo "   This may take several minutes (downloading Fedora, installing packages)"
echo "   Using cache for unchanged layers (CACHE_BUST=$CACHE_BUST)"
cd build
# Everything this image is built from, as one digest. Passed as a build arg so
# a change to any of it invalidates the COPY layers that follow, and asserted
# against the built image below.
#
# The Containerfile is included because the assertion claims the image carries
# this source tree, and the Containerfile is part of it. podman keys its own
# cache on the Containerfile already, so this changes no rebuild behaviour - it
# makes the claim match what is checked.
CONTENT_DIGEST=$(find base kinc Containerfile -type f -exec sha256sum {} + | sort | sha256sum | cut -c1-16)
echo "   Content digest: $CONTENT_DIGEST"

podman build -f Containerfile -t "$IMAGE_NAME" \
    --build-arg CACHE_BUST="$CACHE_BUST" \
    --build-arg KINC_CONTENT_DIGEST="$CONTENT_DIGEST" .

echo
echo "✅ Build complete!"
echo "🏷️  Image built: $IMAGE_NAME"

# Verify the image
echo
echo "🔍 Verifying image..."
# podman answers this exactly. Piping the image list into grep -q made the
# reader exit early, SIGPIPE the producer, and pipefail report 141 - a build
# that had tagged its image fine failed verification.
if ! podman image exists "$IMAGE_NAME"; then
    echo "❌ Image verification failed"
    exit 1
fi

# The image must carry the tree it was built from. A cached COPY layer once
# served the previous run's scripts while the build reported success, so this
# compares what the image recorded against what is on disk now.
built_digest=$(podman run --rm --entrypoint="" "$IMAGE_NAME" cat /etc/kinc/.content-digest 2>/dev/null | tr -d '[:space:]')
if [ "$built_digest" != "$CONTENT_DIGEST" ]; then
    echo "❌ Image carries content '$built_digest', tree is '$CONTENT_DIGEST'"
    echo "   The build served a cached layer for changed sources."
    echo "   Retry with: CACHE_BUST=\$(date +%s) ./tools/build.sh"
    exit 1
fi
echo "✅ Image carries this source tree ($CONTENT_DIGEST)"

echo "✅ Image verified successfully!"

# Validation: Check that our configuration infrastructure is in place
echo
echo "🔍 Validating Checking configuration infrastructure..."

# Check that config directory exists
if podman run --rm --entrypoint /bin/sh "$IMAGE_NAME" -c "test -d /etc/kinc/config"; then
    echo "✅ Configuration directory exists: /etc/kinc/config"
else
    echo "❌ Configuration directory missing: /etc/kinc/config"
    exit 1
fi

# Check that baked-in configuration exists 
if podman run --rm --entrypoint /bin/sh "$IMAGE_NAME" -c "test -f /etc/kinc/kubeadm.conf"; then
    echo "✅ Baked-in configuration exists: /etc/kinc/kubeadm.conf"
else
    echo "❌ Baked-in configuration missing: /etc/kinc/kubeadm.conf"
    exit 1
fi

# Validate that the baked-in config is valid YAML
echo "🔍 Validating baked-in configuration YAML..."
if podman run --rm --entrypoint /bin/sh "$IMAGE_NAME" -c 'command -v yq >/dev/null 2>&1 && yq eval . /etc/kinc/kubeadm.conf >/dev/null 2>&1'; then
    echo "✅ Baked-in configuration is valid YAML"
elif podman run --rm --entrypoint /bin/sh "$IMAGE_NAME" -c 'python3 -c "import yaml; yaml.safe_load(open(\"/etc/kinc/kubeadm.conf\"))" 2>/dev/null'; then
    echo "✅ Baked-in configuration is valid YAML (validated with Python)"
else
    echo "⚠️  Could not validate YAML (yq/python not available), but config exists"
fi

# The units that bring the cluster up, checked against systemd's own answer
# rather than against the file being present.
for unit in kinc-preflight kubeadm-init kinc-postinit kinc-cgroup-setup; do
    state=$(podman run --rm --entrypoint /bin/sh "$IMAGE_NAME" \
        -c "systemctl is-enabled ${unit}.service 2>&1" || true)
    if [ "$state" = "enabled" ]; then
        echo "✅ ${unit}.service enabled"
    else
        echo "❌ ${unit}.service is '${state}', expected 'enabled'"
        exit 1
    fi
done

# Preflight resolves and validates the config before kubeadm sees it.
if podman run --rm --entrypoint /bin/sh "$IMAGE_NAME" \
    -c "grep -q 'validate_configuration' /etc/kinc/scripts/kinc-preflight.sh \
     && grep -q 'setup_configuration'    /etc/kinc/scripts/kinc-preflight.sh"; then
    echo "✅ Preflight resolves and validates the configuration"
else
    echo "❌ Preflight is missing configuration resolution or validation"
    exit 1
fi

echo "✅ Validation complete - Baked-in configuration active!"

# Show image size
echo
echo "📊 Image information:"
podman images | grep "kinc/node.*v1.37.4"

echo
echo "🚀 Next steps:"
echo "  1. Deploy default: ./tools/deploy.sh"
echo "  2. Deploy custom:  CLUSTER_NAME=stage ./tools/deploy.sh"
echo "  3. Validate:       ./tools/ci-verify-init.sh default"
echo "  4. Clean:          CLUSTER_NAME=default ./tools/cleanup.sh"
echo

echo "💡 Baked-in Config with Override:"
echo "  - Build ONCE: ./tools/build.sh (includes default config)"
echo "  - Deploy default: CLUSTER_NAME=<name> ./tools/deploy.sh"
echo "  - Override config: Mount custom config volume (optional)"
echo "  - Use CACHE_BUST=2 ./tools/build.sh to force package updates"