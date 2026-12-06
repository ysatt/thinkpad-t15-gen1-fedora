#!/usr/bin/env bash
# Step 03: Fix Synaptics TM3471-020 touchpad pressure, SMBus power management, and boot/resume recovery.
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
#   - Before each unbind, thinkpad-touchpad-fix.sh waits until the touchpad is completely untouched
#     (BTN_TOUCH=0 and zero evdev events for 1.5s, up to 12s) so testing the pad right after login
#     never contaminates capacitive baseline calibration. On the initial post-boot transition from
#     rmi4-00, it performs 2 clean reset passes (rmi4-00 -> rmi4-01 -> rmi4-02), matching the
#     empirically reliable post-boot recalibration state; resume and manual restarts perform 1 pass.
#   - If the system is booted in SynPS/2 fallback mode (e.g. psmouse.synaptics_intertouch=0),
#     upstream 60-evdev.hwdb lacks a ThinkPadT15Gen1 entry (causing fuzz=0 -> 0.25mm hysteresis)
#     and TM3471-only libinput quirks do not match "SynPS/2 Synaptics TouchPad". Installing the
#     T15 Gen 1 hwdb + SynPS/2 quirks keeps the fallback mode responsive and accurate as well.
#
# Safety & dynamic hardware detection:
#   - Gated on DMI product_version ("ThinkPad T15 Gen 1") unless FORCE_TOUCHPAD_FIX=1 is set,
#     so non-T15 laptops do not get the SMBus PM override or resume rebind service.
#   - Dynamically discovers the Intel i801_smbus PCI address and the primary Synaptics psmouse
#     serio port (requiring protocol=Syn* and excluding RMI4 PS/2 pass-through TrackPoint devices)
#     both at install time and at runtime.
#   - CRITICAL KERNEL SAFETY GUARD: thinkpad-touchpad-fix.sh NEVER unbinds serio when
#     proto == "SynPS/2" (or when any direct PS/2 pass-through child serio exists, or when
#     psmouse.synaptics_intertouch=0 is set on /proc/cmdline). Unbinding serio1 in SynPS/2 mode
#     triggers a kernel NULL pointer dereference in ps2_command+0x16/0x70 during pass-through
#     child teardown.
#   - Uses ACTION=="add|bind" in udev so power/control="on" is applied as soon as i801_smbus binds.
#   - Does NOT run at boot (no multi-user.target/graphical.target boot trigger). Instead, a user
#     service (thinkpad-touchpad-fix-login.service, gated on ConditionUser=!@system and
#     ConditionGroup=wheel so gdm-greeter skips it) starts thinkpad-touchpad-fix.service 3s after
#     graphical-session.target, authorized by a narrowly scoped polkit rule for active local wheel
#     users (start/restart of thinkpad-touchpad-fix.service only). Also runs on suspend/hibernate resume.
#   - Retries serio bind up to 3 times (with a 2s initial recalibration pause) so transient
#     failures do not leave the touchpad unbound.
#
# Files written (when matching hardware is detected):
#   - /etc/udev/rules.d/99-smbus-pm.rules                  (keep detected i801_smbus device power/control=on)
#   - /etc/udev/hwdb.d/61-thinkpad-t15-touchpad.hwdb       (SynPS/2 resolution & fuzz for ThinkPad T15 Gen 1)
#   - /usr/local/sbin/thinkpad-touchpad-fix.sh             (safe SynSMBus-only serio reset & recalibration)
#   - /etc/systemd/system/thinkpad-touchpad-fix.service    (privileged oneshot triggered on login and resume)
#   - /etc/systemd/user/thinkpad-touchpad-fix-login.service (triggers system service on successful user login)
#   - /etc/polkit-1/rules.d/90-thinkpad-touchpad-fix.rules (allows active local wheel user to start/restart unit)
#   - /etc/libinput/local-overrides.quirks                 (pressure, palm, and thumb thresholds for RMI4 & SynPS/2)

set -euo pipefail

echo "==> [3/8] Configuring ThinkPad T15 Gen 1 touchpad (SMBus PM, boot/resume fix, libinput quirks)..."

