#!/bin/sh
# Capture the frozen Agent UI fixture without credentials or network requests.
# Usage: sh store/capture_agent_scene.sh <simulator-udid> <zh-Hans|en> <output.png>
# Both languages use DeepSeek. The native research preview is isolated.
set -eu
device=$1 language=$2 output=$3
container=$(xcrun simctl get_app_container "$device" net.lazyjazz.gameoflife data)
proof="$container/Documents/StoreScene.json"
if [ -f "$proof" ]; then mv "$proof" "$proof.previous"; fi
mkdir -p "$(dirname "$output")"
env SIMCTL_CHILD_GOL_STORE_SCENE=ai-glider xcrun simctl launch \
  --terminate-running-process "$device" net.lazyjazz.gameoflife \
  -AppleLanguages "($language)"
# Wait for the native preview to be ready, not a model response.
elapsed=0
while [ ! -f "$proof" ]; do
  if [ "$elapsed" -ge 45 ]; then
    echo 'Store scene did not become ready; inspect simulator rendering.' >&2
    exit 1
  fi
  sleep 2
  elapsed=$((elapsed + 2))
done
cp "$proof" "${output%.png}-evidence.json"
sleep 2
if [ -n "${4:-}" ]; then
  xcrun simctl io "$device" screenshot --display="$4" "$output"
else
  xcrun simctl io "$device" screenshot "$output"
fi
echo 'Frozen scene captured. Review previewResult and localized UI before upload.'
