#!/usr/bin/env bash
set -euo pipefail

# Barista Studio Linux installer
# Supports both:
#   - Mode A (Release Tarball): run next to barista_studio, data/, lib/
#   - Mode B (Source Checkout): run from linux/ inside the repository
#
# Runtime location:   ${XDG_DATA_HOME:-$HOME/.local/share}/barista_studio
# Launcher symlink:   $HOME/.local/bin/barista_studio
# Desktop entry:      ${XDG_DATA_HOME:-$HOME/.local/share}/applications/barista_studio.desktop
# Icon (512x512):     ${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor/512x512/apps/barista_studio.png
#
# User data note (from linux/CMakeLists.txt):
#   APPLICATION_ID = "com.baristastudio.barista_studio"
#   BINARY_NAME    = "barista_studio"
#   path_provider_linux / shared_preferences_linux store shared_preferences.json in
#   ${XDG_DATA_HOME:-$HOME/.local/share}/com.baristastudio.barista_studio/ by default,
#   and fall back to the legacy ${XDG_DATA_HOME:-$HOME/.local/share}/barista_studio/
#   directory if it already exists. This installer never wipes $INSTALL_DIR wholesale,
#   so shared_preferences.json is preserved in either location.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"

APP_NAME="barista_studio"
APP_ID="com.baristastudio.barista_studio"
INSTALL_DIR="${XDG_DATA_HOME}/${APP_NAME}"
DATA_DIR="${XDG_DATA_HOME}/${APP_ID}"
BIN_DIR="${HOME}/.local/bin"
DESKTOP_DIR="${XDG_DATA_HOME}/applications"
ICON_ROOT="${XDG_DATA_HOME}/icons/hicolor"
ICON_DIR="${ICON_ROOT}/512x512/apps"

FORCE_BUILD=false
NO_BUILD=false

usage() {
    cat <<EOF
Usage: $(basename -- "${BASH_SOURCE[0]}") [OPTIONS]

Install Barista Studio for the current user from either a packaged release
tarball or a source checkout.

Options:
  --build     Force a fresh 'flutter build linux --release' (source checkout only)
  --no-build  Do not run Flutter; fail if the release bundle is missing or stale
  -h, --help  Show this help message and exit

Environment:
  FLUTTER_BIN    Explicit path to the flutter executable (checked first)
  XDG_DATA_HOME  Override data directory (default: \$HOME/.local/share)
EOF
}

die() {
    echo "Error: $*" >&2
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --build)
            FORCE_BUILD=true
            shift
            ;;
        --no-build)
            NO_BUILD=true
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

if [[ "${FORCE_BUILD}" == true && "${NO_BUILD}" == true ]]; then
    die "Cannot combine --build and --no-build."
fi

# ---------------------------------------------------------------------------
# Dual-mode bundle detection
# ---------------------------------------------------------------------------
MODE=""
REPO_ROOT=""
BUNDLE_DIR=""

if [[ -f "${SCRIPT_DIR}/barista_studio" && -d "${SCRIPT_DIR}/data" && -d "${SCRIPT_DIR}/lib" ]]; then
    # Mode A — Release Tarball
    MODE="tarball"
    BUNDLE_DIR="${SCRIPT_DIR}"
    if [[ "${FORCE_BUILD}" == true ]]; then
        die "--build is only supported when running from a source checkout."
    fi
