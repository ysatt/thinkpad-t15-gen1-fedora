# ThinkPad T15 Gen 1 Touchpad Light-Touch & RMI4 SMBus Technical Reference

This document is a complete engineering reference for diagnosing, maintaining, and upstreaming fixes for the Synaptics `TM3471-020` touchpad light-touch registration issue on the **Lenovo ThinkPad T15 Gen 1** running **Fedora Linux (GNOME Wayland)**.

It captures the exact hardware/firmware topology, everything that has already been empirically ruled out, the confirmed root cause, a critical Linux kernel NULL pointer dereference in `psmouse` (`SynPS/2` mode), why `SynPS/2` fallback felt sluggish, how the current workaround in [`steps/03-touchpad-fix.sh`](../steps/03-touchpad-fix.sh) works, and a playbook for future debugging and upstream kernel/systemd bug reports.

---

## 1. Hardware, Firmware, and Software Environment

| Component | Exact Value / Details |
| :--- | :--- |
| **Machine** | Lenovo ThinkPad T15 Gen 1 (`product_name=20S7S3WW00`, `product_version=ThinkPad T15 Gen 1`, DMI `pvrThinkPadT15Gen1`) |
| **BIOS / EC** | BIOS `N2XET46W (1.36 )` (`06/02/2026`), EC `N2XHT27W` |
| **DMI Modalias** | `dmi:bvnLENOVO:bvrN2XET46W(1.36):bd06/02/2026:br1.36:efr1.17:svnLENOVO:pn20S7S3WW00:pvrThinkPadT15Gen1:...` |
| **Touchpad** | Synaptics `TM3471-020` (`firmware_id=PNP: LEN2068 PNP0f13`), fw `10.32`, fw id `3972349`, board id `3471`, package id `2559.0001`, bootloader `V8.5` |
| **Touchpad Capabilities** | `caps: 0xf014a3/0x940300/0x12e800/0x500000`; coordinates `x [1266..5678]`, `y [1162..4694]` (span `4412 x 3532`, physical ~100 x 68 mm, `44 x 52` units/mm) |
| **RMI4 Functions (`7-002c`)** | `fn01` (`rmi4_f01`), `fn03` (`rmi4_f03`, PS/2 pass-through), `fn12` (`rmi4_f12`, 2D touch), `fn34` (`rmi4_f34`, firmware), `fn3a` (`rmi4_f3a`, buttons), `fn54` (unbound), `fn55` (`rmi4_f55`) |
| **TrackPoint** | `TPPS/2 Elan TrackPoint` (fw `0x11`, buttons `3/3`) via RMI4 PS/2 pass-through (`rmi4-XX.fn03/serioN`) in SMBus mode, or `serio1/serio2` (`isa0060/serio1/input0`) in PS/2 mode |
| **OS & Kernels** | Fedora 45, kernels `7.3.6-300.fc45.x86_64` (active) and `7.2.11-300.fc45.x86_64` (installed) |
| **Desktop & Input Stack** | GNOME Shell / Mutter 51.1 on Wayland, `libinput`, `libinput-config` (`/etc/ld.so.preload` + `/etc/libinput.conf` with `override-compositor=enabled`, `scroll-factor=0.4`) |
| **Power Management** | `TuneD` + `tuned-ppd` (active profile `throughput-performance`) |
| **LVFS / `fwupdmgr`** | Synaptics touchpad is not exposed in `fwupdmgr get-devices`; no LVFS firmware update is available |

### Bus Topology (Default `SynSMBus` Mode)

```text
i8042 AUX port (IRQ 12)
  └── serio1 (psmouse [built-in in vmlinux], proto=SynSMBus, synaptics_intertouch=1)
        └── devlink consumer: i2c:7-002c
              └── PCI 0000:00:1f.4 (Intel i801_smbus, IRQ 16, power/control=on)
                    └── i2c-7 / 7-002c (rmi4_smbus -> rmi_smbus.ko.xz + rmi_core.ko.xz)
                          └── rmi4-XX (rmi4_physical)
                                ├── input: "Synaptics TM3471-020" (PROP=0x5: POINTER | BUTTONPAD, true 5-finger MT)
                                └── rmi4-XX.fn03 -> serioN -> psmouse -> "TPPS/2 Elan TrackPoint"
```

