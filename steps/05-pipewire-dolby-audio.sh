#!/usr/bin/env bash
# Step 05: Generate ThinkPad T15 Warm Dolby IRS and deploy native PipeWire speaker-only filter-chain.
#
# What this does:
#   - Verifies required Fedora packages (pipewire, wireplumber, pipewire-module-filter-chain-lv2,
#     lsp-plugins-lv2, lv2-calf-plugins) are installed.
#   - Copies DolbyMusicBalanced.irs to ~/.local/share/pipewire/irs/ and runs audio/generate-t15-irs.py
#     (pure Python 3 stdlib) to synthesize DolbyMusicBalanced_T15.irs (48 kHz, 24-bit stereo, 2048
#     frames, 80 Hz 3rd-order Butterworth HPF, 480 Hz -5.0 dB low-shelf, 8400 Hz -1.4 dB treble
#     tame, L-channel 9190 Hz symmetry trim, 65536-pt FFT normalized strictly <= -0.50 dBFS).
#   - Installs ~/.config/pipewire/pipewire.conf.d/99-thinkpad-t15-dolby-warmbass.conf as a
#     WirePlumber Smart Filter targeting ONLY the Intel SOF built-in speaker sink
#     (alsa_output.pci-0000_00_1f.3-platform-skl_hda_dsp_generic.HiFi__Speaker__sink).
#     Headphones, Bluetooth, USB DACs, and HDMI bypass automatically.
#   - Restarts pipewire and wireplumber and verifies the filter-chain node is active.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "==> [5/7] Configuring native PipeWire Dolby WarmBass filter-chain (ThinkPad T15 Gen 1 speakers only)..."
for pkg in pipewire wireplumber pipewire-module-filter-chain-lv2 lsp-plugins-lv2 lv2-calf-plugins; do
    if ! rpm -q "$pkg" > /dev/null 2>&1; then
        echo "WARNING: Required package '$pkg' is missing; native PipeWire LV2 filter-chain will not load until installed." >&2
    fi
done

mkdir -p \
    "$HOME/.local/share/pipewire/irs" \
    "$HOME/.config/pipewire/pipewire.conf.d"

cp "$REPO_DIR/audio/irs/DolbyMusicBalanced.irs" "$HOME/.local/share/pipewire/irs/DolbyMusicBalanced.irs"
python3 "$REPO_DIR/audio/generate-t15-irs.py" \
    "$HOME/.local/share/pipewire/irs/DolbyMusicBalanced.irs" \
    "$HOME/.local/share/pipewire/irs/DolbyMusicBalanced_T15.irs"

sed "s|__HOME__|$HOME|g" \
    "$REPO_DIR/audio/pipewire/99-thinkpad-t15-dolby-warmbass.conf" \
    > "$HOME/.config/pipewire/pipewire.conf.d/99-thinkpad-t15-dolby-warmbass.conf"

systemctl --user restart pipewire wireplumber
sleep 2
if wpctl status | grep -q "effect_input.thinkpad_t15_dolby_warmbass"; then
    echo "==> Native PipeWire filter-chain 'ThinkPad T15 Dolby WarmBass' is active."
else
    echo "WARNING: PipeWire filter-chain node not visible yet; check 'journalctl --user -u pipewire -u wireplumber -n 30'." >&2
fi
