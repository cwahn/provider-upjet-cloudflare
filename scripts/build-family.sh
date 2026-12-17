#!/usr/bin/env bash
# build-family.sh — Build xpkg packages for provider family sub-providers.
#
# Usage:
#   ./scripts/build-family.sh <subpackage> <version> <output-dir> <crossplane-cli> <build-registry> <arch> <platform>
#   Set RUNTIME_IMAGE_TARBALL to embed the supplied image archive instead of using Docker's image cache.
#
# Each sub-provider gets:
#   1. Filtered CRDs (only its API group)
#   2. Rendered crossplane.yaml (with dependsOn for non-config/monolith)
#   3. xpkg built with embedded runtime image
#
# CRD naming convention:
#   <apigroup>.upjet-cloudflare.upbound.io_<kind>.yaml   (cluster-scoped)
#   <apigroup>.upjet-cloudflare.m.upbound.io_<kind>.yaml  (namespaced)
#
# The sub-provider name matches the API group prefix (e.g., "dns" matches dns.upjet-cloudflare.*)

set -euo pipefail

SUBPACKAGE="${1:?Usage: build-family.sh <subpackage> <version> <output-dir> <crossplane-cli> <build-registry> <arch> <platform>}"
VERSION="${2:?}"
OUTPUT_DIR="${3:?}"
CROSSPLANE_CLI="${4:?}"
BUILD_REGISTRY="${5:?}"
ARCH="${6:?}"
PLATFORM="${7:?}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PACKAGE_DIR="${ROOT_DIR}/package"
CRD_DIR="${PACKAGE_DIR}/crds"

# Map subpackage name to xpkg repo name
map_repo_name() {
    case "$1" in
    config) echo "provider-family-cloudflare" ;;
    monolith) echo "provider-cloudflare" ;;
    *) echo "provider-cloudflare-$1" ;;
    esac
}

REPO_NAME=$(map_repo_name "${SUBPACKAGE}")
FAMILY_REPOSITORY="${FAMILY_REPOSITORY:-xpkg.upbound.io/wildbitca/provider-family-cloudflare}"
FAMILY_MIN_VERSION="${FAMILY_MIN_VERSION:-${VERSION}}"
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

mkdir -p "${WORK_DIR}/crds"

# Filter CRDs for this subpackage
if [ "${SUBPACKAGE}" = "monolith" ]; then
    # Monolith gets all CRDs
    cp "${CRD_DIR}"/*.yaml "${WORK_DIR}/crds/"
elif [ "${SUBPACKAGE}" = "arsvivendi" ]; then
    # arsvivendi runs the config package and ARSVIVENDI_GROUPS in one process
    # (see internal/controller/*/arsvivendi_setup.go), so it ships their CRDs.
    ARSVIVENDI_GROUPS="api d1 dns r2 zero"
    cp "${CRD_DIR}"/upjet-cloudflare.*.yaml "${WORK_DIR}/crds/"
    for group in ${ARSVIVENDI_GROUPS}; do
        cp "${CRD_DIR}/${group}".upjet-cloudflare.*.yaml "${WORK_DIR}/crds/"
    done
