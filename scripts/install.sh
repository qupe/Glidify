#!/bin/bash
set -euo pipefail

# Non-interactive Glidify installer and CLI linker (no sudo required).
# Builds /Applications/Glidify.app via ./build-local.sh, installs ~/.local/bin/glidify,
# and runs `glidify doctor` to verify the setup.

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_BIN="/Applications/Glidify.app/Contents/MacOS/Glidify"
BIN_DIR="${HOME}/.local/bin"
WRAPPER="${BIN_DIR}/glidify"

ARCH="$(uname -m)"
if [[ "${ARCH}" != "arm64" ]]; then
    echo "error: Glidify requires Apple Silicon (arm64); detected ${ARCH}." >&2
    exit 1
fi

MACOS_VER="$(sw_vers -productVersion)"
MACOS_MAJOR="$(echo "${MACOS_VER}" | cut -d. -f1)"
MACOS_MINOR="$(echo "${MACOS_VER}" | cut -d. -f2)"
if [[ -z "${MACOS_MAJOR}" || "${MACOS_MAJOR}" -lt 15 || ( "${MACOS_MAJOR}" -eq 15 && "${MACOS_MINOR:-0}" -lt 4 ) ]]; then
    echo "error: Glidify requires macOS 15.4 (Sequoia) or newer; detected ${MACOS_VER}." >&2
    exit 1
fi

if ! command -v swiftc >/dev/null 2>&1; then
    echo "error: swiftc not found. Install Apple Command Line Tools with: xcode-select --install" >&2
    exit 1
fi

"${REPO_DIR}/build-local.sh" "$@"

mkdir -p "${BIN_DIR}"
cat > "${WRAPPER}" <<EOF
#!/bin/sh
exec "${APP_BIN}" --cli "\$@"
EOF
chmod +x "${WRAPPER}"

if [[ ":${PATH}:" != *":${BIN_DIR}:"* ]]; then
    echo "note: ${BIN_DIR} is not on your PATH. Add: export PATH=\"${BIN_DIR}:\$PATH\"" >&2
fi

if [[ -x "${APP_BIN}" ]]; then
    "${WRAPPER}" doctor
else
    echo "note: app built without installing to /Applications (passed --no-install?)." >&2
fi
