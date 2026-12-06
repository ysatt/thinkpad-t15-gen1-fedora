#!/usr/bin/env bash
# Step 03: Fix Synaptics TM3471-020 touchpad pressure, SMBus power management, and boot/resume recovery.
#
# Why this is needed on Lenovo ThinkPad T15 Gen 1:
#   - The Synaptics TM3471-020 touchpad uses RMI4 over SMBus (rmi_smbus). Default libinput pressure
#     thresholds can feel stiff or miss light taps, and aggressive PCI runtime PM on the Intel SMBus
#     controller (i801_smbus) can leave the touchpad unresponsive or stuck in PS/2 fallback after
#     boot or suspend/resume.
#
# Safety & dynamic hardware detection:
#   - Only installs Synaptics TM3471-020 libinput quirks if that touchpad is present in
#     /proc/bus/input/devices (and preserves any existing unrelated entries in local-overrides.quirks).
#   - Dynamically discovers the Intel i801_smbus PCI address and the Synaptics psmouse serio port
#     (excluding RMI4 PS/2 pass-through TrackPoint devices) instead of hardcoding 0000:00:1f.4 or serio1.
#   - Safely skips SMBus/serio recovery if no compatible Synaptics SMBus touchpad is detected.
#
# Files written (when matching hardware is detected):
#   - /etc/libinput/local-overrides.quirks            (pressure, palm, and thumb thresholds)
#   - /etc/udev/rules.d/99-smbus-pm.rules             (keep detected i801_smbus device power/control=on)
#   - /usr/local/sbin/thinkpad-touchpad-fix.sh        (dynamically enable synaptics_intertouch & rebind serio)
#   - /etc/systemd/system/thinkpad-touchpad-fix.service (runs automatically on boot and resume)

set -euo pipefail

echo "==> [3/8] Configuring ThinkPad touchpad (hardware-aware libinput quirks, SMBus PM, boot/resume fix)..."

# --- 1. Detect Synaptics TM3471-020 for libinput pressure quirks ---
HAS_TM3471=0
if [[ -r /proc/bus/input/devices ]] && grep -q 'Name="Synaptics TM3471-020"' /proc/bus/input/devices; then
    HAS_TM3471=1
fi

if [[ "$HAS_TM3471" -eq 1 ]]; then
    echo "    Detected Synaptics TM3471-020 touchpad; installing libinput pressure quirks..."
    sudo mkdir -p /etc/libinput
    QUIRKS_FILE="/etc/libinput/local-overrides.quirks"
    if [[ -f "$QUIRKS_FILE" ]] && ! grep -q '^\[Synaptics TM3471-020 Pressure Fix\]' "$QUIRKS_FILE"; then
        sudo cp -a "$QUIRKS_FILE" "${QUIRKS_FILE}.bak"
        sudo tee -a "$QUIRKS_FILE" > /dev/null <<'EOF'

[Synaptics TM3471-020 Pressure Fix]
MatchName=Synaptics TM3471-020
MatchUdevType=touchpad
AttrPressureRange=6:4
AttrPalmPressureThreshold=120
AttrThumbPressureThreshold=60
EOF
    elif [[ ! -f "$QUIRKS_FILE" ]]; then
        sudo tee "$QUIRKS_FILE" > /dev/null <<'EOF'
[Synaptics TM3471-020 Pressure Fix]
MatchName=Synaptics TM3471-020
MatchUdevType=touchpad
AttrPressureRange=6:4
AttrPalmPressureThreshold=120
AttrThumbPressureThreshold=60
EOF
    else
        echo "    Synaptics TM3471-020 quirks already present in $QUIRKS_FILE."
    fi
else
    echo "    Skipping Synaptics TM3471-020 libinput quirks (device not detected)."
fi

# --- 2. Dynamically detect Intel i801_smbus PCI address and Synaptics psmouse serio port ---
SMBUS_PCI=""
for dev in /sys/bus/pci/drivers/i801_smbus/0000:*; do
    if [[ -d "$dev" ]]; then
        SMBUS_PCI="$(basename "$dev")"
        break
    fi
