#!/usr/bin/env bash
# Puts ONNX Runtime for iOS where ios/Podfile expects it, see README.md next to this file. Run it before "pod install".
set -euo pipefail

VERSION=1.23.2
# Of the package as nuget.org serves it. Packages there are never replaced, so this stays valid.
PACKAGE_SHA256=25fe172f7fcdf34f2b5b02c8b997f6b88abc282956849d4af4335af23d0c4e4a
PACKAGE_URL="https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/${VERSION}/microsoft.ml.onnxruntime.${VERSION}.nupkg"

TARGET="$(cd "$(dirname "$0")" && pwd)/onnxruntime-c"
STAMP="$TARGET/.fetched"

if [ -d "$TARGET/onnxruntime.xcframework" ] && [ "$(cat "$STAMP" 2> /dev/null)" = "$PACKAGE_SHA256" ]; then
  echo "ONNX Runtime ${VERSION} is already there"
  exit 0
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

echo "Downloading ONNX Runtime ${VERSION}"
# A download that stalls is given up and tried again: without the limits, curl waits for as long as the connection stays open
curl -fsSL --connect-timeout 30 --speed-limit 20000 --speed-time 60 --max-time 900 \
  --retry 5 --retry-delay 5 --retry-all-errors -o "$WORK/package.nupkg" "$PACKAGE_URL"
echo "${PACKAGE_SHA256}  $WORK/package.nupkg" | shasum -a 256 -c -

# The package is a zip file, the framework is another one inside of it
unzip -q "$WORK/package.nupkg" runtimes/ios/native/onnxruntime.xcframework.zip LICENSE -d "$WORK/package"
rm -rf "$TARGET/onnxruntime.xcframework" "$STAMP"
unzip -q "$WORK/package/runtimes/ios/native/onnxruntime.xcframework.zip" -d "$TARGET"
cp "$WORK/package/LICENSE" "$TARGET/LICENSE"
if [ ! -f "$TARGET/onnxruntime.xcframework/Info.plist" ]; then
  echo "The package doesn't contain onnxruntime.xcframework" >&2
  exit 1
fi
echo "$PACKAGE_SHA256" > "$STAMP"
echo "ONNX Runtime ${VERSION} is in $TARGET"
