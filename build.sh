#!/bin/bash
# Term.ipa, not signed by Apple: for an iOS that installs apps without Apple's signature and lets an app start
# programs (the K40 port), or for whatever re-signs it.
#   macOS:      ./build.sh                      (Xcode's clang and iPhoneOS SDK, through xcrun)
#   elsewhere:  CC=<a clang that targets iOS and links with ld64> SDK=<an iPhoneOS SDK> ./build.sh
#               e.g. CC=xnu-clang SDK=$THEOS/sdks/iPhoneOS16.5.sdk
# OUT=DIR (default build/): DIR/Payload/Term.app and DIR/Term.ipa. With ldid on PATH (or LDID=another) the program
# is signed ad hoc.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${OUT:-$HERE/build}
if [ -z "${SDK:-}" ] && command -v xcrun >/dev/null 2>&1; then
	SDK=$(xcrun --sdk iphoneos --show-sdk-path)
	CC=${CC:-$(xcrun --sdk iphoneos --find clang)}
fi
: "${SDK:?SDK: an iPhoneOS SDK (on macOS xcrun finds it)}"
CC=${CC:-clang}
LDID=${LDID:-ldid}
APP=$OUT/Payload/Term.app
OBJ=$OUT/obj

rm -rf "$OUT/Payload" "$OUT/Term.ipa"
mkdir -p "$APP" "$OBJ"
# libvterm (vterm/, MIT, 0.3.3), C99
for f in "$HERE"/vterm/src/*.c; do
	$CC -target arm64-apple-ios15.0 -isysroot "$SDK" -O2 -std=c99 -w -I"$HERE/vterm/include" -I"$HERE/vterm/src" \
		-c "$f" -o "$OBJ/$(basename "$f" .c).o"
done
$CC -target arm64-apple-ios15.0 -isysroot "$SDK" -O1 -fobjc-arc -Wall -Wno-unused-parameter -I"$HERE/vterm/include" \
	-framework UIKit -framework Foundation -framework CoreGraphics -framework CoreText -framework QuartzCore \
	-o "$APP/Term" "$HERE/main.m" "$OBJ"/*.o
if command -v "$LDID" >/dev/null 2>&1; then
	"$LDID" -S "$APP/Term"
	echo "build.sh: signed by $LDID"
fi
sed 's/\r$//' "$HERE/Info.plist" > "$APP/Info.plist"
python3 -I "$HERE/mkicon.py" "$APP"
printf 'APPL????' > "$APP/PkgInfo"
(cd "$OUT" && python3 -c "import shutil; shutil.make_archive('Term', 'zip', '.', 'Payload')" && mv Term.zip Term.ipa)
ls -l "$OUT/Term.ipa"