done

SYNAPTICS_SERIO=""
for serio in /sys/bus/serio/devices/serio*; do
    [[ -d "$serio" ]] || continue
    drv="$(basename "$(readlink -f "$serio/driver" 2>/dev/null || true)")"
    [[ "$drv" == "psmouse" ]] || continue
    desc="$(cat "$serio/description" 2>/dev/null || true)"
    proto="$(cat "$serio/protocol" 2>/dev/null || true)"
    # Skip TrackPoint pass-through devices
    [[ "$desc" == *"pass-through"* ]] && continue
    if [[ "$proto" == Syn* ]] || [[ "$desc" == *"i8042 AUX port"* && "$HAS_TM3471" -eq 1 ]]; then
        SYNAPTICS_SERIO="$(basename "$serio")"
        break
    fi
done

if [[ -z "$SMBUS_PCI" || -z "$SYNAPTICS_SERIO" ]]; then
    echo "    Skipping SMBus PM and serio recovery service:"
    echo "      i801_smbus PCI device: ${SMBUS_PCI:-not found}"
    echo "      Synaptics serio port:  ${SYNAPTICS_SERIO:-not found}"
    exit 0
fi

echo "    Detected Intel SMBus at PCI ${SMBUS_PCI} and Synaptics touchpad on ${SYNAPTICS_SERIO}."

sudo mkdir -p /etc/udev/rules.d
sudo tee /etc/udev/rules.d/99-smbus-pm.rules > /dev/null <<EOF
ACTION=="add", SUBSYSTEM=="pci", DRIVER=="i801_smbus", KERNEL=="${SMBUS_PCI}", ATTR{power/control}="on"
EOF

sudo udevadm control --reload-rules

sudo tee /usr/local/sbin/thinkpad-touchpad-fix.sh > /dev/null <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

# Keep all Intel i801_smbus controllers awake so rmi_smbus does not drop on suspend/resume
for dev in /sys/bus/pci/drivers/i801_smbus/0000:*; do
    if [[ -w "$dev/power/control" ]]; then
        echo on > "$dev/power/control"
    fi
done

if [[ -w /sys/module/psmouse/parameters/synaptics_intertouch ]]; then
    echo 1 > /sys/module/psmouse/parameters/synaptics_intertouch
fi

# Dynamically locate the primary Synaptics psmouse serio port (excluding pass-through TrackPoint)
for serio in /sys/bus/serio/devices/serio*; do
    [[ -d "$serio" ]] || continue
    drv="$(basename "$(readlink -f "$serio/driver" 2>/dev/null || true)")"
    [[ "$drv" == "psmouse" ]] || continue
    desc="$(cat "$serio/description" 2>/dev/null || true)"
    proto="$(cat "$serio/protocol" 2>/dev/null || true)"
    [[ "$desc" == *"pass-through"* ]] && continue
    if [[ "$proto" == Syn* ]] || [[ "$desc" == *"i8042 AUX port"* ]]; then
        serio_name="$(basename "$serio")"
        if [[ -e "/sys/bus/serio/drivers/psmouse/${serio_name}" ]]; then
            echo -n "$serio_name" > /sys/bus/serio/drivers/psmouse/unbind
            sleep 1
            echo -n "$serio_name" > /sys/bus/serio/drivers/psmouse/bind
        fi
        break
    fi
done
EOF
sudo chmod 755 /usr/local/sbin/thinkpad-touchpad-fix.sh

sudo tee /etc/systemd/system/thinkpad-touchpad-fix.service > /dev/null <<'EOF'
[Unit]
Description=Fix ThinkPad Synaptics rmi_smbus touchpad after boot and resume
After=multi-user.target systemd-udev-settle.service suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/thinkpad-touchpad-fix.sh

[Install]
WantedBy=multi-user.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now thinkpad-touchpad-fix.service