elif [ "${SUBPACKAGE}" = "config" ]; then
    # Config/family provider gets ProviderConfig + StoreConfig CRDs
    # These are in the upjet-cloudflare.upbound.io and upjet-cloudflare.m.upbound.io groups directly
    for f in "${CRD_DIR}"/*.yaml; do
        basename=$(basename "$f")
        if echo "${basename}" | grep -qE '^upjet-cloudflare\.(m\.)?upbound\.io_'; then
            cp "$f" "${WORK_DIR}/crds/"
        fi
    done
else
    # Sub-provider gets only its API group CRDs
    # Match: <subpackage>.upjet-cloudflare.upbound.io_* and <subpackage>.upjet-cloudflare.m.upbound.io_*
    for f in "${CRD_DIR}/${SUBPACKAGE}.upjet-cloudflare."*.yaml; do
        [ -f "$f" ] && cp "$f" "${WORK_DIR}/crds/"
    done
fi

# Count CRDs
CRD_COUNT=$(find "${WORK_DIR}/crds" -maxdepth 1 -type f -name '*.yaml' | wc -l | tr -d ' ')
echo "  ${SUBPACKAGE}: ${CRD_COUNT} CRDs"

if [ "${CRD_COUNT}" -eq 0 ] && [ "${SUBPACKAGE}" != "config" ]; then
    echo "WARNING: No CRDs found for subpackage '${SUBPACKAGE}'" >&2
fi

# Render crossplane.yaml
cat >"${WORK_DIR}/crossplane.yaml" <<YAML
apiVersion: meta.pkg.crossplane.io/v1
kind: Provider
metadata:
  name: ${REPO_NAME}
  annotations:
    meta.crossplane.io/maintainer: "Wildbit"
    meta.crossplane.io/source: "https://github.com/wildbitca/provider-upjet-cloudflare"
    meta.crossplane.io/license: "Apache-2.0"
YAML

case "${FAMILY_REPOSITORY}:${SUBPACKAGE}" in
    ghcr.io/cwahn/provider-family-cloudflare:config)
        printf '    meta.crossplane.io/description: "%s"\n' \
            "Upjet-based Crossplane provider family for the Cloudflare API. Shared ProviderConfig for all Cloudflare sub-providers." >>"${WORK_DIR}/crossplane.yaml"
        ;;
    ghcr.io/cwahn/provider-family-cloudflare:arsvivendi)
        printf '    meta.crossplane.io/description: "%s"\n' \
            "Crossplane provider for the Cloudflare ProviderConfig, api, d1, dns, r2 and zero resources in one process. Part of provider-family-cloudflare." >>"${WORK_DIR}/crossplane.yaml"
        ;;
    ghcr.io/cwahn/provider-family-cloudflare:*)
        printf '    meta.crossplane.io/description: "%s"\n' \
            "Crossplane provider for Cloudflare ${SUBPACKAGE} resources. Part of provider-family-cloudflare." >>"${WORK_DIR}/crossplane.yaml"
        ;;
esac

# Add family label to all family members (config + sub-providers, not monolith)
# Crossplane RBAC manager uses this label to share RBAC across family members.
# Without it on the config provider, sub-providers can't access ProviderConfig CRDs.
if [ "${SUBPACKAGE}" != "monolith" ]; then
    cat >>"${WORK_DIR}/crossplane.yaml" <<YAML
  labels:
    pkg.crossplane.io/provider-family: provider-family-cloudflare
YAML
fi

# Add dependsOn for sub-providers (not config, arsvivendi, which carries the
# config package, or monolith)
if [ "${SUBPACKAGE}" != "config" ] && [ "${SUBPACKAGE}" != "arsvivendi" ] && [ "${SUBPACKAGE}" != "monolith" ]; then
    cat >>"${WORK_DIR}/crossplane.yaml" <<YAML
spec:
  dependsOn:
    - provider: ${FAMILY_REPOSITORY}
      version: ">= ${FAMILY_MIN_VERSION}"
  capabilities:
    - SafeStart
YAML
else
    cat >>"${WORK_DIR}/crossplane.yaml" <<YAML
spec:
  capabilities:
    - SafeStart
YAML
fi

# Build xpkg
IMAGE_NAME="${BUILD_REGISTRY}/${REPO_NAME}-${ARCH}"
if [[ -n "${RUNTIME_IMAGE_TARBALL:-}" ]]; then
    RUNTIME_ARGS=(--embed-runtime-image-tarball "${RUNTIME_IMAGE_TARBALL}")
else
    RUNTIME_ARGS=(--embed-runtime-image "${IMAGE_NAME}")
fi
mkdir -p "${OUTPUT_DIR}/${PLATFORM}"

"${CROSSPLANE_CLI}" xpkg build \
    "${RUNTIME_ARGS[@]}" \
    --package-root "${WORK_DIR}" \
    --package-file "${OUTPUT_DIR}/${PLATFORM}/${REPO_NAME}-${VERSION}.xpkg"

echo "  Built: ${OUTPUT_DIR}/${PLATFORM}/${REPO_NAME}-${VERSION}.xpkg"
