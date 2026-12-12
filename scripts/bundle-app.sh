#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_CONFIG="release"
APP_VERSION="${APP_VERSION:-1.7.0}"
APP_BUILD="${APP_BUILD:-1}"
CERT_NAME="${SIGN_IDENTITY:-MeetingCopilot Dev}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --debug)
            BUILD_CONFIG="debug"
            shift
            ;;
        --release)
            BUILD_CONFIG="release"
            shift
            ;;
        --version)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "❌ --version requires a non-empty value" >&2
                exit 2
            fi
            APP_VERSION="$2"
            shift 2
            ;;
        --build)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "❌ --build requires a non-empty value" >&2
                exit 2
            fi
            APP_BUILD="$2"
            shift 2
            ;;
        *)
            echo "Unknown option: $1" >&2
            echo "Usage: $0 [--debug|--release] [--version X.Y.Z] [--build N]" >&2
            exit 2
            ;;
    esac
done

echo "🔨 Building MeetingCopilotApp & meeting-copilot-mcp (${BUILD_CONFIG})..."
cd "${ROOT_DIR}"
swift build -c "${BUILD_CONFIG}" --product MeetingCopilotApp
swift build -c "${BUILD_CONFIG}" --product meeting-copilot-mcp

BIN_DIR="$(swift build -c "${BUILD_CONFIG}" --show-bin-path)"
APP_BIN="${BIN_DIR}/MeetingCopilotApp"
MCP_BIN="${BIN_DIR}/meeting-copilot-mcp"

if [[ ! -x "${APP_BIN}" || ! -x "${MCP_BIN}" ]]; then
    echo "❌ Built binaries not found in ${BIN_DIR}" >&2
    exit 1
fi

APP_BUNDLE="${ROOT_DIR}/dist/MeetingCopilot.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RES_DIR="${CONTENTS_DIR}/Resources"
RES_BIN_DIR="${RES_DIR}/bin"
ICON_PATH="${ROOT_DIR}/Resources/AppIcon.icns"

if [[ ! -f "${ICON_PATH}" ]]; then
    echo "🎨 Generating AppIcon.icns..."
    swift "${ROOT_DIR}/scripts/generate-app-icon.swift"
fi

echo "📦 Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RES_BIN_DIR}"

cp "${APP_BIN}" "${MACOS_DIR}/MeetingCopilotApp"
cp "${MCP_BIN}" "${RES_BIN_DIR}/meeting-copilot-mcp"
cp "${ICON_PATH}" "${RES_DIR}/AppIcon.icns"
chmod +x "${MACOS_DIR}/MeetingCopilotApp" "${RES_BIN_DIR}/meeting-copilot-mcp"

cp "${ROOT_DIR}/Resources/Info.plist.template" "${CONTENTS_DIR}/Info.plist"
plutil -replace CFBundleShortVersionString -string "${APP_VERSION}" "${CONTENTS_DIR}/Info.plist"
plutil -replace CFBundleVersion -string "${APP_BUILD}" "${CONTENTS_DIR}/Info.plist"
plutil -lint "${CONTENTS_DIR}/Info.plist" >/dev/null

printf 'APPL????' > "${CONTENTS_DIR}/PkgInfo"

SIGN_MODE="ad-hoc"
if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"${CERT_NAME}\""; then
    SIGN_MODE="${CERT_NAME}"
    echo "✍️  Signing bundle inside-out with stable identity \"${CERT_NAME}\"..."
    codesign --force --sign "${CERT_NAME}" "${RES_BIN_DIR}/meeting-copilot-mcp"
    codesign --force --sign "${CERT_NAME}" "${APP_BUNDLE}"
else
    echo "ℹ️  Identity \"${CERT_NAME}\" not found; falling back to ad-hoc signing (-)."
    echo "   Tip: Run ./scripts/setup-signing.sh once to prevent macOS TCC permission resets across rebuilds."
    codesign --force --sign - "${RES_BIN_DIR}/meeting-copilot-mcp"
    codesign --force --sign - "${APP_BUNDLE}"
fi

echo "🔍 Verifying bundle code signature..."
codesign --verify --strict --verbose=2 "${RES_BIN_DIR}/meeting-copilot-mcp"
codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"

echo ""
echo "✅ Bundled successfully:"
echo "   App: ${APP_BUNDLE}"
echo "   MCP: ${RES_BIN_DIR}/meeting-copilot-mcp"
echo "   Sign: ${SIGN_MODE}"
