#!/bin/zsh
# Runs the MediaPlayback.swift tests on this Mac. Needs the Xcode command line tools and ffmpeg.
set -euo pipefail

root=${0:A:h:h}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

command -v ffmpeg >/dev/null || { echo "ffmpeg is required: brew install ffmpeg" >&2; exit 1; }

silence() { ffmpeg -v error -f lavfi -i anullsrc=r=44100:cl=stereo -t "$1" "$work/$2"; }
silence 80 long.mp3
for ext in mp3 m4a aac wav aiff; do
  silence 1.6 "short.$ext"
done
cp "$work/short.aiff" "$work/short.aif"

swiftc -swift-version 5 -o "$work/tests" \
  "$root/MuseBleProbe/MediaPlayback.swift" "$root/Tests/MediaPlayback/main.swift"
"$work/tests" "$work"
