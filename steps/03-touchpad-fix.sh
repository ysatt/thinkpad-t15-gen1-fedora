#!/usr/bin/env bash
# Step 03: Fix Synaptics TM3471-020 touchpad pressure, SMBus power management, and boot/resume recovery.
#
# Why this is needed on Lenovo ThinkPad T15 Gen 1:
#   - The Synaptics TM3471-020 touchpad uses RMI4 over SMBus (rmi_smbus). Default libinput pressure
#     thresholds can feel stiff or miss light taps, and aggressive PCI runtime PM on the Intel SMBus
#     controller (0000:00:1f.4) can leave the touchpad unresponsive or stuck in PS/2 fallback after
#     boot or suspend/resume.
#
# Files written:
#   - /etc/libinput/local-overrides.quirks     (pressure, palm, and thumb thresholds)
#   - /etc/udev/rules.d/99-smbus-pm.rules      (keep SMBus controller 0000:00:1f.4 power/control=on)
#   - /usr/local/sbin/thinkpad-touchpad-fix.sh (enable synaptics_intertouch and rebind serio1)
#   - /etc/systemd/system/thinkpad-touchpad-fix.service (runs automatically on boot and resume)

set -euo pipefail

echo "==> [3/7] Configuring ThinkPad T15 Gen 1 touchpad (libinput quirks, SMBus PM, boot/resume fix)..."
sudo mkdir -p /etc/libinput /etc/udev/rules.d

sudo tee /etc/libinput/local-overrides.quirks > /dev/null <<'EOF'
[Synaptics TM3471-020 Pressure Fix]
MatchName=Synaptics TM3471-020
MatchUdevType=touchpad
AttrPressureRange=6:4
AttrPalmPressureThreshold=120
AttrThumbPressureThreshold=60
EOF

sudo tee /etc/udev/rules.d/99-smbus-pm.rules > /dev/null <<'EOF'
ACTION=="add", SUBSYSTEM=="pci", KERNEL=="0000:00:1f.4", ATTR{power/control}="on"
EOF

sudo rm -f /etc/udev/hwdb.d/61-evdev-local.hwdb
sudo systemd-hwdb update
sudo udevadm control --reload-rules

sudo tee /usr/local/sbin/thinkpad-touchpad-fix.sh > /dev/null <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [[ -e /sys/bus/pci/devices/0000:00:1f.4/power/control ]]; then
    echo on > /sys/bus/pci/devices/0000:00:1f.4/power/control
fi

if [[ -e /sys/module/psmouse/parameters/synaptics_intertouch ]]; then
    echo 1 > /sys/module/psmouse/parameters/synaptics_intertouch
fi

if [[ -e /sys/bus/serio/drivers/psmouse/serio1 ]]; then
    echo -n serio1 > /sys/bus/serio/drivers/psmouse/unbind
    sleep 1
    echo -n serio1 > /sys/bus/serio/drivers/psmouse/bind
fi
EOF
sudo chmod 755 /usr/local/sbin/thinkpad-touchpad-fix.sh

sudo tee /etc/systemd/system/thinkpad-touchpad-fix.service > /dev/null <<'EOF'
[Unit]
Description=Fix ThinkPad T15 Gen 1 Synaptics rmi_smbus touchpad after boot and resume
After=multi-user.target systemd-udev-settle.service suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/thinkpad-touchpad-fix.sh

[Install]
WantedBy=multi-user.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now thinkpad-touchpad-fix.service
