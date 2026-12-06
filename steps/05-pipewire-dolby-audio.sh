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
#   - Restarts pipewire, pipewire-pulse, and wireplumber and verifies the filter-chain node is active.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEFAULT_SINK="alsa_output.pci-0000_00_1f.3-platform-skl_hda_dsp_generic.HiFi__Speaker__sink"

echo "==> [5/8] Configuring native PipeWire Dolby WarmBass filter-chain (built-in speakers only)..."
MISSING_PKGS=()
for pkg in pipewire wireplumber pipewire-module-filter-chain-lv2 lsp-plugins-lv2 lv2-calf-plugins; do
    if ! rpm -q "$pkg" > /dev/null 2>&1; then
        MISSING_PKGS+=("$pkg")
    fi
done
if [[ ${#MISSING_PKGS[@]} -gt 0 ]]; then
    echo "ERROR: Missing required RPM package(s): ${MISSING_PKGS[*]}" >&2
    echo "       Install them first (e.g. 'sudo dnf install -y ${MISSING_PKGS[*]}' or run steps/01-packages.sh)." >&2
    exit 1
fi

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
excluded_tokens = ("hdmi", "displayport", "iec958", "spdif", "headphone")
for obj in data:
    if obj.get("type") != "PipeWire:Interface:Node":
        continue
    props = obj.get("info", {}).get("props", {})
    if props.get("media.class") != "Audio/Sink":
        continue
    name = props.get("node.name", "")
    if not name.startswith("alsa_output.pci-"):
        continue
    haystack = " ".join(
        str(props.get(k, ""))
        for k in ("node.name", "device.profile.description", "alsa.name", "node.nick", "node.description")
    ).lower()
    if any(tok in haystack for tok in excluded_tokens):
        continue
    sinks.append((name, props))

def sort_key(item):
    name, props = item
    drv = str(props.get("alsa.driver_name", "")).lower()
    card = str(props.get("alsa.card_name", "")).lower()
    desc = str(props.get("device.profile.description", "")).lower()
    is_internal = (
        drv.startswith(("snd_soc_skl_hda", "snd_sof_", "snd_hda_intel"))
        or "sof-hda" in card
        or "hda intel" in card
    )
    return (0 if is_internal else 1, 0 if desc == "speaker" else 1, name)

sinks.sort(key=sort_key)

# 1. Modern UCM2 Speaker sink
for name, props in sinks:
    desc = str(props.get("device.profile.description", "")).lower()
    if "HiFi__Speaker__sink" in name or (".HiFi__" in name and "speaker" in desc):
        print(name)
        sys.exit(0)
# 2. Older SOF UCM2 speaker sink (e.g., HiFi__hw_sofhdadsp__sink)
for name, _ in sinks:
    if "HiFi__hw_sofhdadsp" in name and name.endswith("__sink"):
        print(name)
        sys.exit(0)
# 3. Legacy non-UCM analog-stereo fallback
for name, _ in sinks:
    if "analog-stereo" in name:
        print(name)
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

if [[ "$TARGET_SINK" == *"analog-stereo"* ]]; then
    echo "WARNING: Target sink '${TARGET_SINK}' uses a legacy shared 'analog-stereo' profile." >&2
    echo "         Wired 3.5 mm headphones share this sink and will NOT bypass the speaker DSP automatically." >&2
fi

mkdir -p \
    "$HOME/.local/share/pipewire/irs" \
    "$HOME/.config/pipewire/pipewire.conf.d"

cp "$REPO_DIR/audio/irs/DolbyMusicBalanced.irs" "$HOME/.local/share/pipewire/irs/DolbyMusicBalanced.irs"
python3 "$REPO_DIR/audio/generate-t15-irs.py" \
    "$HOME/.local/share/pipewire/irs/DolbyMusicBalanced.irs" \
    "$HOME/.local/share/pipewire/irs/DolbyMusicBalanced_T15.irs"

TEMPLATE_CONF="$REPO_DIR/audio/pipewire/99-thinkpad-t15-dolby-warmbass.conf"
DEST_CONF="$HOME/.config/pipewire/pipewire.conf.d/99-thinkpad-t15-dolby-warmbass.conf"

python3 - "$TEMPLATE_CONF" "$DEST_CONF" "$HOME" "$TARGET_SINK" <<'PYEOF'
import os
import pathlib
import sys
import tempfile

template_path, dest_path, home_dir, target_sink = sys.argv[1:5]
template = pathlib.Path(template_path).read_text(encoding="utf-8")

for placeholder in ("__HOME__", "__TARGET_SINK__"):
    if placeholder not in template:
        raise RuntimeError(f"Template '{template_path}' is missing expected placeholder {placeholder}")

def spa_escape(val: str) -> str:
    return val.replace("\\", "\\\\").replace('"', '\\"')

rendered = (
    template
    .replace("__HOME__", spa_escape(home_dir))
    .replace("__TARGET_SINK__", spa_escape(target_sink))
)

for placeholder in ("__HOME__", "__TARGET_SINK__"):
    if placeholder in rendered:
        raise RuntimeError(f"Unreplaced placeholder {placeholder} in rendered config")

dst = pathlib.Path(dest_path)
tmp_path = None
try:
    with tempfile.NamedTemporaryFile(
        mode="w",
        encoding="utf-8",
        dir=dst.parent,
        prefix=f".{dst.name}.",
        suffix=".tmp",
        delete=False,
    ) as tf:
        tmp_path = tf.name
        tf.write(rendered)
        tf.flush()
        os.fsync(tf.fileno())
    os.chmod(tmp_path, 0o644)
    os.replace(tmp_path, dst)
    tmp_path = None
finally:
    if tmp_path is not None:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
PYEOF

if systemctl --user is-active pipewire.service >/dev/null 2>&1 || systemctl --user is-active wireplumber.service >/dev/null 2>&1; then
    RESTART_UNITS=(pipewire)
    if systemctl --user cat pipewire-pulse.service >/dev/null 2>&1; then
        RESTART_UNITS+=(pipewire-pulse)
    fi
    RESTART_UNITS+=(wireplumber)
    systemctl --user restart "${RESTART_UNITS[@]}"

    active=0
    if command -v wpctl >/dev/null 2>&1; then
        for _ in {1..10}; do
            if wpctl status -n 2>/dev/null | grep -Fq "effect_input.thinkpad_t15_dolby_warmbass"; then
                active=1
                break
            fi
            sleep 0.5
        done
    fi

    if [[ $active -eq 1 ]]; then
        echo "==> Native PipeWire filter-chain 'ThinkPad T15 Dolby WarmBass' is active."
    else
        echo "WARNING: PipeWire filter-chain node not visible yet; check 'journalctl --user -u pipewire -u pipewire-pulse -u wireplumber -n 30'." >&2
    fi
else
    echo "    PipeWire user session is not active; config installed and will load on next login."
fi
