#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

RED='\033[0;31m'
GREEN='\033[0;32m'
BOLD='\033[1m'
RESET='\033[0m'

fail=0

# ── iOS unit tests ──────────────────────────────────────────────────

echo -e "\n${BOLD}Running iOS unit tests…${RESET}\n"

derive_destination() {
  xcrun simctl list devices available --json | xcrun python3 -c '
import json, os, sys

name = os.environ.get("SIMULATOR_NAME")
version = os.environ.get("SIMULATOR_OS")
choices = []
for runtime, devices in json.load(sys.stdin)["devices"].items():
    if ".iOS-" not in runtime:
        continue
    ios = runtime.split(".iOS-")[1].replace("-", ".")
    if version and ios != version:
        continue
    for device in devices:
        if name:
            if device["name"] != name:
                continue
        elif ".iPhone-" not in device["deviceTypeIdentifier"]:
            continue
        choices.append((tuple(map(int, ios.split("."))), device["udid"]))
if choices:
    print("platform=iOS Simulator,id=" + max(choices)[1])
'
}

SIMULATOR_DESTINATION="${SIMULATOR_DESTINATION-}"
if [ -z "$SIMULATOR_DESTINATION" ]; then
  SIMULATOR_DESTINATION="$(derive_destination)"
fi

if [ -z "$SIMULATOR_DESTINATION" ]; then
  echo -e "\n${RED}✖ No matching iOS simulator found${RESET}"
  fail=1
else
  echo "Using iOS simulator: $SIMULATOR_DESTINATION"
  RESULT_BUNDLE_PATH="$ROOT/.build/TestResults.xcresult"
  rm -rf "$RESULT_BUNDLE_PATH"

  if xcodebuild test \
    -project "$ROOT/linkstr.xcodeproj" \
    -scheme linkstr \
    -destination "$SIMULATOR_DESTINATION" \
    -resultBundlePath "$RESULT_BUNDLE_PATH" \
    -quiet; then
    echo -e "\n${GREEN}✔ iOS tests passed${RESET}"
  else
    echo -e "\n${RED}✖ iOS tests failed${RESET}"
    fail=1
  fi
fi

# ── Go tests (push-service) ────────────────────────────────────────

echo -e "\n${BOLD}Running push-service Go tests…${RESET}\n"

if (cd "$ROOT/push-service" && go vet ./... && go test -v -race -count=1 ./...); then
  echo -e "\n${GREEN}✔ Go tests passed${RESET}"
else
  echo -e "\n${RED}✖ Go tests failed${RESET}"
  fail=1
fi

# ── Summary ─────────────────────────────────────────────────────────

echo ""
if [ "$fail" -ne 0 ]; then
  echo -e "${RED}${BOLD}Some tests failed.${RESET}"
  exit 1
else
  echo -e "${GREEN}${BOLD}All tests passed.${RESET}"
fi
