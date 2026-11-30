#!/usr/bin/env bash
set -euo pipefail

PICKER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PICKER_ROOT"
PICKER_BUILD="$PICKER_ROOT/build"
mkdir -p "$PICKER_BUILD"

picker_failure_diagnostics() {
  PICKER_EXIT_STATUS=$?
  if [[ "$PICKER_EXIT_STATUS" -ne 0 ]]; then
    if [[ -n "${PICKER_SIMULATOR_ID:-}" && ! -f "$PICKER_BUILD/SubtitlePicker-last-screen.png" ]]; then
      xcrun simctl io "$PICKER_SIMULATOR_ID" screenshot "$PICKER_BUILD/SubtitlePicker-last-screen.png" \
        > "$PICKER_BUILD/SubtitlePicker-screenshot.log" 2>&1 || true
    fi
    for PICKER_LOG in "$PICKER_BUILD"/SubtitlePicker-*.log; do
      if [[ -f "$PICKER_LOG" ]]; then
        printf 'Diagnostic: %s\n' "$PICKER_LOG"
        cat "$PICKER_LOG"
      fi
    done
  fi
  return "$PICKER_EXIT_STATUS"
}
trap picker_failure_diagnostics EXIT

command -v xcodebuild >/dev/null
command -v xcodegen >/dev/null
command -v python3 >/dev/null

# Seed the simulator's own local File Provider, without granting the harness
# file sharing or open-in-place capabilities that production does not have.
xcrun simctl list devices available -j > "$PICKER_BUILD/SubtitlePicker-devices.json"
PICKER_DEVICE_RECORD="$(python3 - "$PICKER_BUILD/SubtitlePicker-devices.json" "${TEST_DESTINATION:-}" <<'PY'
import json
import re
import sys

devices = []
for runtime_key, runtime_devices in json.load(open(sys.argv[1], encoding="utf-8"))["devices"].items():
    match = re.search(r"(?:^|\.)iOS-(\d+(?:-\d+)*)", runtime_key)
    if match is None:
        continue
    version = tuple(int(part) for part in match.group(1).split("-"))
    for device in runtime_devices:
        if device.get("isAvailable") and device["name"].startswith("iPhone"):
            devices.append({
                **device, "runtimeKey": runtime_key, "version": version,
                "osVersion": ".".join(str(part) for part in version),
            })
destination = sys.argv[2]
requested = re.search(r"(?:^|,)id=([^,]+)", destination)
if destination and requested is None:
    raise SystemExit("TEST_DESTINATION must contain an explicit simulator id.")
if requested:
    devices = [device for device in devices if device["udid"].lower() == requested.group(1).lower()]
else:
    devices.sort(key=lambda device: (device["version"], device.get("state") == "Booted"), reverse=True)
if not devices:
    raise SystemExit("No matching available iPhone simulator was found.")
device = devices[0]
print(device["udid"], device["state"], device["runtimeKey"], device["osVersion"],
      device.get("dataPath", ""), sep="\t")
PY
)"
IFS=$'\t' read -r PICKER_SIMULATOR_ID PICKER_SIMULATOR_STATE PICKER_RUNTIME_KEY PICKER_OS_VERSION PICKER_DEVICE_DATA <<< "$PICKER_DEVICE_RECORD"
printf 'Subtitle picker simulator: id=%s runtime=%s iOS=%s\n' \
  "$PICKER_SIMULATOR_ID" "$PICKER_RUNTIME_KEY" "$PICKER_OS_VERSION"
if [[ "$PICKER_SIMULATOR_STATE" != "Booted" ]]; then
  xcrun simctl boot "$PICKER_SIMULATOR_ID"
fi
xcrun simctl bootstatus "$PICKER_SIMULATOR_ID" -b
xcrun simctl launch "$PICKER_SIMULATOR_ID" com.apple.DocumentsApp \
  > "$PICKER_BUILD/SubtitlePicker-files-launch.log" 2>&1