Important boot-time note: `psmouse` is compiled **built-in** into `vmlinux` (`modinfo psmouse` reports `filename: (builtin)`), not a loadable `.ko` module. Consequently:
1. `/etc/modprobe.d/*.conf` options for `psmouse` are ignored at boot; only kernel command-line arguments (`psmouse.synaptics_intertouch=0|1`) or runtime sysfs writes (`/sys/module/psmouse/parameters/synaptics_intertouch`) take effect.
2. During early initramfs boot, `i801_smbus` is not loaded yet, so `psmouse` initially probes `serio1` as `SynPS/2` (`SMbus companion is not ready yet`) with child `serio2` (`TPPS/2 Elan TrackPoint`). Once `i801_smbus` probes in real root, `psmouse_smbus_notifier_call()` triggers `serio_rescan(serio1)`, transitioning `serio1` to `SynSMBus` and creating `rmi4-00`.

---

## 2. Symptoms and What Was Ruled Out

### Symptom
In default `SynSMBus` (`rmi4_smbus`) mode after a cold boot or reboot:
- Pointer movement with a firm finger is smooth and responsive.
- Light touches and light tap-to-click gestures **do not register at all**.
- Only firm/hard presses (`Z = 20..59`) register as touch contacts.

### Hypotheses Empirically Ruled Out

1. **Ruled out `libinput`, quirks, GNOME Shell, and `libinput-config`**:
   - Running `sudo libinput measure touchpad-pressure` reads raw `EV_ABS` events (`ABS_MT_TRACKING_ID >= 0`, `ABS_MT_PRESSURE`) directly through `libevdev`, independent of `AttrPressureRange` or GNOME settings.
   - During the broken state, light taps produced **zero rows** in `libinput measure touchpad-pressure` (zero kernel `evdev` events emitted at all). Only firm presses appeared, starting around `Z = 20..59`.
   - `/etc/libinput/local-overrides.quirks` (`AttrPressureRange=6:4`) cannot lower a threshold below what the kernel/ASIC never emits.

2. **Ruled out `rmi_core` kernel driver pressure filtering**:
   - Disassembly of `rmi_f12_attention` and `rmi_2d_sensor_abs_report` in `rmi_core.ko.xz` confirmed there is **zero Z/pressure filtering** in the Linux RMI4 driver.
   - Any object slot where `buf[0] & 0x07 != 0` (i.e. `type != RMI_2D_OBJECT_NONE`) is forwarded unconditionally to the input subsystem. When `libinput measure touchpad-pressure` sees nothing, the touchpad ASIC itself is returning `type == 0` (`RMI_2D_OBJECT_NONE`).

3. **Ruled out `i801_smbus` PCI runtime PM (while `99-smbus-pm.rules` is active), `TuneD`, and AC vs. battery power**:
   - `/sys/bus/pci/drivers/i801_smbus/0000:00:1f.4/power/control` remains `on`, `runtime_status=active`, and `runtime_suspended_time=0` across the entire boot (via `/etc/udev/rules.d/99-smbus-pm.rules`). This proves `i801_smbus` runtime PM is not the cause of the light-touch bug while `99-smbus-pm.rules` is active (it does not prove that removing `99-smbus-pm.rules` would be harmless across suspend/resume).
   - `7-002c/power/runtime_status` and `serio1/power/runtime_status` are both `unsupported`.
   - `TuneD` (`throughput-performance`) does not touch `i801_smbus`, I2C, or `serio` power states, and testing on AC vs. battery power showed no difference.

4. **Ruled out a `7.2.11` to `7.3.6` Linux kernel regression**:
   - Comparing `7.2.11-300.fc45.x86_64` and `7.3.6-300.fc45.x86_64` showed zero functional diff in `rmi_smbus.ko` and only an unrelated `x_mm`/`y_mm` guard in `rmi_core.ko`. Boot behavior and kernel messages are identical on both kernels.

---

## 3. Root Cause Deep Dive

### 3.1 Firmware-Level Light-Touch Suppression in `SynSMBus` Mode
In `SynSMBus` (`rmi4_smbus`) mode, the Synaptics `TM3471-020` ASIC/firmware suppresses light contacts (`Z < ~20`) internally before emitting RMI4 F12 touch reports (reporting `RMI_2D_OBJECT_NONE` / `type == 0`). In contrast, when switched to legacy `SynPS/2` (`psmouse.synaptics_intertouch=0`), the exact same physical sensor streams light touches reliably.

