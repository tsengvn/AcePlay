#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SKIP_VM_ASSETS=false

for arg in "$@"; do
    case "${arg}" in
        --skip-vm-assets)
            SKIP_VM_ASSETS=true
            ;;
        -h|--help)
            echo "Usage: $0 [--skip-vm-assets]"
            exit 0
            ;;
        *)
            echo "Unknown argument: ${arg}" >&2
            echo "Usage: $0 [--skip-vm-assets]" >&2
            exit 1
            ;;
    esac
done

CLEAN_VERSION=""
if [[ -n "${APP_VERSION:-}" ]]; then
    CLEAN_VERSION="${APP_VERSION#[vV]}"
    if [[ ! "${CLEAN_VERSION}" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]]; then
        echo "Error: Invalid APP_VERSION '${APP_VERSION}'. Expected numeric version like 1.2 or 1.2.3 (optional leading v)." >&2
        exit 1
    fi
fi

if [[ -n "${APP_BUILD:-}" ]]; then
    if [[ ! "${APP_BUILD}" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
        echo "Error: Invalid APP_BUILD '${APP_BUILD}'. Expected numeric build number like 42 or 1.2.3." >&2
        exit 1
    fi
fi

cd "${REPO_ROOT}"

echo "==> Building AcePlayApp (release, arm64)..."
swift build -c release --arch arm64 --disable-keychain

BIN_DIR="$(swift build -c release --arch arm64 --disable-keychain --show-bin-path)"
BIN_PATH="${BIN_DIR}/AcePlayApp"

if [[ ! -x "${BIN_PATH}" ]]; then
    echo "Error: Release binary not found at ${BIN_PATH}" >&2
    exit 1
fi

APP_BUNDLE="${REPO_ROOT}/build/AcePlay.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
VM_DEST_DIR="${RESOURCES_DIR}/VM"

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${VM_DEST_DIR}"

cp "${BIN_PATH}" "${MACOS_DIR}/AcePlayApp"
chmod +x "${MACOS_DIR}/AcePlayApp"
cp "${REPO_ROOT}/Packaging/Info.plist" "${CONTENTS_DIR}/Info.plist"
if [[ -n "${CLEAN_VERSION}" ]]; then
    echo "==> Setting CFBundleShortVersionString to ${CLEAN_VERSION}..."
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${CLEAN_VERSION}" "${APP_BUNDLE}/Contents/Info.plist"
fi
if [[ -n "${APP_BUILD:-}" ]]; then
    echo "==> Setting CFBundleVersion to ${APP_BUILD}..."
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${APP_BUILD}" "${APP_BUNDLE}/Contents/Info.plist"
fi
cp "${REPO_ROOT}/Packaging/AppIcon.icns" "${RESOURCES_DIR}/AppIcon.icns"

if [[ "${SKIP_VM_ASSETS}" == "false" ]]; then
    VM_SRC_DIR="${REPO_ROOT}/build/vm-assets"
    for asset in Image initramfs.cpio.gz manifest.json; do
        if [[ ! -f "${VM_SRC_DIR}/${asset}" ]]; then
            echo "Error: Missing VM asset ${VM_SRC_DIR}/${asset}. Run Scripts/build-vm-assets.sh or pass --skip-vm-assets." >&2
            exit 1
        fi
        cp "${VM_SRC_DIR}/${asset}" "${VM_DEST_DIR}/${asset}"
    done
else
    echo "==> Skipping VM assets (--skip-vm-assets)"
fi

echo "==> Signing ${APP_BUNDLE} (without --deep)..."
codesign --force --sign - --entitlements "${REPO_ROOT}/Packaging/entitlements.plist" "${APP_BUNDLE}"

echo "==> Verifying signature..."
codesign --verify --strict "${APP_BUNDLE}"

echo "==> Verifying embedded entitlements..."
codesign -d --entitlements - --xml "${APP_BUNDLE}"

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "${LSREGISTER}" ]]; then
    echo "==> Registering URL & document handlers via lsregister..."
    "${LSREGISTER}" -f "${APP_BUNDLE}"
fi

echo "==> Packaged successfully: ${APP_BUNDLE}"
