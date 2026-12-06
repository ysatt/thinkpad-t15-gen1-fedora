#!/usr/bin/env bash
# Step 02: Add Flathub and install GNOME Extension Manager.
#
# What this does:
#   - Registers the Flathub remote if it is not already configured.
#   - Installs com.mattjakeman.ExtensionManager for managing GNOME Shell extensions cleanly.

set -euo pipefail

echo "==> [2/7] Installing Extension Manager from Flathub..."
flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
flatpak install -y flathub com.mattjakeman.ExtensionManager
