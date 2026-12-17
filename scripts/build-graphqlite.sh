#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DEFAULT_SRC_DIR="$(cd "$REPO_ROOT/../.." && pwd)/elui/references/graphqlite"
SRC_DIR="${1:-$DEFAULT_SRC_DIR}"

if [ ! -f "$SRC_DIR/src/extension.c" ]; then
  echo "Error: graphqlite source not found at '$SRC_DIR' (expected src/extension.c)" >&2
  exit 1
fi
SRC_DIR="$(cd "$SRC_DIR" && pwd)"

find_bison() {
  local candidates=()
  [ -n "${BISON:-}" ] && candidates+=("$BISON")
  candidates+=(
    "/opt/homebrew/opt/bison/bin/bison"
    "/usr/local/opt/bison/bin/bison"
  )
  local path_bison
  path_bison="$(command -v bison || true)"
  [ -n "$path_bison" ] && candidates+=("$path_bison")

  for bin in "${candidates[@]}"; do
    if [ -x "$bin" ]; then
      local ver
      ver="$("$bin" --version | head -n 1 | grep -Eo '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1 || true)"
      if [ -n "$ver" ]; then
        local major minor
        major="$(echo "$ver" | cut -d. -f1)"
        minor="$(echo "$ver" | cut -d. -f2)"
        if [ "$major" -gt 3 ] || { [ "$major" -eq 3 ] && [ "$minor" -ge 6 ]; }; then
          echo "$bin"
          return 0
        fi
      fi
    fi
  done
  return 1
}

BISON_BIN="$(find_bison || true)"
if [ -z "$BISON_BIN" ]; then
  echo "Error: Bison >= 3.6 not found (checked \$BISON, /opt/homebrew/opt/bison/bin/bison, /usr/local/opt/bison/bin/bison, PATH)." >&2
  exit 1
fi

FLEX_BIN="${FLEX:-$(command -v flex || true)}"
if [ -z "$FLEX_BIN" ] || [ ! -x "$FLEX_BIN" ]; then
  echo "Error: flex not found." >&2
  exit 1
fi

echo "Using BISON: $BISON_BIN ($("$BISON_BIN" --version | head -n 1))"
echo "Using FLEX:  $FLEX_BIN ($("$FLEX_BIN" --version | head -n 1))"
echo "Using SRC:   $SRC_DIR"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

GEN_DIR="$WORK_DIR/gen"
STAGE_DIR="$WORK_DIR/stage"
OBJ_ROOT="$WORK_DIR/obj"
mkdir -p "$GEN_DIR" "$STAGE_DIR" "$OBJ_ROOT"

echo "==> Generating Cypher Bison grammar & Flex scanner..."
"$BISON_BIN" -d -o "$GEN_DIR/cypher_gram.tab.c" "$SRC_DIR/src/backend/parser/cypher_gram.y"
"$FLEX_BIN" -o "$GEN_DIR/cypher_scanner.c" --header="$GEN_DIR/cypher_flex.h" "$SRC_DIR/src/backend/parser/cypher_scanner.l"

STATIC_SRCS=()
while IFS= read -r line; do
  STATIC_SRCS+=("$line")
done < <(find "$SRC_DIR/src" -name "*.c" ! -name "main.c" | sort)

ALL_SRCS=(
  "${STATIC_SRCS[@]}"
  "$GEN_DIR/cypher_scanner.c"
  "$GEN_DIR/cypher_gram.tab.c"
)
echo "==> Total C translation units: ${#ALL_SRCS[@]}"

COMMON_INC=(
  "-I$SRC_DIR/bindings/python/vendor/sqlite"
  "-I$SRC_DIR/src/include"
  "-I$GEN_DIR"
)
COMMON_CFLAGS="-DGRAPHQLITE_EXTENSION -O2 -fPIC"

write_ios_plist() {
  local plist_path="$1"
  local min_os="$2"
  cat > "$plist_path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>graphqlite</string>
	<key>CFBundleIdentifier</key>
	<string>com.elearnet.graphqlite</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>graphqlite</string>
	<key>CFBundlePackageType</key>
	<string>FMWK</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0.0</string>
	<key>CFBundleSignature</key>
	<string>????</string>
	<key>CFBundleVersion</key>
	<string>1.0.0</string>
	<key>MinimumOSVersion</key>
	<string>${min_os}</string>
</dict>
</plist>
EOF
}

