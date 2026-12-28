#!/bin/zsh
# Runs the media playback tests on this Mac. Needs the Xcode command line tools and ffmpeg.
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
clip() { ffmpeg -v error -f lavfi -i testsrc=size=320x180:rate=24 -f lavfi -i anullsrc=r=44100:cl=stereo -t "$1" -pix_fmt yuv420p "${@:3}" "$work/$2"; }
clip 4 clip.mp4 -c:v libx264 -c:a aac
for ext in mp4 m4v mov; do
  clip 1.6 "short.$ext" -c:v libx264 -c:a aac
done
clip 1.6 undecodable.mov -c:v ffv1 -c:a aac
cp "$work/short.aiff" "$work/short.aif"

swiftc -swift-version 5 -target "$(uname -m)-apple-macosx12.0" -o "$work/tests" \
  "$root"/MuseBleProbe/Media{Sources,Backends,Playback}.swift "$root/Tests/MediaPlayback/main.swift"
"$work/tests" "$work"
