#!/usr/bin/env bash
# Step 04: Rebind Intel SOF HDA DSP PCI device(s) dynamically.
#
# Why this is needed:
#   - After installing alsa-sof-firmware and alsa-ucm on a fresh Fedora install, rebinding the
#     Intel SOF PCI driver reloads the SOF DSP firmware and UCM2 speaker/headphone sinks
#     without requiring a full reboot.
#
# Safety & dynamic hardware detection:
#   - Dynamically discovers bound devices under /sys/bus/pci/drivers/sof-audio-pci-* and verifies
#     their PCI audio class (0x0401* / 0x0403*) instead of hardcoding 0000:00:1f.3.
#   - Safely skips if no Intel SOF PCI audio device is present.

set -euo pipefail

echo "==> [4/8] Rebinding Intel SOF audio device if present..."

REBOUND=0
for drv_dir in /sys/bus/pci/drivers/sof-audio-pci-*; do
    [[ -d "$drv_dir" ]] || continue
    drv_name="$(basename "$drv_dir")"
    for dev in "$drv_dir"/0000:*; do
        [[ -d "$dev" ]] || continue
        pci_class="$(cat "$dev/class" 2>/dev/null || true)"
        if [[ "$pci_class" != 0x0401* && "$pci_class" != 0x0403* ]]; then
            continue
        fi
        pci_addr="$(basename "$dev")"
        echo "    Rebinding ${drv_name} device ${pci_addr}..."
        echo "$pci_addr" | sudo tee "$drv_dir/unbind" > /dev/null
        sleep 1
        echo "$pci_addr" | sudo tee "$drv_dir/bind" > /dev/null
        sleep 1
        REBOUND=1
    done
done

if [[ "$REBOUND" -eq 0 ]]; then
    echo "    No Intel SOF PCI audio device detected; skipping rebind."
fi
