#!/usr/bin/env bash
# Step 01: Install Fedora packages for audio DSP, firmware, GNOME tools, fonts, and libinput-config build.
#
# What this does:
#   - Installs Intel SOF audio firmware and ALSA UCM2 profiles (alsa-sof-firmware, alsa-ucm, alsa-utils).
#   - Installs native PipeWire LV2 filter-chain support and DSP plugins:
#       pipewire, wireplumber, pipewire-utils, pipewire-module-filter-chain-lv2,
#       lsp-plugins-lv2, lv2-calf-plugins
#   - Installs GNOME configuration apps and Inter fonts (gnome-tweaks, gnome-extensions-app,
#     dconf-editor, rsms-inter-fonts, rsms-inter-vf-fonts).
#   - Installs build toolchain needed by Step 07 to compile libinput-config (gcc, meson, ninja-build,
#     libinput-devel, git).

set -euo pipefail

echo "==> [1/8] Installing audio firmware, PipeWire LV2 filter-chain plugins, and GNOME tools via dnf..."
sudo dnf install -y \
    alsa-sof-firmware \
    alsa-ucm \
    alsa-utils \
    pipewire \
    wireplumber \
    pipewire-utils \
    pipewire-module-filter-chain-lv2 \
    lsp-plugins-lv2 \
    lv2-calf-plugins \
    gnome-tweaks \
    gnome-extensions-app \
    dconf-editor \
    rsms-inter-fonts \
    rsms-inter-vf-fonts \
    gcc \
    meson \
    ninja-build \
    libinput-devel \
    git
