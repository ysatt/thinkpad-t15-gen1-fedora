#!/usr/bin/env bash
# Step 07: Configure Inter font rendering, GNOME desktop tweaks, and global touchpad scroll speed.
#
# What this does:
#   - Writes ~/.config/fontconfig/fonts.conf enabling RGB subpixel rendering with slight hinting
#     and preferring Inter for sans-serif (crisp on 1080p ThinkPad LCD panels).
#   - Sets GNOME interface/document fonts to Inter 11, touchpad speed to 0.0, and enables
#     sound over-amplification in GNOME Settings.
#   - Builds and installs libinput-config from GitLab and configures /etc/libinput.conf with
#     scroll-factor=0.4 so 2-finger scrolling feels smooth across GTK, Wayland, and browser apps
#     without altering libinput touchpad geometry.

set -euo pipefail

echo "==> [7/7] Configuring font rendering (Inter + subpixel), GNOME settings, and touchpad scroll speed..."
mkdir -p "$HOME/.config/fontconfig"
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

gsettings set org.gnome.desktop.interface font-name 'Inter 11'
gsettings set org.gnome.desktop.interface document-font-name 'Inter 11'
gsettings set org.gnome.desktop.interface font-rendering 'manual'
gsettings set org.gnome.desktop.interface font-antialiasing 'rgba'
gsettings set org.gnome.desktop.interface font-hinting 'slight'
gsettings set org.gnome.desktop.interface font-rgba-order 'rgb'
gsettings set org.gnome.desktop.peripherals.touchpad speed 0.0
gsettings set org.gnome.desktop.sound allow-volume-above-100-percent true

LIBINPUT_CFG_DIR="$(mktemp -d)"
git clone --depth 1 https://gitlab.com/warningnonpotablewater/libinput-config.git "$LIBINPUT_CFG_DIR"
meson setup "$LIBINPUT_CFG_DIR/build" "$LIBINPUT_CFG_DIR"
ninja -C "$LIBINPUT_CFG_DIR/build"
sudo ninja -C "$LIBINPUT_CFG_DIR/build" install
rm -rf "$LIBINPUT_CFG_DIR"

sudo tee /etc/libinput.conf > /dev/null <<'EOF'
override-compositor=enabled
scroll-factor=0.4
EOF
sudo restorecon -v /usr/local/lib64/libinput-config.so /etc/ld.so.preload /etc/libinput.conf 2>/dev/null || true