TMP_STAGE_DIR="$(mktemp -d)"
cleanup_stage_dir() {
    rm -rf "$TMP_STAGE_DIR"
}
trap cleanup_stage_dir EXIT

INSTALLED_PATHS=()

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

    sudo install -d -m 0755 -o root -g root /etc/udev/rules.d /usr/local/sbin /etc/systemd/system /etc/systemd/user /etc/polkit-1/rules.d
    if [[ "${FORCE_TOUCHPAD_FIX:-0}" == "1" ]]; then
        cat > "${TMP_STAGE_DIR}/99-smbus-pm.rules" <<EOF
ACTION=="add|bind", SUBSYSTEM=="pci", DRIVER=="i801_smbus", KERNEL=="${SMBUS_PCI}", ATTR{power/control}="on"
EOF
    else
        cat > "${TMP_STAGE_DIR}/99-smbus-pm.rules" <<EOF
ACTION=="add|bind", SUBSYSTEM=="pci", DRIVER=="i801_smbus", KERNEL=="${SMBUS_PCI}", ATTR{[dmi/id]product_version}=="*ThinkPad T15 Gen 1*", ATTR{power/control}="on"
EOF
    fi
    sudo install -m 0644 -o root -g root "${TMP_STAGE_DIR}/99-smbus-pm.rules" /etc/udev/rules.d/99-smbus-pm.rules
    INSTALLED_PATHS+=(/etc/udev/rules.d/99-smbus-pm.rules)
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

    cat > "${TMP_STAGE_DIR}/thinkpad-touchpad-fix.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail

# Serialize concurrent triggers (e.g. login + resume + manual)
exec 9>/run/thinkpad-touchpad-fix.lock
flock -w 30 9 || exit 0

FORCE_REBIND=0
if [[ "\${1:-}" == "--force" || "\${1:-}" == "-f" ]]; then
    FORCE_REBIND=1
fi

${RUNTIME_DMI_GUARD}
EOF
    cat >> "${TMP_STAGE_DIR}/thinkpad-touchpad-fix.sh" <<'EOF'

# Keep Intel i801_smbus controllers awake so rmi_smbus does not drop on suspend/resume
for dev in /sys/bus/pci/drivers/i801_smbus/0000:*; do
    if [[ -w "$dev/power/control" ]]; then
        echo on > "$dev/power/control" || true
    fi
done

# Respect explicit kernel cmdline override disabling Synaptics InterTouch (SynPS/2 mode)
if [[ -r /proc/cmdline ]] && grep -qw 'psmouse\.synaptics_intertouch=0' /proc/cmdline; then
    exit 0
fi

# Wait until the Synaptics touchpad has BTN_TOUCH=0, BTN_LEFT=0, and zero evdev events for 1.5s
# (max 12s) so touching/resting on the pad never contaminates capacitive baseline calibration.
# Note: under FORCE_TOUCHPAD_FIX=1 on non-T15 hardware, prefers TM3471-020 and falls back to
# any Synaptics touchpad input device (excluding TrackPoint / pass-through).
wait_for_touchpad_idle() {
    [[ -x /usr/bin/python3 ]] || return 0
    /usr/bin/python3 - <<'PY' || true
import fcntl, glob, os, select, sys, time

dev_path = None
fallback_path = None
for name_file in sorted(glob.glob("/sys/class/input/event*/device/name")):
    try:
        with open(name_file) as f:
            name = f.read().strip()
        ev = os.path.basename(os.path.dirname(os.path.dirname(name_file)))
        candidate = f"/dev/input/{ev}"
        if not os.path.exists(candidate):
            continue
        if name == "Synaptics TM3471-020":
            dev_path = candidate
            break
        if fallback_path is None and name.startswith("Synaptics ") and "TrackPoint" not in name and "pass-through" not in name.lower():
            fallback_path = candidate
    except OSError:
        continue

if not dev_path:
    dev_path = fallback_path
if not dev_path:
    raise SystemExit(0)

# EVIOCGKEY(96): _IOR('E', 0x18, 96) = 0x80604518
# BTN_LEFT = 0x110 (byte 34, bit 0), BTN_TOUCH = 0x14a (byte 41, bit 2)
EVIOCGKEY_96 = 0x80604518
BTN_LEFT_BYTE, BTN_LEFT_MASK = 34, 1 << 0
BTN_TOUCH_BYTE, BTN_TOUCH_MASK = 41, 1 << 2

fd = os.open(dev_path, os.O_RDONLY | os.O_NONBLOCK)
try:
    deadline = time.monotonic() + 12.0
    idle_since = time.monotonic()
    timed_out = True
    last_pressed = False
    while time.monotonic() < deadline:
        r, _, _ = select.select([fd], [], [], 0.25)
        if r:
            try:
                while os.read(fd, 4096):
                    idle_since = time.monotonic()
            except BlockingIOError:
                pass
        key_bits = bytearray(96)
        fcntl.ioctl(fd, EVIOCGKEY_96, key_bits)
        last_pressed = bool(
            (key_bits[BTN_TOUCH_BYTE] & BTN_TOUCH_MASK)
            or (key_bits[BTN_LEFT_BYTE] & BTN_LEFT_MASK)
        )
        if last_pressed:
            idle_since = time.monotonic()
        elif time.monotonic() - idle_since >= 1.5:
            timed_out = False
            break
    if timed_out and last_pressed:
        print(
            f"WARNING: wait_for_touchpad_idle() timed out after 12s while BTN_TOUCH/BTN_LEFT still asserted on {dev_path}.",
            file=sys.stderr,
        )
finally:
    os.close(fd)
PY
}

