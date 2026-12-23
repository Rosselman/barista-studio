#!/usr/bin/env bash
set -euo pipefail

# Barista Studio Linux uninstaller
# Removes installed runtime artifacts while preserving shared_preferences.json
# unless --purge is passed.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"

APP_NAME="barista_studio"
APP_ID="com.baristastudio.barista_studio"
INSTALL_DIR="${XDG_DATA_HOME}/${APP_NAME}"
DATA_DIR="${XDG_DATA_HOME}/${APP_ID}"
BIN_LINK="${HOME}/.local/bin/barista_studio"
DESKTOP_DIR="${XDG_DATA_HOME}/applications"
DESKTOP_FILE="${DESKTOP_DIR}/barista_studio.desktop"
ICON_ROOT="${XDG_DATA_HOME}/icons/hicolor"
ICON_FILE="${ICON_ROOT}/512x512/apps/barista_studio.png"

PURGE=false

usage() {
    cat <<EOF
Usage: $(basename -- "${BASH_SOURCE[0]}") [OPTIONS]

Uninstall Barista Studio for the current user.
By default, saved preferences and cached data (shared_preferences.json) are
preserved.

Options:
  --purge     Also delete saved user data in ${INSTALL_DIR} and ${DATA_DIR}
  -h, --help  Show this help message and exit

Environment:
  XDG_DATA_HOME  Override data directory (default: \$HOME/.local/share)
EOF
}

die() {
    echo "Error: $*" >&2
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --purge)
            PURGE=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage >&2
            die "Unknown option: $1"
            ;;
    esac
done

echo "Uninstalling Barista Studio (invoked from ${SCRIPT_DIR})..."

# Remove installed runtime artifacts explicitly so shared_preferences.json is kept
rm -f \
    "${INSTALL_DIR}/barista_studio" \
    "${INSTALL_DIR}/uninstall.sh" \
    "${INSTALL_DIR}/barista_studio.png" \
    "${INSTALL_DIR}/barista_studio.desktop"
rm -rf "${INSTALL_DIR}/lib" "${INSTALL_DIR}/data"

# Clean any stray C++ source artifacts from older unhardened installs
for stray in \
    "CMakeLists.txt" \
    "runner" \
    "flutter" \
    "main.cc" \
    "my_application.cc" \
    "my_application.h" \
    "install.sh" \
    ".gitignore"; do
    rm -rf "${INSTALL_DIR}/${stray}"
done

if [[ "${PURGE}" == true ]]; then
    rm -rf "${INSTALL_DIR}" "${DATA_DIR}"
    echo "Removed saved user data (--purge)."
else
    # Only remove $INSTALL_DIR if it is now empty (preserves shared_preferences.json)
    rmdir "${INSTALL_DIR}" 2>/dev/null || true
    if [[ -f "${DATA_DIR}/shared_preferences.json" ]]; then
        echo "Preserved user data at ${DATA_DIR}/shared_preferences.json (pass --purge to remove)."
    elif [[ -f "${INSTALL_DIR}/shared_preferences.json" ]]; then
        echo "Preserved user data at ${INSTALL_DIR}/shared_preferences.json (pass --purge to remove)."
    fi
fi

rm -f "${BIN_LINK}" "${DESKTOP_FILE}" "${ICON_FILE}"

if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "${DESKTOP_DIR}" >/dev/null 2>&1 || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -f -t "${ICON_ROOT}" >/dev/null 2>&1 || true
fi

echo "Barista Studio uninstalled."
