#!/usr/bin/env bash
# Isolated Android VIDEO profile builder for libmpv-scripts.
# Invoked via: LIBMPV_PROFILE=video ./scripts/build_libmpv_android.sh
#
# Strictly isolated from Audio mode:
# - Separate work dir: builds/work/Android-<variant>
# - Separate release dir: builds/release-<variant>
# - Preserves upstream Audio mode untouched
# - Keeps libswscale, libass+fonts, Lua 5.2 (stats.lua), OpenGL ES/EGL,
#   Vulkan (libplacebo + shaderc + lcms2), JNI/MediaCodec, stream-record muxers,
#   and encode_lavc (aac + optional libx264 for T11).

set -euo pipefail

VIDEO_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$(cd "$VIDEO_SCRIPT_DIR/.." && pwd)"

source "$SCRIPT_DIR/shared/_helpers.sh"
source "$SCRIPT_DIR/shared/_versions.sh"
# Intentionally override MPV_SONAME for Video mode BEFORE sourcing _elf.sh/_audio_only.sh
export MPV_SONAME="${MPV_SONAME:-libmpv.so}"
source "$SCRIPT_DIR/shared/_elf.sh"
source "$SCRIPT_DIR/shared/_cross.sh"
source "$SCRIPT_DIR/build_openssl.sh"
source "$VIDEO_SCRIPT_DIR/_video_config.sh"

# Helper: minimal assert_define (reused from _config.sh convention)
assert_define() {
  local file="$1" key="$2" expected="$3" actual
  actual=$(awk -v k="$key" '$1=="#define" && $2==k {print $3; found=1; exit}
                        END { if (!found) print "0" }' "$file")
  if [[ "$actual" != "$expected" ]]; then
    die "Config audit: $(basename "$file"): $key=$actual (expected $expected)"
  fi
}

# Stub patch_on for build_openssl/write_licenses compatibility if needed
patch_on() {
  case "$1" in
    embed_cacert|tls_extra_ca|audiotrack) return 0 ;;
    libsmb2) [[ "$VIDEO_ENABLE_LIBSMB2" == "1" ]] ;;
    *) return 1 ;;
  esac
}

ANDROID_API="${ANDROID_API:-24}"
ABIS="${ABIS:-arm64-v8a}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
NDK_VERSION="r30"
NDK_SEMVER="30.0.16248370"

# Isolate per variant so positive (x264) and negative control (nox264) NEVER share prefixes!
BUILD_DIR="${BUILD_DIR:-$LIBMPV_SCRIPTS_ROOT/builds/work/Android-${VIDEO_VARIANT}}"
RELEASE_DIR="${RELEASE_DIR:-$LIBMPV_SCRIPTS_ROOT/builds/release-${VIDEO_VARIANT}}"
SHARED_SRC_DIR="${SHARED_SRC_DIR:-$LIBMPV_SCRIPTS_ROOT/builds/work/Android/src}"
PREFIX_BASE="$BUILD_DIR/prefix"

mkdir -p "$BUILD_DIR/src" "$BUILD_DIR/build" "$RELEASE_DIR"
start_build_log "android-${VIDEO_VARIANT}" "build_android_${VIDEO_VARIANT}_*.log" \
  "Profile: video (variant=$VIDEO_VARIANT, x264=$VIDEO_ENABLE_X264, vulkan=$VIDEO_ENABLE_VULKAN, license=$VIDEO_LICENSE)" \
  "FFmpeg:  $FFMPEG_VERSION   mpv: $MPV_VERSION   Lua: $LUA_VERSION"

# ── NDK discovery ────────────────────────────────────────────────────────────
ndk_revision() {
  sed -n 's/^Pkg\.Revision *= *//p' "$1/source.properties" 2>/dev/null | tr -d '\r' | head -1
}

find_ndk() {
  if [[ -n "${ANDROID_NDK_ROOT:-}" && -d "$ANDROID_NDK_ROOT" ]]; then
    local rev; rev="$(ndk_revision "$ANDROID_NDK_ROOT")"
    if [[ "$rev" != "$NDK_SEMVER" && "${ALLOW_ANY_NDK:-0}" != "1" ]]; then
      die "ANDROID_NDK_ROOT=$ANDROID_NDK_ROOT is NDK $rev (expected $NDK_SEMVER)"
    fi
    ok "NDK found: $ANDROID_NDK_ROOT ($rev)"
    return
  fi
  local sys_sdk="${NDK_SYSTEM_SDK:-/usr/local/lib/android/sdk}"
  local c
  for c in "$HOME/work/ndk/android-ndk-${NDK_VERSION}" "$BUILD_DIR/ndk/android-ndk-${NDK_VERSION}" \
           "$LIBMPV_SCRIPTS_ROOT/builds/work/Android/ndk/android-ndk-${NDK_VERSION}" \
           "$sys_sdk/ndk/${NDK_SEMVER}"; do
    if [[ -d "$c" && "$(ndk_revision "$c")" == "$NDK_SEMVER" ]]; then
      export ANDROID_NDK_ROOT="$c"
      ok "NDK found: $ANDROID_NDK_ROOT ($NDK_SEMVER)"
      return
    fi
  done
  warn "NDK $NDK_VERSION ($NDK_SEMVER) not found; downloading pinned archive..."
  local ndk_dir="$LIBMPV_SCRIPTS_ROOT/builds/work/Android/ndk"
  mkdir -p "$ndk_dir"
  local url="https://dl.google.com/android/repository/android-ndk-${NDK_VERSION}-linux.zip"
  [[ -n "$(pinned_source "$url")" ]] || die "No SHA-256 for $url in scripts/shared/_sources.sha256"
  curl -fsSL --retry 3 -o "$ndk_dir/ndk.zip" "$url" || die "NDK download failed"
  verify_source "$url" "$ndk_dir/ndk.zip"
  rm -rf "$ndk_dir/android-ndk-${NDK_VERSION}"
  unzip -qo "$ndk_dir/ndk.zip" -d "$ndk_dir"
  rm -f "$ndk_dir/ndk.zip"
  export ANDROID_NDK_ROOT="$ndk_dir/android-ndk-${NDK_VERSION}"
  [[ "$(ndk_revision "$ANDROID_NDK_ROOT")" == "$NDK_SEMVER" ]] || die "Downloaded NDK mismatch"
  ok "NDK installed: $ANDROID_NDK_ROOT ($NDK_SEMVER)"
}

abi_to_triple() {
  case "$1" in
    arm64-v8a)   echo "aarch64-linux-android" ;;
    armeabi-v7a) echo "armv7a-linux-androideabi" ;;
    x86_64)      echo "x86_64-linux-android" ;;
    x86)         echo "i686-linux-android" ;;
    *) die "Unknown ABI: $1" ;;
  esac
}
abi_to_arch() {
  case "$1" in
    arm64-v8a) echo "aarch64" ;;
    armeabi-v7a) echo "arm" ;;
    x86_64) echo "x86_64" ;;
    x86) echo "x86" ;;
  esac
}
ndk_toolchain() { echo "$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64"; }
ndk_cc()     { echo "$(ndk_toolchain)/bin/$(abi_to_triple "$1")${ANDROID_API}-clang"; }
ndk_cxx()    { echo "$(ndk_cc "$1")++"; }
ndk_ar()     { echo "$(ndk_toolchain)/bin/llvm-ar"; }
ndk_ranlib() { echo "$(ndk_toolchain)/bin/llvm-ranlib"; }
ndk_strip()  { echo "$(ndk_toolchain)/bin/llvm-strip"; }

