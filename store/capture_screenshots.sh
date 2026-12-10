#!/bin/sh
# Capture the five original paused scenes plus the frozen Agent scene.
# Usage: capture_screenshots.sh <iphone-udid> <ipad-udid|none> <raw-dir> [phone-prefix]
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
python3 "$HERE/capture_fixed_scenes.py" "$1" "${4:-iphone-large}" "$3"
if [ "$2" != none ]; then
  python3 "$HERE/capture_fixed_scenes.py" "$2" ipad "$3"
fi
