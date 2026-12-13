#!/usr/bin/env bash
# Step 03: Fix Synaptics TM3471-020 touchpad pressure, SMBus power management, and login/resume recovery.
#
# Usage:
#   ./steps/03-touchpad-fix.sh               Install / update (idempotent)
#   ./steps/03-touchpad-fix.sh --uninstall   Remove everything this step installed
#   FORCE_TOUCHPAD_FIX=1 ./steps/03-touchpad-fix.sh   Install on hardware other than T15 Gen 1
#
# Why this is needed on Lenovo ThinkPad T15 Gen 1:
#   - The Synaptics TM3471-020 touchpad uses RMI4 over SMBus (rmi_smbus). Out of the box, its
#     firmware baseline after early boot or suspend/resume can suppress light touches (Z < ~20),
#     default libinput pressure thresholds feel stiff, and aggressive PCI runtime PM on the Intel
#     SMBus controller (i801_smbus) can disrupt rmi_smbus across suspend/resume.
#   - A clean, hands-off psmouse serio unbind/rebind in SynSMBus mode triggered ONLY after a
#     successful graphical user login (and after suspend/hibernate resume) issues a PS/2
#     psmouse_reset() and recalibrates the TM3471-020 capacitive baseline once the user's Wayland
#     session is active and gdm-greeter has exited.
#   - Before each unbind, thinkpad-touchpad-fix.sh settles udev, then waits until the touchpad is
#     completely untouched (BTN_TOUCH=0, BTN_LEFT=0, and zero evdev events for 1.5s, up to 12s)
#     so testing the pad right after login does not contaminate capacitive baseline calibration.
#     On the initial post-boot transition from rmi4-00, it performs 2 clean reset passes
#     (rmi4-00 -> rmi4-01 -> rmi4-02); resume and manual restarts perform 1 pass.
#   - If the system is booted in SynPS/2 fallback mode (e.g. psmouse.synaptics_intertouch=0),
#     upstream 60-evdev.hwdb lacks a ThinkPadT15Gen1 entry (causing fuzz=0 -> 0.25mm hysteresis)
#     and TM3471-only libinput quirks do not match "SynPS/2 Synaptics TouchPad". Installing the
#     T15 Gen 1 hwdb + SynPS/2 quirks keeps the fallback mode responsive and accurate as well.
#
# Safety & dynamic hardware detection:
#   - Gated on DMI product_version ("ThinkPad T15 Gen 1") unless FORCE_TOUCHPAD_FIX=1 is set,
#     so non-T15 laptops do not get the SMBus PM override or login/resume rebind service.
#   - Dynamically discovers the Intel i801_smbus controller and the primary Synaptics psmouse
#     serio port (requiring protocol=Syn* and excluding RMI4 PS/2 pass-through TrackPoint devices)
#     both at install time and at runtime.
#   - CRITICAL KERNEL SAFETY GUARD: thinkpad-touchpad-fix.sh NEVER unbinds serio when
#     proto == "SynPS/2" (or when any direct PS/2 pass-through child serio exists, or when
#     psmouse synaptics_intertouch is 0). Unbinding serio1 in SynPS/2 mode triggers a kernel
#     NULL pointer dereference in ps2_command+0x16/0x70 during pass-through child teardown.
#   - Uses ACTION=="add|bind" in udev so power/control="on" is applied as soon as i801_smbus binds.
#   - Does NOT run at boot (no multi-user.target/graphical.target boot trigger). Instead, a user
#     service (thinkpad-touchpad-fix-login.service, gated on ConditionUser=!@system and
#     ConditionGroup=wheel so gdm-greeter skips it) enqueues thinkpad-touchpad-fix.service 3s after
#     graphical-session.target, authorized by a narrowly scoped polkit rule for active local wheel
#     users (start/restart of thinkpad-touchpad-fix.service only). Also runs on suspend/hibernate resume.
#   - Uses flock mutual exclusion (60s timeout), an EXIT trap that rebinds serio on any exit path
#     during the unbind -> bind window, guarded unbind/bind with post-bind SynSMBus verification,
#     safe recovery binding if a non-pass-through i8042 AUX port was left unbound, and a
#     TimeoutStartSec on both units.
#
# Source files (in ../touchpad/) and installed locations (when matching hardware is detected):
#   - (generated)                          -> /etc/udev/rules.d/99-smbus-pm.rules
#   - 61-thinkpad-t15-touchpad.hwdb        -> /etc/udev/hwdb.d/61-thinkpad-t15-touchpad.hwdb
#   - thinkpad-touchpad-fix.sh             -> /usr/local/sbin/thinkpad-touchpad-fix.sh
#   - (generated, only if forced)          -> /etc/thinkpad-touchpad-fix.conf  (SKIP_DMI_CHECK=1)
#   - thinkpad-touchpad-fix.service        -> /etc/systemd/system/thinkpad-touchpad-fix.service
#   - thinkpad-touchpad-fix-login.service  -> /etc/systemd/user/thinkpad-touchpad-fix-login.service
#   - 90-thinkpad-touchpad-fix.rules       -> /etc/polkit-1/rules.d/90-thinkpad-touchpad-fix.rules
#   - merge-libinput-quirks.py             -> upserts sections in /etc/libinput/local-overrides.quirks
#                                             (original saved once as local-overrides.quirks.bak)

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_DIR="${REPO_DIR}/touchpad"

