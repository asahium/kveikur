#!/bin/bash
# Builds build/kveikur-tools.zip: kveikur-library and kveikur-lyrics for a Mac without Xcode or a checkout.
set -euo pipefail
cd "$(dirname "$0")"
OUT="$PWD/../build/kveikur-tools"
rm -rf "$OUT" "$OUT.zip"
mkdir -p "$OUT/aligner"
for t in kveikur-library kveikur-lyrics; do
    for a in arm64 x86_64; do (cd $t && swift build -c release --triple $a-apple-macosx15.0 --scratch-path .build/$a >/dev/null); done
    lipo -create $t/.build/{arm64,x86_64}/release/$t -output "$OUT/$t"
    codesign --force --sign - "$OUT/$t"
done
cp kveikur-lyrics/aligner/{align.py,pyproject.toml,uv.lock} "$OUT/aligner/"
cp kveikur-lyrics/background.sh "$OUT/"
ditto -c -k --keepParent "$OUT" "$OUT.zip"
echo "Built $OUT.zip"