stage_tarball() {
  local name="$1"
  if [[ ! -s "$BUILD_DIR/src/$name" && -s "$SHARED_SRC_DIR/$name" ]]; then
    ln -sf "$SHARED_SRC_DIR/$name" "$BUILD_DIR/src/$name"
  fi
}

write_android_cross() {
  local abi="$1" prefix="$2"
  local file="$BUILD_DIR/meson_cross_android_${abi}.ini"
  local arch; arch="$(abi_to_arch "$abi")"
  local cc; cc="$(ndk_cc "$abi")"
  local cxx; cxx="$(ndk_cxx "$abi")"
  local ar; ar="$(ndk_ar)"
  local strip; strip="$(ndk_strip)"
  cat > "$file" <<EOF
[binaries]
c = '$cc'
cpp = '$cxx'
ar = '$ar'
strip = '$strip'
pkg-config = 'pkg-config'

[built-in options]
c_args = ['-I${prefix}/include', '-fPIC', '-ffunction-sections', '-fdata-sections']
cpp_args = ['-I${prefix}/include', '-fPIC', '-ffunction-sections', '-fdata-sections']
c_link_args = ['-L${prefix}/lib', '-static-libstdc++']
cpp_link_args = ['-L${prefix}/lib', '-static-libstdc++']

[host_machine]
system = 'android'
cpu_family = '${arch}'
cpu = '${arch}'
endian = 'little'
EOF
  echo "$file"
}

cmake_android_flags() {
  local abi="$1" prefix="$2"
  echo "-DCMAKE_TOOLCHAIN_FILE=$ANDROID_NDK_ROOT/build/cmake/android.toolchain.cmake \
    -DANDROID_ABI=$abi \
    -DANDROID_PLATFORM=android-$ANDROID_API \
    -DANDROID_STL=c++_static \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_POLICY_DEFAULT_CMP0074=NEW \
    -DCMAKE_FIND_ROOT_PATH=$prefix"
}

# ── Video deps ───────────────────────────────────────────────────────────────
vid_zlib() {
  local abi="$1" prefix="$2"
  [[ -f "$prefix/lib/libz.a" ]] && return
  stage_tarball "zlib-$ZLIB_VERSION.tar.gz"
  local src="$BUILD_DIR/src/zlib-$ZLIB_VERSION.tar.gz"
  download "https://github.com/madler/zlib/releases/download/v${ZLIB_VERSION}/zlib-${ZLIB_VERSION}.tar.gz" "$src"
  local dir; dir="$(extract "$src" "$BUILD_DIR/src")"
  pushd "$dir" >/dev/null
  make clean 2>/dev/null || true
  CC="$(ndk_cc "$abi")" CFLAGS="-O2 -fPIC" ./configure --prefix="$prefix" --static
  make -j"$JOBS" AR="$(ndk_ar)" ARFLAGS="rc" RANLIB="$(ndk_ranlib)"; make install
  popd >/dev/null; ok "zlib ($abi) ✓"
}

vid_iconv() {
  local abi="$1" prefix="$2"
  [[ -f "$prefix/lib/libiconv.a" ]] && return
  stage_tarball "libiconv-$LIBICONV_VERSION.tar.gz"
  local src="$BUILD_DIR/src/libiconv-$LIBICONV_VERSION.tar.gz"
  download "https://ftp.gnu.org/pub/gnu/libiconv/libiconv-$LIBICONV_VERSION.tar.gz" "$src" \
    "https://ftpmirror.gnu.org/libiconv/libiconv-$LIBICONV_VERSION.tar.gz" \
    "https://mirrors.kernel.org/gnu/libiconv/libiconv-$LIBICONV_VERSION.tar.gz"
  local dir; dir="$(extract "$src" "$BUILD_DIR/src")"
  pushd "$dir" >/dev/null
  make distclean 2>/dev/null || true
  ./configure --prefix="$prefix" --host="$(abi_to_triple "$abi")" --enable-static --disable-shared
  make -j"$JOBS"; make install
  mkdir -p "$prefix/lib/pkgconfig"
  printf "prefix=%s\nexec_prefix=\${prefix}\nlibdir=\${exec_prefix}/lib\nincludedir=\${prefix}/include\n\nName: iconv\nDescription: Character set conversion library\nVersion: %s\nLibs: -L\${libdir} -liconv\nCflags: -I\${includedir}\n" "$prefix" "$LIBICONV_VERSION" > "$prefix/lib/pkgconfig/iconv.pc"
  cp "$prefix/lib/pkgconfig/iconv.pc" "$prefix/lib/pkgconfig/libiconv.pc"
  popd >/dev/null; ok "iconv ($abi) ✓"
}

vid_libpng() {
  local abi="$1" prefix="$2"
  [[ -f "$prefix/lib/libpng.a" ]] && return
  stage_tarball "libpng-$LIBPNG_VERSION.tar.xz"
  local src="$BUILD_DIR/src/libpng-$LIBPNG_VERSION.tar.xz"
  download "https://downloads.sourceforge.net/libpng/libpng-${LIBPNG_VERSION}.tar.xz" "$src"
  local dir; dir="$(extract "$src" "$BUILD_DIR/src")"
  pushd "$dir" >/dev/null
  make clean 2>/dev/null || true
  CC="$(ndk_cc "$abi")" AR="$(ndk_ar)" RANLIB="$(ndk_ranlib)" \
  CFLAGS="-O2 -fPIC" CPPFLAGS="-I$prefix/include" LDFLAGS="-L$prefix/lib" \
  ./configure --prefix="$prefix" --host="$(abi_to_triple "$abi")" --enable-static --disable-shared
  make -j"$JOBS"; make install
  popd >/dev/null; ok "libpng ($abi) ✓"
}

vid_freetype_r1() {
  local abi="$1" prefix="$2"
  [[ -f "$prefix/lib/libfreetype.a" ]] && return
  stage_tarball "freetype-$FREETYPE_VERSION.tar.xz"
  local src="$BUILD_DIR/src/freetype-$FREETYPE_VERSION.tar.xz"
  download "https://downloads.sourceforge.net/freetype/freetype-${FREETYPE_VERSION}.tar.xz" "$src"
  local dir; dir="$(extract "$src" "$BUILD_DIR/src")"
  local bdir="$BUILD_DIR/build/freetype-r1-$abi"; mkdir -p "$bdir"
  pushd "$bdir" >/dev/null
  cmake "$dir" $(cmake_android_flags "$abi" "$prefix") -DCMAKE_INSTALL_PREFIX="$prefix" \
    -DBUILD_SHARED_LIBS=OFF -DFT_DISABLE_HARFBUZZ=ON -DFT_REQUIRE_ZLIB=ON -DFT_REQUIRE_PNG=ON \
    -DZLIB_INCLUDE_DIR="$prefix/include" -DZLIB_LIBRARY="$prefix/lib/libz.a" \
    -DPNG_PNG_INCLUDE_DIR="$prefix/include" -DPNG_LIBRARY="$prefix/lib/libpng.a" -GNinja
  ninja -j"$JOBS"; ninja install
  popd >/dev/null; ok "freetype r1 ($abi) ✓"
}

