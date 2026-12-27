#!/bin/bash
# Build WorldClock.app (universal x86_64 + arm64, ad-hoc signed) together with
# a pure-code vector AppIcon.icns (16–512 px, indexed PNG, ~38 KB).
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$PWD"
APP="$ROOT/build/WorldClock.app"
command -v clang >/dev/null || { echo "clang not found (need Command Line Tools)"; exit 1; }
command -v python3 >/dev/null || { echo "python3 not found (need system Python 3 + Pillow)"; exit 1; }

# Pick a usable macOS SDK: prefer WC_SDK or the active xcrun SDK, verify it
# with a tiny compile+link probe, then fall back to the newest working
# Command Line Tools SDK (older SDKs can be more reliable on new betas).
SDK="${WC_SDK:-$(xcrun --show-sdk-path 2>/dev/null || true)}"
sdk_usable() {
  local candidate="$1" probe_dir
  [ -n "$candidate" ] && [ -d "$candidate" ] || return 1
  probe_dir="$(mktemp -d)"
  printf 'int main(void){return 0;}\n' > "$probe_dir/probe.c"
  if clang -isysroot "$candidate" -mmacosx-version-min=13.0 -arch arm64 -arch x86_64 \
      -o "$probe_dir/probe" "$probe_dir/probe.c" >/dev/null 2>&1; then
    rm -rf "$probe_dir"
    return 0
  fi
  rm -rf "$probe_dir"
  return 1
}
if ! sdk_usable "$SDK"; then
  for candidate in $(ls -1d /Library/Developer/CommandLineTools/SDKs/MacOSX*.sdk 2>/dev/null | sort -V -r); do
    if sdk_usable "$candidate"; then
      SDK="$candidate"
      break
    fi
  done
fi
if ! sdk_usable "$SDK"; then
  echo "No usable macOS SDK found; set WC_SDK to a valid SDK path" >&2
  exit 1
fi
echo "Using SDK: $SDK"
rm -rf "$APP" "$ROOT/build/WorldClock" "$ROOT/build/icongen" \
       "$ROOT/build/icon-src" "$ROOT/build/icon-png" "$ROOT/build/AppIcon.icns"
mkdir -p "$ROOT/build"
clang -fobjc-arc -fmodules -O2 -Wall -Wextra -Wno-unused-parameter \
  -mmacosx-version-min=13.0 -isysroot "$SDK" \
  -arch arm64 -arch x86_64 \
  -framework Cocoa -framework QuartzCore -framework IOKit -framework CoreGraphics \
  -o "$ROOT/build/WorldClock" "$ROOT/src/WorldClock.m"

# --- App icon: pure-code vector render -> quantized indexed PNG -> tiny ICNS ---
echo "Generating AppIcon.icns from vector code..."
clang -fobjc-arc -fmodules -O2 -Wall -Wextra -Wno-unused-parameter \
  -mmacosx-version-min=13.0 -isysroot "$SDK" \
  -framework Foundation -framework CoreGraphics -framework ImageIO -framework CoreServices \
  -o "$ROOT/build/icongen" "$ROOT/tools/icongen.m"
mkdir -p "$ROOT/build/icon-src"
"$ROOT/build/icongen" "$ROOT/build/icon-src"
python3 "$ROOT/tools/pack_icon.py" --src "$ROOT/build/icon-src" \
  --out "$ROOT/build/AppIcon.icns" --png-dir "$ROOT/build/icon-png" --verbose

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/build/WorldClock" "$APP/Contents/MacOS/WorldClock"
chmod +x "$APP/Contents/MacOS/WorldClock"
cp "$ROOT/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/build/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
xattr -cr "$APP"
# File-provider folders (e.g. synced Documents) may re-attach FinderInfo/FPFS
# attributes right after creation; clear them again and retry signing briefly.
signed=0
for attempt in 1 2 3 4 5 6 7 8 9 10; do
  xattr -d com.apple.FinderInfo "$APP" 2>/dev/null || true
  xattr -d 'com.apple.fileprovider.fpfs#P' "$APP" 2>/dev/null || true
  if codesign --force --deep --sign - "$APP" >/dev/null 2>&1; then
    signed=1
    break
  fi
  sleep 0.2
done
if [ "$signed" -ne 1 ]; then
  echo "codesign failed" >&2
  codesign --force --deep --sign - "$APP" || true
  exit 1
fi
echo "Built: $APP"
echo "AppIcon.icns: $(stat -f%z "$APP/Contents/Resources/AppIcon.icns") bytes"
lipo -info "$APP/Contents/MacOS/WorldClock"
# Verify right after clearing any file-provider attributes; retry briefly in
# case a syncing file provider re-attaches FinderInfo between the two steps.
verified=0
for attempt in 1 2 3 4 5 6 7 8 9 10; do
  xattr -cr "$APP" 2>/dev/null || true
  xattr -d com.apple.FinderInfo "$APP" 2>/dev/null || true
  xattr -d 'com.apple.fileprovider.fpfs#P' "$APP" 2>/dev/null || true
  if codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then
    verified=1
    break
  fi
  sleep 0.2
done
if [ "$verified" -ne 1 ]; then
  echo "Signature verification failed" >&2
  exit 1
fi
echo "Signature verified: OK"
echo "Self-test:"
"$APP/Contents/MacOS/WorldClock" --self-test
# Optional icon review sheet:
#   python3 tools/make_preview.py --src build/icon-png --out ./worldclock-icon-preview.png
