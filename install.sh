#!/usr/bin/env bash
# Master post-install runner for Lenovo ThinkPad T15 Gen 1 (Fedora GNOME).
# Runs steps/01 through steps/08 in order. Each step script can also be executed standalone.

set -euo pipefail

if [[ $EUID -eq 0 ]]; then
    echo "Please run this script as your normal user (not with sudo); it will prompt for sudo when needed."
    exit 1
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
