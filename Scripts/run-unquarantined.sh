#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

usage() {
    echo "Usage: $0 [--no-open|--verify-only] [--] [path/to/AcePlay.app]"
}

OPEN_APP=1
TARGET_PATH=""
HAS_TARGET_PATH=0
END_OF_OPTIONS=0

while [[ "$#" -gt 0 ]]; do
    arg="$1"
    shift
    if [[ "${END_OF_OPTIONS}" -eq 0 ]]; then
        case "${arg}" in
            --no-open|--verify-only)
                OPEN_APP=0
                continue
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            --)
                END_OF_OPTIONS=1
                continue
                ;;
            -*)
                echo "Error: Unknown option: ${arg}" >&2
                usage >&2
                exit 2
                ;;
        esac
    fi

    if [[ "${HAS_TARGET_PATH}" -eq 1 ]]; then
        echo "Error: Too many arguments: ${arg}" >&2
        usage >&2
        exit 2
    fi
    TARGET_PATH="${arg}"
    HAS_TARGET_PATH=1
done

if [[ "${HAS_TARGET_PATH}" -eq 1 ]]; then
    APP_PATH="${TARGET_PATH}"
else
    candidates=(
        "${SCRIPT_DIR}/AcePlay.app"
        "/Applications/AcePlay.app"
        "${HOME}/Applications/AcePlay.app"
        "./AcePlay.app"
    )
    if [[ -f "${REPO_ROOT}/Package.swift" ]]; then
        candidates+=("${REPO_ROOT}/build/AcePlay.app")
    fi

    APP_PATH=""
    for candidate in "${candidates[@]}"; do
        if [[ -d "${candidate}" && ! -L "${candidate}" ]]; then
            APP_PATH="${candidate}"
            break
        fi
    done

    if [[ -z "${APP_PATH}" ]]; then
        echo "Error: Could not find AcePlay.app." >&2
        echo "Searched:" >&2
        for candidate in "${candidates[@]}"; do
            echo "  - ${candidate}" >&2
        done
        exit 1
    fi
fi

while [[ "${APP_PATH}" == */ && "${APP_PATH}" != "/" ]]; do
    APP_PATH="${APP_PATH%/}"
done

if [[ -L "${APP_PATH}" ]]; then
    echo "Error: Refusing symlinked app bundle: ${APP_PATH}" >&2
    exit 1
fi

if [[ ! -d "${APP_PATH}" || "${APP_PATH}" != *.app ]]; then
    echo "Error: Not a valid .app bundle directory: ${APP_PATH}" >&2
    exit 1
fi

if [[ -L "${APP_PATH}/Contents" || -L "${APP_PATH}/Contents/Info.plist" || -L "${APP_PATH}/Contents/MacOS" || -L "${APP_PATH}/Contents/MacOS/AcePlayApp" ]]; then
    echo "Error: Refusing bundle with symlinked core paths: ${APP_PATH}" >&2
    exit 1
fi

INFO_PLIST="${APP_PATH}/Contents/Info.plist"
if [[ ! -f "${INFO_PLIST}" ]]; then
    echo "Error: Missing Info.plist at ${INFO_PLIST}" >&2
    exit 1
fi

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${INFO_PLIST}" 2>/dev/null || true)"
if [[ "${BUNDLE_ID}" != "com.aceplay.app" ]]; then
    echo "Error: Unexpected CFBundleIdentifier '${BUNDLE_ID}' (expected 'com.aceplay.app') in ${APP_PATH}" >&2
    exit 1
fi

if [[ ! -x "${APP_PATH}/Contents/MacOS/AcePlayApp" ]]; then
    echo "Error: Missing or non-executable binary at ${APP_PATH}/Contents/MacOS/AcePlayApp" >&2
    exit 1
fi

if [[ ! -f "${APP_PATH}/Contents/Resources/VM/Image" || ! -f "${APP_PATH}/Contents/Resources/VM/initramfs.cpio.gz" ]]; then
    echo "Warning: VM assets (VM/Image or VM/initramfs.cpio.gz) are missing from ${APP_PATH}/Contents/Resources; continuing." >&2
fi

if ! codesign --verify --strict "${APP_PATH}"; then
    echo "Error: Code signature verification failed for ${APP_PATH}" >&2
    exit 1
fi

ENTITLEMENTS_XML="$(codesign -d --entitlements - --xml "${APP_PATH}" 2>/dev/null || true)"
VIRT_ENTITLEMENT="$(printf '%s\n' "${ENTITLEMENTS_XML}" | plutil -extract 'com\.apple\.security\.virtualization' raw -o - - 2>/dev/null || true)"
if [[ "${VIRT_ENTITLEMENT}" != "true" ]]; then
    echo "Error: Missing required com.apple.security.virtualization entitlement on ${APP_PATH}" >&2
    exit 1
fi

print_permission_fallback() {
    echo "Error: Unable to remove quarantine attribute from ${APP_PATH}." >&2
    echo "Run manually with administrator privileges:" >&2
    echo "  sudo xattr -dr com.apple.quarantine -- \"${APP_PATH}\" && open -- \"${APP_PATH}\"" >&2
}

if [[ ! -w "${APP_PATH}" || ! -w "${APP_PATH}/Contents" || ! -w "${APP_PATH}/Contents/MacOS/AcePlayApp" ]]; then
    print_permission_fallback
    exit 1
fi

if ! xattr -dr com.apple.quarantine -- "${APP_PATH}"; then
    print_permission_fallback
    exit 1
fi

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ "${OPEN_APP}" -eq 1 ]]; then
    if [[ -x "${LSREGISTER}" ]]; then
        "${LSREGISTER}" -f "${APP_PATH}" >/dev/null 2>&1 || true
    fi
    open -- "${APP_PATH}"
fi
