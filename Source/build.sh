#!/bin/zsh
set -euo pipefail
project_dir="${0:A:h}"
output_dir="${1:-$project_dir/../Build}"
application_dir="$output_dir/SleepToggle.app"
mkdir -p "$application_dir/Contents/MacOS" "$application_dir/Contents/Resources" "$output_dir/module-cache"
xcrun clang -arch arm64 -mmacosx-version-min=13.0 -std=c11 -Wall -Wextra -Werror -O2 "$project_dir/power-helper.c" -o "$application_dir/Contents/MacOS/power-helper"
xcrun swiftc -target arm64-apple-macosx13.0 -swift-version 5 -O -module-cache-path "$output_dir/module-cache" \
  -framework AppKit -framework Carbon -framework ServiceManagement \
  "$project_dir/SleepToggle.swift" -o "$application_dir/Contents/MacOS/SleepToggle"
cp "$project_dir/Info.plist" "$application_dir/Contents/Info.plist"
codesign --force --sign - "$application_dir/Contents/MacOS/power-helper"
codesign --force --sign - "$application_dir"
codesign --verify --deep --strict "$application_dir"
print -r -- "$application_dir"