PICKER_GROUP_ID="group.com.apple.FileProvider.LocalStorage"
PICKER_GROUP_PATH=""
if PICKER_GROUP_PATH="$(xcrun simctl get_app_container "$PICKER_SIMULATOR_ID" \
    com.apple.DocumentsApp "$PICKER_GROUP_ID" \
    2> "$PICKER_BUILD/SubtitlePicker-group-direct.log")"; then
  PICKER_GROUP_METHOD="simctl-explicit-group"
else
  # The simulator OS may expose shared groups only through container metadata.
  # Record both probes and verify the group identifier instead of guessing UUIDs.
  if xcrun simctl get_app_container "$PICKER_SIMULATOR_ID" com.apple.DocumentsApp groups \
      > "$PICKER_BUILD/SubtitlePicker-groups.log" 2>&1; then
    printf '%s\n' "Recorded Files app groups."
  else
    printf '%s\n' "simctl groups probe failed; checking this simulator's container metadata." >&2
  fi
  if [[ -z "$PICKER_DEVICE_DATA" ]]; then
    PICKER_FILES_DATA="$(xcrun simctl get_app_container "$PICKER_SIMULATOR_ID" com.apple.DocumentsApp data)"
    PICKER_DEVICE_DATA="$(python3 - "$PICKER_FILES_DATA" "$PICKER_SIMULATOR_ID" <<'PY'
from pathlib import Path
import sys

app_data = Path(sys.argv[1]).resolve()
device = next((parent for parent in app_data.parents if parent.name == sys.argv[2]), None)
if device is None or not (device / "data").is_dir():
    raise SystemExit("Cannot derive this simulator's data directory from the Files container.")
print(device / "data")
PY
)"
  fi
  PICKER_GROUP_PATH="$(python3 - "$PICKER_DEVICE_DATA" "$PICKER_GROUP_ID" \
      "$PICKER_BUILD/SubtitlePicker-group-metadata.json" <<'PY'
from pathlib import Path
import json
import plistlib
import sys

shared = Path(sys.argv[1]).resolve() / "Containers" / "Shared" / "AppGroup"
matches = []
observed = []
for metadata in sorted(shared.glob("*/.com.apple.mobile_container_manager.metadata.plist")):
    with metadata.open("rb") as stream:
        item = plistlib.load(stream)
    identifier = item.get("MCMMetadataIdentifier")
    observed.append({"identifier": identifier, "container": str(metadata.parent)})
    if identifier == sys.argv[2]:
        matches.append(metadata.parent)
Path(sys.argv[3]).write_text(json.dumps(observed, indent=2), encoding="utf-8")
if len(matches) != 1:
    raise SystemExit(f"Expected one local Files group, found {len(matches)}; see group metadata diagnostics.")
print(matches[0])
PY
)"
  PICKER_GROUP_METHOD="simulator-container-metadata"
fi

python3 - "$PICKER_ROOT" "$PICKER_GROUP_PATH" "$PICKER_GROUP_METHOD" "$PICKER_SIMULATOR_ID" \
    "$PICKER_RUNTIME_KEY" "$PICKER_OS_VERSION" <<'PY'
from pathlib import Path
import hashlib
import json
import shutil
import sys

root = Path(sys.argv[1]).resolve()
group = Path(sys.argv[2]).resolve()
if not group.is_dir():
    raise SystemExit(f"Resolved local Files group does not exist: {group}")
source = root / "NeiroApp/Tests/Resources/SubtitleArchives/equivalent.zip"
if not source.is_file():
    raise SystemExit(f"Required real ZIP fixture is missing: {source}")
storage = group / "File Provider Storage"
storage_preexisted = storage.is_dir()
folder = storage / "Downloads" / "Neiro Subtitle Picker Tests"
marker = folder / ".neiro-subtitle-picker-fixture.json"
owner = "NeiroSubtitlePickerTouchTests"
if folder.exists():
    if not marker.is_file() or json.loads(marker.read_text(encoding="utf-8")).get("owner") != owner:
        raise SystemExit(f"Refusing to overwrite an unowned Files directory: {folder}")
