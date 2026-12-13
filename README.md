# Lenovo ThinkPad T15 Gen 1 Fedora Linux Setup & Dolby Audio DSP

Modular post-install configuration, touchpad fixes, and speaker-tuned Dolby audio DSP for the **Lenovo ThinkPad T15 Gen 1** running **Fedora Linux (GNOME + PipeWire + WirePlumber)**.

Most of the audio assets (both the native PipeWire filter-chain and EasyEffects presets/IRS files) also work cleanly on the **ThinkPad T14 Gen 1** and other ThinkPads with 2x 2W speakers.

## Repository Layout

```text
thinkpad-t15-gen1-fedora/
├── install.sh                                   # Runs steps/01 through steps/08 in order
├── steps/
│   ├── 01-packages.sh                           # Fedora audio, PipeWire LV2, GNOME, and build packages
│   ├── 02-flatpak-extensions.sh                 # Flathub remote and GNOME Extension Manager
│   ├── 03-touchpad-fix.sh                       # Synaptics TM3471-020 quirks, SMBus PM, boot/resume service
│   ├── 04-sof-audio-rebind.sh                   # Intel SOF HDA DSP PCI driver rebind
│   ├── 05-pipewire-dolby-audio.sh               # Pure-Python Warm IRS generator + native PipeWire Smart Filter
│   ├── 06-gnome-swipe-extension.sh              # 3-finger swipe down to show desktop GNOME extension
│   ├── 07-fonts-desktop-scroll.sh               # Inter font + subpixel rendering, GNOME tweaks, libinput-config
│   └── 08-tuned-power.sh                        # TuneD + tuned-ppd power management (GNOME Quick Settings + ACPI)
├── touchpad/                                    # Source files installed by steps/03-touchpad-fix.sh
│   ├── thinkpad-touchpad-fix.sh                 # Runtime SynSMBus-only serio reset & recalibration (-> /usr/local/sbin)
│   ├── thinkpad-touchpad-fix.service            # Privileged oneshot run on login and resume
│   ├── thinkpad-touchpad-fix-login.service      # User unit that triggers the system service after graphical login
│   ├── 90-thinkpad-touchpad-fix.rules           # Narrow polkit rule (wheel users may start/restart that unit only)
│   ├── 61-thinkpad-t15-touchpad.hwdb            # SynPS/2 fallback resolution & fuzz override
│   └── merge-libinput-quirks.py                 # Upserts/removes the managed sections in local-overrides.quirks
└── audio/
    ├── generate-t15-irs.py                      # Pure Python 3 stdlib DSP script to build DolbyMusicBalanced_T15.irs
    ├── irs/
    │   ├── DolbyMusicBalanced.irs               # Reference Dolby Music Balanced IRS (48 kHz, 24-bit, 112 frames)
    │   └── DolbyMusicBalanced_T15.irs           # Final T15-Warm tuned IRS (48 kHz, 24-bit, 2048 frames, <= -0.502 dBFS)
    ├── pipewire/
    │   └── 99-thinkpad-t15-dolby-warmbass.conf  # Native PipeWire module-filter-chain (WirePlumber Smart Filter)
    └── easyeffects/
        ├── T15-Dolby-WarmBass.json              # EasyEffects 8.x preset: Warm IRS + StereoTools + 4-band MB + Limiter
        └── T15-Dolby-Balanced.json              # EasyEffects 8.x preset: Static Warm IRS + StereoTools only
```

## Quick Start (Full Setup)

Run the entire setup on a fresh Fedora GNOME installation:

```bash
git clone https://github.com/ysatt/thinkpad-t15-gen1-fedora.git
cd thinkpad-t15-gen1-fedora
./install.sh
```

> **Hardware safety guards:** `install.sh` verifies Fedora Linux and checks DMI hardware identity, prompting for confirmation if run on a non-ThinkPad T15 Gen 1 machine (pass `--force` to skip the prompt). Hardware-specific steps (`03`, `04`, `05`) dynamically discover the Intel `i801_smbus` PCI address, Synaptics `serio` port, Intel SOF PCI device, and built-in speaker PipeWire sink instead of assuming fixed addresses, and safely skip incompatible hardware.