UDEV_RULE=/etc/udev/rules.d/99-smbus-pm.rules
HWDB_FILE=/etc/udev/hwdb.d/61-thinkpad-t15-touchpad.hwdb
FIX_SCRIPT=/usr/local/sbin/thinkpad-touchpad-fix.sh
FIX_CONF=/etc/thinkpad-touchpad-fix.conf
SYSTEM_UNIT=/etc/systemd/system/thinkpad-touchpad-fix.service
USER_UNIT=/etc/systemd/user/thinkpad-touchpad-fix-login.service
POLKIT_RULE=/etc/polkit-1/rules.d/90-thinkpad-touchpad-fix.rules
QUIRKS_FILE=/etc/libinput/local-overrides.quirks

MODE=install
case "${1:-}" in
    "") ;;
    --uninstall) MODE=uninstall ;;
    -h|--help)
        sed -n '4,7p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
        exit 0
        ;;
    *)
        echo "ERROR: Unknown argument '$1' (expected --uninstall or --help)." >&2
        exit 2
        ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR:-}"' EXIT

ensure_dir() {
    local dir="$1"
    if [[ ! -d "$dir" ]]; then
        sudo install -d -m 0755 -o root -g root "$dir"
    fi
}

# install_file MODE SRC DST: atomic root-owned install + SELinux relabel
install_file() {
    sudo install -m "$1" -o root -g root "$2" "$3"
    sudo restorecon "$3" 2>/dev/null || true
}

have_python() {
    [[ -x /usr/bin/python3 ]]
}

# Rewrite QUIRKS_FILE through merge-libinput-quirks.py (extra args, e.g. --remove)
update_quirks() {
    local existing="${TMP_DIR}/local-overrides.quirks.orig"
    local new="${TMP_DIR}/local-overrides.quirks.new"
    if sudo test -f "$QUIRKS_FILE"; then
        # shellcheck disable=SC2024  # intentional: read as root, write to our own temp file
        sudo cat "$QUIRKS_FILE" > "$existing"
    else
        : > "$existing"
    fi
    /usr/bin/python3 "${SRC_DIR}/merge-libinput-quirks.py" "$existing" "$new" "$@"

    if sudo test -f "$QUIRKS_FILE" && sudo cmp -s "$new" "$QUIRKS_FILE"; then
        echo "    ${QUIRKS_FILE} already up to date (unchanged)."
    elif [[ ! -s "$new" ]]; then
        sudo rm -f "$QUIRKS_FILE"
        echo "    Removed now-empty ${QUIRKS_FILE}."
        return 0
    else
        # Keep the very first pre-existing version; never overwrite an existing backup
        if sudo test -f "$QUIRKS_FILE" && ! sudo test -e "${QUIRKS_FILE}.bak"; then
            sudo cp -a "$QUIRKS_FILE" "${QUIRKS_FILE}.bak"
            echo "    Saved original ${QUIRKS_FILE} as ${QUIRKS_FILE}.bak."
        fi
        sudo install -m 0644 -o root -g root "$new" "$QUIRKS_FILE"
        echo "    Updated ${QUIRKS_FILE}."
    fi
    # Always enforce 0644 root:root and SELinux label even when content is unchanged
    sudo chown root:root "$QUIRKS_FILE"
    sudo chmod 0644 "$QUIRKS_FILE"
    sudo restorecon "$QUIRKS_FILE" 2>/dev/null || true
}