vid_fribidi() {
  local abi="$1" prefix="$2"
  [[ -f "$prefix/lib/libfribidi.a" ]] && return
  stage_tarball "fribidi-$FRIBIDI_VERSION.tar.xz"
  local src="$BUILD_DIR/src/fribidi-$FRIBIDI_VERSION.tar.xz"
  download "https://github.com/fribidi/fribidi/releases/download/v${FRIBIDI_VERSION}/fribidi-${FRIBIDI_VERSION}.tar.xz" "$src"
  local dir; dir="$(extract "$src" "$BUILD_DIR/src")"
  local bdir="$BUILD_DIR/build/fribidi-$abi"; mkdir -p "$bdir"
  pushd "$bdir" >/dev/null
  PKG_CONFIG_PATH="$prefix/lib/pkgconfig" meson setup "$dir" --prefix="$prefix" --libdir=lib \
    --buildtype=release --default-library=static -Ddocs=false -Dtests=false --cross-file="$CROSS_MESON_FILE"
  ninja -j"$JOBS"; ninja install
  popd >/dev/null; ok "fribidi ($abi) ✓"
}

vid_harfbuzz() {
  local abi="$1" prefix="$2"
  [[ -f "$prefix/lib/libharfbuzz.a" ]] && return
  stage_tarball "harfbuzz-$HARFBUZZ_VERSION.tar.gz"
  local src="$BUILD_DIR/src/harfbuzz-$HARFBUZZ_VERSION.tar.gz"
  download "https://github.com/harfbuzz/harfbuzz/archive/refs/tags/${HARFBUZZ_VERSION}.tar.gz" "$src"
  local dir; dir="$(extract "$src" "$BUILD_DIR/src")"
  local bdir="$BUILD_DIR/build/harfbuzz-$abi"; mkdir -p "$bdir"
  pushd "$bdir" >/dev/null
  PKG_CONFIG_PATH="$prefix/lib/pkgconfig" meson setup "$dir" --prefix="$prefix" --libdir=lib \
    --buildtype=release --default-library=static -Dfreetype=enabled -Dglib=disabled -Dgobject=disabled \
    -Dicu=disabled -Dtests=disabled -Ddocs=disabled --cross-file="$CROSS_MESON_FILE"
  ninja -j"$JOBS"; ninja install
  popd >/dev/null; ok "harfbuzz ($abi) ✓"
}

vid_freetype_r2() {
  local abi="$1" prefix="$2"
  local sentinel="$prefix/.ft_r2_$abi"
  [[ -f "$sentinel" ]] && return
  local src="$BUILD_DIR/src/freetype-$FREETYPE_VERSION.tar.xz"
  local dir; dir="$(extract "$src" "$BUILD_DIR/src")"
  local bdir="$BUILD_DIR/build/freetype-r2-$abi"; mkdir -p "$bdir"
  pushd "$bdir" >/dev/null
  cmake "$dir" $(cmake_android_flags "$abi" "$prefix") -DCMAKE_INSTALL_PREFIX="$prefix" \
    -DBUILD_SHARED_LIBS=OFF -DFT_DISABLE_HARFBUZZ=OFF -DFT_REQUIRE_HARFBUZZ=ON \
    -DFT_REQUIRE_ZLIB=ON -DFT_REQUIRE_PNG=ON \
    -DZLIB_INCLUDE_DIR="$prefix/include" -DZLIB_LIBRARY="$prefix/lib/libz.a" \
    -DPNG_PNG_INCLUDE_DIR="$prefix/include" -DPNG_LIBRARY="$prefix/lib/libpng.a" \
    -DHarfBuzz_DIR="$prefix/lib/cmake/harfbuzz" -GNinja
  ninja -j"$JOBS"; ninja install; touch "$sentinel"
  popd >/dev/null; ok "freetype r2 ($abi) ✓"
}

vid_fontconfig() {
  local abi="$1" prefix="$2"
  [[ -f "$prefix/lib/libfontconfig.a" ]] && return
  stage_tarball "fontconfig-$FONTCONFIG_VERSION.tar.xz"
  local src="$BUILD_DIR/src/fontconfig-$FONTCONFIG_VERSION.tar.xz"
  download "https://gitlab.freedesktop.org/api/v4/projects/890/packages/generic/fontconfig/${FONTCONFIG_VERSION}/fontconfig-${FONTCONFIG_VERSION}.tar.xz" "$src"
  local dir; dir="$(extract "$src" "$BUILD_DIR/src")"
  local bdir="$BUILD_DIR/build/fontconfig-$abi"; mkdir -p "$bdir"
  pushd "$bdir" >/dev/null
  PKG_CONFIG_PATH="$prefix/lib/pkgconfig" meson setup "$dir" --prefix="$prefix" --libdir=lib \
    --buildtype=release --default-library=static -Dtests=disabled -Dtools=disabled -Ddoc=disabled \
    --cross-file="$CROSS_MESON_FILE"
  ninja -j"$JOBS"; ninja install
  popd >/dev/null; ok "fontconfig ($abi) ✓"
}

vid_libass() {
  local abi="$1" prefix="$2"
  [[ -f "$prefix/lib/libass.a" ]] && return
  stage_tarball "libass-$LIBASS_VERSION.tar.gz"
  local src="$BUILD_DIR/src/libass-$LIBASS_VERSION.tar.gz"
  download "https://github.com/libass/libass/releases/download/${LIBASS_VERSION}/libass-${LIBASS_VERSION}.tar.gz" "$src"
  local dir; dir="$(extract "$src" "$BUILD_DIR/src")"
  pushd "$dir" >/dev/null
  make clean 2>/dev/null || true
  CC="$(ndk_cc "$abi")" AR="$(ndk_ar)" RANLIB="$(ndk_ranlib)" \
  CFLAGS="-O2 -fPIC" LDFLAGS="-L$prefix/lib" PKG_CONFIG_PATH="$prefix/lib/pkgconfig" \
  ./configure --prefix="$prefix" --host="$(abi_to_triple "$abi")" \
    --enable-static --disable-shared --disable-require-system-font-provider --with-pic
  make -j"$JOBS"; make install
  popd >/dev/null; ok "libass ($abi) ✓"
}

vid_lua() {
  local abi="$1" prefix="$2"
  [[ -f "$prefix/lib/liblua.a" ]] && return
  stage_tarball "lua-$LUA_VERSION.tar.gz"
  local src="$BUILD_DIR/src/lua-$LUA_VERSION.tar.gz"
  local lua_sha="b9e2e4aad6789b3b63a056d442f7b39f0ecfca3ae0f1fc0ae4e9614401b69f4b"
  if [[ ! -s "$src" ]]; then
    curl -fsSL --retry 3 -o "$src" "https://www.lua.org/ftp/lua-${LUA_VERSION}.tar.gz" || die "lua download failed"
  fi
  if [[ "$LUA_VERSION" == "5.2.4" ]]; then
    local got; got="$(sha256_of "$src")"
    [[ "$got" == "$lua_sha" ]] || { rm -f "$src"; die "lua SHA-256 mismatch: $got != $lua_sha"; }
  fi
  rm -rf "$BUILD_DIR/src/lua-$LUA_VERSION"
  local dir; dir="$(extract "$src" "$BUILD_DIR/src")"
  pushd "$dir" >/dev/null
  make -C src clean 2>/dev/null || true
  make -C src \
    CC="$(ndk_cc "$abi")" \
    AR="$(ndk_ar) rcu" \
    RANLIB="$(ndk_ranlib)" \
    MYCFLAGS='-O2 -fPIC -Dgetlocaledecpoint\(\)=\(46\) -Dlua_fseek' \
    PLAT=linux liblua.a -j"$JOBS"
  mkdir -p "$prefix/lib/pkgconfig" "$prefix/include"
  install -m 644 src/liblua.a "$prefix/lib/"
  install -m 644 src/lua.h src/luaconf.h src/lualib.h src/lauxlib.h src/lua.hpp "$prefix/include/"
  cat > "$prefix/lib/pkgconfig/lua.pc" <<EOF
prefix=$prefix
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: Lua
Description: An Extensible Extension Language
Version: $LUA_VERSION
Libs: -L\${libdir} -llua -lm
Cflags: -I\${includedir}
EOF
  popd >/dev/null; ok "lua $LUA_VERSION ($abi) ✓"
}

