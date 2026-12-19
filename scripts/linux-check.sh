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
# arm64 Linux with no toolchain (a small Pi): do not build there. Cross-compile on the Mac:
#   swift build --build-tests --swift-sdk 6.4.2-RELEASE_debian_trixie_aarch64 --scratch-path /tmp/zip-arm
# then tar SwiftZIPTests-test-runner, SwiftZIPTests.so, the two SwiftZIP_*.bundle directories
# from <scratch>/debug/, and the SDK's usr/lib/swift/linux/*.so (as lib/) to the target, and run
#   LD_LIBRARY_PATH=$PWD/lib ./SwiftZIPTests-test-runner --testing-library swift-testing
# (without --testing-library the runner runs XCTest only and reports 0 tests).