# ---------------------------------------------------------------------------------------------
# Uninstall
# ---------------------------------------------------------------------------------------------
if [[ "$MODE" == "uninstall" ]]; then
    echo "==> [3/8] Removing ThinkPad T15 Gen 1 touchpad fix..."
    sudo systemctl disable --now thinkpad-touchpad-fix.service 2>/dev/null || true
    sudo systemctl --global disable thinkpad-touchpad-fix-login.service 2>/dev/null || true
    sudo rm -f "$UDEV_RULE" "$HWDB_FILE" "$FIX_SCRIPT" "$FIX_CONF" "$SYSTEM_UNIT" "$USER_UNIT" "$POLKIT_RULE"

    if sudo test -f "$QUIRKS_FILE"; then
        if have_python; then
            update_quirks --remove
        else
            echo "    WARNING: python3 not found; remove the touchpad sections from ${QUIRKS_FILE} manually." >&2
        fi
    fi

    sudo systemctl daemon-reload
    systemctl --user daemon-reload 2>/dev/null || true
    sudo udevadm control --reload-rules
    sudo systemd-hwdb update
    echo "    Removed. The original quirks backup (if any) remains at ${QUIRKS_FILE}.bak."
    echo "    i801_smbus runtime PM and touchpad settings return to defaults after reboot."
    exit 0
fi

# ---------------------------------------------------------------------------------------------
# Install
# ---------------------------------------------------------------------------------------------
echo "==> [3/8] Configuring ThinkPad T15 Gen 1 touchpad (SMBus PM, login/resume fix, libinput quirks)..."

for f in thinkpad-touchpad-fix.sh thinkpad-touchpad-fix.service thinkpad-touchpad-fix-login.service \
         90-thinkpad-touchpad-fix.rules 61-thinkpad-t15-touchpad.hwdb merge-libinput-quirks.py; do
    if [[ ! -f "${SRC_DIR}/${f}" ]]; then
        echo "ERROR: Missing ${SRC_DIR}/${f}; run this step from a full repository checkout." >&2
        exit 1
    fi
done

# --- 1. Gate on ThinkPad T15 Gen 1 DMI (allow explicit opt-in via FORCE_TOUCHPAD_FIX=1) ---
FORCED=0
[[ "${FORCE_TOUCHPAD_FIX:-0}" == "1" ]] && FORCED=1
DMI_VERSION="$(cat /sys/class/dmi/id/product_version 2>/dev/null || echo 'Unknown')"
if [[ "$DMI_VERSION" != *"ThinkPad T15 Gen 1"* && "$FORCED" -ne 1 ]]; then
    echo "    Skipping Step 03: detected '${DMI_VERSION}' (not ThinkPad T15 Gen 1)."
    echo "    Set FORCE_TOUCHPAD_FIX=1 to override if you intentionally want this on another model."
    exit 0
fi

serio_driver() {
    local serio="$1"
    if [[ -L "$serio/driver" ]]; then
        basename "$(readlink -e "$serio/driver" 2>/dev/null || true)"
    fi
}

# --- 2. Dynamically detect Intel i801_smbus controller and Synaptics psmouse serio port ---
SMBUS_PCI=""
for dev in /sys/bus/pci/drivers/i801_smbus/0000:*; do
    if [[ -d "$dev" ]]; then
        SMBUS_PCI="$(basename "$dev")"
        break
    fi
done

# Recover an i8042 AUX port left unbound by an earlier interrupted run (binding is always safe),
# otherwise the touchpad would not be detected below and the service would never be installed.
for serio in /sys/bus/serio/devices/serio*; do
    [[ -d "$serio" ]] || continue
    [[ -z "$(serio_driver "$serio")" ]] || continue
    desc="$(cat "$serio/description" 2>/dev/null || true)"
    [[ "$desc" == *"pass-through"* ]] && continue
    if [[ "$desc" == *"i8042 AUX port"* ]]; then
        serio_name="$(basename "$serio")"
        echo "    Found unbound ${serio_name} (${desc}); binding it back to psmouse..."
        echo -n "$serio_name" | sudo tee /sys/bus/serio/drivers/psmouse/bind > /dev/null 2>&1 || true
        sudo udevadm settle --timeout=5 2>/dev/null || sleep 1
        break
    fi
done

SYNAPTICS_SERIO=""
for serio in /sys/bus/serio/devices/serio*; do
    [[ -d "$serio" ]] || continue
    [[ "$(serio_driver "$serio")" == "psmouse" ]] || continue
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

    ensure_dir /etc/udev/rules.d
    ensure_dir /usr/local/sbin
    ensure_dir /etc/systemd/system
    ensure_dir /etc/systemd/user
    # Preserve RPM-owned permissions/group on /etc/polkit-1/rules.d (0750 root:polkitd on Fedora)
    sudo mkdir -p /etc/polkit-1/rules.d

    # Match on driver (not a fixed PCI address); DMI-gated unless forced
    if [[ "$FORCED" -eq 1 ]]; then
        cat > "${TMP_DIR}/99-smbus-pm.rules" <<'EOF'