vid_dav1d() {
  local abi="$1" prefix="$2"
  [[ -f "$prefix/lib/libdav1d.a" ]] && return
  local dir="$BUILD_DIR/src/dav1d"
  if [[ ! -d "$dir/.git" ]]; then
    if [[ -d "$HOME/libmpv-build/work/deps/dav1d/.git" ]]; then
      git clone --no-hardlinks "$HOME/libmpv-build/work/deps/dav1d" "$dir"
    else
      git clone https://code.videolan.org/videolan/dav1d.git "$dir"
    fi
    git -C "$dir" checkout -q "$DAV1D_COMMIT"
  fi
  local got; got="$(git -C "$dir" rev-parse HEAD)"
  [[ "$got" == "$DAV1D_COMMIT" ]] || die "dav1d commit mismatch: got $got expected $DAV1D_COMMIT"
  local bdir="$BUILD_DIR/build/dav1d-$abi"; rm -rf "$bdir"; mkdir -p "$bdir"
  pushd "$bdir" >/dev/null
  meson setup "$dir" --cross-file="$CROSS_MESON_FILE" --prefix="$prefix" --libdir=lib \
    --buildtype=release --default-library=static -Denable_tests=false -Denable_tools=false -Dstack_alignment=16
  ninja -j"$JOBS"; ninja install
  popd >/dev/null; ok "dav1d ($abi) ✓"
}

vid_x264() {
  local abi="$1" prefix="$2"
  [[ "$VIDEO_ENABLE_X264" == "1" ]] || return 0
  [[ -f "$prefix/lib/libx264.a" ]] && return
  local dir="$BUILD_DIR/src/x264"
  if [[ ! -d "$dir/.git" ]]; then
    if [[ -d "$HOME/libmpv-build/work/deps/x264/.git" ]]; then
      git clone --no-hardlinks "$HOME/libmpv-build/work/deps/x264" "$dir"
    else
      git clone https://code.videolan.org/videolan/x264.git "$dir"
    fi
    git -C "$dir" checkout -q "$X264_COMMIT"
  fi
  local got; got="$(git -C "$dir" rev-parse HEAD)"
  [[ "$got" == "$X264_COMMIT" ]] || die "x264 commit mismatch: got $got expected $X264_COMMIT"
  local bdir="$BUILD_DIR/build/x264-$abi"; rm -rf "$bdir"; mkdir -p "$bdir"
  pushd "$bdir" >/dev/null
  CC="$(ndk_cc "$abi")" AR="$(ndk_ar)" RANLIB="$(ndk_ranlib)" STRIP="$(ndk_strip)" \
  CFLAGS="-O2 -fPIC -ffunction-sections -fdata-sections" \
  "$dir/configure" --prefix="$prefix" --host="$(abi_to_triple "$abi")" \
    --enable-static --disable-shared --disable-cli --enable-pic \
    --cross-prefix="$(ndk_toolchain)/bin/llvm-" --disable-asm
  # Note: verify whether arm64 asm works with clang+gas; fallback --disable-asm guarantees clean first pass
  make -j"$JOBS"; make install
  popd >/dev/null; ok "x264 ($abi) ✓"
}

vid_lcms2() {
  local abi="$1" prefix="$2"
  [[ "$VIDEO_ENABLE_VULKAN" == "1" ]] || return 0
  [[ -f "$prefix/lib/liblcms2.a" ]] && return
  local dir="$BUILD_DIR/src/lcms2"
  if [[ ! -d "$dir/.git" ]]; then
    if [[ -d "$HOME/libmpv-build/work/deps/lcms2/.git" ]]; then
      git clone --no-hardlinks "$HOME/libmpv-build/work/deps/lcms2" "$dir"
    else
      git clone https://github.com/mm2/Little-CMS.git "$dir"
    fi
    git -C "$dir" checkout -q "$LCMS2_COMMIT"
  fi
  local got; got="$(git -C "$dir" rev-parse HEAD)"
  [[ "$got" == "$LCMS2_COMMIT" ]] || die "lcms2 commit mismatch: got $got expected $LCMS2_COMMIT"
  local bdir="$BUILD_DIR/build/lcms2-$abi"; rm -rf "$bdir"; mkdir -p "$bdir"
  pushd "$bdir" >/dev/null
  meson setup "$dir" --cross-file="$CROSS_MESON_FILE" --prefix="$prefix" --libdir=lib \
    --buildtype=release --default-library=static -Dfastfloat=false -Dthreaded=false -Dtests=disabled -Dutils=false
  ninja -j"$JOBS"; ninja install
  popd >/dev/null; ok "lcms2 ($abi) ✓"
}

vid_shaderc() {
  local abi="$1" prefix="$2"
  [[ "$VIDEO_ENABLE_VULKAN" == "1" ]] || return 0
  [[ -f "$prefix/lib/libshaderc_combined.a" ]] && return
  local bdir="$BUILD_DIR/build/shaderc-$abi"; mkdir -p "$bdir"
  local sh_src="$ANDROID_NDK_ROOT/sources/third_party/shaderc"
  [[ -d "$sh_src" ]] || die "NDK missing sources/third_party/shaderc at $sh_src"
  pushd "$sh_src" >/dev/null
  "$ANDROID_NDK_ROOT/ndk-build" -j"$JOBS" \
    NDK_PROJECT_PATH=. APP_BUILD_SCRIPT=Android.mk \
    APP_PLATFORM="android-$ANDROID_API" APP_STL=c++_static APP_ABI="$abi" \
    NDK_APP_OUT="$bdir/out" NDK_APP_LIBS_OUT="$bdir/libs" \
    libshaderc_combined
  popd >/dev/null
  mkdir -p "$prefix/include" "$prefix/lib/pkgconfig"
  cp -rf "$sh_src/libshaderc/include/"* "$prefix/include/"
  local combined
  combined="$(find "$bdir" -name 'libshaderc_combined.a' | head -1)"
  [[ -s "$combined" ]] || die "libshaderc_combined.a not found under $bdir"
  cp -f "$combined" "$prefix/lib/libshaderc_combined.a"
  cat > "$prefix/lib/pkgconfig/shaderc_combined.pc" <<EOF
prefix=$prefix
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: shaderc_combined
Description: Google shaderc combined static library (from NDK r30)
Version: 2025.1-r30
Libs: -L\${libdir} -lshaderc_combined
Cflags: -I\${includedir}
EOF
  ok "shaderc ($abi) ✓"
}

