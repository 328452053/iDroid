#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
out=build/home-frame
lib=idroid-home-frame.dylib
mkdir -p "$out"
xcrun -sdk iphoneos clang -arch arm64e -miphoneos-version-min=18.0 -Os -fobjc-arc \
  -Wall -Wextra -Werror -dynamiclib -install_name "/usr/libexec/$lib" \
  -framework Foundation -framework UIKit -framework QuartzCore -framework CoreGraphics \
  spikes/home-frame/HomeFrame.m -o "$out/$lib"
codesign -f -s - "$out/$lib"
codesign --verify --strict "$out/$lib"