### 3.2 Linux RMI4 Driver Limitations (`rmi_smbus` and `rmi_core`)
Disassembly and source analysis of kernel `7.3.6-300.fc45.x86_64` (`rmi_smbus.ko.xz` and `rmi_core.ko.xz`) confirmed three driver constraints:

1. **`rmi_smb_reset()` does not send an RMI4 F01 software reset (`CMD0 = 0x01`)**:
   - Disassembly of `rmi_smb_reset` shows it only calls `rmi_smb_clear_state()` followed by `rmi_smb_enable_smbus_mode()` (tail-call). It intentionally omits F01 `CMD0=0x01` over SMBus to avoid PS/2-vs-SMBus transport races.
   - As a result, probing `rmi4_smbus` does not force an RMI4-level ASIC reset or baseline re-zero (`ReZero`).

2. **`rmi_f01_probe` leaves F01 power management and F12 thresholds at firmware defaults**:
   - F01 `power_management` remains at firmware defaults (`nosleep = 0`, meaning Doze mode is enabled, with default `doze_interval` and `wakeup_threshold`).
   - Neither `rmi_core` nor `rmi_smbus` exposes any module parameter or sysfs attribute for `nosleep`, `doze_interval`, `wakeup_threshold`, `rezero`, or F12 sensitivity thresholds (only `rmi_core.debug_flags`).
   - Disassembly of `rmi_f01_resume` confirms the driver caches `f01->device_control.ctrl0` and `old_nosleep` in kernel memory and writes `ctrl0` back to the ASIC on resume, so any out-of-band userspace F01 register write would be overwritten after suspend/resume.

3. **F12 descriptor warnings on every probe**:
   - Every `rmi4_physical` probe logs:
     ```text
     rmi4_physical rmi4-XX: rmi_read_register_desc: Register 9 has 0 size, ignoring it
     rmi4_physical rmi4-XX: rmi_read_register_desc: Failed to parse register 10 descriptor, ignoring it
     ```
   - This indicates partially non-standard F12 control/data register descriptors on the `TM3471-020` firmware (`fw id: 3972349`).

### 3.3 Empirical 5-Boot Pattern (`rmi4-00` vs. `rmi4-01` vs. `rmi4-02`) and Baseline Contamination
A clean, hands-off `psmouse` unbind/rebind in `SynSMBus` mode causes `psmouse_connect` -> `synaptics_init_smbus()` to send a PS/2 reset (`0xFF` via `psmouse_reset()`) before re-entering SMBus mode, forcing the TM3471-020 ASIC to recalibrate its capacitive zero baseline.

However, detailed log analysis across five consecutive reboots revealed two crucial empirical findings:

| Boot | `rmi4-00` (Boot) | `rmi4-01` (1st Unbind/Bind) | `rmi4-02` (2nd Unbind/Bind) | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `22:01` | Failed | Failed (pre-GDM, `22:01:21..23`) | Not run | Raced `rmi4-00` TrackPoint probe and GDM |
| `22:20` | Failed | Failed (mid-login, `22:20:43..45`) | **Worked** (manual, `22:41:12`) | `After=display-manager.service` ran during login |
| `23:02` | Failed | Failed (pre-GDM, `23:02:38..41`, hands off) | Not run | Ran cleanly before GDM started; still failed |
| `23:14` | Failed | Failed (post-login, `23:14:53..56`) | Not run | Ran 3-6s after desktop appeared via user login unit |
| `23:15` | Failed | Failed (post-login, `23:16:18..21`) | **Worked** (manual `run0`, `23:17:14..17`) | Kernel & `gnome-shell` logs for `rmi4-01` and `rmi4-02` were byte-for-byte identical (~2.9s each) |

Two interacting causes explain this pattern:
1. **First vs. second post-boot reset**: Across all 5 boots (including pre-GDM hands-off boots `22:01` and `23:02` and post-login boots `23:14` and `23:15`), the initial transition `rmi4-00 -> rmi4-01` failed 5/5 times, whereas the second reset (`rmi4-01 -> rmi4-02`) succeeded 2/2 times (`22:41` and `23:17`).
2. **Touchpad contact during `psmouse_reset()` contaminates baseline calibration**: If a finger or palm touches or rests near the surface while the TM3471-020 ASIC is executing its ~500-1000 ms reset calibration, that capacitance is baked into the zero baseline, leaving the touchpad with an artificially high threshold. Running a silent rebind 3-6 seconds after login (right when the user reaches for the pad to test it) guarantees contamination unless the script waits for the pad to be completely untouched and notifies the user.

---