vid_libplacebo() {
  local abi="$1" prefix="$2"
  local gitdir="$BUILD_DIR/src/libplacebo-git"
  if [[ ! -f "$prefix/lib/libplacebo.a" ]]; then
    if [[ ! -d "$gitdir/.git" ]]; then
      if [[ -d "$SHARED_SRC_DIR/libplacebo-git/.git" ]]; then
        cp -a "$SHARED_SRC_DIR/libplacebo-git" "$gitdir"
      else
        download_git "https://code.videolan.org/videolan/libplacebo.git" "$gitdir" "v$LIBPLACEBO_VERSION"
        git -C "$gitdir" submodule update --init --recursive
      fi
    fi
    verify_git_source "https://code.videolan.org/videolan/libplacebo.git" "v$LIBPLACEBO_VERSION" "$gitdir"
    local bdir="$BUILD_DIR/build/libplacebo-$abi"; rm -rf "$bdir"; mkdir -p "$bdir"
    local vk_args=(-Dvulkan=disabled -Dshaderc=disabled -Dlcms=disabled -Dopengl=enabled)
    if [[ "$VIDEO_ENABLE_VULKAN" == "1" ]]; then
      vk_args=(-Dvulkan=enabled -Dshaderc=enabled -Dlcms=enabled -Dopengl=enabled)
    fi
    pushd "$bdir" >/dev/null
    PKG_CONFIG_PATH="$prefix/lib/pkgconfig" meson setup "$gitdir" \
      --cross-file="$CROSS_MESON_FILE" --prefix="$prefix" --libdir=lib \
      --buildtype=release --default-library=static \
      "${vk_args[@]}" -Dglslang=disabled -Dd3d11=disabled -Ddemos=false -Dtests=false
    ninja -j"$JOBS"; ninja install
    popd >/dev/null
  fi

  # Remove dynamic -lc++ from libplacebo.pc (we statically link libc++_static + libc++abi + libunwind)
  if [[ -f "$prefix/lib/pkgconfig/libplacebo.pc" ]]; then
    sed -i 's/ -lc++//g' "$prefix/lib/pkgconfig/libplacebo.pc"
  fi

  # Install Vulkan 1.4 headers from libplacebo submodule so mpv 0.42.0 finds >= 1.4.309
  if [[ "$VIDEO_ENABLE_VULKAN" == "1" && ! -f "$prefix/lib/pkgconfig/vulkan.pc" ]]; then
    local vh="$gitdir/3rdparty/Vulkan-Headers/include"
    [[ -f "$vh/vulkan/vulkan_core.h" ]] || die "Missing Vulkan-Headers in $vh"
    local vkver; vkver=$(grep -m1 'VK_HEADER_VERSION ' "$vh/vulkan/vulkan_core.h" | awk '{print $3}' | tr -d '\r')
    (( ${vkver:-0} >= 309 )) || die "Vulkan-Headers $vkver < 309 required by mpv $MPV_VERSION"
    mkdir -p "$prefix/include" "$prefix/lib/pkgconfig"
    cp -rf "$vh/vulkan" "$prefix/include/"
    cp -rf "$vh/vk_video" "$prefix/include/"
    cat > "$prefix/lib/pkgconfig/vulkan.pc" <<EOF
prefix=$prefix
includedir=\${prefix}/include

Name: vulkan
Description: Vulkan headers (from libplacebo 3rdparty Vulkan-Headers)
Version: 1.4.$vkver
Libs: -lvulkan
Cflags: -I\${includedir}
EOF
    ok "Installed Vulkan 1.4.$vkver headers and vulkan.pc"
  fi
  ok "libplacebo ($abi) ✓"
}

vid_ffmpeg() {
  local abi="$1" prefix="$2"
  [[ -f "$prefix/lib/libavcodec.a" ]] && return
  stage_tarball "ffmpeg-$FFMPEG_VERSION.tar.gz"
  local src="$BUILD_DIR/src/ffmpeg-$FFMPEG_VERSION.tar.gz"
  download "https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.gz" "$src"
  rm -rf "$BUILD_DIR/src/ffmpeg-$FFMPEG_VERSION"
  local dir; dir="$(extract "$src" "$BUILD_DIR/src")"

  # Apply ONLY reviewed/safe FFmpeg patches compatible with Video mode & standard mpv
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_codec_longnames.py" "$dir"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_filter_bounds.py" "$dir"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_graph_filters.py" "$dir"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_hls_keepalive.py" "$dir"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_dash_keepalive.py" "$dir"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_advanced_editlist.py" "$dir"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_embed_cacert.py" "$dir"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_tls_extra_ca.py" "$dir"

  # Double-check private FLV CodecID 12 HEVC exists in FFmpeg 9.0.3
  grep -q 'FLV_CODECID_X_HEVC' "$dir/libavformat/flv.h" || die "FFmpeg missing FLV_CODECID_X_HEVC=12"

  local bdir="$BUILD_DIR/build/ffmpeg-$abi"; rm -rf "$bdir"; mkdir -p "$bdir"
  local arch; arch="$(abi_to_arch "$abi")"
  local ff_cflags="-O2 -fPIC -ffunction-sections -fdata-sections -I$prefix/include"
  local ff_extra=""
  [[ "$abi" == "armeabi-v7a" ]] && ff_cflags+=" -mfpu=neon -mfloat-abi=softfp"
  [[ "$abi" == "x86" ]] && ff_extra="--disable-asm"
  pushd "$bdir" >/dev/null
  PKG_CONFIG_PATH="$prefix/lib/pkgconfig" \
  PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig" \
  "$dir/configure" \
    --prefix="$prefix" \
    --enable-cross-compile \
    --arch="$arch" \
    --target-os=android \
    --cc="$(ndk_cc "$abi")" \
    --cxx="$(ndk_cxx "$abi")" \
    --ar="$(ndk_ar)" \
    --ranlib="$(ndk_ranlib)" \
    --strip="$(ndk_strip)" \
    --extra-cflags="$ff_cflags" \
    --extra-ldflags="-L$prefix/lib" \
    $ff_extra \
    $(video_ffmpeg_common_args)
  verify_video_ffmpeg_config "$bdir"
  make -j"$JOBS"; make install
  popd >/dev/null
  ok "ffmpeg $FFMPEG_VERSION video ($abi) ✓"
}

