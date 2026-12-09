#!/bin/sh
# Builds libgit2 as a static libgit2.xcframework for iOS (device, and the
# simulator on arm64 and x86_64) into ios/libgit2/build/. It needs macOS with
# Xcode and cmake, so it runs in CI and on a Mac, never on Linux.
#
# The headers in the xcframework carry a module map named CLibgit2 with the
# same shim as ../TaskSyncCore/Sources/CLibgit2, so the app compiles
# GitStore.swift as it is.
set -eu

VERSION=1.9.1
SHA256=14cab3014b2b7ad75970ff4548e83615f74d719afe00aa479b4a889c1e13fc00
IOS_MIN=17.0

here=$(cd "$(dirname "$0")" && pwd)
build="$here/build"
out="$build/libgit2.xcframework"

if [ -d "$out" ]; then
  echo "$out exists; delete $build to rebuild"
  exit 0
fi

# CMake finds the iOS SDKs through xcrun. Without them it stops with only
# "iphoneos is not an iOS SDK".
for sdk in iphoneos iphonesimulator; do
  xcrun --sdk "$sdk" --show-sdk-path >/dev/null 2>&1 || {
    echo "xcrun finds no $sdk SDK in $(xcode-select -p)." >&2
    echo "Point it at Xcode, not the Command Line Tools:" >&2
    echo "  sudo xcode-select -s /Applications/Xcode.app" >&2
    echo "and unset DEVELOPER_DIR and SDKROOT if a nix shell set them." >&2
    exit 1
  }
done

rm -rf "$build"
mkdir -p "$build"
cd "$build"

curl -fsSL -o libgit2.tar.gz "https://github.com/libgit2/libgit2/archive/refs/tags/v$VERSION.tar.gz"
echo "$SHA256  libgit2.tar.gz" | shasum -a 256 -c -
tar xzf libgit2.tar.gz
src="$build/libgit2-$VERSION"

# One static library per slice: $1 is the slice's name, $2 the SDK, $3 the
# architectures.
build_slice() {
  name=$1
  sdk=$2
  archs=$3
  cmake -S "$src" -B "$build/$name" -G Xcode \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$sdk" \
    -DCMAKE_OSX_ARCHITECTURES="$archs" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_MIN" \
    -DCMAKE_XCODE_ATTRIBUTE_ONLY_ACTIVE_ARCH=NO \
    -DBUILD_SHARED_LIBS=OFF \
    -DUSE_HTTPS=SecureTransport \
    -DUSE_SSH=OFF \
    -DUSE_NTLMCLIENT=OFF \
    -DUSE_BUNDLED_ZLIB=ON \
    -DREGEX_BACKEND=builtin \
    -DUSE_HTTP_PARSER=builtin \
    -DBUILD_TESTS=OFF \
    -DBUILD_CLI=OFF \
    -DBUILD_EXAMPLES=OFF \
    -DBUILD_FUZZERS=OFF
  cmake --build "$build/$name" --config Release -- CODE_SIGNING_ALLOWED=NO
  # The Xcode generator makes one static library per CMake target (libgit2,
  # the util code, the bundled zlib, llhttp, xdiff and so on), in Release-<sdk>/.
  # One archive is what the xcframework needs, so merge them.
  libs=$(find "$build/$name" -name "*.a" -path "*Release*")
  [ -n "$libs" ] || { echo "no static libraries for $name" >&2; exit 1; }
  echo "merging for $name:"
  echo "$libs"
  mkdir -p "$build/slices/$name"
  # shellcheck disable=SC2086
  libtool -static -o "$build/slices/$name/libgit2.a" $libs
}

build_slice iphoneos iphoneos "arm64"
build_slice iphonesimulator iphonesimulator "arm64;x86_64"

mkdir -p "$build/headers"
cp -R "$src/include/git2" "$src/include/git2.h" "$build/headers/"
cp "$here/../TaskSyncCore/Sources/CLibgit2/shim.h" "$build/headers/shim.h"
cat > "$build/headers/module.modulemap" <<'MAP'
module CLibgit2 [system] {
    header "shim.h"
    export *
}
MAP

xcodebuild -create-xcframework \
  -library "$build/slices/iphoneos/libgit2.a" -headers "$build/headers" \
  -library "$build/slices/iphonesimulator/libgit2.a" -headers "$build/headers" \
  -output "$out"
# Keep the xcframework only; the sources and the slices are large.
rm -rf "$src" "$build/iphoneos" "$build/iphonesimulator" "$build/slices" "$build/headers" "$build/libgit2.tar.gz"
echo "built $out"
