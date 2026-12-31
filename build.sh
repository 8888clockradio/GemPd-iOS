#!/bin/sh
# usage: ./build.sh [iphonesimulator|iphoneos]   (default: both, Release, arm64, unsigned)
set -e
cd "$(dirname "$0")"
cmake -S . -B build -G Xcode -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_ARCHITECTURES=arm64
for sdk in ${1:-iphonesimulator iphoneos}; do
  xcodebuild -project build/GemPd.xcodeproj -target GemPd -configuration Release -sdk "$sdk" \
    ARCHS=arm64 CODE_SIGNING_ALLOWED=NO -quiet build
  echo "built: $PWD/build/Release-$sdk/GemPd.app"
done
