#!/bin/bash
# iPad simulator for CI. "up" prints the UDID to use, "down" cleans up.
# GitHub's Macs are fresh every time, so any iPad Pro will do. Our own Mac keeps its simulators
# between runs, so there each run gets a brand new one and deletes it afterwards.
set -euo pipefail
NAME=claudebook-ci

remove_ours() {
  xcrun simctl list devices -j | jq -r --arg n "$NAME" '.devices[][] | select(.name == $n) | .udid' |
    while read -r udid; do
      xcrun simctl shutdown "$udid" 2>/dev/null || true
      xcrun simctl delete "$udid"
    done
}

case "${1:-}" in
  up)
    if [ "${RUNNER_ENVIRONMENT:-}" != self-hosted ]; then
      UDID=$(xcrun simctl list devices available -j | jq -r '[.devices[][] | select(.name | test("iPad Pro"))][0].udid // empty')
    else
      remove_ours >&2
      RUNTIME=$(xcrun simctl list runtimes available -j |
        jq -c '[.runtimes[] | select(.identifier | test("SimRuntime.iOS-"))] | sort_by(.version | split(".") | map(tonumber)) | last // empty')
      TYPE=$(jq -r '(.supportedDeviceTypes // []) as $t | ([$t[] | select(.name | test("iPad Pro 11"))] + [$t[] | select(.name | test("iPad Pro"))])[0].identifier // empty' <<< "$RUNTIME")
      [ -n "$TYPE" ] || { echo "No iOS runtime with an iPad Pro is installed" >&2; exit 1; }
      UDID=$(xcrun simctl create "$NAME" "$TYPE" "$(jq -r .identifier <<< "$RUNTIME")")
    fi
    if [ -z "$UDID" ]; then
      echo "No available iPad Pro simulator found" >&2
      xcrun simctl list devices available >&2
      exit 1
    fi
    echo "Using $(xcrun simctl list devices | grep "$UDID")" >&2
    echo "$UDID"
    ;;
  down)
    [ "${RUNNER_ENVIRONMENT:-}" != self-hosted ] || remove_ours
    ;;
  *) echo "usage: ci-simulator.sh up|down" >&2; exit 2 ;;
esac