folder.mkdir(parents=True, exist_ok=True)
archive = folder / "RJ01619315.zip"
control = folder / "picker-control.txt"
shutil.copyfile(source, archive)
control.write_bytes(b"Neiro system document picker TXT control. This is not an archive.\n")
report = {
    "owner": owner,
    "simulator": sys.argv[4],
    "runtimeKey": sys.argv[5],
    "osVersion": sys.argv[6],
    "groupDiscovery": sys.argv[3],
    "group": str(group),
    "storagePreexisted": storage_preexisted,
    "browseRoute": ["Browse", "On My iPhone", "Downloads", folder.name],
    "files": [
        {"name": path.name, "path": str(path), "bytes": path.stat().st_size,
         "sha256": hashlib.sha256(path.read_bytes()).hexdigest()}
        for path in (archive, control)
    ],
    "capabilitiesChanged": [],
    "initialDirectoryURL": None,
    "note": "Only actual Files enumeration and the real import assertion establish UI success.",
}
marker.write_text(json.dumps(report, indent=2), encoding="utf-8")
(root / "build/SubtitlePicker-fixture.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
print(json.dumps(report, indent=2))
PY

PICKER_TEST_STATUS=0
if TEST_DESTINATION="platform=iOS Simulator,id=$PICKER_SIMULATOR_ID" \
    bash tools/test_work_menu_smoke.sh NeiroInteractionUITests/SubtitlePickerTouchTests; then
  PICKER_TEST_STATUS=0
else
  PICKER_TEST_STATUS=$?
fi

# Always emit errors and per-configuration results without tail truncation.
if [[ -f "$PICKER_BUILD/WorkMenuSmoke.log" ]]; then
  grep -E "error:|fatal error:|Test Case .*failed|SUBTITLE_PICKER_DIAGNOSTIC|SUBTITLE_PICKER_NAVIGATION|Executed|TEST SUCCEEDED|TEST FAILED" \
    "$PICKER_BUILD/WorkMenuSmoke.log" || true
fi
PICKER_DIAGNOSTIC_STATUS=0
if [[ -d "$PICKER_BUILD/WorkMenuSmoke.xcresult" ]]; then
  if ! xcrun xcresulttool get test-results summary --path "$PICKER_BUILD/WorkMenuSmoke.xcresult" \
      > "$PICKER_BUILD/SubtitlePicker-summary.json" 2> "$PICKER_BUILD/SubtitlePicker-summary-error.log"; then
    cat "$PICKER_BUILD/SubtitlePicker-summary-error.log" >&2
    PICKER_DIAGNOSTIC_STATUS=1
  else
    cat "$PICKER_BUILD/SubtitlePicker-summary.json"
  fi
  if ! xcrun xcresulttool export attachments --path "$PICKER_BUILD/WorkMenuSmoke.xcresult" \
      --output-path "$PICKER_BUILD/SubtitlePickerAttachments" \
      > "$PICKER_BUILD/SubtitlePicker-export.log" 2>&1; then
    cat "$PICKER_BUILD/SubtitlePicker-export.log" >&2
    PICKER_DIAGNOSTIC_STATUS=1
  fi
else
  printf '%s\n' "No xcresult was produced; inspect the complete WorkMenuSmoke.log." >&2
  PICKER_DIAGNOSTIC_STATUS=1
fi
if ! xcrun simctl io "$PICKER_SIMULATOR_ID" screenshot "$PICKER_BUILD/SubtitlePicker-last-screen.png" \
    > "$PICKER_BUILD/SubtitlePicker-screenshot.log" 2>&1; then
  cat "$PICKER_BUILD/SubtitlePicker-screenshot.log" >&2
fi
if [[ "$PICKER_TEST_STATUS" -ne 0 ]]; then
  exit "$PICKER_TEST_STATUS"
fi
exit "$PICKER_DIAGNOSTIC_STATUS"
