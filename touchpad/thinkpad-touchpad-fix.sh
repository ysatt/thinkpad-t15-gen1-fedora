#!/usr/bin/env bash
# thinkpad-touchpad-fix.sh: SynSMBus-only serio reset & capacitive baseline recalibration for the
# Synaptics TM3471-020 touchpad on the Lenovo ThinkPad T15 Gen 1.
#
# Installed to /usr/local/sbin/thinkpad-touchpad-fix.sh by steps/03-touchpad-fix.sh and run as root
# by thinkpad-touchpad-fix.service (after graphical login and suspend/hibernate resume).
#
# Usage: thinkpad-touchpad-fix.sh [--force|-f]
#   --force   Reset even if the TM3471-020 input device is already present.
#
# Optional config: /etc/thinkpad-touchpad-fix.conf
#   SKIP_DMI_CHECK=1   Run on hardware other than ThinkPad T15 Gen 1 (set by FORCE_TOUCHPAD_FIX=1).

set -euo pipefail

CONF_FILE="/etc/thinkpad-touchpad-fix.conf"
PSMOUSE_DRV="/sys/bus/serio/drivers/psmouse"

FORCE_REBIND=0
if [[ "${1:-}" == "--force" || "${1:-}" == "-f" ]]; then
    FORCE_REBIND=1
fi

# Guard in case the OS drive is moved/cloned to non-T15 hardware (unless explicitly overridden)
skip_dmi_check=0
if [[ -r "$CONF_FILE" ]] && grep -qE '^[[:space:]]*SKIP_DMI_CHECK=1[[:space:]]*$' "$CONF_FILE"; then
    skip_dmi_check=1
fi
if [[ "$skip_dmi_check" -ne 1 ]]; then
    dmi_version="$(cat /sys/class/dmi/id/product_version 2>/dev/null || true)"
    if [[ "$dmi_version" != *"ThinkPad T15 Gen 1"* ]]; then
        exit 0
    fi
fi

# Prevent concurrent login, resume, and manual runs from racing across unbind/bind
exec 9>/run/thinkpad-touchpad-fix.lock
if ! flock -w 60 9; then
    echo "WARNING: Timed out waiting 60s for lock; skipping concurrent run." >&2
    exit 0
fi

# Keep Intel i801_smbus controllers awake so rmi_smbus does not drop on suspend/resume
for dev in /sys/bus/pci/drivers/i801_smbus/0000:*; do
    if [[ -w "$dev/power/control" ]]; then
        echo on > "$dev/power/control" || true
    fi
done

# Respect effective kernel parameter disabling Synaptics InterTouch (SynPS/2 mode)
if [[ "$(cat /sys/module/psmouse/parameters/synaptics_intertouch 2>/dev/null || true)" == "0" ]]; then
    exit 0
fi

# Print the driver name bound to a serio device (empty if unbound)
serio_driver() {
    local serio="$1"
    if [[ -L "$serio/driver" ]]; then
        basename "$(readlink -e "$serio/driver" 2>/dev/null || true)"
    fi
}

is_bound_to_psmouse() {
    [[ -e "${PSMOUSE_DRV}/$1" ]]
}

# Write a serio name to psmouse bind/unbind; on failure, print the kernel error to stdout
psmouse_write() {
    local op="$1" name="$2"
    { echo -n "$name" > "${PSMOUSE_DRV}/${op}"; } 2>&1
}