## 4. Critical Kernel Oops Bug (`ps2_command+0x16/0x70` NULL Pointer Dereference)

**CRITICAL SAFETY CONSTRAINT: NEVER unbind `serio1` when `protocol == "SynPS/2"`.**

### Exact Trigger
Unbinding `serio1` via `/sys/bus/serio/drivers/psmouse/unbind` while `serio1` is in `SynPS/2` mode (`synaptics_intertouch=0`) with the Synaptics PS/2 pass-through child port (`serio2`, `SERIO_PS_PSTHRU`, bound to `TPPS/2 Elan TrackPoint`) attached triggers a reproducible kernel NULL pointer dereference in `7.3.6-300.fc45.x86_64`.

### Kernel Crash Trace (Captured from Boot `-1`, `22:16:46`)
```text
BUG: kernel NULL pointer dereference, address: 0000000000000000
#PF: supervisor read access in kernel mode
#PF: error_code(0x0000) - not-present page
Oops: Oops: 0000 [#1] SMP NOPTI
CPU: 1 UID: 0 PID: 631 Comm: kworker/1:2 Not tainted 7.3.6-300.fc45.x86_64 #1 PREEMPT(lazy)
Hardware name: LENOVO 20S7S3WW00/20S7S3WW00, BIOS N2XET46W (1.36 ) 06/02/2026
Workqueue: events_long serio_handle_event
RIP: 0010:ps2_command+0x16/0x70
CR2: 0000000000000000  RDI: 0000000000000000  RBX: 0000000000000000  R13: fffffffffffffff0
Call Trace:
 psmouse_deactivate+0x22/0x90
 psmouse_disconnect+0x19e/0x210
 serio_driver_remove+0x3e/0x60
 device_release_driver_internal+0x191/0x240
 serio_disconnect_port+0x75/0xb0
 serio_handle_event+0x189/0x2f0
```