elif [[ -f "${SCRIPT_DIR}/CMakeLists.txt" && -f "${SCRIPT_DIR}/../pubspec.yaml" ]]; then
    # Mode B — Source Tree
    MODE="source"
    REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

    MACHINE_ARCH="$(uname -m)"
    case "${MACHINE_ARCH}" in
        x86_64)
            ARCH="x64"
            ;;
        aarch64|arm64)
            ARCH="arm64"
            ;;
        *)
            die "Unsupported architecture: ${MACHINE_ARCH} (expected x86_64, aarch64, or arm64)."
            ;;
    esac

    BUNDLE_DIR="${REPO_ROOT}/build/linux/${ARCH}/release/bundle"
    BUNDLE_BIN="${BUNDLE_DIR}/barista_studio"

    NEEDS_BUILD=false
    BUILD_REASON=""
    if [[ "${FORCE_BUILD}" == true ]]; then
        NEEDS_BUILD=true
        BUILD_REASON="--build requested"
    elif [[ ! -s "${BUNDLE_BIN}" || ! -f "${BUNDLE_BIN}" || ! -d "${BUNDLE_DIR}/data" || ! -d "${BUNDLE_DIR}/lib" ]]; then
        NEEDS_BUILD=true
        BUILD_REASON="release bundle missing at ${BUNDLE_DIR}"
    else
        CHECK_PATHS=()
        for p in \
            "${REPO_ROOT}/lib" \
            "${REPO_ROOT}/linux" \
            "${REPO_ROOT}/assets" \
            "${REPO_ROOT}/pubspec.yaml" \
            "${REPO_ROOT}/pubspec.lock"; do
            if [[ -e "${p}" ]]; then
                CHECK_PATHS+=("${p}")
            fi
        done

        if [[ ${#CHECK_PATHS[@]} -gt 0 ]]; then
            NEWER_FILE="$(find "${CHECK_PATHS[@]}" \
                -path "${REPO_ROOT}/linux/flutter/ephemeral" -prune \
                -o -type f -newer "${BUNDLE_BIN}" -print -quit)"
            if [[ -n "${NEWER_FILE}" ]]; then
                NEEDS_BUILD=true
                BUILD_REASON="source file is newer than bundle (${NEWER_FILE#"${REPO_ROOT}/"})"
            fi
        fi
    fi

    if [[ "${NEEDS_BUILD}" == true ]]; then
        if [[ "${NO_BUILD}" == true ]]; then
            die "Release bundle is unavailable or stale (${BUILD_REASON}), and --no-build was set. Run 'flutter build linux --release' or re-run without --no-build."
        fi

        FLUTTER=""
        if [[ -n "${FLUTTER_BIN:-}" ]]; then
            if [[ -x "${FLUTTER_BIN}" ]]; then
                FLUTTER="${FLUTTER_BIN}"
            else
                die "FLUTTER_BIN is set to '${FLUTTER_BIN}', which is not an executable file."
            fi
        elif command -v flutter >/dev/null 2>&1; then
            FLUTTER="$(command -v flutter)"
        elif [[ -x "${HOME}/development/flutter/bin/flutter" ]]; then
            FLUTTER="${HOME}/development/flutter/bin/flutter"
        else
            die "Could not locate 'flutter' (checked \$FLUTTER_BIN, PATH, and ${HOME}/development/flutter/bin/flutter). Install Flutter or set FLUTTER_BIN before running this script."
        fi

        echo "Building Barista Studio Linux release (${BUILD_REASON})..."
        echo "Using Flutter: ${FLUTTER}"
        (cd -- "${REPO_ROOT}" && "${FLUTTER}" build linux --release)
    fi
else
    die "Could not detect a release bundle or source checkout at '${SCRIPT_DIR}'. Expected either barista_studio + data/ + lib/ alongside install.sh, or linux/CMakeLists.txt + ../pubspec.yaml."
fi

# ---------------------------------------------------------------------------
# Pre-flight gate: verify bundle BEFORE touching any directory under $HOME/.local
# ---------------------------------------------------------------------------
if [[ ! -f "${BUNDLE_DIR}/barista_studio" || ! -s "${BUNDLE_DIR}/barista_studio" ]]; then
    die "Pre-flight check failed: missing or empty executable '${BUNDLE_DIR}/barista_studio'."
fi
if [[ ! -d "${BUNDLE_DIR}/data" ]]; then
    die "Pre-flight check failed: missing directory '${BUNDLE_DIR}/data'."
fi
if [[ ! -d "${BUNDLE_DIR}/lib" ]]; then
    die "Pre-flight check failed: missing directory '${BUNDLE_DIR}/lib'."
fi

# ---------------------------------------------------------------------------
# Explicit artifact staging (preserving shared_preferences.json)
# ---------------------------------------------------------------------------
echo "Installing Barista Studio (${MODE} mode) from ${BUNDLE_DIR}..."
mkdir -p "${INSTALL_DIR}" "${BIN_DIR}" "${DESKTOP_DIR}" "${ICON_DIR}"

# Remove any stray C++ source artifacts left by older unhardened installs.
# Explicitly enumerated so shared_preferences.json (if present) is untouched.
for stray in \
    "CMakeLists.txt" \
    "runner" \
    "flutter" \
    "main.cc" \
    "my_application.cc" \
    "my_application.h" \
    "install.sh" \
    ".gitignore" \
    "barista_studio.png" \
    "barista_studio.desktop"; do
    rm -rf "${INSTALL_DIR}/${stray}"
done

# Replace only runtime payload directories and binary.
rm -rf "${INSTALL_DIR}/lib" "${INSTALL_DIR}/data"
cp -f "${BUNDLE_DIR}/barista_studio" "${INSTALL_DIR}/barista_studio"
cp -a "${BUNDLE_DIR}/lib" "${INSTALL_DIR}/lib"
cp -a "${BUNDLE_DIR}/data" "${INSTALL_DIR}/data"
chmod 755 "${INSTALL_DIR}/barista_studio"

# Launcher symlink for PATH usage
ln -sfn "${INSTALL_DIR}/barista_studio" "${BIN_DIR}/barista_studio"

# Locate and install uninstall.sh
UNINSTALL_SRC=""
for candidate in \
    "${BUNDLE_DIR}/uninstall.sh" \
    "${REPO_ROOT:+${REPO_ROOT}/linux/uninstall.sh}"; do
    if [[ -n "${candidate}" && -f "${candidate}" ]]; then
        UNINSTALL_SRC="${candidate}"
        break
    fi
done
if [[ -n "${UNINSTALL_SRC}" ]]; then
    cp -f "${UNINSTALL_SRC}" "${INSTALL_DIR}/uninstall.sh"
    chmod 755 "${INSTALL_DIR}/uninstall.sh"
fi

# Locate and install app icon
ICON_SRC=""
for candidate in \
    "${BUNDLE_DIR}/data/barista_studio.png" \
    "${BUNDLE_DIR}/barista_studio.png" \
    "${REPO_ROOT:+${REPO_ROOT}/linux/barista_studio.png}" \
    "${REPO_ROOT:+${REPO_ROOT}/packaging/flatpak/com.baristastudio.barista_studio.png}" \
    "${REPO_ROOT:+${REPO_ROOT}/assets/icon/app_icon.png}"; do
    if [[ -n "${candidate}" && -f "${candidate}" ]]; then
        ICON_SRC="${candidate}"
        break
    fi
done
ICON_PATH="${ICON_DIR}/barista_studio.png"
if [[ -n "${ICON_SRC}" ]]; then
    cp -f "${ICON_SRC}" "${ICON_PATH}"
    chmod 644 "${ICON_PATH}"
fi

# Locate and install .desktop entry with resolved Exec/Icon paths
DESKTOP_SRC=""
for candidate in \
    "${BUNDLE_DIR}/barista_studio.desktop" \
    "${REPO_ROOT:+${REPO_ROOT}/linux/barista_studio.desktop}"; do
    if [[ -n "${candidate}" && -f "${candidate}" ]]; then
        DESKTOP_SRC="${candidate}"
        break
    fi
done
DESKTOP_FILE="${DESKTOP_DIR}/barista_studio.desktop"
if [[ -n "${DESKTOP_SRC}" ]]; then
    awk -v exec_line="Exec=${INSTALL_DIR}/barista_studio %u" \
        -v icon_line="Icon=${ICON_PATH}" '
        /^Exec=/ { print exec_line; seen_exec=1; next }
        /^Icon=/ { print icon_line; seen_icon=1; next }
        { print }
        END {
            if (!seen_exec) print exec_line
            if (!seen_icon) print icon_line
        }
    ' "${DESKTOP_SRC}" > "${DESKTOP_FILE}"
else
    cat <<EOF > "${DESKTOP_FILE}"
[Desktop Entry]
Version=1.0
Type=Application
Name=Barista Studio
GenericName=Recipe Maker & Studio
Comment=Flashing and managing custom recipes on the Nespresso Barista Recipe Maker W545
Exec=${INSTALL_DIR}/barista_studio %u
Icon=${ICON_PATH}
Terminal=false
Categories=Utility;HardwareSettings;
StartupWMClass=barista_studio
Keywords=nespresso;barista;coffee;recipe;ble;bluetooth;w545;
EOF
fi
chmod 644 "${DESKTOP_FILE}"

# Refresh desktop/icon caches when tools are available
if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "${DESKTOP_DIR}" >/dev/null 2>&1 || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -f -t "${ICON_ROOT}" >/dev/null 2>&1 || true
fi

echo "Barista Studio installed successfully!"
echo "  Binary:   ${INSTALL_DIR}/barista_studio"
echo "  Launcher: ${BIN_DIR}/barista_studio"
echo "  Desktop:  ${DESKTOP_FILE}"
if [[ -f "${DATA_DIR}/shared_preferences.json" ]]; then
    echo "  Data:     ${DATA_DIR}/shared_preferences.json (preserved)"
elif [[ -f "${INSTALL_DIR}/shared_preferences.json" ]]; then
    echo "  Data:     ${INSTALL_DIR}/shared_preferences.json (preserved)"
fi
