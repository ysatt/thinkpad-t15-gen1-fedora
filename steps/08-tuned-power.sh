#!/usr/bin/env bash
# Step 08: Migrate power management from power-profiles-daemon (ppd) to TuneD + tuned-ppd.
#
# What this does:
#   - Replaces power-profiles-daemon with tuned and tuned-ppd (idempotent if already migrated).
#   - Enables and starts tuned.service and tuned-ppd.service so GNOME Quick Settings and the
#     PowerProfiles D-Bus API seamlessly control ThinkPad ACPI platform profiles and Intel P-State EPP.
#   - Preserves Step 03 SMBus runtime PM (0000:00:1f.4 stays power/control=on) and Step 04/05
#     Intel SOF audio (0000:00:1f.3 is untouched by TuneD's legacy HDA audio plugin).

set -euo pipefail

echo "==> [8/8] Migrating power management to TuneD and tuned-ppd..."

# Abort cleanly if conflicting power daemons are installed or active
for conflict in tlp auto-cpufreq; do
    if rpm -q "$conflict" >/dev/null 2>&1 || systemctl is-active "${conflict}.service" >/dev/null 2>&1; then
        echo "ERROR: Conflicting power daemon '${conflict}' is installed or active." >&2
        echo "       Remove/disable '${conflict}' before migrating to TuneD + tuned-ppd." >&2
        exit 1
    fi
done

if rpm -q power-profiles-daemon >/dev/null 2>&1; then
    echo "    Swapping power-profiles-daemon -> tuned-ppd (and tuned)..."
    sudo systemctl disable --now power-profiles-daemon.service 2>/dev/null || true
    sudo dnf swap -y power-profiles-daemon tuned-ppd
    if ! rpm -q tuned >/dev/null 2>&1; then
        sudo dnf install -y tuned
    fi
elif ! rpm -q tuned >/dev/null 2>&1 || ! rpm -q tuned-ppd >/dev/null 2>&1; then
    echo "    Installing tuned and tuned-ppd..."
    sudo dnf install -y tuned tuned-ppd
else
    echo "    tuned and tuned-ppd are already installed."
fi

sudo systemctl enable --now tuned.service tuned-ppd.service

echo "    Active TuneD profile: $(tuned-adm active 2>/dev/null || echo 'unknown')"
if command -v powerprofilesctl >/dev/null 2>&1; then
    echo "    Active PPD profile:   $(powerprofilesctl get 2>/dev/null || echo 'unknown')"
else
    ppd_profile="$(busctl get-property org.freedesktop.UPower.PowerProfiles \
        /org/freedesktop/UPower/PowerProfiles \
        org.freedesktop.UPower.PowerProfiles ActiveProfile 2>/dev/null | awk -F'"' '{print $2}' || true)"
    echo "    Active PPD profile:   ${ppd_profile:-unknown}"
fi
