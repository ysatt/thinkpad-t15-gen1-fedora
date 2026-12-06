#!/usr/bin/env bash
# Step 07: Configure Inter font rendering, GNOME desktop tweaks, and global touchpad scroll speed.
#
# What this does:
#   - Writes ~/.config/fontconfig/fonts.conf enabling RGB subpixel rendering with slight hinting
#     and preferring Inter for sans-serif (crisp on 1080p ThinkPad LCD panels).
#   - Sets GNOME interface/document fonts to Inter 11, touchpad speed to 0.0, and enables
#     sound over-amplification in GNOME Settings (skipped cleanly on non-GNOME desktops).
#   - Builds and installs libinput-config from GitLab (skipped if already installed unless
#     FORCE_REBUILD=1) and configures /etc/libinput.conf with scroll-factor=0.4 so 2-finger
#     scrolling feels smooth across GTK, Wayland, and browser apps without altering touchpad geometry.

set -euo pipefail

echo "==> [7/8] Configuring font rendering (Inter + subpixel), GNOME settings, and touchpad scroll speed..."
mkdir -p "$HOME/.config/fontconfig"
if [[ -f "$HOME/.config/fontconfig/fonts.conf" ]] && ! grep -q 'Crisp subpixel rendering with slight hinting' "$HOME/.config/fontconfig/fonts.conf"; then
    cp -a "$HOME/.config/fontconfig/fonts.conf" "$HOME/.config/fontconfig/fonts.conf.bak"
    echo "    Backed up existing ~/.config/fontconfig/fonts.conf to fonts.conf.bak"
fi
cat > "$HOME/.config/fontconfig/fonts.conf" <<'EOF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  <!-- Crisp subpixel rendering with slight hinting (ideal for 1080p LCD) -->
  <match target="font">
    <edit name="antialias" mode="assign"><bool>true</bool></edit>
    <edit name="hinting" mode="assign"><bool>true</bool></edit>
    <edit name="hintstyle" mode="assign"><const>hintslight</const></edit>
    <edit name="rgba" mode="assign"><const>rgb</const></edit>
    <edit name="lcdfilter" mode="assign"><const>lcddefault</const></edit>
    <edit name="embeddedbitmap" mode="assign"><bool>false</bool></edit>
  </match>

  <!-- Prefer Inter for generic sans-serif -->
  <alias>
    <family>sans-serif</family>
    <prefer>
      <family>Inter</family>
      <family>Noto Sans</family>
    </prefer>
  </alias>
</fontconfig>
EOF
fc-cache -f

if command -v gsettings >/dev/null 2>&1 && gsettings list-schemas 2>/dev/null | grep -qx 'org.gnome.desktop.interface'; then
    gsettings set org.gnome.desktop.interface font-name 'Inter 11'
    gsettings set org.gnome.desktop.interface document-font-name 'Inter 11'
    gsettings set org.gnome.desktop.interface font-rendering 'manual'
    gsettings set org.gnome.desktop.interface font-antialiasing 'rgba'
    gsettings set org.gnome.desktop.interface font-hinting 'slight'
    gsettings set org.gnome.desktop.interface font-rgba-order 'rgb'
    gsettings set org.gnome.desktop.peripherals.touchpad speed 0.0
    gsettings set org.gnome.desktop.sound allow-volume-above-100-percent true
else
    echo "    GNOME desktop schemas not detected; skipping gsettings tweaks."
fi

if [[ "${FORCE_REBUILD:-0}" == "1" ]] || [[ ! -f /usr/local/lib64/libinput-config.so && ! -f /usr/local/lib/libinput-config.so ]]; then
    for tool in git meson ninja; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            echo "WARNING: '$tool' is not installed; skipping libinput-config build." >&2
            exit 0
        fi
    done

    LIBINPUT_CFG_DIR="$(mktemp -d)"
    trap 'rm -rf "$LIBINPUT_CFG_DIR"' EXIT

    git clone --depth 1 https://gitlab.com/warningnonpotablewater/libinput-config.git "$LIBINPUT_CFG_DIR"
    meson setup "$LIBINPUT_CFG_DIR/build" "$LIBINPUT_CFG_DIR"
    ninja -C "$LIBINPUT_CFG_DIR/build"
    sudo ninja -C "$LIBINPUT_CFG_DIR/build" install
else
    echo "    libinput-config is already installed (set FORCE_REBUILD=1 to rebuild)."
fi

if [[ -f /etc/libinput.conf ]] && ! grep -q '^scroll-factor=0\.4$' /etc/libinput.conf; then
    sudo cp -a /etc/libinput.conf /etc/libinput.conf.bak
fi
sudo tee /etc/libinput.conf > /dev/null <<'EOF'
override-compositor=enabled
scroll-factor=0.4
EOF
sudo restorecon -v /usr/local/lib64/libinput-config.so /usr/local/lib/libinput-config.so /etc/ld.so.preload /etc/libinput.conf 2>/dev/null || true