Or run any individual step standalone (for example, only the touchpad fix or only the PipeWire audio chain):

```bash
./steps/03-touchpad-fix.sh
./steps/05-pipewire-dolby-audio.sh
```

## Step-by-Step Documentation

### Step 01: Packages (`steps/01-packages.sh`)
Installs Intel SOF firmware (`alsa-sof-firmware`, `alsa-ucm`, `alsa-utils`), native PipeWire LV2 filter-chain packages (`pipewire`, `wireplumber`, `pipewire-utils`, `pipewire-module-filter-chain-lv2`, `lsp-plugins-lv2`, `lv2-calf-plugins`), GNOME utilities (`gnome-tweaks`, `gnome-extensions-app`, `dconf-editor`), Inter fonts (`rsms-inter-fonts`, `rsms-inter-vf-fonts`), and the build toolchain (`gcc`, `meson`, `ninja-build`, `libinput-devel`, `git`) used by Step 07.

### Step 02: Flatpak & Extension Manager (`steps/02-flatpak-extensions.sh`)
Adds the Flathub remote if missing and installs `com.mattjakeman.ExtensionManager`.

### Step 03: Synaptics Touchpad Fix (`steps/03-touchpad-fix.sh`)
The ThinkPad T15 Gen 1 uses a **Synaptics TM3471-020** touchpad over `rmi_smbus`. Out of the box on Linux, pressure thresholds can feel stiff and PCI runtime power management on the Intel SMBus controller (`i801_smbus`) can break or degrade the touchpad after boot or suspend/resume. This step auto-detects the hardware and configures (skipping safely on non-matching hardware):
- `/etc/libinput/local-overrides.quirks` and `/etc/udev/hwdb.d/61-thinkpad-t15-touchpad.hwdb`: sets `AttrPressureRange=6:4`, `AttrPalmPressureThreshold=120`, and `AttrThumbPressureThreshold=60` for both `Synaptics TM3471-020` (`SynSMBus`) and DMI-gated `SynPS/2 Synaptics TouchPad` fallback (plus `44 x 52` units/mm resolution and `fuzz=1` hwdb overrides for `SynPS/2` fallback), upserting in place while preserving unrelated existing quirks.
- `/etc/udev/rules.d/99-smbus-pm.rules`: keeps the dynamically detected `i801_smbus` PCI device at `power/control=on`.
- `/usr/local/sbin/thinkpad-touchpad-fix.sh`, `thinkpad-touchpad-fix.service`, `thinkpad-touchpad-fix-login.service`, and `90-thinkpad-touchpad-fix.rules` (sources in [`touchpad/`](touchpad/)): in verified `SynSMBus` mode, dynamically locates and unbinds/rebinds the primary Synaptics `psmouse` `serio` port (excluding TrackPoint pass-through, and never unbinding in `SynPS/2` mode) on graphical user login and after suspend/hibernate resume (not at boot).

To remove everything this step installed (the first original quirks file is kept as `local-overrides.quirks.bak`):

```bash
./steps/03-touchpad-fix.sh --uninstall
```

### Step 04: Intel SOF Audio Rebind (`steps/04-sof-audio-rebind.sh`)
Dynamically discovers bound Intel SOF audio PCI device(s) under `/sys/bus/pci/drivers/sof-audio-pci-*` (verifying audio PCI class) and unbinds/rebinds them so newly installed SOF firmware and ALSA UCM2 profiles load immediately without a reboot. Safely skips if no Intel SOF audio device is present.

### Step 05: Native PipeWire Dolby WarmBass Audio (`steps/05-pipewire-dolby-audio.sh`)
Deploys a 4-stage speaker DSP chain directly inside PipeWire (`libpipewire-module-filter-chain`) with **no EasyEffects background process needed**:

1. **Convolver (`DolbyMusicBalanced_T15.irs`):** Synthesized from `DolbyMusicBalanced.irs` by `audio/generate-t15-irs.py` (Python 3 standard library only, 48 kHz, 24-bit stereo, 2048 frames):
   - 80 Hz 3rd-order Butterworth minimum-phase HPF (18 dB/oct) to cut unusable sub-70 Hz speaker excursion and prevent chassis rattle at 100% ALSA volume.
   - 480 Hz `-5.0 dB` low-shelf (`S=0.75`) placing audible 150 to 250 Hz bass cleanly at the `-0.50 dBFS` ceiling.
   - 8400 Hz `-1.4 dB` peaking filter (`Q=1.05`) softening the 6.5 to 10 kHz treble ridge to around `-2.0 dBFS`.
   - 9190 Hz `-0.85 dB` left-channel symmetry trim (`Q=3.2`) correcting L/R treble asymmetry in the original impulse response.
   - 128-sample half-cosine tail fade and 65536-point zero-padded FFT peak normalization capped strictly at `-0.502 dBFS` (at 156.7 Hz).
2. **Calf StereoTools (`http://calf.sourceforge.net/plugins/StereoTools`):** Subtle width enhancement (`stereo_base = 0.15`), neutral gains.
3. **LSP Multiband Compressor (`http://lsp-plug.in/plugins/lv2/mb_compressor_stereo`):** Modern 4-band crossover (`220 / 900 / 4500 Hz`), `RMS` `Middle` internal sidechain, `-6.0 dB` knee, `10 ms` reactivity:
   - Band 0 (`< 220 Hz`): Boosting mode, `-12 dB` threshold, `1.8:1`, `12/140 ms`, capped at `+2.4 dB` for consistent bass warmth across quiet and loud playback.
   - Band 1 (`220 to 900 Hz`): Boosting mode, `-18 dB`, `1.3:1`, `45/260 ms`, capped at `+1.0 dB`.
   - Band 2 (`900 to 4500 Hz`): Boosting mode, `-20 dB`, `1.25:1`, `50/280 ms`, capped at `+0.8 dB`.
   - Band 3 (`> 4500 Hz`): Downward mode, `-12 dB`, `2.0:1`, `5/80 ms`, `0.0 dB` makeup (protective only).
4. **LSP Limiter (`http://lsp-plug.in/plugins/lv2/limiter_stereo`):** `Herm Wide` mode, `-0.5 dBFS` threshold, `Half x4/24 bit` oversampling, `5 ms` lookahead, `5 ms` attack, `20 ms` release, `ALR` off, `gain-boost` off.

#### Speaker-Only Isolation
Because Intel SOF ALSA UCM2 exposes built-in speakers (`HiFi__Speaker__sink`) and 3.5mm headphones (`HiFi__Headphones__sink`) as separate PipeWire sink nodes, the WirePlumber Smart Filter targets strictly:

```text
alsa_output.pci-0000_00_1f.3-platform-skl_hda_dsp_generic.HiFi__Speaker__sink
```

Result:
- Built-in 2W speakers are processed transparently with no duplicate virtual sink cluttering GNOME Sound Settings.
- 3.5mm headphones, Bluetooth speakers/headsets, USB DACs, and HDMI outputs bypass the filter automatically (0% CPU when idle).

### Step 06: 3-Finger Swipe Down Extension (`steps/06-gnome-swipe-extension.sh`)
Installs a local GNOME Shell extension (`swipe-show-desktop@local`, GNOME 45 to 51) that minimizes all visible windows on the active workspace on a 3-finger downward touchpad swipe and restores them on a second swipe down.

### Step 07: Fonts, GNOME Tweaks, and Touchpad Scroll Speed (`steps/07-fonts-desktop-scroll.sh`)
- Configures `~/.config/fontconfig/fonts.conf` for Inter sans-serif with RGB subpixel rendering and slight hinting (crisp on 1080p LCD panels).
- Sets GNOME interface/document fonts to `Inter 11`, touchpad speed to `0.0`, and enables sound over-amplification.
- Builds and installs `libinput-config` with `scroll-factor=0.4` in `/etc/libinput.conf` for comfortable 2-finger scrolling without altering touchpad geometry.

