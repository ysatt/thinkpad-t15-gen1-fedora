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
#   - Gated on DMI product_version ("ThinkPad T15 Gen 1") unless FORCE_TOUCHPAD_FIX=1 is set,
#     so non-T15 laptops do not get the SMBus PM override or resume rebind service.
#   - Dynamically discovers the Intel i801_smbus PCI address and the primary Synaptics psmouse
#     serio port (requiring protocol=Syn* and excluding RMI4 PS/2 pass-through TrackPoint devices)
#     both at install time and at runtime.
#   - Uses ACTION=="add|bind" in udev so power/control="on" is applied as soon as i801_smbus binds.
#   - Runs SMBus/serio recovery BEFORE checking /proc/bus/input/devices for Synaptics TM3471-020,
#     so quirks are still installed even if the touchpad started in SynPS/2 fallback mode.
#   - Retries serio bind up to 3 times on resume so transient failures do not leave the touchpad unbound.
#
# Files written (when matching hardware is detected):
#   - /etc/udev/rules.d/99-smbus-pm.rules               (keep detected i801_smbus device power/control=on)
#   - /usr/local/sbin/thinkpad-touchpad-fix.sh          (dynamically enable synaptics_intertouch & rebind serio)
#   - /etc/systemd/system/thinkpad-touchpad-fix.service (runs automatically on boot and resume)
#   - /etc/libinput/local-overrides.quirks              (pressure, palm, and thumb thresholds)

set -euo pipefail

echo "==> [3/8] Configuring ThinkPad T15 Gen 1 touchpad (SMBus PM, boot/resume fix, libinput quirks)..."

# --- 1. Gate on ThinkPad T15 Gen 1 DMI (allow explicit opt-in via FORCE_TOUCHPAD_FIX=1) ---
DMI_VERSION="$(cat /sys/class/dmi/id/product_version 2>/dev/null || echo 'Unknown')"
if [[ "$DMI_VERSION" != *"ThinkPad T15 Gen 1"* && "${FORCE_TOUCHPAD_FIX:-0}" != "1" ]]; then
    echo "    Skipping Step 03: detected '${DMI_VERSION}' (not ThinkPad T15 Gen 1)."
    echo "    Set FORCE_TOUCHPAD_FIX=1 to override if you intentionally want this on another model."
    exit 0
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
    # Skip TrackPoint pass-through devices and require a Synaptics protocol (SynSMBus or SynPS/2)
    [[ "$desc" == *"pass-through"* ]] && continue
    if [[ "$proto" == Syn* ]]; then
        SYNAPTICS_SERIO="$(basename "$serio")"
        break
    fi
done

SERVICE_INSTALLED=0
if [[ -n "$SMBUS_PCI" && -n "$SYNAPTICS_SERIO" ]]; then
    echo "    Detected Intel SMBus at PCI ${SMBUS_PCI} and Synaptics touchpad on ${SYNAPTICS_SERIO}."

    sudo mkdir -p /etc/udev/rules.d
    if [[ "${FORCE_TOUCHPAD_FIX:-0}" == "1" ]]; then
        sudo tee /etc/udev/rules.d/99-smbus-pm.rules > /dev/null <<EOF
ACTION=="add|bind", SUBSYSTEM=="pci", DRIVER=="i801_smbus", KERNEL=="${SMBUS_PCI}", ATTR{power/control}="on"
EOF
    else
        sudo tee /etc/udev/rules.d/99-smbus-pm.rules > /dev/null <<EOF
ACTION=="add|bind", SUBSYSTEM=="pci", DRIVER=="i801_smbus", KERNEL=="${SMBUS_PCI}", ATTR{[dmi/id]product_version}=="*ThinkPad T15 Gen 1*", ATTR{power/control}="on"
EOF
    fi
    sudo udevadm control --reload-rules

    if [[ "${FORCE_TOUCHPAD_FIX:-0}" == "1" ]]; then
        RUNTIME_DMI_GUARD=""
    else
        RUNTIME_DMI_GUARD='# Guard in case the OS drive is moved/cloned to non-T15 hardware
dmi_version="$(cat /sys/class/dmi/id/product_version 2>/dev/null || true)"
if [[ "$dmi_version" != *"ThinkPad T15 Gen 1"* ]]; then
    exit 0
fi'
    fi

    sudo tee /usr/local/sbin/thinkpad-touchpad-fix.sh > /dev/null <<EOF
#!/usr/bin/env bash
set -euo pipefail

FORCE_REBIND=0
if [[ "\${1:-}" == "--force" || "\${1:-}" == "-f" ]]; then
    FORCE_REBIND=1
fi

