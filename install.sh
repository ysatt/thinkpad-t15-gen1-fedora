#!/usr/bin/env bash
# Master post-install runner for Lenovo ThinkPad T15 Gen 1 (Fedora GNOME).
# Runs steps/01 through steps/08 in order. Each step script can also be executed standalone.
#
# Safety guards:
#   - Requires Fedora Linux (dnf-based).
#   - Checks DMI hardware model and prompts for confirmation if not a ThinkPad T15 Gen 1
#     (pass --force or set FORCE_INSTALL=1 to skip the prompt).

set -euo pipefail

FORCE_INSTALL="${FORCE_INSTALL:-0}"
for arg in "$@"; do
    case "$arg" in
        -f|--force) FORCE_INSTALL=1 ;;
        -h|--help)
            echo "Usage: $0 [--force]"
            echo "  --force, -f   Skip hardware model confirmation prompt on non-T15 Gen 1 systems."
            exit 0
            ;;
        *)
            echo "Unknown option: $arg (use --help for usage)" >&2
            exit 1
            ;;
    esac
done

if [[ $EUID -eq 0 ]]; then
    echo "Please run this script as your normal user (not with sudo); it will prompt for sudo when needed."
    exit 1
fi

# Verify Fedora Linux
if [[ ! -r /etc/os-release ]] || ! grep -qiE '^ID=fedora\b' /etc/os-release; then
    echo "ERROR: This setup script is intended for Fedora Linux (dnf)." >&2
    exit 1
fi

# Verify hardware model via DMI
DMI_VENDOR="$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || echo 'Unknown')"
DMI_VERSION="$(cat /sys/class/dmi/id/product_version 2>/dev/null || echo 'Unknown')"
DMI_NAME="$(cat /sys/class/dmi/id/product_name 2>/dev/null || echo 'Unknown')"

echo "==> Detected system: ${DMI_VENDOR} ${DMI_VERSION} (${DMI_NAME})"
if [[ "$DMI_VERSION" != *"ThinkPad T15 Gen 1"* ]]; then
    echo ""
    echo "WARNING: This repository is tuned specifically for Lenovo ThinkPad T15 Gen 1."
    echo "         Detected hardware: ${DMI_VENDOR} ${DMI_VERSION} (${DMI_NAME})"
    echo "         Hardware-specific steps (touchpad SMBus fix, SOF audio rebind, speaker DSP)"
    echo "         will auto-detect compatible devices and safely skip unsupported hardware,"
    echo "         but desktop/package/power tweaks will still be applied."
    echo ""
    if [[ "$FORCE_INSTALL" != "1" ]]; then
        if [[ ! -t 0 ]]; then
            echo "ERROR: Refusing to run non-interactively on non-T15 Gen 1 hardware. Re-run with --force to proceed." >&2
            exit 1
        fi
        read -r -p "Continue anyway? [y/N] " reply
        if [[ ! "$reply" =~ ^[Yy]$ ]]; then
            echo "Aborted."
            exit 0
        fi
    fi
fi

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "==> Requesting sudo privileges..."
sudo -v

for step in \
    "01-packages.sh" \
    "02-flatpak-extensions.sh" \
    "03-touchpad-fix.sh" \
    "04-sof-audio-rebind.sh" \
    "05-pipewire-dolby-audio.sh" \
    "06-gnome-swipe-extension.sh" \
    "07-fonts-desktop-scroll.sh" \
    "08-tuned-power.sh"
do
    echo ""
    bash "$REPO_DIR/steps/$step"
done

echo ""
echo "==> All done! Your ThinkPad T15 Gen 1 Fedora setup is complete."