# Wait until Synaptics touchpad has BTN_TOUCH=0, BTN_LEFT=0, and zero evdev events for 1.5s
# (max 12s) so touching/resting on the pad does not contaminate capacitive baseline calibration.
wait_for_touchpad_idle() {
    [[ -x /usr/bin/python3 ]] || return 0
    /usr/bin/python3 - <<'PY' 9>&- || true
import fcntl, glob, os, select, sys, time

dev_path = None
fallback_path = None
for name_file in sorted(glob.glob("/sys/class/input/event*/device/name")):
    try:
        with open(name_file, "r", encoding="utf-8", errors="ignore") as f:
            name = f.read().strip()
    except OSError:
        continue
    ev = os.path.basename(os.path.dirname(os.path.dirname(name_file)))
    candidate = f"/dev/input/{ev}"
    if not os.path.exists(candidate):
        continue
    if name == "Synaptics TM3471-020":
        dev_path = candidate
        break
    if (
        fallback_path is None
        and name.startswith("Synaptics ")
        and "TrackPoint" not in name
        and "pass-through" not in name.lower()
    ):
        fallback_path = candidate

dev_path = dev_path or fallback_path
if not dev_path:
    raise SystemExit(0)

# EVIOCGKEY(96): _IOR('E', 0x18, 96) = 0x80604518
# BTN_LEFT  = 0x110 (272): byte 34, bit 0
# BTN_TOUCH = 0x14a (330): byte 41, bit 2
EVIOCGKEY_96 = 0x80604518
BTN_LEFT_BYTE, BTN_LEFT_MASK = 34, 1 << 0
BTN_TOUCH_BYTE, BTN_TOUCH_MASK = 41, 1 << 2

try:
    fd = os.open(dev_path, os.O_RDONLY | os.O_NONBLOCK)
except OSError:
    raise SystemExit(0)

try:
    deadline = time.monotonic() + 12.0
    idle_since = time.monotonic()
    timed_out = True
    last_pressed = False
    device_lost = False
    while time.monotonic() < deadline:
        r, _, _ = select.select([fd], [], [], 0.25)
        if r:
            try:
                while True:
                    chunk = os.read(fd, 4096)
                    if not chunk:
                        device_lost = True
                        break
                    idle_since = time.monotonic()
            except BlockingIOError:
                pass
            except OSError:
                device_lost = True
        if device_lost:
            sys.stderr.write("WARNING: touchpad input device disappeared during idle wait; proceeding with reset.\n")
            timed_out = False
            break
        key_bits = bytearray(96)
        try:
            fcntl.ioctl(fd, EVIOCGKEY_96, key_bits)
        except OSError:
            timed_out = False
            break
        last_pressed = bool(
            (key_bits[BTN_TOUCH_BYTE] & BTN_TOUCH_MASK)
            or (key_bits[BTN_LEFT_BYTE] & BTN_LEFT_MASK)
        )
        if last_pressed:
            idle_since = time.monotonic()
        elif time.monotonic() - idle_since >= 1.5:
            timed_out = False
            break
    if timed_out:
        reason = "touch/click still active" if last_pressed else "recent input activity did not settle"
        sys.stderr.write(
            f"WARNING: wait_for_touchpad_idle timed out after 12s ({reason}); proceeding with reset.\n"
        )
finally:
    os.close(fd)
PY
}

# Track notification IDs per UID so GNOME Shell replaces banners cleanly via -p / -r
declare -A NOTIFY_IDS=()

