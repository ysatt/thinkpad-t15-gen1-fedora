#!/usr/bin/env bash
# Step 04: Rebind Intel SOF HDA DSP PCI device (0000:00:1f.3).
#
# Why this is needed:
#   - After installing alsa-sof-firmware and alsa-ucm on a fresh Fedora install, rebinding the
#     sof-audio-pci-intel-cnl driver reloads the SOF DSP firmware and UCM2 speaker/headphone sinks
#     without requiring a full reboot.

set -euo pipefail

echo "==> [4/7] Rebinding Intel SOF audio device if needed..."
if sudo test -e /sys/bus/pci/drivers/sof-audio-pci-intel-cnl/0000:00:1f.3; then
    echo 0000:00:1f.3 | sudo tee /sys/bus/pci/drivers/sof-audio-pci-intel-cnl/unbind > /dev/null
    sleep 1
    echo 0000:00:1f.3 | sudo tee /sys/bus/pci/drivers/sof-audio-pci-intel-cnl/bind > /dev/null
    sleep 1
fi
