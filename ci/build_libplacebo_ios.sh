#!/bin/bash
# Build libplacebo (the exact renderer PXPlay uses) for iOS arm64 with Vulkan.
set -euo pipefail
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode_26.3.app}"
ROOT="$PWD"
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
PREFIX="$ROOT/ios-prefix"
mkdir -p "$PREFIX/lib" "$PREFIX/include" "$PREFIX/lib/pkgconfig"

echo "=== toolchain ==="
if [ ! -f ios/ios.toolchain.cmake ]; then
  curl -sL -o ios/ios.toolchain.cmake https://raw.githubusercontent.com/leetal/ios-cmake/master/ios.toolchain.cmake
fi

brew install meson ninja cmake pkg-config || true
pip3 install --user --break-system-packages jinja2 || true

echo "=== Vulkan-Headers ==="
if [ ! -d Vulkan-Headers ]; then
  git clone --depth 1 https://github.com/KhronosGroup/Vulkan-Headers.git
fi

echo "=== shaderc ==="
if [ ! -d shaderc ]; then
  git clone --recursive https://github.com/google/shaderc.git
fi
cd shaderc
python3 utils/git-sync-deps
cmake -S . -B build-ios -G Ninja \
  -DCMAKE_TOOLCHAIN_FILE="$ROOT/ios/ios.toolchain.cmake" \
  -DPLATFORM=OS64 -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" \
  -DSHADERC_SKIP_TESTS=ON -DSHADERC_SKIP_EXAMPLES=ON \
  -DSHADERC_SKIP_COPYRIGHT_CHECK=ON \
  -DENABLE_GLSLANG_BINARIES=OFF -DSPIRV_SKIP_EXECUTABLES=ON
cmake --build build-ios --target shaderc_combined -j4
SHADERC_LIB=$(find build-ios -name 'libshaderc_combined.a' | head -1)
echo "shaderc lib: $SHADERC_LIB"
cp "$SHADERC_LIB" "$PREFIX/lib/"
cp -R libshaderc/include/shaderc "$PREFIX/include/" 2>/dev/null || true
cp -R libshaderc/include/spirv "$PREFIX/include/" 2>/dev/null || true
cat > "$PREFIX/lib/pkgconfig/shaderc.pc" <<EOF
prefix=$PREFIX
includedir=\${prefix}/include
libdir=\${prefix}/lib
Name: shaderc
Description: shaderc
Version: 2024
Libs: -L\${libdir} -lshaderc_combined -lc++
Cflags: -I\${includedir}
EOF
cd "$ROOT"

echo "=== libplacebo ==="
if [ ! -d libplacebo ]; then
  git clone --recursive https://github.com/haasn/libplacebo.git
fi
cat > ios-cross.ini <<EOF
[binaries]
c = ['xcrun','--sdk','iphoneos','clang','-arch','arm64','-miphoneos-version-min=16.0']
cpp = ['xcrun','--sdk','iphoneos','clang++','-arch','arm64','-miphoneos-version-min=16.0','-stdlib=libc++']
ar = ['xcrun','--sdk','iphoneos','ar']
strip = ['xcrun','--sdk','iphoneos','strip']
pkg-config = 'pkg-config'
[host_machine]
system = 'darwin'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
[properties]
needs_exe_wrapper = true
[built-in options]
c_args = ['-isysroot','$SDK','-I$ROOT/Vulkan-Headers/include','-I$PREFIX/include']
c_link_args = ['-isysroot','$SDK','-arch','arm64']
cpp_args = ['-isysroot','$SDK','-I$ROOT/Vulkan-Headers/include','-I$PREFIX/include']
cpp_link_args = ['-isysroot','$SDK','-arch','arm64','-stdlib=libc++']
EOF
cd libplacebo
PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig" PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig" \
meson setup build-ios --cross-file "$ROOT/ios-cross.ini" \
  --prefix="$PREFIX" --default-library=static --buildtype=release \
  -Dopengl=disabled -Dvulkan=enabled -Dvk-proc-addr=disabled \
  -Dvulkan-registry="$ROOT/Vulkan-Headers/registry/vk.xml" \
  -Dshaderc=enabled -Dglslang=disabled -Dd3d11=disabled \
  -Dlcms=disabled -Ddovi=disabled -Dxxhash=disabled -Dunwind=disabled \
  -Ddemos=false -Dtests=false
ninja -C build-ios -j4
DESTDIR="$PREFIX" ninja -C build-ios install
cd "$ROOT"

echo "=== result ==="
find "$PREFIX" -maxdepth 3 -type f \( -name '*.a' -o -name '*.pc' -o -name '*.h' \) | head -50
ls -lh "$PREFIX/lib" || true