declare -A NOTIFY_IDS=()

# Send a non-fatal desktop notification to active graphical user sessions (UID 1000..59999)
# so login, suspend/resume, and manual runs all display calibration status.
notify_users() {
    local timeout_ms="$1"
    local title="$2"
    local body="$3"
    local urgency="${4:-normal}"
    [[ -x /usr/bin/notify-send && -x /usr/bin/runuser ]] || return 0

    local bus uid user new_id
    local -a replace_args
    for bus in /run/user/*/bus; do
        [[ -S "$bus" ]] || continue
        uid="$(basename "$(dirname "$bus")")"
        [[ "$uid" =~ ^[0-9]+$ && "$uid" -ge 1000 && "$uid" -lt 60000 ]] || continue
        user="$(getent passwd "$uid" 2>/dev/null | cut -d: -f1 || true)"
        [[ -n "$user" ]] || continue

        replace_args=()
        if [[ -n "${NOTIFY_IDS[$uid]:-}" ]]; then
            replace_args=(-r "${NOTIFY_IDS[$uid]}")
        fi

        if [[ -x /usr/bin/timeout ]]; then
            new_id="$(/usr/bin/timeout -k 1 2 /usr/bin/runuser -u "$user" -- /usr/bin/env \
                XDG_RUNTIME_DIR="/run/user/${uid}" \
                DBUS_SESSION_BUS_ADDRESS="unix:path=${bus}" \
                /usr/bin/notify-send -p -a "Touchpad Fix" -u "$urgency" -t "$timeout_ms" \
                -h boolean:transient:true \
                -h string:x-canonical-private-synchronous:touchpad-fix \
                "${replace_args[@]}" \
                -- "$title" "$body" 2>/dev/null || true)"
        else
            new_id="$(/usr/bin/runuser -u "$user" -- /usr/bin/env \
                XDG_RUNTIME_DIR="/run/user/${uid}" \
                DBUS_SESSION_BUS_ADDRESS="unix:path=${bus}" \
                /usr/bin/notify-send -p -a "Touchpad Fix" -u "$urgency" -t "$timeout_ms" \
                -h boolean:transient:true \
                -h string:x-canonical-private-synchronous:touchpad-fix \
                "${replace_args[@]}" \
                -- "$title" "$body" 2>/dev/null || true)"
        fi
        new_id="${new_id//$'\r'/}"
        new_id="${new_id//$'\n'/}"
        if [[ "$new_id" =~ ^[0-9]+$ ]]; then
            NOTIFY_IDS["$uid"]="$new_id"
        fi
    done
}

UNBOUND_SERIO=""
rebind_on_signal() {
    trap - TERM HUP INT
    if [[ -n "${UNBOUND_SERIO:-}" && ! -e "/sys/bus/serio/drivers/psmouse/${UNBOUND_SERIO}" ]]; then
        echo "Interrupted during reset; rebinding ${UNBOUND_SERIO} to psmouse..." >&2
        local attempt
        for attempt in 1 2 3; do
            [[ -e "/sys/bus/serio/drivers/psmouse/${UNBOUND_SERIO}" ]] && break
            echo -n "$UNBOUND_SERIO" > /sys/bus/serio/drivers/psmouse/bind 2>/dev/null && break
            sleep 1
        done
    fi
    exit 1
}

# Dynamically locate the primary Synaptics psmouse serio port (exclude TrackPoint pass-through)
for serio in /sys/bus/serio/devices/serio*; do
    [[ -d "$serio" ]] || continue
    drv="$(basename "$(readlink -f "$serio/driver" 2>/dev/null || true)")"
    desc="$(cat "$serio/description" 2>/dev/null || true)"
    [[ "$desc" == *"pass-through"* ]] && continue

    # Safe recovery fallback: if an i8042 AUX port was left unbound (e.g. interrupted run),
    # bind it back to psmouse. Binding is safe and never triggers the SynPS/2 unbind crash.
    if [[ -z "$drv" && "$desc" == *"i8042 AUX port"* ]] && ! compgen -G "${serio}/serio*" > /dev/null; then
        serio_name="$(basename "$serio")"
        echo "Recovering unbound ${serio_name} (${desc}) by binding to psmouse..." >&2
        if [[ ! -e "/sys/bus/serio/drivers/psmouse/${serio_name}" ]]; then
            echo -n "$serio_name" > /sys/bus/serio/drivers/psmouse/bind 2>/dev/null || true
        fi
        udevadm settle --timeout=5 2>/dev/null || true
        drv="$(basename "$(readlink -f "$serio/driver" 2>/dev/null || true)")"
    fi

    [[ "$drv" == "psmouse" ]] || continue
    proto="$(cat "$serio/protocol" 2>/dev/null || true)"
    if [[ "$proto" == Syn* ]]; then
        serio_name="$(basename "$serio")"

        # CRITICAL SAFETY GUARD: Never unbind serio when proto == "SynPS/2".
        # Unbinding serio1 in SynPS/2 mode triggers a kernel NULL pointer dereference
        # in ps2_command+0x16/0x70 during asynchronous pass-through child teardown.
        if [[ "$proto" == "SynPS/2" ]]; then
            echo "Skipping serio rebind for ${serio_name}: proto is SynPS/2 (unsafe to unbind due to kernel ps2_command NULL dereference)." >&2
            break
        fi
        if [[ "$proto" != "SynSMBus" ]]; then
            echo "Skipping serio rebind for ${serio_name}: unsupported protocol '${proto}' (requires SynSMBus)." >&2
            break
        fi
        if compgen -G "${serio}/serio*" > /dev/null; then
            echo "Skipping serio rebind for ${serio_name}: direct PS/2 pass-through child port detected." >&2
            break
        fi

        if [[ -w /sys/module/psmouse/parameters/synaptics_intertouch ]]; then
            echo 1 > /sys/module/psmouse/parameters/synaptics_intertouch || true
        fi

        # Avoid redundant mid-session resets when already on SynSMBus with TM3471 active, unless --force
        if [[ "$FORCE_REBIND" -ne 1 ]] && \
           [[ -r /proc/bus/input/devices ]] && grep -q 'Name="Synaptics TM3471-020"' /proc/bus/input/devices; then
            break
        fi

        if [[ ! -e "/sys/bus/serio/drivers/psmouse/${serio_name}" ]]; then
            break
        fi

        # On cold boot (rmi4-00), run 2 clean reset passes (rmi4-00 -> rmi4-01 -> rmi4-02)
        # because the first post-boot SynSMBus reset leaves TM3471-020 on a high baseline
        # while the second reset reliably calibrates light touches.
        reset_passes=1
        warn_timeout_ms=15000
        if compgen -G "/sys/bus/i2c/drivers/rmi4_smbus/*/rmi4-00" > /dev/null; then
            reset_passes=2
            warn_timeout_ms=25000
        fi

        rebound_any=0
        aborted=0

        for ((pass = 1; pass <= reset_passes; pass++)); do
            notify_users "$warn_timeout_ms" "Recalibrating touchpad (Pass ${pass}/${reset_passes})" "Keep hands off touchpad for a few seconds..."

            # Wait until no finger is touching the pad before resetting capacitive baseline
            wait_for_touchpad_idle

            # Allow pending udev coldplug or resume probes (e.g. TrackPoint fn03) to settle first
            udevadm settle --timeout=5 2>/dev/null || true

            # Re-verify protocol and pass-through children right before unbind to prevent TOCTOU races
            proto="$(cat "$serio/protocol" 2>/dev/null || true)"
            if [[ "$proto" == "SynPS/2" || "$proto" != "SynSMBus" ]] || compgen -G "${serio}/serio*" > /dev/null; then
                echo "Skipping serio rebind for ${serio_name}: state changed before unbind (proto='${proto}')." >&2
                aborted=1
                break
            fi

            if [[ -e "/sys/bus/serio/drivers/psmouse/${serio_name}" ]]; then
                UNBOUND_SERIO="$serio_name"
                trap rebind_on_signal TERM HUP INT
                echo -n "$serio_name" > /sys/bus/serio/drivers/psmouse/unbind
                bound=0
                bind_err=""
                for attempt in 1 2 3; do
                    # Allow 2s on initial reset for full TM3471-020 ASIC capacitive baseline calibration
                    if [[ "$attempt" -eq 1 ]]; then
                        sleep 2
                    else
                        sleep 1
                    fi
                    if [[ -e "/sys/bus/serio/drivers/psmouse/${serio_name}" ]]; then
                        bound=1
                        break
                    fi
                    if bind_err="$(echo -n "$serio_name" > /sys/bus/serio/drivers/psmouse/bind 2>&1)"; then
                        bound=1
                        break
                    fi
                done
                UNBOUND_SERIO=""
                trap - TERM HUP INT
                if [[ "$bound" -ne 1 ]]; then
                    echo "WARNING: Failed to rebind ${serio_name} to psmouse after 3 attempts (${bind_err})." >&2
                    notify_users 6000 "Touchpad fix failed" "Failed to rebind ${serio_name} to psmouse after 3 attempts." "critical"
                    exit 1
                fi
                rebound_any=1
            fi

            if [[ "$pass" -lt "$reset_passes" ]]; then
                udevadm settle --timeout=5 2>/dev/null || true
                sleep 1
            fi
        done

        if [[ "$rebound_any" -eq 1 && "$aborted" -eq 0 ]]; then
            notify_users 2500 "Touchpad ready" "Touchpad calibration complete."
        fi
        break
    fi
done
EOF
    sudo install -m 0755 -o root -g root "${TMP_STAGE_DIR}/thinkpad-touchpad-fix.sh" /usr/local/sbin/thinkpad-touchpad-fix.sh
    INSTALLED_PATHS+=(/usr/local/sbin/thinkpad-touchpad-fix.sh)

    cat > "${TMP_STAGE_DIR}/thinkpad-touchpad-fix.service" <<'EOF'
[Unit]
Description=Fix ThinkPad T15 Gen 1 Synaptics rmi_smbus touchpad after login and resume
After=suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/thinkpad-touchpad-fix.sh --force

[Install]
WantedBy=suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target
EOF
    sudo install -m 0644 -o root -g root "${TMP_STAGE_DIR}/thinkpad-touchpad-fix.service" /etc/systemd/system/thinkpad-touchpad-fix.service
    INSTALLED_PATHS+=(/etc/systemd/system/thinkpad-touchpad-fix.service)

    # Trigger recalibration only on successful graphical login (not at boot or gdm-greeter)
    cat > "${TMP_STAGE_DIR}/thinkpad-touchpad-fix-login.service" <<'EOF'
[Unit]
Description=Trigger ThinkPad T15 Gen 1 touchpad recalibration after graphical login
After=graphical-session.target
PartOf=graphical-session.target
ConditionUser=!@system
ConditionGroup=wheel

[Service]
Type=oneshot
ExecStartPre=/usr/bin/sleep 3
ExecStart=/usr/bin/systemctl --no-ask-password start thinkpad-touchpad-fix.service

[Install]
WantedBy=graphical-session.target
EOF
    sudo install -m 0644 -o root -g root "${TMP_STAGE_DIR}/thinkpad-touchpad-fix-login.service" /etc/systemd/user/thinkpad-touchpad-fix-login.service
    INSTALLED_PATHS+=(/etc/systemd/user/thinkpad-touchpad-fix-login.service)

    # Narrowly scoped polkit rule allowing active local wheel users to start/restart only this unit
    cat > "${TMP_STAGE_DIR}/90-thinkpad-touchpad-fix.rules" <<'EOF'
// Allow active local wheel users to trigger ThinkPad T15 Gen 1 touchpad recalibration on login
polkit.addRule(function(action, subject) {
    if (action.id === "org.freedesktop.systemd1.manage-units" &&
        action.lookup("unit") === "thinkpad-touchpad-fix.service" &&
        (action.lookup("verb") === "start" || action.lookup("verb") === "restart") &&
        subject.local &&
        subject.active &&
        subject.isInGroup("wheel")) {
        return polkit.Result.YES;
    }
});
EOF
    sudo install -m 0644 -o root -g root "${TMP_STAGE_DIR}/90-thinkpad-touchpad-fix.rules" /etc/polkit-1/rules.d/90-thinkpad-touchpad-fix.rules
    INSTALLED_PATHS+=(/etc/polkit-1/rules.d/90-thinkpad-touchpad-fix.rules)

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

# --- 3. Install libinput pressure quirks (RMI4 & SynPS/2) and T15 Gen 1 SynPS/2 evdev hwdb ---
if [[ -r /proc/bus/input/devices ]] && grep -qE 'Name="(Synaptics TM3471-020|SynPS/2 Synaptics TouchPad)"' /proc/bus/input/devices; then
    echo "    Detected Synaptics touchpad; installing libinput pressure quirks and T15 Gen 1 evdev hwdb..."
    sudo install -d -m 0755 -o root -g root /etc/libinput /etc/udev/hwdb.d
    QUIRKS_FILE="/etc/libinput/local-overrides.quirks"
    QUIRKS_ORIG="${TMP_STAGE_DIR}/local-overrides.quirks.orig"
    QUIRKS_NEW="${TMP_STAGE_DIR}/local-overrides.quirks"

    if sudo test -f "$QUIRKS_FILE"; then
        sudo cat "$QUIRKS_FILE" > "$QUIRKS_ORIG"
    else
        : > "$QUIRKS_ORIG"
    fi

    /usr/bin/python3 - "$QUIRKS_ORIG" "$QUIRKS_NEW" <<'PY'
import re
import sys

orig_path, new_path = sys.argv[1], sys.argv[2]
with open(orig_path, "r", encoding="utf-8") as f:
    orig_text = f.read()

target_sections = {
    "Synaptics TM3471-020 Pressure Fix": (
        "[Synaptics TM3471-020 Pressure Fix]\n"
        "MatchName=Synaptics TM3471-020\n"
        "MatchUdevType=touchpad\n"
        "AttrPressureRange=6:4\n"
        "AttrPalmPressureThreshold=120\n"
        "AttrThumbPressureThreshold=60"
    ),
    "ThinkPad T15 Gen 1 SynPS/2 TouchPad Pressure Fix": (
        "[ThinkPad T15 Gen 1 SynPS/2 TouchPad Pressure Fix]\n"
        "MatchName=SynPS/2 Synaptics TouchPad\n"
        "MatchUdevType=touchpad\n"
        "MatchDMIModalias=dmi:*:svnLENOVO:*:pvrThinkPadT15Gen1:*\n"
        "AttrPressureRange=6:4\n"
        "AttrPalmPressureThreshold=120\n"
        "AttrThumbPressureThreshold=60"
    ),
}

section_re = re.compile(r"^\[([^\]]+)\]\s*$")
preamble_lines = []
sections = []  # list of (header_name, lines_including_header)
current_name = None
current_lines = []

for line in orig_text.splitlines():
    m = section_re.match(line)
    if m:
        if current_name is not None:
            sections.append((current_name, current_lines))
        current_name = m.group(1)
        current_lines = [line]
    else:
        if current_name is None:
            preamble_lines.append(line)
        else:
            current_lines.append(line)

if current_name is not None:
    sections.append((current_name, current_lines))

seen = set()
out_blocks = []
preamble_text = "\n".join(preamble_lines).strip("\n")
if preamble_text:
    out_blocks.append(preamble_text)

for name, lines in sections:
    if name in target_sections:
        if name not in seen:
            out_blocks.append(target_sections[name])
            seen.add(name)
    else:
        block_text = "\n".join(lines).strip("\n")
        if block_text:
            out_blocks.append(block_text)

for name, block in target_sections.items():
    if name not in seen:
        out_blocks.append(block)

result = "\n\n".join(out_blocks)
if result and not result.endswith("\n"):
    result += "\n"

with open(new_path, "w", encoding="utf-8") as f:
    f.write(result)
PY

    if ! sudo test -f "$QUIRKS_FILE" || ! cmp -s "$QUIRKS_ORIG" "$QUIRKS_NEW"; then
        if sudo test -f "$QUIRKS_FILE"; then
            sudo cp -a "$QUIRKS_FILE" "${QUIRKS_FILE}.bak"
        fi
        sudo install -m 0644 -o root -g root "$QUIRKS_NEW" "$QUIRKS_FILE"
        echo "    Updated ${QUIRKS_FILE}."
    else
        echo "    ${QUIRKS_FILE} already up to date (unchanged)."
    fi
    INSTALLED_PATHS+=("$QUIRKS_FILE")

    # Upstream 60-evdev.hwdb lacks ThinkPadT15Gen1 for SynPS/2 fallback; provide exact physical
    # resolution (100x68mm, matching T14 Gen 1) and minimal fuzz to prevent 0.25mm hysteresis.
    cat > "${TMP_STAGE_DIR}/61-thinkpad-t15-touchpad.hwdb" <<'EOF'
# Lenovo ThinkPad T15 Gen 1 (Synaptics TM3471-020 in SynPS/2 fallback mode)
evdev:name:SynPS/2 Synaptics TouchPad:dmi:*:svnLENOVO:*:pvrThinkPadT15Gen1:*
 EVDEV_ABS_00=::44:1
 EVDEV_ABS_01=::52:1
 EVDEV_ABS_35=::44:1
 EVDEV_ABS_36=::52:1
EOF
    sudo install -m 0644 -o root -g root "${TMP_STAGE_DIR}/61-thinkpad-t15-touchpad.hwdb" /etc/udev/hwdb.d/61-thinkpad-t15-touchpad.hwdb
    INSTALLED_PATHS+=(/etc/udev/hwdb.d/61-thinkpad-t15-touchpad.hwdb)
    sudo systemd-hwdb update
    if grep -q 'Name="SynPS/2 Synaptics TouchPad"' /proc/bus/input/devices; then
        sudo udevadm trigger --subsystem-match=input 2>/dev/null || true
    fi
else
    echo "    Skipping Synaptics libinput quirks and evdev hwdb (device not detected in /proc/bus/input/devices)."
fi

if [[ "${#INSTALLED_PATHS[@]}" -gt 0 ]] && command -v restorecon >/dev/null 2>&1; then
    sudo restorecon -v "${INSTALLED_PATHS[@]}"
fi

# --- 4. Apply recalibration and reload touchpad device once so libinput picks up quirks immediately ---
if [[ "$SERVICE_INSTALLED" -eq 1 ]]; then
    if [[ -r /proc/cmdline ]] && grep -qw 'psmouse\.synaptics_intertouch=0' /proc/cmdline; then
        echo "    SynPS/2 fallback mode active (psmouse.synaptics_intertouch=0); skipping SMBus reset."
    else
        echo "    Applying touchpad SMBus reset and recalibration (keep hands off touchpad for a few seconds)..."
    fi
    sudo systemctl start thinkpad-touchpad-fix.service
    sudo udevadm settle --timeout=5 2>/dev/null || sleep 1
fi
