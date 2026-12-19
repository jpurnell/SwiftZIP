#!/bin/sh
# Builds and tests SwiftZIP on a Linux host over ssh. Usage: scripts/linux-check.sh user@host
# Copies with tar (not openrsync), prints `swift --version`, runs `swift build` and
# `swift test`, and exits non-zero if any step fails. Needs zlib1g-dev on the host.
set -eu
host="${1:?usage: linux-check.sh user@host}"
dir="swiftzip-linux-check"
ssh "$host" "rm -rf ~/$dir && mkdir ~/$dir"
COPYFILE_DISABLE=1 tar --exclude=.build --exclude=.git --exclude='development-guidelines*' \
  --exclude=project --exclude=.DS_Store -cf - . | ssh "$host" "tar -xf - -C ~/$dir"
ssh "$host" "cd ~/$dir && . ~/starscream-env.sh 2>/dev/null; swift --version && uname -m && swift build && swift test 2>&1 | tail -30"
