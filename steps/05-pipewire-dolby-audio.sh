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
#   - Auto-detects the built-in speaker PipeWire sink node.name (override with SPEAKER_SINK_NODE)
#     instead of assuming PCI 0000:00:1f.3, then installs
#     ~/.config/pipewire/pipewire.conf.d/99-thinkpad-t15-dolby-warmbass.conf as a WirePlumber
#     Smart Filter targeting ONLY the built-in speaker sink.
#     Headphones, Bluetooth, USB DACs, and HDMI bypass automatically.
#   - Restarts pipewire and wireplumber and verifies the filter-chain node is active.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEFAULT_SINK="alsa_output.pci-0000_00_1f.3-platform-skl_hda_dsp_generic.HiFi__Speaker__sink"

echo "==> [5/8] Configuring native PipeWire Dolby WarmBass filter-chain (built-in speakers only)..."
for pkg in pipewire wireplumber pipewire-module-filter-chain-lv2 lsp-plugins-lv2 lv2-calf-plugins; do
    if ! rpm -q "$pkg" > /dev/null 2>&1; then
        echo "WARNING: Required package '$pkg' is missing; native PipeWire LV2 filter-chain will not load until installed." >&2
    fi
done

# Auto-detect built-in speaker sink node.name (allow manual override via SPEAKER_SINK_NODE)
TARGET_SINK="${SPEAKER_SINK_NODE:-}"
if [[ -z "$TARGET_SINK" ]] && command -v pw-dump >/dev/null 2>&1; then
    TARGET_SINK="$(python3 - <<'PYEOF'
import json, subprocess, sys
try:
    data = json.loads(subprocess.check_output(["pw-dump"], text=True, stderr=subprocess.DEVNULL))
except Exception:
    sys.exit(0)

sinks = []
for obj in data:
    if obj.get("type") != "PipeWire:Interface:Node":
        continue
    props = obj.get("info", {}).get("props", {})
    if props.get("media.class") != "Audio/Sink":
        continue
    name = props.get("node.name", "")
    if name.startswith("alsa_output.pci-"):
        sinks.append(name)

# Prefer UCM2 HiFi built-in Speaker sink, then fallback to PCI analog-stereo sink
for s in sinks:
    if "HiFi__Speaker__sink" in s:
        print(s)
        sys.exit(0)
for s in sinks:
    if "analog-stereo" in s:
        print(s)
        sys.exit(0)
PYEOF
)"
fi

if [[ -n "$TARGET_SINK" ]]; then
    echo "    Target speaker sink: ${TARGET_SINK}"
else
    TARGET_SINK="$DEFAULT_SINK"
    echo "WARNING: Could not auto-detect a built-in PCI speaker sink; using default target:" >&2
    echo "         ${TARGET_SINK}" >&2
    echo "         (Set SPEAKER_SINK_NODE=<node.name> and re-run if your hardware uses a different sink.)" >&2
fi

mkdir -p \
    "$HOME/.local/share/pipewire/irs" \
    "$HOME/.config/pipewire/pipewire.conf.d"

cp "$REPO_DIR/audio/irs/DolbyMusicBalanced.irs" "$HOME/.local/share/pipewire/irs/DolbyMusicBalanced.irs"
python3 "$REPO_DIR/audio/generate-t15-irs.py" \
    "$HOME/.local/share/pipewire/irs/DolbyMusicBalanced.irs" \
    "$HOME/.local/share/pipewire/irs/DolbyMusicBalanced_T15.irs"

sed -e "s|__HOME__|$HOME|g" \
    -e "s|${DEFAULT_SINK}|${TARGET_SINK}|g" \
    "$REPO_DIR/audio/pipewire/99-thinkpad-t15-dolby-warmbass.conf" \
    > "$HOME/.config/pipewire/pipewire.conf.d/99-thinkpad-t15-dolby-warmbass.conf"

if systemctl --user is-active pipewire.service >/dev/null 2>&1 || systemctl --user is-active wireplumber.service >/dev/null 2>&1; then
    systemctl --user restart pipewire wireplumber
    sleep 2
    if command -v wpctl >/dev/null 2>&1 && wpctl status | grep -q "effect_input.thinkpad_t15_dolby_warmbass"; then
        echo "==> Native PipeWire filter-chain 'ThinkPad T15 Dolby WarmBass' is active."
    else
        echo "WARNING: PipeWire filter-chain node not visible yet; check 'journalctl --user -u pipewire -u wireplumber -n 30'." >&2
    fi
else
    echo "    PipeWire user session is not active; config installed and will load on next login."
fi