# Send a non-fatal desktop notification to active graphical user sessions (UID 1000..59999)
notify_users() {
    local timeout_ms="$1"
    local title="$2"
    local body="$3"
    local urgency="${4:-normal}"
    [[ -x /usr/bin/notify-send && -x /usr/bin/runuser ]] || return 0

    local bus uid user existing_id new_id
    local -a notify_args runner
    for bus in /run/user/*/bus; do
        [[ -S "$bus" ]] || continue
        uid="$(basename "$(dirname "$bus")")"
        [[ "$uid" =~ ^[0-9]+$ && "$uid" -ge 1000 && "$uid" -lt 60000 ]] || continue
        user="$(getent passwd "$uid" 2>/dev/null | cut -d: -f1 | head -n 1 || true)"
        [[ -n "$user" ]] || continue

        existing_id="${NOTIFY_IDS[$uid]:-}"
        notify_args=(
            -a "Touchpad Fix"
            -u "$urgency"
            -t "$timeout_ms"
            -p
            -h boolean:transient:true
            -h string:x-canonical-private-synchronous:touchpad-fix
        )
        if [[ "$existing_id" =~ ^[0-9]+$ && "$existing_id" -gt 0 ]]; then
            notify_args+=(-r "$existing_id")
        fi

        runner=()
        if [[ -x /usr/bin/timeout ]]; then
            runner=(/usr/bin/timeout -k 1 2)
        fi
        new_id="$("${runner[@]}" /usr/bin/runuser -u "$user" -- /usr/bin/env \
            XDG_RUNTIME_DIR="/run/user/${uid}" \
            DBUS_SESSION_BUS_ADDRESS="unix:path=${bus}" \
            /usr/bin/notify-send "${notify_args[@]}" -- "$title" "$body" 9>&- 2>/dev/null || true)"
        new_id="${new_id//$'\r'/}"
        new_id="${new_id//$'\n'/}"
        if [[ "$new_id" =~ ^[0-9]+$ && "$new_id" -gt 0 ]]; then
            NOTIFY_IDS[$uid]="$new_id"
        fi
    done
}

# Name of the serio port currently between unbind and successful rebind (empty otherwise).
# The EXIT trap rebinds it on ANY exit path (signals, set -e failures, explicit exit).
ACTIVE_SERIO_NAME=""
restore_binding() {
    [[ -n "${ACTIVE_SERIO_NAME:-}" ]] || return 0
    is_bound_to_psmouse "$ACTIVE_SERIO_NAME" && return 0
    local attempt err=""
    for attempt in 1 2 3; do
        sleep 1 || true
        is_bound_to_psmouse "$ACTIVE_SERIO_NAME" && return 0
        if err="$(psmouse_write bind "$ACTIVE_SERIO_NAME")"; then
            return 0
        fi
    done
    echo "WARNING: Exiting while ${ACTIVE_SERIO_NAME} unbound; failed to rebind: ${err}" >&2
}
on_exit() {
    local rc=$?
    trap '' TERM HUP INT
    restore_binding
    exit "$rc"
}
trap on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Recovery fallback: if a non-pass-through i8042 AUX port was left unbound by an earlier failed
# or interrupted run, safely bind it back to psmouse (binding is safe; never unbind unless SynSMBus).
for serio in /sys/bus/serio/devices/serio*; do
    [[ -d "$serio" ]] || continue
    [[ -z "$(serio_driver "$serio")" ]] || continue
    desc="$(cat "$serio/description" 2>/dev/null || true)"
    [[ "$desc" == *"pass-through"* ]] && continue
    if [[ "$desc" == *"i8042 AUX port"* ]]; then
        serio_name="$(basename "$serio")"
        if rec_err="$(psmouse_write bind "$serio_name")"; then
            echo "Recovered previously unbound ${serio_name} by binding to psmouse." >&2
            udevadm settle --timeout=5 2>/dev/null || sleep 1
        elif ! is_bound_to_psmouse "$serio_name"; then
            echo "WARNING: Failed to recover unbound ${serio_name}: ${rec_err}" >&2
        fi
        break
    fi
done

# Dynamically locate the primary Synaptics psmouse serio port (exclude TrackPoint pass-through)
for serio in /sys/bus/serio/devices/serio*; do
    [[ -d "$serio" ]] || continue
    [[ "$(serio_driver "$serio")" == "psmouse" ]] || continue
    desc="$(cat "$serio/description" 2>/dev/null || true)"
    proto="$(cat "$serio/protocol" 2>/dev/null || true)"
    [[ "$desc" == *"pass-through"* ]] && continue
    [[ "$proto" == Syn* ]] || continue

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

    # Avoid redundant mid-session resets when already on SynSMBus with TM3471 active, unless --force
    if [[ "$FORCE_REBIND" -ne 1 ]] && \
       [[ -r /proc/bus/input/devices ]] && grep -q 'Name="Synaptics TM3471-020"' /proc/bus/input/devices; then
        break
    fi

    # On cold boot (rmi4-00), run 2 clean reset passes (rmi4-00 -> rmi4-01 -> rmi4-02)
    # because the first post-boot SynSMBus reset leaves TM3471-020 on a high baseline
    # while the second reset reliably calibrates light touches.
    reset_passes=1
    notify_timeout_ms=15000
    if compgen -G "/sys/bus/i2c/drivers/rmi4_smbus/*/rmi4-00" > /dev/null; then
        reset_passes=2
        notify_timeout_ms=25000
    fi

    rebound_any=0
    aborted=0
    degraded=0
    post_proto=""

    for ((pass = 1; pass <= reset_passes; pass++)); do
        if [[ "$reset_passes" -gt 1 ]]; then
            notify_users "$notify_timeout_ms" "Recalibrating touchpad (pass ${pass}/${reset_passes})" "Keep hands off touchpad for a few seconds..."
        else
            notify_users "$notify_timeout_ms" "Recalibrating touchpad" "Keep hands off touchpad for a few seconds..."
        fi

        # Settle pending udev/probe activity BEFORE idle wait so eventX exists and unbind runs immediately after idle
        udevadm settle --timeout=5 2>/dev/null || true

        # Wait until no finger or click is active before resetting capacitive baseline
        wait_for_touchpad_idle

        # Re-verify protocol and pass-through children right before unbind to prevent TOCTOU races
        proto="$(cat "$serio/protocol" 2>/dev/null || true)"
        if [[ "$proto" != "SynSMBus" ]] || compgen -G "${serio}/serio*" > /dev/null; then
            echo "Skipping serio rebind for ${serio_name}: state changed before unbind (proto='${proto}')." >&2
            aborted=1
            notify_users 4000 "Touchpad recalibration skipped" "Protocol changed to '${proto:-unknown}'."
            break
        fi

        if ! is_bound_to_psmouse "$serio_name"; then
            echo "Skipping serio rebind for ${serio_name}: device was unbound before reset." >&2
            aborted=1
            notify_users 4000 "Touchpad recalibration skipped" "${serio_name} was unbound before reset."
            break
        fi

        ACTIVE_SERIO_NAME="$serio_name"
        if ! unbind_err="$(psmouse_write unbind "$serio_name")"; then
            ACTIVE_SERIO_NAME=""
            echo "WARNING: Failed to unbind ${serio_name}: ${unbind_err}" >&2
            notify_users 6000 "Touchpad fix failed" "Failed to unbind ${serio_name}." "critical"
            exit 1
        fi

        bound=0
        bind_err=""
        for attempt in 1 2 3; do
            # Allow 2s on initial reset for full TM3471-020 ASIC capacitive baseline calibration
            if [[ "$attempt" -eq 1 ]]; then
                sleep 2
            else
                sleep 1
            fi
            if is_bound_to_psmouse "$serio_name"; then
                bound=1
                break
            fi
            if bind_err="$(psmouse_write bind "$serio_name")"; then
                bound=1
                break
            fi
        done

        if [[ "$bound" -ne 1 ]]; then
            # Leave ACTIVE_SERIO_NAME set so the EXIT trap makes one final rebind attempt
            echo "WARNING: Failed to rebind ${serio_name} to psmouse after 3 attempts: ${bind_err}" >&2
            notify_users 6000 "Touchpad fix failed" "Failed to rebind ${serio_name} to psmouse after 3 attempts." "critical"
            exit 1
        fi
        ACTIVE_SERIO_NAME=""
        rebound_any=1

        # Verify the rebound device came back in SynSMBus mode (not SynPS/2 fallback)
        udevadm settle --timeout=5 2>/dev/null || true
        post_proto="$(cat "$serio/protocol" 2>/dev/null || true)"
        if [[ "$post_proto" != "SynSMBus" ]]; then
            echo "WARNING: ${serio_name} rebound as '${post_proto:-unknown}' instead of SynSMBus; reboot to restore SMBus mode." >&2
            degraded=1
            break
        fi

        if [[ "$pass" -lt "$reset_passes" ]]; then
            sleep 1
        fi
    done

    if [[ "$degraded" -eq 1 ]]; then
        notify_users 10000 "Touchpad recalibration degraded" "Rebound as '${post_proto:-unknown}' instead of SynSMBus. Reboot to restore SMBus mode." "critical"
    elif [[ "$rebound_any" -eq 1 && "$aborted" -eq 0 ]]; then
        notify_users 2500 "Touchpad ready" "Touchpad calibration complete."
    fi
    break
done
