#!/bin/sh
# Builds Rakta.app into build/.   ./scripts/build.sh        fast build, for development
#                                 ./scripts/build.sh --release   optimized build
set -eu
cd "$(dirname "$0")/.."
PATH="$HOME/.blood/bin:$PATH"
app=build/Rakta.app

# Any letter outside ASCII would stop the whole app there.
if blood lint 2>&1 | grep unsafe_text_push_byte; then echo "Fix the lines above first."; exit 1; fi

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
blood build "${1:---dev}" -o "$app/Contents/MacOS/Rakta"
cp assets/Info.plist "$app/Contents/Info.plist"
cp assets/Rakta.icns "$app/Contents/Resources/Rakta.icns"

# macOS ties permissions to the signature. With a real certificate they survive a rebuild;
# without one, Rakta must be allowed again after every build.
name=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development[^"]*\)".*/\1/p' | head -1)
codesign --force --options runtime --entitlements assets/Rakta.entitlements --sign "${name:--}" "$app"
echo "Built $app"