### Step 08: TuneD + `tuned-ppd` Power Management (`steps/08-tuned-power.sh`)
Replaces `power-profiles-daemon` with `tuned` and `tuned-ppd` (idempotent on re-runs) and enables `tuned.service` + `tuned-ppd.service`:
- Preserves GNOME Quick Settings and the `PowerProfiles` D-Bus API (`power-saver` -> `powersave`, `balanced` -> `balanced` / `balanced-battery` on battery, `performance` -> `throughput-performance`).
- Drives ThinkPad ACPI platform profiles (`low-power` / `balanced` / `performance`) and Intel P-State EPP (`power` / `balance_performance` / `performance`) cleanly.
- Verified with zero regression on Step 03 SMBus runtime PM (`0000:00:1f.4` remains `power/control=on` across all profiles) and Step 04/05 Intel SOF audio (`0000:00:1f.3` is unaffected by TuneD's legacy HDA `[audio]` plugin; PipeWire `pw-top` stays at `ERR=0`).

---

## Using the Audio Files in EasyEffects (Optional)

If you prefer EasyEffects instead of native PipeWire `module-filter-chain` (do not run both at the same time):

1. Copy the `.irs` files from `audio/irs/` into `~/.local/share/easyeffects/irs/`.
2. Copy the JSON presets from `audio/easyeffects/` into `~/.local/share/easyeffects/output/`.
3. Load your preferred preset:
   - `T15-Dolby-WarmBass.json`: Full Warm IRS + StereoTools + 4-band WarmBass Multiband Compressor + Limiter.
   - `T15-Dolby-Balanced.json`: Minimal static chain (Warm IRS + StereoTools only).

## Adapting the PipeWire Config for Other ThinkPads

`steps/05-pipewire-dolby-audio.sh` automatically detects your built-in PCI speaker sink via `pw-dump` (preferring `*.HiFi__Speaker__sink`). If you need to target a specific sink manually, pass `SPEAKER_SINK_NODE`:

```bash
SPEAKER_SINK_NODE="your_speaker_sink_node_name" ./steps/05-pipewire-dolby-audio.sh
```

Or find your speaker sink `node.name` manually:

1. Find your speaker sink `node.name`:
   ```bash
   wpctl status
   wpctl inspect <SPEAKER_SINK_ID> | grep node.name
   ```
2. Update `filter.smart.target.node.name` in `~/.config/pipewire/pipewire.conf.d/99-thinkpad-t15-dolby-warmbass.conf` and restart PipeWire:
   ```bash
   systemctl --user restart pipewire wireplumber
   ```

## Verification & Quick Toggle Commands

Check active routing and DSP CPU/latency (`ERR` should stay `0`):

```bash
wpctl status
pw-link -l
pw-top
```

Temporarily disable the native PipeWire filter (raw speakers):

```bash
mv ~/.config/pipewire/pipewire.conf.d/99-thinkpad-t15-dolby-warmbass.conf{,.disabled} && systemctl --user restart pipewire wireplumber
```

Re-enable it:

```bash
mv ~/.config/pipewire/pipewire.conf.d/99-thinkpad-t15-dolby-warmbass.conf{.disabled,} && systemctl --user restart pipewire wireplumber
```

Check active TuneD and PPD power profile state:

```bash
tuned-adm active
busctl get-property org.freedesktop.UPower.PowerProfiles /org/freedesktop/UPower/PowerProfiles org.freedesktop.UPower.PowerProfiles ActiveProfile
cat /sys/firmware/acpi/platform_profile /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference
```

Rollback from `tuned-ppd` back to `power-profiles-daemon`:

```bash
pkexec sh -c 'dnf swap -y tuned-ppd power-profiles-daemon && systemctl enable --now power-profiles-daemon'
```

## License

MIT License. See `LICENSE`.
