#!/bin/bash
cd "$(dirname "$0")" || exit 1
LOG="$PWD/build-install.log"
{
  echo "== build $(date)"
  UNIVERSAL=1 ./Scripts/build_app.sh && echo BUILD_OK || echo BUILD_FAIL
} 2>&1 | tee "$LOG"
APP="$PWD/DELIVERABLES/ImageCuller.app"
if grep -q BUILD_OK "$LOG" && [ -d "$APP" ]; then
  pkill -x ImageCuller; sleep 1
  rm -rf /Applications/ImageCuller.app && ditto "$APP" /Applications/ImageCuller.app && echo INSTALL_OK | tee -a "$LOG"
fi
echo DONE | tee -a "$LOG"