### Failure Mechanism
1. When `serio1` is unbound in `SynPS/2` mode, `psmouse_disconnect()` on `serio1` clears `serio1->drvdata = NULL` (and tears down `serio1`'s `psmouse` state) before the asynchronous workqueue (`serio_handle_event` on `events_long`) finishes disconnecting the child pass-through port `serio2` (`SERIO_PS_PSTHRU`).
2. When `serio_handle_event` runs `serio_disconnect_port()` -> `psmouse_disconnect()` on the child TrackPoint port `serio2`, `psmouse_disconnect()` dereferences `serio->parent->drvdata` (which is now `NULL`), computes `parent_psmouse = NULL` (passing `R13 = -0x10` / `RDI = 0x0`) into `psmouse_deactivate()` -> `ps2_command(NULL, ...)`, faulting at `ps2_command+0x16/0x70` (`CR2 = 0x0`).
3. The `kworker` thread dies holding locks / with IRQs disabled, leaving the `unbind` caller wedged indefinitely in uninterruptible sleep (`Ds+`) until a hard reboot.

### Why `SynSMBus` Mode Does Not Trigger This Oops
In `SynSMBus` mode, `serio1` has **no direct child `serio*` pass-through port** under `/sys/bus/serio/devices/serio1/` (only `consumer:i2c:7-002c`). The TrackPoint pass-through `serioN` is a child of `rmi4-XX.fn03` and is torn down synchronously via `i2c_unregister_device()` inside `psmouse_smbus_disconnect()`.

### Security Assessment
Writing to `/sys/bus/serio/drivers/psmouse/unbind` requires root privileges (`CAP_SYS_ADMIN`), so this is a local root-only DoS / kernel lifetime bug, not an unprivileged privilege escalation. It is a clean, reproducible upstream kernel bug worth reporting to `linux-input@vger.kernel.org`.

---

## 5. Why `SynPS/2` Mode (`synaptics_intertouch=0`) Felt Sloppy and How to Tune It

Switching to legacy PS/2 mode (`psmouse.synaptics_intertouch=0` on the kernel command line) makes light touches register reliably because the ASIC uses its legacy PS/2 touch-detection path instead of RMI4 over SMBus. However, out of the box on Fedora 45, `SynPS/2` felt sluggish and sloppy for four concrete reasons:

1. **Missing `ThinkPadT15Gen1` entry in `/usr/lib/udev/hwdb.d/60-evdev.hwdb`**:
   - Upstream `60-evdev.hwdb` includes entries for `ThinkPadT490`, `ThinkPadT14Gen1`, and `ThinkPadT15gGen1` (`44 x 52` or `44 x 50` units/mm), but omits `ThinkPadT15Gen1`. Without it, `SynPS/2` lacks accurate physical resolution and aspect ratio.
2. **`fuzz=0` triggers 0.25 mm `libinput` software hysteresis**:
   - Because `ext_cap_0c = 0x12e800` does not set `SYN_CAP_REDUCED_FILTER` and `fuzz=0` in `SynPS/2` mode, `libinput`'s `tp_init_hysteresis()` enables a 0.25 mm deadzone/hysteresis margin when jitter is detected, making small pointer corrections feel sticky and laggy.
   - Setting minimal fuzz (`EVDEV_ABS_00=::44:1`, `EVDEV_ABS_01=::52:1`, `EVDEV_ABS_35=::44:1`, `EVDEV_ABS_36=::52:1`) in a local `hwdb` file provides exact physical resolution and prevents the 0.25 mm hysteresis fallback.
3. **`/etc/libinput/local-overrides.quirks` only matched `Synaptics TM3471-020`**:
   - In PS/2 mode, the input device name changes to `SynPS/2 Synaptics TouchPad`, so `TM3471-020` quirks were skipped and `libinput` fell back to its default SynPS/2 pressure range (`30:25`).
4. **Hard protocol limitations of `SynPS/2` (unfixable in software)**:
   - `INPUT_PROP_SEMI_MT` (`num_slots=1` bounding-box reporting instead of true 5-finger independent tracking).
   - 80 packets/sec PS/2 bus ceiling (~40 Hz effective per finger during 2-finger AGM scrolling).
   - Pinch gestures are disabled and 3-finger swipe gestures (used by GNOME Overview and [`steps/06-gnome-swipe-extension.sh`](../steps/06-gnome-swipe-extension.sh)) are degraded.

### If You Ever Intentionally Opt Into `SynPS/2` Mode
Because `psmouse` is built-in (not a `.ko` module), switching to `SynPS/2` requires a kernel command-line parameter (not `/etc/modprobe.d`):
```bash
sudo grubby --update-kernel=ALL --args="psmouse.synaptics_intertouch=0"
```
To revert back to `SynSMBus`:
```bash
sudo grubby --update-kernel=ALL --remove-args="psmouse.synaptics_intertouch=0"
```
`steps/03-touchpad-fix.sh` already installs both the `ThinkPadT15Gen1` `SynPS/2` `hwdb` override and the DMI-gated `SynPS/2` `libinput` quirks, and `thinkpad-touchpad-fix.sh` respects an effective `psmouse` `synaptics_intertouch=0` (read from `/sys/module/psmouse/parameters/synaptics_intertouch`, which reflects the kernel cmdline value and any runtime sysfs write; `/etc/modprobe.d` is ignored because `psmouse` is built-in) and refuses to unbind `serio1` in `SynPS/2` mode.

---

## 6. Current Workaround Architecture (`steps/03-touchpad-fix.sh`)

`steps/03-touchpad-fix.sh` keeps `SynSMBus` as the primary mode for full multitouch, ~67 Hz polling (14 to 15 ms intervals), and 3-finger gestures, while installing the tuned `SynPS/2` fallback config, atomic `install -m 0644`/`0755` + SELinux `restorecon`, and strict kernel-crash guards. All installed files live as plain sources in [`touchpad/`](../touchpad/) (shellcheck-clean, no heredoc generation except the one-line udev rule). `./steps/03-touchpad-fix.sh --uninstall` removes everything again.

### Installed Files

| File | Purpose |
| :--- | :--- |
| `/etc/udev/rules.d/99-smbus-pm.rules` | Keeps dynamically detected Intel `i801_smbus` PCI device (matched by `DRIVER=="i801_smbus"`, e.g. `0000:00:1f.4`) at `ATTR{power/control}="on"` on `ACTION=="add\|bind"`, gated on DMI `*ThinkPad T15 Gen 1*` (unless `FORCE_TOUCHPAD_FIX=1`). |
| `/usr/local/sbin/thinkpad-touchpad-fix.sh` | Privileged reset & recalibration script (`0755`, SELinux restored) with `/run/thinkpad-touchpad-fix.lock` (`flock -w 60`), an `EXIT` trap that rebinds `serio` on any exit path inside the unbind -> bind window (signals exit with `129`/`130`/`143`), post-bind `SynSMBus` verification (critical "reboot to restore SMBus mode" notification if it fell back to `SynPS/2`), unbound `i8042 AUX port` recovery fallback, `-EBUSY` already-bound check, DMI guard (skippable via `SKIP_DMI_CHECK=1` in `/etc/thinkpad-touchpad-fix.conf`, written only when `FORCE_TOUCHPAD_FIX=1`), `SynPS/2` crash guards, `wait_for_touchpad_idle()`, cold-boot 2-pass recalibration, and `notify_users()` (sends and replaces synchronous transient desktop notifications via `runuser` + `notify-send -p` / `-r` across active graphical user buses on login, suspend/resume, and manual runs). |
| `/etc/systemd/system/thinkpad-touchpad-fix.service` | Privileged `Type=oneshot` service (`ExecStart=/usr/local/sbin/thinkpad-touchpad-fix.sh --force`, `TimeoutStartSec=150`). **No boot-time `multi-user.target` trigger**; triggered only by the login user unit and on resume (`suspend.target`, `hibernate.target`, `hybrid-sleep.target`, `suspend-then-hibernate.target`). |
| `/etc/systemd/user/thinkpad-touchpad-fix-login.service` | Global user unit (`WantedBy=graphical-session.target`, `After=graphical-session.target`, `PartOf=graphical-session.target`). Gated on `ConditionUser=!@system` and `ConditionGroup=wheel` so `gdm` and dynamic `gdm-greeter` (uid `60578`) skip it cleanly. Sleeps 3s (so `gdm-greeter` exits and the user's Wayland desktop is active), then invokes `systemctl --no-ask-password --no-block start thinkpad-touchpad-fix.service` (`TimeoutStartSec=30`). |
| `/etc/polkit-1/rules.d/90-thinkpad-touchpad-fix.rules` | Narrowly scoped polkit rule (`0644`, SELinux restored) allowing `org.freedesktop.systemd1.manage-units` **only** for `unit === "thinkpad-touchpad-fix.service"` and `verb` in `start \| restart` when `subject.local && subject.active && subject.isInGroup("wheel")`. |
| `/etc/libinput/local-overrides.quirks` | Atomically upserts `[Synaptics TM3471-020 Pressure Fix]` and `[ThinkPad T15 Gen 1 SynPS/2 TouchPad Pressure Fix]` (`AttrPressureRange=6:4`, `AttrPalmPressureThreshold=120`, `AttrThumbPressureThreshold=60`) in place, via `touchpad/merge-libinput-quirks.py`, preserving all unrelated user sections and saving the first pre-existing version as `.bak` (never overwritten) (`0644`, SELinux restored). |
| `/etc/udev/hwdb.d/61-thinkpad-t15-touchpad.hwdb` | Supplies the missing upstream `ThinkPadT15Gen1` `SynPS/2` evdev override (`EVDEV_ABS_00/35=::44:1`, `EVDEV_ABS_01/36=::52:1`) and runs `systemd-hwdb update` (`0644`, SELinux restored). |

### Multi-Layer `SynPS/2` Crash Guards in `thinkpad-touchpad-fix.sh`
Before any write to `/sys/bus/serio/drivers/psmouse/unbind`, the script enforces five independent guards:
1. **InterTouch parameter check**: Exits `0` immediately if `/sys/module/psmouse/parameters/synaptics_intertouch` is `0`. The script never writes this parameter.
2. **Explicit `SynPS/2` refusal**: Logs and breaks if `proto == "SynPS/2"`.
3. **Strict allowlist**: Refuses any protocol other than `proto == "SynSMBus"`.
4. **Pass-through child check**: Refuses unbind if any direct child `${serio}/serio*` directory exists (which is present in `SynPS/2` mode as `serio1/serio2`, absent in `SynSMBus`).
5. **TOCTOU re-check**: After `wait_for_touchpad_idle()` and `udevadm settle --timeout=5`, re-reads `$serio/protocol` and re-checks `${serio}/serio*` immediately before every `unbind` pass (setting `aborted=1` if triggered so `"Touchpad ready"` is suppressed).

### `wait_for_touchpad_idle()` and Cold-Boot 2-Pass Recalibration
- **`wait_for_touchpad_idle()`**: Uses `/usr/bin/python3` to locate `Synaptics TM3471-020`'s `/dev/input/event*` node (or any `Synaptics ` touchpad excluding `TrackPoint`/`pass-through`), queries `EVIOCGKEY(96)` (`_IOR('E', 0x18, 96) = 0x80604518`) for both `BTN_LEFT` (`0x110`, byte 34, bit 0) and `BTN_TOUCH` (`0x14a`, byte 41, bit 2), and uses `select()` non-blocking reads to wait until both are `0` **and** zero evdev events have arrived for `1.5` continuous seconds (capped at `12` seconds; logs a concise `stderr` warning if the deadline expires while `BTN_TOUCH` or `BTN_LEFT` is still asserted, with safe no-op fallback if Python or the node is absent).
- **2-pass cold-boot recalibration**: Checks `/sys/bus/i2c/drivers/rmi4_smbus/*/rmi4-00`. If `rmi4-00` is present (first post-boot run), sets `reset_passes=2` (`rmi4-00 -> rmi4-01 -> rmi4-02`), running `notify_users()` per pass (`15000` ms for 1 pass, `25000` ms for 2 passes, replacing the banner via `-p`/`-r`), `wait_for_touchpad_idle()`, `udevadm settle`, all TOCTOU guards, `EXIT` rebind trap + `unbind`, `sleep 2` (or `sleep 1` on retry attempts 2-3, treating an already-bound symlink as success and logging `bind` stderr on failure), and `bind` on each pass, followed by `udevadm settle` + a `SynSMBus` protocol check, separated by `sleep 1`. On resume or manual restarts (`rmi4-01`/`rmi4-02`+), `reset_passes=1`.

---

## 7. Future Investigation and Upstream Debugging Playbook

### 7.1 Inspecting Raw RMI4 Packets Live
To verify whether the ASIC is emitting raw RMI4 F12 packets during light touches (before `libinput`), enable `rmi_core` debug logging:

```bash
# Enable RMI4 core + transport debug flags (bit 0 = core, bit 1 = transport)
echo 3 | sudo tee /sys/module/rmi_core/parameters/debug_flags

# Watch kernel RMI4 logs in one terminal while testing light taps
journalctl -k -f | grep -i rmi4

# In parallel, inspect raw evdev events and pressure values
sudo libinput measure touchpad-pressure
# Or raw evdev stream (replace eventX with Synaptics TM3471-020's node):
sudo evtest /dev/input/eventX

# Disable verbose RMI4 debug logging when done
echo 0 | sudo tee /sys/module/rmi_core/parameters/debug_flags
```

Useful diagnostic checks after a reboot/login:
```bash
# Check login trigger and privileged service execution
journalctl --user -b 0 -u thinkpad-touchpad-fix-login.service --no-pager
journalctl -b 0 -u thinkpad-touchpad-fix.service --no-pager

# Check which rmi4-XX instance is active and verify serio1 protocol
ls -ld /sys/bus/i2c/drivers/rmi4_smbus/*/rmi4-*
cat /sys/bus/serio/devices/serio1/protocol
cat /sys/bus/pci/drivers/i801_smbus/0000:00:1f.4/power/{control,runtime_status,runtime_suspended_time}

# Verify active libinput quirks on the touchpad event node
sudo libinput quirks list /dev/input/eventX
```

### 7.2 Why Raw `i2ctransfer -f` on `7-002c` While `rmi4_smbus` Is Bound Is Unsafe
Do **not** attempt to hack F01 `nosleep`, F01 `CMD0=0x01`, or F12 registers from userspace using `i2ctransfer -f` / `I2C_SLAVE_FORCE` on `/dev/i2c-7` address `0x2c` while `rmi4_smbus` is bound:
1. **Command-code mapping table corruption**: `drivers/input/rmi4/rmi_smbus.c` maintains a stateful 128-entry in-kernel `mapping_table[]` (protected by `mappingtable_mutex`) that dynamically maps 16-bit RMI4 register addresses to 7-bit SMBus command codes via `SMB_SET_COMMAND_CODE` (`0x81`). Out-of-band userspace writes race with IRQ reads without holding `mappingtable_mutex` and silently overwrite slots in the ASIC that the kernel driver believes map to other registers.
2. **SMBus mode exit on F01 reset**: Sending F01 `CMD0=0x01` out-of-band resets the ASIC back to PS/2 mode and clears its hardware mapping table, breaking `rmi4_smbus` until `rmi_smb_reset()` runs.
3. **Clobbered on resume**: `rmi_f01_resume()` rewrites F01 `ctrl0` from the driver's cached `f01->device_control.ctrl0`, undoing any out-of-band `nosleep` write on the first suspend/resume cycle.

Any clean register-level F01 (`nosleep` / `wakeup_threshold` / `CMD0` reset) or F12 fix must be implemented **inside the kernel `rmi_core` / `rmi_smbus` driver** (e.g. via a DMI/product-ID quirk or module parameter), not via userspace `I2C_SLAVE_FORCE`.

### 7.3 Upstream Kernel and Systemd Patch Directions

1. **Linux kernel (`drivers/input/mouse/psmouse-base.c` & `synaptics.c`) - `ps2_command+0x16/0x70` NULL Dereference Fix**:
   - Ensure `synaptics_disconnect()` / `psmouse_disconnect()` tears down or flushes the pass-through child port (`psmouse->pt_port`) **before** clearing `serio->drvdata` to `NULL`, and/or guard `psmouse_disconnect()` on `SERIO_PS_PSTHRU` ports when `serio->parent->drvdata` is `NULL`.
2. **Linux kernel (`drivers/input/rmi4/rmi_f01.c`, `rmi_smbus.c`, `rmi_f12.c`) - `TM3471-020` Sensitivity / Reset Investigation**:
   - Investigate exposing `nosleep` / F01 Doze controls (`syna,nosleep-mode` equivalent for ACPI/SMBus x86 laptops, where Device Tree is not used) or a DMI/product quirk for `TM3471-020` (`fw id: 3972349`) to disable aggressive Doze wakeup thresholds or issue a clean F12 ReZero / F01 reset during SMBus probe/resume.
   - Investigate the F12 register descriptor parsing warnings (`Register 9 has 0 size`, `Failed to parse register 10 descriptor`) in `rmi_f12_read_register_descs()` to see if skipped F12 control registers affect sensor tuning on `TM3471-020`.
3. **Upstream `systemd` (`hwdb.d/60-evdev.hwdb`) PR**:
   - Submit a small PR to `systemd/systemd` adding `evdev:name:SynPS/2 Synaptics TouchPad:dmi:*:svnLENOVO:*:pvrThinkPadT15Gen1:*` alongside `ThinkPadT14Gen1` (`EVDEV_ABS_00=::44`, `EVDEV_ABS_01=::52`, `EVDEV_ABS_35=::44`, `EVDEV_ABS_36=::52`, plus verified fuzz if appropriate via `libinput measure fuzz`).

### 7.4 Checklist for Reporting to `linux-input@vger.kernel.org`
Send two separate, focused reports (do not mix the oops and the RMI4 sensitivity issue in one thread):

**Report A: Reproducible NULL Pointer Dereference in `ps2_command+0x16/0x70` on `serio1` Unbind in `SynPS/2` Mode**
- [ ] Kernel version (`7.3.6-300.fc45.x86_64`, untainted) and hardware DMI (`LENOVO 20S7S3WW00`, BIOS `N2XET46W 1.36`).
- [ ] Full `dmesg` boot lines for `psmouse serio1` (`SynPS/2 Synaptics TouchPad`) and `serio2` (`TPPS/2 Elan TrackPoint` pass-through).
- [ ] Minimal reproducer: boot with `psmouse.synaptics_intertouch=0`, then run `echo -n serio1 > /sys/bus/serio/drivers/psmouse/unbind`.
- [ ] Full kernel Oops stack trace (`RIP: ps2_command+0x16/0x70` via `psmouse_deactivate` <- `psmouse_disconnect` <- `serio_disconnect_port` <- `serio_handle_event`).

**Report B: Synaptics `TM3471-020` (`LEN2068`, `fw id 3972349`) Suppresses Light Touches (`Z < ~20`) in `rmi4_smbus` Mode**
- [ ] Full `dmesg` for `psmouse`, `i801_smbus`, `rmi4_smbus`, `rmi4_f01`, and `rmi4_physical` (including the F12 Register 9 / Register 10 descriptor warnings).
- [ ] `rmi_core.debug_flags=3` kernel trace comparing light taps in broken `rmi4-00`/`rmi4-01` state vs. working `rmi4-02` state vs. `psmouse.synaptics_intertouch=0`.
- [ ] `libinput measure touchpad-pressure` output proving zero evdev events on light taps in broken `rmi4_smbus` state vs. normal `Z` values after 2nd `serio1` unbind/bind (`rmi4-02`) or in `SynPS/2` mode.
- [ ] Note that `0000:00:1f.4` PCI runtime PM is forced `on` (`runtime_suspended_time=0`), confirming the issue is not SMBus runtime suspend.
