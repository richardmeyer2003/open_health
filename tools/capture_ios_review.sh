#!/usr/bin/env bash
# Capture the actual SwiftUI screens on a disposable CI simulator with synthetic data.
set -euo pipefail
simulator="$1"
app_path="$2"
out="$3"
bundle_id=md.thomas.openoura

mkdir -p "$out"
xcrun simctl bootstatus "$simulator" -b
xcrun simctl install "$simulator" "$app_path"
container=$(xcrun simctl get_app_container "$simulator" "$bundle_id" data)
day=$(python3 - "$container" <<'PY'
from datetime import datetime, time, timedelta
from pathlib import Path
import json
import math
import sys

day = datetime.now().astimezone().date()
day_key = day.isoformat()
yesterday = (day - timedelta(days=1)).isoformat()
start = int(datetime.combine(day - timedelta(days=1), time(23)).astimezone().timestamp())
end = start + 8 * 3600
stages = [4] * 24 + ([2] * 60 + [1] * 40 + [2] * 36 + [3] * 24) * 5 + [4] * 136
stages = (stages[:936] + [4] * 24)
samples = [start + i * 300 for i in range(97)]
night = {
    "ymd": yesterday, "wake_ymd": day_key, "start": "23:00", "end": "07:00",
    "start_unix": start, "end_unix": end, "in_bed_h": 8, "hrv_ms": 43, "rhr": 49,
    "skin_temp": 34.6, "staging_source": "ring", "staging_complete": True,
    "stages_full": stages, "efficiency": round(100 * (1 - stages.count(4) / len(stages))),
    **{f"{name}_pct": round(100 * stages.count(code) / len(stages))
       for code, name in enumerate(("deep", "light", "rem", "wake"), 1)},
    "series_t": {
        "hr": [[t, round(55 + 7 * math.cos(i / 9) + 2 * math.sin(i * 1.7), 1)] for i, t in enumerate(samples)],
        "hrv": [[t, round(36 + 13 * math.sin(i / 7) + 5 * math.cos(i), 1)] for i, t in enumerate(samples)],
        "temp": [[t, round(34.6 + 0.3 * math.cos(i / 13), 2)] for i, t in enumerate(samples)],
        "motion": [[t, 1 + i % 9] for i, t in enumerate(samples) if i % 7 == 0 or i % 11 == 0],
        "spo2": [],
    },
}
summary = {
    "digest": "Synthetic readings for the simulator review.",
    "nights": [night],
    "device": {"serial": "SIMULATOR", "battery_pct": 74, "synced": day_key, "synced_hm": "09:31"},
    "vitals": {
        "hrv": {"latest": 43, "series": [36, 42, 39, 45, 43], "baseline": 40, "delta_pct": 8},
        "rhr": {"latest": 49, "series": [55, 50, 54, 48, 49]},
        "hr": {"latest": 62, "date": day_key, "hm": "09:29"},
    },
    "activity_daily": {day_key: {"steps": 6348, "active_kcal": 328, "total_kcal": 1486, "distance_m": 4850}},
    "activity_profile": {day_key: [round(max(0, math.sin(i * 0.49)) * (i % 5), 2) if 26 < i < 61 else 0
                                    for i in range(96)]},
    "fitness": {"vo2max": 38.8},
}
path = Path(sys.argv[1]) / "Library" / "Application Support" / "summary-cache.json"
path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(json.dumps(summary), encoding="utf-8")
print(day_key)
PY
)

capture() {
    local name="$1"
    shift
    xcrun simctl terminate "$simulator" "$bundle_id" 2>/dev/null || true
    xcrun simctl launch "$simulator" "$bundle_id" -uiReview "$@"
    # Wait for a cold SwiftUI launch and the navigation transition on Intel CI.
    sleep 12
    xcrun simctl io "$simulator" screenshot "$out/$name.png"
}

xcrun simctl status_bar "$simulator" override --time '9:41' || true
xcrun simctl ui "$simulator" content_size large
for appearance in light dark; do
    xcrun simctl ui "$simulator" appearance "$appearance"
    capture "overview-$appearance"
    capture "sleep-$appearance" -openDay "$day"
done

xcrun simctl ui "$simulator" appearance light
if ! xcrun simctl ui "$simulator" content_size accessibility-medium; then
    xcrun simctl ui "$simulator" content_size extra-extra-extra-large
fi
capture "overview-large-text"
capture "sleep-large-text" -openDay "$day"

# Review the same route without any saved stages, as on a model-free install.
xcrun simctl terminate "$simulator" "$bundle_id" 2>/dev/null || true
python3 - "$container" <<'PY'
import json, sys
from pathlib import Path
path = Path(sys.argv[1]) / "Library" / "Application Support" / "summary-cache.json"
data = json.loads(path.read_text())
night = data["nights"][0]
for key in ("stages_full", "staging_source", "staging_complete", "efficiency",
            "deep_pct", "light_pct", "rem_pct", "wake_pct"):
    night.pop(key, None)
path.write_text(json.dumps(data))
PY
xcrun simctl ui "$simulator" content_size large
xcrun simctl ui "$simulator" appearance dark
capture "sleep-estimated" -openDay "$day"