write_macos_plist() {
  local plist_path="$1"
  cat > "$plist_path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>graphqlite</string>
	<key>CFBundleIdentifier</key>
	<string>com.elearnet.graphqlite</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>graphqlite</string>
	<key>CFBundlePackageType</key>
	<string>FMWK</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0.0</string>
	<key>CFBundleSignature</key>
	<string>????</string>
	<key>CFBundleVersion</key>
	<string>1.0.0</string>
</dict>
</plist>
EOF
}

compile_objects() {
  local cc="$1"
  local sdk_flags="$2"
  local target_flag="$3"
  local obj_dir="$4"
  mkdir -p "$obj_dir"

  local idx=0
  for src in "${ALL_SRCS[@]}"; do
    local base
    base="$(basename "$src" .c)"
    local extra=""
    case "$src" in
      *cypher_scanner.c) extra="-Wno-sign-compare" ;;
      *cypher_gram.tab.c) extra="-Wno-unused-but-set-variable" ;;
    esac
    "$cc" $COMMON_CFLAGS $target_flag $sdk_flags "${COMMON_INC[@]}" $extra -c "$src" -o "$obj_dir/${idx}_${base}.o" &
    idx=$((idx + 1))
    # Limit parallelism to 8 jobs
    if [ $((idx % 8)) -eq 0 ]; then
      wait
    fi
  done
  wait
}

build_apple_slice() {
  local slice="$1"
  local sdk="$2"
  local target_triple="$3"
  local layout="$4"
  local install_name="$5"
  local min_os="$6"

  echo "==> Building Apple slice: $slice ($sdk, $target_triple)..."
  local sdk_path cc
  sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
  cc="$(xcrun --sdk "$sdk" --find clang)"

  local obj_dir="$OBJ_ROOT/$slice"
  compile_objects "$cc" "-isysroot $sdk_path" "-target $target_triple" "$obj_dir"

  local objs=()
  while IFS= read -r obj; do
    objs+=("$obj")
  done < <(find "$obj_dir" -name "*.o" | sort)

  local fwk_dir="$STAGE_DIR/$slice/graphqlite.framework"
  local bin_out
  if [ "$layout" = "versioned" ]; then
    mkdir -p "$fwk_dir/Versions/A/Resources"
    bin_out="$fwk_dir/Versions/A/graphqlite"
    write_macos_plist "$fwk_dir/Versions/A/Resources/Info.plist"
    ln -s A "$fwk_dir/Versions/Current"
    ln -s Versions/Current/graphqlite "$fwk_dir/graphqlite"
    ln -s Versions/Current/Resources "$fwk_dir/Resources"
  else
    mkdir -p "$fwk_dir"
    bin_out="$fwk_dir/graphqlite"
    write_ios_plist "$fwk_dir/Info.plist" "$min_os"
  fi

  # Link strictly WITHOUT -lsqlite3 and WITHOUT -undefined dynamic_lookup
  "$cc" -dynamiclib -target "$target_triple" -isysroot "$sdk_path" \
    -install_name "$install_name" \
    "${objs[@]}" \
    -o "$bin_out"
}

build_apple_slice "macos-arm64" "macosx" "arm64-apple-macos11.0" "versioned" "@rpath/graphqlite.framework/Versions/A/graphqlite" "11.0"
build_apple_slice "ios-arm64" "iphoneos" "arm64-apple-ios13.0" "flat" "@rpath/graphqlite.framework/graphqlite" "13.0"
build_apple_slice "ios-arm64-simulator" "iphonesimulator" "arm64-apple-ios14.0-simulator" "flat" "@rpath/graphqlite.framework/graphqlite" "14.0"

OUT_XCF="$REPO_ROOT/ios/graphqlite.xcframework"
rm -rf "$OUT_XCF"
echo "==> Creating $OUT_XCF..."
xcodebuild -create-xcframework \
  -framework "$STAGE_DIR/macos-arm64/graphqlite.framework" \
  -framework "$STAGE_DIR/ios-arm64/graphqlite.framework" \
  -framework "$STAGE_DIR/ios-arm64-simulator/graphqlite.framework" \
  -output "$OUT_XCF"