vid_mpv() {
  local abi="$1" prefix="$2"
  [[ -f "$prefix/lib/libmpv.so" ]] && return
  stage_tarball "mpv-$MPV_VERSION.tar.gz"
  local src="$BUILD_DIR/src/mpv-$MPV_VERSION.tar.gz"
  download "https://github.com/mpv-player/mpv/archive/refs/tags/v${MPV_VERSION}.tar.gz" "$src"
  rm -rf "$BUILD_DIR/src/mpv-$MPV_VERSION"
  local dir; dir="$(extract "$src" "$BUILD_DIR/src")"

  # Stamp version honestly so mpv-version identifies the exact video build variant
  printf '%s+golive-%s-%s\n' "$MPV_VERSION" "$LIBMPV_RELEASE" "$VIDEO_VARIANT" > "$dir/MPV_VERSION"
  # Remove meson.build_options() noise? Keep upstream default; apply safe shared patches:
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/shared/patch_optional_deps.py" "$dir/meson.build"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/shared/patch_strip_env.py" "$dir"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/android/patch_audiotrack.py" "$dir"
  # Export mpv_lavc_set_java_vm() required by media_kit AndroidHelper when FFmpeg is static
  patch -d "$dir" -p1 < "$LIBMPV_SCRIPTS_ROOT/patches/video/mpv_lavc_set_java_vm.patch"

  # Compile JNI_OnLoad bridge (calls av_jni_set_java_vm on System.loadLibrary)
  local bdir="$BUILD_DIR/build/mpv-$abi"; rm -rf "$bdir"; mkdir -p "$bdir"
  local bridge_obj="$bdir/android_jni_bridge.o"
  "$(ndk_cc "$abi")" -fPIC -O2 -c \
    "$LIBMPV_SCRIPTS_ROOT/patches/mpv/android/android_jni_bridge.c" -o "$bridge_obj"

  local gpl_flag="false"
  [[ "$VIDEO_ENABLE_X264" == "1" ]] && gpl_flag="true"
  local vk_flag="disabled"
  [[ "$VIDEO_ENABLE_VULKAN" == "1" ]] && vk_flag="enabled"

  local ld_args="-Wl,--gc-sections,--exclude-libs=ALL,--no-undefined,--no-as-needed,--build-id=sha1,-Bsymbolic,--pack-dyn-relocs=android,-z,max-page-size=16384,-soname,libmpv.so,--version-script=$LIBMPV_SCRIPTS_ROOT/patches/video/mpv_android_video.ver"
  local cxx_static="-Wl,-Bstatic,-l:libc++_static.a,-l:libc++abi.a,-l:libunwind.a,-Bdynamic"
  local extra_libs="$bridge_obj -llog"
  if [[ "$VIDEO_ENABLE_VULKAN" == "1" ]]; then
    # vkGetPhysicalDeviceProperties2 / QueueFamilyProperties2 are in API 28+ libvulkan.so (matches baseline vnext!)
    local vk_triple; vk_triple="$(abi_to_triple "$abi")"
    [[ "$abi" == "armeabi-v7a" ]] && vk_triple="arm-linux-androideabi"
    local vk_stub="$(ndk_toolchain)/sysroot/usr/lib/${vk_triple}/28/libvulkan.so"
    [[ -f "$vk_stub" ]] || die "Missing Vulkan API 28 stub: $vk_stub"
    extra_libs+=" $vk_stub"
  fi

  pushd "$bdir" >/dev/null
  PKG_CONFIG_PATH="$prefix/lib/pkgconfig" \
  PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig" \
  meson setup "$dir" \
    --prefix="$prefix" \
    --libdir=lib \
    --buildtype=release \
    --default-library=shared \
    --cross-file="$CROSS_MESON_FILE" \
    -Db_lto=false \
    -Doptimization=s \
    -Dauto_features=disabled \
    -Dgpl="$gpl_flag" \
    -Dlibmpv=true \
    -Dcplayer=false \
    -Dbuild-date=false \
    -Dtests=false \
    -Diconv=disabled \
    -Dzlib=enabled \
    -Dlua=enabled \
    -Dgl=enabled \
    -Degl-android=enabled \
    -Dandroid-media-ndk=enabled \
    -Dvulkan="$vk_flag" \
    -Dlibcurl=disabled \
    -Daudiotrack=enabled \
    -Daaudio=enabled \
    -Dopensles=enabled \
    -Dc_args="-O2 -fPIC -ffunction-sections -fdata-sections -I$prefix/include" \
    -Dc_link_args="$ld_args -L$prefix/lib $cxx_static $extra_libs" \
    -Dcpp_link_args="$ld_args -L$prefix/lib $cxx_static $extra_libs"
  verify_video_mpv_config "$bdir"
  ninja -j"$JOBS"; ninja install
  popd >/dev/null
  ok "mpv $MPV_VERSION video ($abi) ✓"
}

vid_helper() {
  local abi="$1" prefix="$2"
  local hdir="$BUILD_DIR/src/media-kit-android-helper"
  if [[ ! -d "$hdir/.git" ]]; then
    if [[ -d "$HOME/libmpv-build/work/deps/media-kit-android-helper/.git" ]]; then
      git clone --no-hardlinks "$HOME/libmpv-build/work/deps/media-kit-android-helper" "$hdir"
    else
      git clone https://github.com/Predidit/media-kit-android-helper.git "$hdir"
    fi
    git -C "$hdir" checkout -q "$MEDIA_KIT_HELPER_COMMIT"
  fi
  local got; got="$(git -C "$hdir" rev-parse HEAD)"
  [[ "$got" == "$MEDIA_KIT_HELPER_COMMIT" ]] || die "helper commit mismatch: $got != $MEDIA_KIT_HELPER_COMMIT"
  local out="$prefix/lib/libmediakitandroidhelper.so"
  "$(ndk_cxx "$abi")" -shared -fPIC -O2 -DNDEBUG -fvisibility=hidden -static-libstdc++ -s \
    -Wl,--build-id=sha1 -Wl,-z,max-page-size=16384 \
    -o "$out" "$hdir/app/src/main/cpp/native-lib.cpp" -llog -landroid
  [[ -s "$out" ]] || die "Failed to build $out"
  ok "libmediakitandroidhelper.so ($abi) ✓"
}

