#!/usr/bin/env bash
# Step 06: Install and enable the 3-finger swipe down (show desktop) GNOME Shell extension.
#
# What this does:
#   - Writes a lightweight local GNOME Shell extension under
#     ~/.local/share/gnome-shell/extensions/swipe-show-desktop@local/ (compatible with GNOME 45-51).
#   - Captures 3-finger downward touchpad swipes outside the Overview to minimize all visible
#     windows on the active workspace, and restores them if swiped down again while minimized.
#   - Appends swipe-show-desktop@local to org.gnome.shell enabled-extensions via gsettings.

set -euo pipefail

echo "==> [6/8] Installing 3-finger swipe down (show desktop) GNOME extension..."
if ! command -v gsettings >/dev/null 2>&1 || ! gsettings list-schemas 2>/dev/null | grep -qx 'org.gnome.shell'; then
    echo "    GNOME Shell schema not detected; skipping GNOME Shell extension."
    exit 0
fi
EXT_DIR="$HOME/.local/share/gnome-shell/extensions/swipe-show-desktop@local"
mkdir -p "$EXT_DIR"

cat > "$EXT_DIR/metadata.json" <<'EOF'
{
  "uuid": "swipe-show-desktop@local",
  "name": "3-Finger Swipe Down to Show Desktop",
  "description": "Minimizes all windows on the active workspace on a 3-finger swipe down (and restores them if swiped down again while all are minimized).",
  "shell-version": [
    "45",
    "46",
    "47",
    "48",
    "49",
    "50",
    "51"
  ],
  "version": 1
}
EOF

cat > "$EXT_DIR/extension.js" <<'EOF'
import Clutter from 'gi://Clutter';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const SWIPE_THRESHOLD = 35;

export default class SwipeShowDesktopExtension extends Extension {
    enable() {
        this._dx = 0;
        this._dy = 0;
        this._tracking = false;
        this._minimizedWindows = [];

        this._handlerId = global.stage.connect('captured-event', (_actor, event) => {
            if (event.type() !== Clutter.EventType.TOUCHPAD_SWIPE)
                return Clutter.EVENT_PROPAGATE;

            if (event.get_touchpad_gesture_finger_count() !== 3) {
                this._tracking = false;
                return Clutter.EVENT_PROPAGATE;
            }

            const phase = event.get_gesture_phase();

            if (phase === Clutter.TouchpadGesturePhase.BEGIN) {
                this._dx = 0;
                this._dy = 0;
                this._tracking = !Main.overview.visible;
            } else if (phase === Clutter.TouchpadGesturePhase.UPDATE && this._tracking) {
                const [dx, dy] = event.get_gesture_motion_delta_unaccelerated();
                this._dx += dx;
                this._dy += dy;
            } else if (phase === Clutter.TouchpadGesturePhase.END && this._tracking) {
                this._tracking = false;
                if (!Main.overview.visible &&
                    this._dy > SWIPE_THRESHOLD &&
                    this._dy > Math.abs(this._dx) * 1.5) {
                    this._toggleShowDesktop();
                }
            } else if (phase === Clutter.TouchpadGesturePhase.CANCEL) {
                this._tracking = false;
            }

            return Clutter.EVENT_PROPAGATE;
        });
    }

    _toggleShowDesktop() {
        const workspace = global.workspace_manager.get_active_workspace();
        const windows = workspace.list_windows().filter(
            w => !w.skip_taskbar && w.can_minimize()
        );
        const visible = windows.filter(w => !w.minimized);

        if (visible.length > 0) {
            this._minimizedWindows = visible;
            for (const w of visible)
                w.minimize();
        } else if (this._minimizedWindows.length > 0) {
            const toRestore = this._minimizedWindows.filter(w => windows.includes(w));
            for (const w of toRestore)
                w.unminimize();
            this._minimizedWindows = [];
        }
    }

    disable() {
        if (this._handlerId) {
            global.stage.disconnect(this._handlerId);
            this._handlerId = 0;
        }
        this._minimizedWindows = [];
        this._tracking = false;
    }
}
EOF

python3 - <<'PYEOF'
import ast
import subprocess

raw = subprocess.check_output(
    ["gsettings", "get", "org.gnome.shell", "enabled-extensions"], text=True
).strip().replace("@as ", "")
cur = ast.literal_eval(raw) if raw else []
if "swipe-show-desktop@local" not in cur:
    cur.append("swipe-show-desktop@local")
    subprocess.check_call(["gsettings", "set", "org.gnome.shell", "enabled-extensions", str(cur)])
PYEOF