echo "==> Signing and verifying Apple slices..."
for spec in \
  "macos-arm64:Versions/A/graphqlite" \
  "ios-arm64:graphqlite" \
  "ios-arm64-simulator:graphqlite"; do
  slice="${spec%%:*}"
  rel_bin="${spec#*:}"
  fwk="$OUT_XCF/$slice/graphqlite.framework"
  bin="$fwk/$rel_bin"

  codesign -f -s - --identifier com.elearnet.graphqlite "$fwk"
  codesign --verify --deep --strict "$fwk"

  lipo_out="$(lipo -info "$bin")"
  echo "  [$slice] $lipo_out"
  if [[ "$lipo_out" != *"arm64"* ]]; then
    echo "Error: $bin is not arm64" >&2
    exit 1
  fi

  otool_out="$(otool -L "$bin")"
  if echo "$otool_out" | grep -qi "sqlite3"; then
    echo "Error: $bin unexpectedly links sqlite3:" >&2
    echo "$otool_out" >&2
    exit 1
  fi

  if ! nm -gU "$bin" | grep -q "_sqlite3_graphqlite_init"; then
    echo "Error: _sqlite3_graphqlite_init not exported in $bin" >&2
    exit 1
  fi
done
echo "✅ Apple graphqlite.xcframework built & verified!"

# Android NDK build
find_ndk() {
  if [ -n "${ANDROID_NDK_HOME:-}" ] && [ -d "$ANDROID_NDK_HOME" ]; then
    echo "$ANDROID_NDK_HOME"
    return 0
  fi
  if [ -n "${NDK_HOME:-}" ] && [ -d "$NDK_HOME" ]; then
    echo "$NDK_HOME"
    return 0
  fi
  local sdk_ndk_dir="${ANDROID_HOME:-$HOME/Library/Android/sdk}/ndk"
  if [ -d "$sdk_ndk_dir" ]; then
    local latest
    latest="$(ls -1 "$sdk_ndk_dir" | sort -V | tail -n 1 || true)"
    if [ -n "$latest" ] && [ -d "$sdk_ndk_dir/$latest" ]; then
      echo "$sdk_ndk_dir/$latest"
      return 0
    fi
  fi
  return 1
}

NDK_DIR="$(find_ndk || true)"
if [ -n "$NDK_DIR" ]; then
  TOOLCHAIN_BIN="$NDK_DIR/toolchains/llvm/prebuilt/darwin-x86_64/bin"
  if [ ! -d "$TOOLCHAIN_BIN" ]; then
    TOOLCHAIN_BIN="$NDK_DIR/toolchains/llvm/prebuilt/darwin-arm64/bin"
  fi
  echo "==> Building Android libgraphqlite.so using NDK: $NDK_DIR"
  READELF_BIN="$TOOLCHAIN_BIN/llvm-readelf"
  NM_BIN="$TOOLCHAIN_BIN/llvm-nm"

  for abi_spec in \
    "arm64-v8a:aarch64-linux-android24-clang" \
    "armeabi-v7a:armv7a-linux-androideabi24-clang" \
    "x86:i686-linux-android24-clang" \
    "x86_64:x86_64-linux-android24-clang"; do
    abi="${abi_spec%%:*}"
    clang_name="${abi_spec#*:}"
    cc="$TOOLCHAIN_BIN/$clang_name"
    obj_dir="$OBJ_ROOT/android-$abi"
    out_dir="$REPO_ROOT/android/src/main/libgraphqlite/$abi"
    out_so="$out_dir/libgraphqlite.so"
    mkdir -p "$out_dir"

    echo "  -> Compiling Android $abi ($clang_name)..."
    compile_objects "$cc" "" "" "$obj_dir"

    objs=()
    while IFS= read -r obj; do
      objs+=("$obj")
    done < <(find "$obj_dir" -name "*.o" | sort)

    "$cc" -shared -fPIC -O2 -DGRAPHQLITE_EXTENSION \
      -Wl,-soname,libgraphqlite.so \
      -Wl,-z,max-page-size=16384 \
      "${objs[@]}" \
      -lm \
      -o "$out_so"

    if "$READELF_BIN" -d "$out_so" | grep -qi "libsqlite3"; then
      echo "Error: $out_so unexpectedly links libsqlite3" >&2
      exit 1
    fi
    if ! "$NM_BIN" -D "$out_so" | grep -q "sqlite3_graphqlite_init"; then
      echo "Error: sqlite3_graphqlite_init not exported in $out_so" >&2
      exit 1
    fi
    echo "  [$abi] OK ($(wc -c < "$out_so" | tr -d ' ') bytes)"
  done
  echo "✅ Android libgraphqlite.so built & verified for all 4 ABIs!"
else
  echo "⚠️ Android NDK not found; skipped Android .so compilation."
fi