write_video_licenses() {
  local abi="$1"
  local out="$RELEASE_DIR/licenses_${VIDEO_VARIANT}_android-${abi}"
  local src="$BUILD_DIR/src"
  local commit; commit="$(git -C "$LIBMPV_SCRIPTS_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
  rm -rf "$out"
  mkdir -p "$out"
  python3 - "$out" "$abi" "$src" "$LIBMPV_SCRIPTS_ROOT" "$ANDROID_NDK_ROOT" \
    "$VIDEO_VARIANT" "$VIDEO_LICENSE" "$VIDEO_ENABLE_X264" "$VIDEO_ENABLE_VULKAN" \
    "$MPV_VERSION" "$FFMPEG_VERSION" "$LUA_VERSION" "$LIBPLACEBO_VERSION" \
    "$OPENSSL_VERSION" "$LIBXML2_VERSION" "$ZLIB_VERSION" "$BZIP2_VERSION" \
    "$XZ_VERSION" "$LIBICONV_VERSION" "$LIBEXPAT_VERSION" "$LIBPNG_VERSION" \
    "$FREETYPE_VERSION" "$FRIBIDI_VERSION" "$HARFBUZZ_VERSION" "$FONTCONFIG_VERSION" \
    "$LIBASS_VERSION" "$DAV1D_COMMIT" "$X264_COMMIT" "$LCMS2_COMMIT" "$MEDIA_KIT_HELPER_COMMIT" "$commit" <<'PY'
import pathlib, re, shutil, sys

(out, abi, src, root, ndk, variant, lic, x264_on, vk_on,
 mpv_v, ff_v, lua_v, lp_v, ssl_v, xml_v, z_v, bz_v, xz_v, ic_v, ex_v, png_v,
 ft_v, fb_v, hb_v, fc_v, ass_v, dav1d_c, x264_c, lcms_c, helper_c, commit) = sys.argv[1:]

out, src, root, ndk = pathlib.Path(out), pathlib.Path(src), pathlib.Path(root), pathlib.Path(ndk)
gpl = x264_on == "1"
vk = vk_on == "1"
USUAL = re.compile(r"^(licen[cs]e|copying|copyright|notice)([.-].*)?$", re.I)

def copy_files(name, tree, files=None):
    dest = out / name
    dest.mkdir(parents=True, exist_ok=True)
    if not tree.is_dir():
        raise SystemExit(f"write_video_licenses: missing tree {tree} for {name}")
    if files is None:
        files = sorted(p.name for p in tree.iterdir() if p.is_file() and USUAL.match(p.name))
    copied = []
    for f in files:
        fp = tree / f
        if fp.is_file():
            dst = dest / f
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(fp, dst)
            copied.append((f, fp.read_bytes().decode("utf-8", errors="replace")))
    if not copied:
        raise SystemExit(f"write_video_licenses: no license files in {tree} for {name}")
    return copied

sections = []
sections.append(("libmpv-scripts", f"commit {commit}", "BSD-3-Clause (with LGPL-2.1/MIT/MPL-2.0 files, see NOTICE)",
                 copy_files("libmpv-scripts", root, ["LICENSE", "LICENSE.LGPL-2.1", "NOTICE"])))
sections.append(("mpv", mpv_v, "GPL-2.0-or-later" if gpl else "LGPL-2.1-or-later",
                 copy_files("mpv", src / f"mpv-{mpv_v}", ["LICENSE.GPL" if gpl else "LICENSE.LGPL", "Copyright"])))
sections.append(("ffmpeg", ff_v, "GPL-3.0-or-later" if gpl else "LGPL-3.0-or-later",
                 copy_files("ffmpeg", src / f"ffmpeg-{ff_v}", (["COPYING.GPLv3"] if gpl else ["COPYING.LGPLv3", "COPYING.GPLv3"]) + ["LICENSE.md"])))
if gpl:
    sections.append(("x264", x264_c, "GPL-2.0-or-later", copy_files("x264", src / "x264", ["COPYING"])))
sections.append(("dav1d", dav1d_c, "BSD-2-Clause", copy_files("dav1d", src / "dav1d", ["COPYING"])))
# Lua license notice lives in doc/readme.html and src/lua.h (MIT)
lua_dest = out / "lua"
lua_dest.mkdir(parents=True, exist_ok=True)
lua_h = (src / f"lua-{lua_v}/src/lua.h").read_text(encoding="utf-8", errors="replace")
lua_notice = lua_h[lua_h.find("Copyright (C)"):lua_h.find("*/")].strip()
(lua_dest / "LICENSE.txt").write_text(
    f"Lua {lua_v} (MIT License)\n\n{lua_notice}\n\n"
    "Permission is hereby granted, free of charge, to any person obtaining a copy of\n"
    "this software and associated documentation files (the \"Software\"), to deal in\n"
    "the Software without restriction, including without limitation the rights to\n"
    "use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of\n"
    "the Software, and to permit persons to whom the Software is furnished to do so.\n",
    encoding="utf-8",
)
sections.append(("lua", lua_v, "MIT", [("LICENSE.txt", (lua_dest / "LICENSE.txt").read_text(encoding="utf-8"))]))
sections.append(("libplacebo", lp_v, "LGPL-2.1-or-later", copy_files("libplacebo", src / "libplacebo-git", ["LICENSE"])))
if vk:
    sections.append(("lcms2", lcms_c, "MIT", copy_files("lcms2", src / "lcms2", ["LICENSE"])))
    sh_dir = ndk / "sources/third_party/shaderc"
    sh_dest = out / "shaderc"
    sh_dest.mkdir(parents=True, exist_ok=True)
    sh_notice = "Google shaderc (Apache-2.0) built from Android NDK r30 sources/third_party/shaderc.\n"
    sh_files = []
    for cand in ["LICENSE", "third_party/glslang/LICENSE.txt", "third_party/spirv-tools/LICENSE"]:
        fp = sh_dir / cand
        if fp.is_file():
            dst = sh_dest / pathlib.Path(cand).name
            shutil.copyfile(fp, dst)
            sh_files.append((dst.name, fp.read_bytes().decode("utf-8", errors="replace")))
    if not sh_files:
        (sh_dest / "NOTICE.txt").write_text(sh_notice, encoding="utf-8")
        sh_files.append(("NOTICE.txt", sh_notice))
    sections.append(("shaderc", "NDK-r30", "Apache-2.0", sh_files))
sections.append(("media-kit-android-helper", helper_c, "MIT", copy_files("media-kit-android-helper", src / "media-kit-android-helper", ["LICENSE"])))
sections.append(("openssl", ssl_v, "Apache-2.0", copy_files("openssl", src / f"openssl-{ssl_v}")))
ca_dest = out / "mozilla-ca"
ca_dest.mkdir(parents=True, exist_ok=True)
ca_text = "Embedded Mozilla CA bundle (MPL-2.0) from patches/ffmpeg/embed_cacert/cacert.pem.\n"
(ca_dest / "NOTICE.txt").write_text(ca_text, encoding="utf-8")
sections.append(("mozilla-ca", "embedded", "MPL-2.0", [("NOTICE.txt", ca_text)]))
for name, ver, spdx, tree, files in [
    ("libxml2", xml_v, "MIT", src / f"libxml2-{xml_v}", None),
    ("zlib", z_v, "Zlib", src / f"zlib-{z_v}", None),
    ("bzip2", bz_v, "bzip2-1.0.6", src / f"bzip2-{bz_v}", None),
    ("xz", xz_v, "0BSD", src / f"xz-{xz_v}", None),
    ("libiconv", ic_v, "LGPL-2.1-or-later", src / f"libiconv-{ic_v}", None),
    ("expat", ex_v, "MIT", src / f"expat-{ex_v}", None),
    ("libpng", png_v, "libpng-2.0", src / f"libpng-{png_v}", None),
    ("freetype", ft_v, "FTL OR GPL-2.0-or-later", src / f"freetype-{ft_v}", ["LICENSE.TXT", "docs/FTL.TXT", "docs/GPLv2.TXT"]),
    ("fribidi", fb_v, "LGPL-2.1-or-later", src / f"fribidi-{fb_v}", None),
    ("harfbuzz", hb_v, "MIT-Modern-Variant", src / f"harfbuzz-{hb_v}", None),
    ("fontconfig", fc_v, "HPND-sell-variant", src / f"fontconfig-{fc_v}", None),
    ("libass", ass_v, "ISC", src / f"libass-{ass_v}", None),
]:
    sections.append((name, ver, spdx, copy_files(name, tree, files)))
sections.append(("llvm-runtimes", "NDK-r30", "Apache-2.0 WITH LLVM-exception, legacy NCSA OR MIT",
                 copy_files("llvm-runtimes", root / "scripts/shared/licenses/llvm-runtimes",
                            ["libcxx/LICENSE.TXT", "libcxxabi/LICENSE.TXT", "libunwind/LICENSE.TXT", "compiler-rt/LICENSE.TXT"])))

summary_lines = [f"  {n:<26} {v:<42} {s}" for n, v, s, _ in sections]
(out / "README.txt").write_text(
    f"libmpv Video ({variant}) for android-{abi}: {lic}\n"
    f"Source commit: {commit}\n\nComponents:\n" + "\n".join(summary_lines) + "\n",
    encoding="utf-8",
)
rule = "=" * 78
parts = [f"Third-Party Licenses — libmpv Video ({variant}) for android-{abi}: {lic}\n"]
for n, v, s, texts in sections:
    parts.append(f"{rule}\n{n} ({v})\nLicense: {s}\n{rule}\n")
    for fn, body in texts:
        parts.append(f"--- {fn} ---\n\n{body.rstrip()}\n")
(out / "THIRD_PARTY_LICENSES.txt").write_text("\n".join(parts), encoding="utf-8")
print(f"Wrote {out} ({len(sections)} components)")
PY
}