${RUNTIME_DMI_GUARD}
EOF
    sudo tee -a /usr/local/sbin/thinkpad-touchpad-fix.sh > /dev/null <<'EOF'

# Keep Intel i801_smbus controllers awake so rmi_smbus does not drop on suspend/resume
for dev in /sys/bus/pci/drivers/i801_smbus/0000:*; do
    if [[ -w "$dev/power/control" ]]; then
        echo on > "$dev/power/control"
    fi
done

if [[ -w /sys/module/psmouse/parameters/synaptics_intertouch ]]; then
    echo 1 > /sys/module/psmouse/parameters/synaptics_intertouch
fi

# Dynamically locate the primary Synaptics psmouse serio port (require Syn* protocol, exclude TrackPoint)
for serio in /sys/bus/serio/devices/serio*; do
    [[ -d "$serio" ]] || continue
    drv="$(basename "$(readlink -f "$serio/driver" 2>/dev/null || true)")"
    [[ "$drv" == "psmouse" ]] || continue
    desc="$(cat "$serio/description" 2>/dev/null || true)"
    proto="$(cat "$serio/protocol" 2>/dev/null || true)"
    [[ "$desc" == *"pass-through"* ]] && continue
    if [[ "$proto" == Syn* ]]; then
        # Avoid redundant mid-login resets when already on SynSMBus with TM3471 active, unless --force
        if [[ "$FORCE_REBIND" -ne 1 && "$proto" == "SynSMBus" ]] && \
           [[ -r /proc/bus/input/devices ]] && grep -q 'Name="Synaptics TM3471-020"' /proc/bus/input/devices; then
            break
        fi
        serio_name="$(basename "$serio")"
        if [[ -e "/sys/bus/serio/drivers/psmouse/${serio_name}" ]]; then
            echo -n "$serio_name" > /sys/bus/serio/drivers/psmouse/unbind
            bound=0
            for attempt in 1 2 3; do
                sleep 1
                if echo -n "$serio_name" > /sys/bus/serio/drivers/psmouse/bind 2>/dev/null; then
                    bound=1
                    break
                fi
            done
            if [[ "$bound" -ne 1 ]]; then
                echo "WARNING: Failed to rebind ${serio_name} to psmouse after 3 attempts." >&2
                exit 1
            fi
        fi
        break
    fi
done
EOF
    sudo chmod 755 /usr/local/sbin/thinkpad-touchpad-fix.sh

    sudo tee /etc/systemd/system/thinkpad-touchpad-fix.service > /dev/null <<'EOF'
[Unit]
Description=Fix ThinkPad T15 Gen 1 Synaptics rmi_smbus touchpad after boot and resume
After=systemd-udev-settle.service suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/thinkpad-touchpad-fix.sh

[Install]
WantedBy=multi-user.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target
EOF

    sudo systemctl daemon-reload
    sudo systemctl enable --now thinkpad-touchpad-fix.service
    sudo udevadm settle --timeout=5 2>/dev/null || sleep 1
    SERVICE_INSTALLED=1
else
    echo "    Skipping SMBus PM and serio recovery service:"
    echo "      i801_smbus PCI device: ${SMBUS_PCI:-not found}"
    echo "      Synaptics serio port:  ${SYNAPTICS_SERIO:-not found}"
fi

# --- 3. Install Synaptics TM3471-020 libinput pressure quirks (after recovery so PS/2 fallback is resolved) ---
QUIRKS_WRITTEN=0
if [[ -r /proc/bus/input/devices ]] && grep -q 'Name="Synaptics TM3471-020"' /proc/bus/input/devices; then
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
        QUIRKS_WRITTEN=1
    elif [[ ! -f "$QUIRKS_FILE" ]]; then
        sudo tee "$QUIRKS_FILE" > /dev/null <<'EOF'
[Synaptics TM3471-020 Pressure Fix]
MatchName=Synaptics TM3471-020
MatchUdevType=touchpad
AttrPressureRange=6:4
AttrPalmPressureThreshold=120
AttrThumbPressureThreshold=60
EOF
        QUIRKS_WRITTEN=1
    else
        echo "    Synaptics TM3471-020 quirks already present in $QUIRKS_FILE."
    fi

    if [[ "$QUIRKS_WRITTEN" -eq 1 && "$SERVICE_INSTALLED" -eq 1 ]]; then
        echo "    Reloading touchpad device so libinput picks up the new pressure quirks immediately..."
        sudo /usr/local/sbin/thinkpad-touchpad-fix.sh --force
    fi
else
    echo "    Skipping Synaptics TM3471-020 libinput quirks (device not detected in /proc/bus/input/devices)."
fi