ACTION=="add|bind", SUBSYSTEM=="pci", DRIVER=="i801_smbus", ATTR{power/control}="on"
EOF
    else
        cat > "${TMP_DIR}/99-smbus-pm.rules" <<'EOF'
ACTION=="add|bind", SUBSYSTEM=="pci", DRIVER=="i801_smbus", ATTR{[dmi/id]product_version}=="*ThinkPad T15 Gen 1*", ATTR{power/control}="on"
EOF
    fi
    install_file 0644 "${TMP_DIR}/99-smbus-pm.rules" "$UDEV_RULE"
    sudo udevadm control --reload-rules

    install_file 0755 "${SRC_DIR}/thinkpad-touchpad-fix.sh" "$FIX_SCRIPT"
    if [[ "$FORCED" -eq 1 ]]; then
        printf '# Written by steps/03-touchpad-fix.sh (FORCE_TOUCHPAD_FIX=1)\nSKIP_DMI_CHECK=1\n' > "${TMP_DIR}/thinkpad-touchpad-fix.conf"
        install_file 0644 "${TMP_DIR}/thinkpad-touchpad-fix.conf" "$FIX_CONF"
    else
        sudo rm -f "$FIX_CONF"
    fi

    install_file 0644 "${SRC_DIR}/thinkpad-touchpad-fix.service" "$SYSTEM_UNIT"
    install_file 0644 "${SRC_DIR}/thinkpad-touchpad-fix-login.service" "$USER_UNIT"
    install_file 0644 "${SRC_DIR}/90-thinkpad-touchpad-fix.rules" "$POLKIT_RULE"

    sudo systemctl daemon-reload
    sudo systemctl reenable thinkpad-touchpad-fix.service
    sudo systemctl --global reenable thinkpad-touchpad-fix-login.service
    systemctl --user daemon-reload 2>/dev/null || true
    SERVICE_INSTALLED=1
else
    echo "    Skipping SMBus PM and serio recovery service:"
    echo "      i801_smbus PCI device: ${SMBUS_PCI:-not found}"
    echo "      Synaptics serio port:  ${SYNAPTICS_SERIO:-not found}"
fi

# --- 3. Install or update libinput pressure quirks (RMI4 & SynPS/2) and T15 Gen 1 SynPS/2 evdev hwdb ---
if [[ -r /proc/bus/input/devices ]] && grep -qE 'Name="(Synaptics TM3471-020|SynPS/2 Synaptics TouchPad)"' /proc/bus/input/devices; then
    echo "    Detected Synaptics touchpad; installing/updating libinput pressure quirks and T15 Gen 1 evdev hwdb..."
    ensure_dir /etc/libinput
    ensure_dir /etc/udev/hwdb.d

    if have_python; then
        update_quirks
    else
        echo "    WARNING: /usr/bin/python3 not found; skipping ${QUIRKS_FILE} update." >&2
    fi

    install_file 0644 "${SRC_DIR}/61-thinkpad-t15-touchpad.hwdb" "$HWDB_FILE"
    sudo systemd-hwdb update
    if grep -q 'Name="SynPS/2 Synaptics TouchPad"' /proc/bus/input/devices; then
        sudo udevadm trigger --subsystem-match=input --property-match=ID_INPUT_TOUCHPAD=1 2>/dev/null || true
    fi
else
    echo "    Skipping Synaptics libinput quirks and evdev hwdb (device not detected in /proc/bus/input/devices)."
fi

# --- 4. Apply recalibration and reload touchpad device once so libinput picks up quirks immediately ---
if [[ "$SERVICE_INSTALLED" -eq 1 ]]; then
    if [[ "$(cat /sys/module/psmouse/parameters/synaptics_intertouch 2>/dev/null || true)" == "0" ]]; then
        echo "    Detected psmouse.synaptics_intertouch=0; skipping SMBus recalibration."
    else
        echo "    Applying touchpad SMBus reset and recalibration (keep hands off touchpad for a few seconds)..."
        sudo systemctl start thinkpad-touchpad-fix.service
        sudo udevadm settle --timeout=5 2>/dev/null || sleep 1
    fi
fi