package_jar() {
  local abi="$1" prefix="$2"
  local stage="$BUILD_DIR/jar-stage-$abi"
  rm -rf "$stage"
  mkdir -p "$stage/lib/$abi"
  cp -f "$prefix/lib/libmpv.so" "$stage/lib/$abi/libmpv.so"
  "$(ndk_strip)" --strip-unneeded "$stage/lib/$abi/libmpv.so"
  cp -f "$prefix/lib/libmediakitandroidhelper.so" "$stage/lib/$abi/libmediakitandroidhelper.so"

  local readelf; readelf="$(ndk_toolchain)/bin/llvm-readelf"
  assert_soname "$stage/lib/$abi/libmpv.so" "$readelf"
  assert_no_relr "$stage/lib/$abi/libmpv.so" "$readelf"
  assert_load_align "$stage/lib/$abi/libmpv.so" 16384 "$readelf"
  assert_load_align "$stage/lib/$abi/libmediakitandroidhelper.so" 16384 "$readelf"

  cp -f "$stage/lib/$abi/libmpv.so" "$RELEASE_DIR/libmpv_${VIDEO_VARIANT}_android-${abi}.so"
  cp -f "$stage/lib/$abi/libmediakitandroidhelper.so" "$RELEASE_DIR/libmediakitandroidhelper_${VIDEO_VARIANT}_android-${abi}.so"

  # Deterministic JAR (sorted paths, fixed timestamp 2025-01-01 00:00:00)
  local jar="$RELEASE_DIR/default-${abi}.jar"
  python3 - "$stage" "$jar" <<'PY'
import pathlib, sys, zipfile
stage, jar = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
files = sorted(p for p in stage.rglob("*.so") if p.is_file())
with zipfile.ZipFile(jar, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
    for p in files:
        rel = p.relative_to(stage).as_posix()
        info = zipfile.ZipInfo(rel, (2025, 1, 1, 0, 0, 0))
        info.compress_type = zipfile.ZIP_DEFLATED
        info.external_attr = 0o755 << 16
        z.writestr(info, p.read_bytes())
print(f"Packaged {jar} ({len(files)} files, {jar.stat().st_size} bytes)")
PY
}

write_video_record() {
  local abi="$1" prefix="$2"
  local jar="$RELEASE_DIR/default-${abi}.jar"
  local so="$RELEASE_DIR/libmpv_${VIDEO_VARIANT}_android-${abi}.so"
  local helper="$RELEASE_DIR/libmediakitandroidhelper_${VIDEO_VARIANT}_android-${abi}.so"
  local commit; commit="$(git -C "$LIBMPV_SCRIPTS_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
  local build_id; build_id="$("$(ndk_toolchain)/bin/llvm-readelf" -n "$so" 2>/dev/null | awk '!found && /Build ID:/{print $3; found=1}')"
  python3 - "$RELEASE_DIR/build_${VIDEO_VARIANT}_android-${abi}.json" "$VIDEO_VARIANT" "$LIBMPV_RELEASE" \
    "$MPV_VERSION" "$FFMPEG_VERSION" "$LUA_VERSION" "$VIDEO_ENABLE_X264" "$VIDEO_ENABLE_VULKAN" \
    "$VIDEO_LICENSE" "$ANDROID_API" "$(ndk_revision "$ANDROID_NDK_ROOT")" "$commit" "$build_id" \
    "$jar" "$so" "$helper" "$abi" "$VIDEO_MUXERS" "$VIDEO_ENCODERS" "$VIDEO_DECODERS" <<'PY'
import hashlib, json, pathlib, sys
(out, variant, rel, mpv, ff, lua, x264, vk, lic, api, ndk, commit, bid,
 jar, so, helper, abi, muxers, encoders, decoders) = sys.argv[1:]
def info(p):
    fp = pathlib.Path(p)
    return {"name": fp.name, "size": fp.stat().st_size, "sha256": hashlib.sha256(fp.read_bytes()).hexdigest()}
rec = {
    "schema_version": 1,
    "profile": "video",
    "variant": variant,
    "release": rel,
    "target": f"android-{abi}",
    "source_commit": commit,
    "license": lic,
    "versions": {"mpv": mpv, "ffmpeg": ff, "lua": lua, "android_api": int(api), "ndk": ndk},
    "flags": {"x264": x264 == "1", "vulkan": vk == "1", "gpl": x264 == "1"},
    "libmpv_build_id": bid,
    "capabilities_compiled": {
        "muxers": muxers.split(","),
        "encoders": encoders.split(","),
        "has_h264_sw_encoder": x264 == "1",
        "has_aac_encoder": "aac" in encoders.split(","),
        "has_mp4_muxer": "mp4" in muxers.split(","),
        "has_flv_muxer": "flv" in muxers.split(","),
        "has_mkv_muxer": "matroska" in muxers.split(","),
        "has_mpegts_muxer": "mpegts" in muxers.split(","),
        "has_dav1d": True,
        "has_mediacodec": True,
        "has_lua_stats": True,
    },
    "artifacts": {"jar": info(jar), "libmpv": info(so), "helper": info(helper)},
}
pathlib.Path(out).write_text(json.dumps(rec, indent=2) + "\n")
print(f"Wrote build record: {out}")
PY
}

build_video_abi() {
  local abi="$1"
  local prefix="$PREFIX_BASE/$abi"
  mkdir -p "$prefix/include" "$prefix/lib/pkgconfig"
  export PKG_CONFIG_PATH="$prefix/lib/pkgconfig"
  export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
  export CC="$(ndk_cc "$abi")"
  export CXX="$(ndk_cxx "$abi")"
  export AR="$(ndk_ar)"
  export RANLIB="$(ndk_ranlib)"
  export STRIP="$(ndk_strip)"
  export CFLAGS="-O2 -fPIC -ffunction-sections -fdata-sections"
  export CXXFLAGS="-O2 -fPIC -ffunction-sections -fdata-sections"
  export LDFLAGS=""
  export CROSS_BUILD_DIR="$BUILD_DIR"
  export CROSS_PREFIX_DIR="$prefix"
  export CROSS_AUTOTOOLS_HOST="--host=$(abi_to_triple "$abi")"
  export CROSS_MESON_FILE="$(write_android_cross "$abi" "$prefix")"
  export CROSS_BUILD_SUFFIX="-${VIDEO_VARIANT}-android-$abi"
  export CROSS_LABEL="$abi"

  log "═══ VIDEO ABI: $abi (variant=$VIDEO_VARIANT, x264=$VIDEO_ENABLE_X264) ═══"
  vid_zlib "$abi" "$prefix"
  CFLAGS="-O2 -fPIC -D_FILE_OFFSET_BITS=64" cross_build_bzip2
  CFLAGS="-O2 -fPIC" cross_build_xz
  vid_iconv "$abi" "$prefix"
  CFLAGS="-O2 -fPIC" cross_build_expat
  vid_libpng "$abi" "$prefix"
  vid_freetype_r1 "$abi" "$prefix"
  vid_fribidi "$abi" "$prefix"
  vid_harfbuzz "$abi" "$prefix"
  vid_freetype_r2 "$abi" "$prefix"
  vid_fontconfig "$abi" "$prefix"
  vid_libass "$abi" "$prefix"
  vid_lua "$abi" "$prefix"
  vid_dav1d "$abi" "$prefix"
  vid_x264 "$abi" "$prefix"
  local openssl_target="android-arm64"
  [[ "$abi" == "armeabi-v7a" ]] && openssl_target="android-arm"
  [[ "$abi" == "x86_64" ]] && openssl_target="android-x86_64"
  [[ "$abi" == "x86" ]] && openssl_target="android-x86"
  (
    export PATH="$(ndk_toolchain)/bin:$PATH"
    unset CC CXX AR RANLIB STRIP
    build_openssl "$prefix" "$BUILD_DIR" "$openssl_target" "-D__ANDROID_API__=${ANDROID_API}"
  )
  CFLAGS="-O2 -fPIC" cross_build_libxml2
  vid_ffmpeg "$abi" "$prefix"
  vid_lcms2 "$abi" "$prefix"
  vid_shaderc "$abi" "$prefix"
  vid_libplacebo "$abi" "$prefix"
  vid_mpv "$abi" "$prefix"
  vid_helper "$abi" "$prefix"
  package_jar "$abi" "$prefix"
  write_video_record "$abi" "$prefix"
  write_video_licenses "$abi"
  ok "VIDEO build complete: $RELEASE_DIR/default-${abi}.jar"
}

# ── Main ─────────────────────────────────────────────────────────────────────
find_ndk
for abi in $ABIS; do
  build_video_abi "$abi"
done
