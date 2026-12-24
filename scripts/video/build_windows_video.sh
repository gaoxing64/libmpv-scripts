#!/usr/bin/env bash
# Isolated Windows VIDEO profile builder for libmpv-scripts (P5 Batch C).
# Invoked via: LIBMPV_PROFILE=video ./scripts/build_libmpv_windows.sh --arch=x86_64|aarch64
#
# Strictly isolated from Audio mode:
# - Separate work dir: builds/work/Windows-<variant>/<arch>
# - Separate release dir: builds/release-<variant>-windows
# - Keeps libswscale, libass + full font stack, Lua 5.2.4 (stats.lua), dav1d,
#   libx264 (GPL-3.0-or-later, optional), D3D11/D3D11VA/DXVA2/OpenGL,
#   stream-record muxers, encode_lavc (aac + optional libx264), and loudnorm.
# - Packages media_kit_libs_windows_video layout:
#     libmpv-2.dll + libmpv.dll.a + include/mpv/*.h

set -euo pipefail

VIDEO_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$(cd "$VIDEO_SCRIPT_DIR/.." && pwd)"

source "$SCRIPT_DIR/shared/_helpers.sh"
source "$SCRIPT_DIR/shared/_versions.sh"
source "$SCRIPT_DIR/shared/_cross.sh"
source "$SCRIPT_DIR/build_openssl.sh"

VIDEO_ENABLE_X264="${VIDEO_ENABLE_X264:-1}"
VIDEO_VARIANT="${VIDEO_VARIANT:-$([[ "$VIDEO_ENABLE_X264" == "1" ]] && echo "video" || echo "video-nox264")}"
LUA_VERSION="${LUA_VERSION:-5.2.4}"
DAV1D_COMMIT="${DAV1D_COMMIT:-676a864a11af2c0522e1f992e770589543894686}"
X264_COMMIT="${X264_COMMIT:-023112c6f2f575c72e9f26274d183b70996fb542}"
EXPAT_VERSION="${EXPAT_VERSION:-${LIBEXPAT_VERSION}}"
if [[ "$VIDEO_ENABLE_X264" == "1" ]]; then
  VIDEO_LICENSE="GPL-3.0-or-later"
else
  VIDEO_LICENSE="LGPL-3.0-or-later"
fi

# Stub patch_on for build_openssl / helpers compatibility
patch_on() {
  case "$1" in
    embed_cacert|tls_extra_ca) return 0 ;;
    *) return 1 ;;
  esac
}

assert_define() {
  local file="$1" key="$2" expected="$3" actual
  actual=$(awk -v k="$key" '$1=="#define" && $2==k {print $3; found=1; exit}
                        END { if (!found) print "0" }' "$file")
  [[ "$actual" == "$expected" ]] || die "Config audit: $(basename "$file"): $key=$actual (expected $expected)"
}

ARCH="${ARCH:-x86_64}"
for arg in "$@"; do
  case "$arg" in
    --arch=*) ARCH="${arg#--arch=}" ;;
    --help|-h) grep -E '^# ' "$0" | sed 's/^# //'; exit 0 ;;
    *) die "Unknown argument: $arg" ;;
  esac
done
case "$ARCH" in
  x86_64|aarch64) ;;
  *) die "Unsupported --arch=$ARCH (must be x86_64 or aarch64)" ;;
esac

JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
BUILD_DIR="${BUILD_DIR:-$LIBMPV_SCRIPTS_ROOT/builds/work/Windows-${VIDEO_VARIANT}/$ARCH}"
RELEASE_DIR="${RELEASE_DIR:-$LIBMPV_SCRIPTS_ROOT/builds/release-${VIDEO_VARIANT}-windows}"
DIST="$BUILD_DIR/dist"
SRC="$BUILD_DIR/src"
mkdir -p "$BUILD_DIR" "$DIST/include" "$DIST/lib" "$DIST/lib/pkgconfig" "$SRC" "$RELEASE_DIR"

if [[ "$ARCH" == "aarch64" ]]; then
  export PATH="${LLVM_MINGW_DIR:-/opt/llvm-mingw}/bin:$PATH"
fi

export CROSS_BUILD_DIR="$BUILD_DIR"
export CROSS_PREFIX_DIR="$DIST"
cross_setup windows "$ARCH"
TRIPLE="$CROSS_TRIPLE"

case "$CROSS_TOOLCHAIN_KIND" in
  gnu)  WIN_SYSROOT_LIB="/usr/${TRIPLE}/lib" ;;
  llvm) WIN_SYSROOT_LIB="${LLVM_MINGW_DIR:-/opt/llvm-mingw}/${TRIPLE}/lib" ;;
esac

start_build_log "windows-${VIDEO_VARIANT}-${ARCH}" "build_windows_${VIDEO_VARIANT}_*.log" \
  "Profile: video (variant=$VIDEO_VARIANT, x264=$VIDEO_ENABLE_X264, license=$VIDEO_LICENSE)" \
  "FFmpeg:  $FFMPEG_VERSION   mpv: $MPV_VERSION   Lua: $LUA_VERSION   target: windows/$ARCH"

OUT_ARCH="$(cross_folder_arch windows "$ARCH")"
# Note: keep _WIN32_WINNT=0x0A00 (Windows 10+) for D3D11/DXGI1.4/WASAPI
WIN_FLAGS="-D_WIN32_WINNT=0x0A00 -DWINVER=0x0A00"
CFLAGS_COMMON="-O2 -pipe $WIN_FLAGS -I$DIST/include -ffunction-sections -fdata-sections"
CXXFLAGS_COMMON="-O2 -pipe $WIN_FLAGS -I$DIST/include -ffunction-sections -fdata-sections"
CPPFLAGS_COMMON="-I$DIST/include"
case "$CROSS_TOOLCHAIN_KIND" in
  gnu)  STATIC_RUNTIME_LDFLAGS="-static-libgcc"; STATIC_RUNTIME_LDFLAGS_CXX="-static-libgcc -static-libstdc++" ;;
  llvm) STATIC_RUNTIME_LDFLAGS="";               STATIC_RUNTIME_LDFLAGS_CXX="" ;;
esac
LDFLAGS_COMMON="-L$DIST/lib $STATIC_RUNTIME_LDFLAGS"
AUTOCONF_COMMON=($CROSS_AUTOTOOLS_HOST --prefix="$DIST" --enable-static --disable-shared)
export PKG_CONFIG_LIBDIR="$DIST/lib/pkgconfig:$DIST/share/pkgconfig"
export PKG_CONFIG_PATH="$PKG_CONFIG_LIBDIR"

fetch() {
  local url="$2"
  local archive="$SRC/$(basename "$url")"
  download "$url" "$archive" "${@:3}"
  echo "$archive"
}

# ── Base & font stack deps ───────────────────────────────────────────────────
cross_build_zlib
if [[ ! -f "$DIST/lib/libbz2.a" ]]; then
  CFLAGS="$CFLAGS_COMMON" cross_build_bzip2
  cat > "$DIST/lib/pkgconfig/bzip2.pc" <<PCF
prefix=${DIST}
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include
Name: bzip2
Version: ${BZIP2_VERSION}
Libs: -L\${libdir} -lbz2
Cflags: -I\${includedir}
PCF
fi

if [[ ! -f "$DIST/lib/liblzma.a" ]]; then
  XZ=$(fetch xz "https://github.com/tukaani-project/xz/releases/download/v${XZ_VERSION}/xz-${XZ_VERSION}.tar.gz")
  rm -rf "$SRC/xz-$XZ_VERSION"; tar -xf "$XZ" -C "$SRC"
  pushd "$SRC/xz-$XZ_VERSION" >/dev/null
  CFLAGS="$CFLAGS_COMMON" ./configure "${AUTOCONF_COMMON[@]}" \
    --disable-xz --disable-xzdec --disable-lzmadec --disable-lzmainfo --disable-scripts --disable-doc \
    SKIP_WERROR_CHECK=yes
  make -j"$JOBS" install
  popd >/dev/null; ok "xz ✓"
fi

if [[ ! -f "$DIST/lib/libiconv.a" ]]; then
  IC=$(fetch libiconv "https://ftp.gnu.org/pub/gnu/libiconv/libiconv-${LIBICONV_VERSION}.tar.gz" \
    "https://ftpmirror.gnu.org/libiconv/libiconv-${LIBICONV_VERSION}.tar.gz" \
    "https://mirrors.kernel.org/gnu/libiconv/libiconv-${LIBICONV_VERSION}.tar.gz")
  rm -rf "$SRC/libiconv-$LIBICONV_VERSION"; tar -xf "$IC" -C "$SRC"
  pushd "$SRC/libiconv-$LIBICONV_VERSION" >/dev/null
  CFLAGS="$CFLAGS_COMMON" ./configure "${AUTOCONF_COMMON[@]}" --enable-extra-encodings --disable-nls
  make -j"$JOBS" install
  popd >/dev/null; ok "libiconv ✓"
fi

if [[ ! -f "$DIST/lib/libexpat.a" ]]; then
  EV="${EXPAT_VERSION//./_}"
  EX=$(fetch expat "https://github.com/libexpat/libexpat/releases/download/R_${EV}/expat-${EXPAT_VERSION}.tar.bz2")
  rm -rf "$SRC/expat-$EXPAT_VERSION"; tar -xf "$EX" -C "$SRC"
  pushd "$SRC/expat-$EXPAT_VERSION" >/dev/null
  CFLAGS="$CFLAGS_COMMON" ./configure "${AUTOCONF_COMMON[@]}" --without-xmlwf
  make -j"$JOBS" install
  popd >/dev/null; ok "expat ✓"
fi

if [[ ! -f "$DIST/lib/libpng.a" ]]; then
  PN=$(fetch libpng "https://downloads.sourceforge.net/libpng/libpng-${LIBPNG_VERSION}.tar.xz")
  rm -rf "$SRC/libpng-$LIBPNG_VERSION"; tar -xf "$PN" -C "$SRC"
  pushd "$SRC/libpng-$LIBPNG_VERSION" >/dev/null
  CFLAGS="$CFLAGS_COMMON" CPPFLAGS="$CPPFLAGS_COMMON" LDFLAGS="$LDFLAGS_COMMON" ./configure "${AUTOCONF_COMMON[@]}"
  make -j"$JOBS" install
  popd >/dev/null; ok "libpng ✓"
fi

if [[ ! -f "$DIST/lib/libfreetype.a" ]]; then
  FT=$(fetch freetype "https://downloads.sourceforge.net/freetype/freetype-${FREETYPE_VERSION}.tar.xz")
  rm -rf "$SRC/freetype-$FREETYPE_VERSION"; tar -xf "$FT" -C "$SRC"
  pushd "$SRC/freetype-$FREETYPE_VERSION" >/dev/null
  CFLAGS="$CFLAGS_COMMON" CPPFLAGS="$CPPFLAGS_COMMON" LDFLAGS="$LDFLAGS_COMMON" \
    ./configure "${AUTOCONF_COMMON[@]}" --with-zlib=yes --with-png=yes --with-harfbuzz=no --with-brotli=no
  make -j"$JOBS" install
  popd >/dev/null; ok "freetype r1 ✓"
fi

if [[ ! -f "$DIST/lib/libfribidi.a" ]]; then
  FB=$(fetch fribidi "https://github.com/fribidi/fribidi/releases/download/v${FRIBIDI_VERSION}/fribidi-${FRIBIDI_VERSION}.tar.xz")
  rm -rf "$SRC/fribidi-$FRIBIDI_VERSION"; tar -xf "$FB" -C "$SRC"
  pushd "$SRC/fribidi-$FRIBIDI_VERSION" >/dev/null
  CFLAGS="$CFLAGS_COMMON" ./configure "${AUTOCONF_COMMON[@]}" --disable-debug --disable-deprecated
  make -j"$JOBS" install
  popd >/dev/null; ok "fribidi ✓"
fi

if [[ ! -f "$DIST/lib/libharfbuzz.a" ]]; then
  HB=$(fetch harfbuzz "https://github.com/harfbuzz/harfbuzz/archive/refs/tags/${HARFBUZZ_VERSION}.tar.gz")
  rm -rf "$SRC/harfbuzz-$HARFBUZZ_VERSION"; tar -xf "$HB" -C "$SRC"
  pushd "$SRC/harfbuzz-$HARFBUZZ_VERSION" >/dev/null
  rm -rf build
  meson setup build --cross-file "$CROSS_MESON_FILE" --prefix="$DIST" --libdir=lib \
    --buildtype=release --default-library=static -Dtests=disabled -Ddocs=disabled -Dglib=disabled \
    -Dc_args="$CFLAGS_COMMON" -Dcpp_args="$CXXFLAGS_COMMON"
  ninja -C build install
  popd >/dev/null; ok "harfbuzz ✓"
fi

if [[ ! -f "$DIST/.ft_r2" ]]; then
  pushd "$SRC/freetype-$FREETYPE_VERSION" >/dev/null
  make clean || true
  CFLAGS="$CFLAGS_COMMON" CPPFLAGS="$CPPFLAGS_COMMON" LDFLAGS="$LDFLAGS_COMMON" \
    ./configure "${AUTOCONF_COMMON[@]}" --with-zlib=yes --with-png=yes --with-harfbuzz=yes --with-brotli=no
  make -j"$JOBS" install
  touch "$DIST/.ft_r2"
  popd >/dev/null; ok "freetype r2 ✓"
fi

if [[ ! -f "$DIST/lib/libfontconfig.a" ]]; then
  FC=$(fetch fontconfig "https://gitlab.freedesktop.org/api/v4/projects/890/packages/generic/fontconfig/${FONTCONFIG_VERSION}/fontconfig-${FONTCONFIG_VERSION}.tar.xz")
  rm -rf "$SRC/fontconfig-$FONTCONFIG_VERSION"; tar -xf "$FC" -C "$SRC"
  pushd "$SRC/fontconfig-$FONTCONFIG_VERSION" >/dev/null
  rm -rf build
  meson setup build --cross-file "$CROSS_MESON_FILE" --prefix="$DIST" --libdir=lib \
    --buildtype=release --default-library=static -Dtests=disabled -Dtools=disabled -Ddoc=disabled \
    -Dcache-build=disabled -Dnls=disabled -Diconv=enabled \
    -Dc_args="$CFLAGS_COMMON" -Dcpp_args="$CXXFLAGS_COMMON"
  ninja -C build install
  popd >/dev/null; ok "fontconfig ✓"
fi

if [[ ! -f "$DIST/lib/libass.a" ]]; then
  LA=$(fetch libass "https://github.com/libass/libass/releases/download/${LIBASS_VERSION}/libass-${LIBASS_VERSION}.tar.gz")
  rm -rf "$SRC/libass-$LIBASS_VERSION"; tar -xf "$LA" -C "$SRC"
  pushd "$SRC/libass-$LIBASS_VERSION" >/dev/null
  CFLAGS="$CFLAGS_COMMON" ./configure "${AUTOCONF_COMMON[@]}" --disable-require-system-font-provider
  make -j"$JOBS" install
  popd >/dev/null; ok "libass ✓"
fi

# ── Lua 5.2.4 ────────────────────────────────────────────────────────────────
if [[ ! -f "$DIST/lib/liblua.a" ]]; then
  LUA_SRC="$SRC/lua-$LUA_VERSION.tar.gz"
  LUA_SHA="b9e2e4aad6789b3b63a056d442f7b39f0ecfca3ae0f1fc0ae4e9614401b69f4b"
  curl -fsSL --retry 3 -o "$LUA_SRC" "https://www.lua.org/ftp/lua-${LUA_VERSION}.tar.gz"
  [[ "$(sha256_of "$LUA_SRC")" == "$LUA_SHA" ]] || die "lua SHA-256 mismatch"
  rm -rf "$SRC/lua-$LUA_VERSION"; tar -xf "$LUA_SRC" -C "$SRC"
  pushd "$SRC/lua-$LUA_VERSION" >/dev/null
  make -C src CC="$CC" AR="$AR rcu" RANLIB="$RANLIB" \
    MYCFLAGS="-O2 $WIN_FLAGS -ffunction-sections -fdata-sections" \
    PLAT=generic liblua.a -j"$JOBS"
  install -m 644 src/liblua.a "$DIST/lib/"
  install -m 644 src/lua.h src/luaconf.h src/lualib.h src/lauxlib.h src/lua.hpp "$DIST/include/"
  cat > "$DIST/lib/pkgconfig/lua.pc" <<EOF
prefix=$DIST
libdir=\${prefix}/lib
includedir=\${prefix}/include
Name: Lua
Description: An Extensible Extension Language
Version: $LUA_VERSION
Libs: -L\${libdir} -llua
Cflags: -I\${includedir}
EOF
  popd >/dev/null; ok "lua $LUA_VERSION ✓"
fi

# ── dav1d ────────────────────────────────────────────────────────────────────
if [[ ! -f "$DIST/lib/libdav1d.a" ]]; then
  DDIR="$SRC/dav1d"
  rm -rf "$DDIR"
  git clone https://code.videolan.org/videolan/dav1d.git "$DDIR"
  git -C "$DDIR" checkout -q "$DAV1D_COMMIT"
  DB="$BUILD_DIR/build-dav1d"; rm -rf "$DB"; mkdir -p "$DB"
  meson setup "$DB" "$DDIR" --cross-file "$CROSS_MESON_FILE" --prefix="$DIST" --libdir=lib \
    --buildtype=release --default-library=static -Denable_tests=false -Denable_tools=false \
    -Dc_args="$CFLAGS_COMMON"
  ninja -C "$DB" -j"$JOBS" install
  ok "dav1d ✓"
fi

# ── x264 (optional, GPL) ─────────────────────────────────────────────────────
if [[ "$VIDEO_ENABLE_X264" == "1" && ! -f "$DIST/lib/libx264.a" ]]; then
  XDIR="$SRC/x264"
  rm -rf "$XDIR"
  git clone https://code.videolan.org/videolan/x264.git "$XDIR"
  git -C "$XDIR" checkout -q "$X264_COMMIT"
  XB="$BUILD_DIR/build-x264"; rm -rf "$XB"; mkdir -p "$XB"
  pushd "$XB" >/dev/null
  CC="$CC" AR="$AR" RANLIB="$RANLIB" STRIP="$STRIP" CFLAGS="$CFLAGS_COMMON" \
    "$XDIR/configure" --prefix="$DIST" --host="$TRIPLE" \
    --enable-static --disable-shared --disable-cli --disable-asm
  make -j"$JOBS" install
  popd >/dev/null; ok "x264 ✓"
fi

# ── OpenSSL & libxml2 ────────────────────────────────────────────────────────
OPENSSL_EXTRA=""
[[ "$ARCH" == "aarch64" ]] && OPENSSL_EXTRA="no-asm"
CFLAGS="$CFLAGS_COMMON" LDFLAGS="$LDFLAGS_COMMON" build_openssl "$DIST" "$BUILD_DIR" "mingw64" "$OPENSSL_EXTRA"
crypto_pc="$DIST/lib/pkgconfig/libcrypto.pc"
if [[ -f "$crypto_pc" ]] && ! grep -qE '^Libs:.*-lws2_32' "$crypto_pc"; then
  priv="$(sed -n 's/^Libs\.private:[[:space:]]*//p' "$crypto_pc")"
  [[ -n "$priv" ]] && sed -i "s|^\(Libs:.*\)|\1 $priv|" "$crypto_pc"
fi
CFLAGS="$CFLAGS_COMMON" cross_build_libxml2

# ── SPIRV-Cross (required by libplacebo D3D11 backend) ──────────────────────
if [[ ! -f "$DIST/lib/pkgconfig/spirv-cross-c-shared.pc" ]]; then
  SC_DIR="$SRC/spirv-cross"
  rm -rf "$SC_DIR"
  git clone --depth=1 --branch vulkan-sdk-1.4.309.0 https://github.com/KhronosGroup/SPIRV-Cross.git "$SC_DIR"
  SC_BUILD="$BUILD_DIR/build-spirv-cross"; rm -rf "$SC_BUILD"; mkdir -p "$SC_BUILD"
  cmake -S "$SC_DIR" -B "$SC_BUILD" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="$CROSS_CMAKE_FILE" \
    -DCMAKE_INSTALL_PREFIX="$DIST" \
    -DCMAKE_BUILD_TYPE=Release \
    -DSPIRV_CROSS_STATIC=ON \
    -DSPIRV_CROSS_SHARED=OFF \
    -DSPIRV_CROSS_ENABLE_C_API=ON \
    -DSPIRV_CROSS_ENABLE_HLSL=ON \
    -DSPIRV_CROSS_ENABLE_GLSL=ON \
    -DSPIRV_CROSS_ENABLE_MSL=OFF \
    -DSPIRV_CROSS_ENABLE_CPP=OFF \
    -DSPIRV_CROSS_ENABLE_REFLECT=OFF \
    -DSPIRV_CROSS_ENABLE_UTIL=OFF \
    -DSPIRV_CROSS_CLI=OFF \
    -DSPIRV_CROSS_ENABLE_TESTS=OFF \
    -DCMAKE_C_FLAGS="$CFLAGS_COMMON" \
    -DCMAKE_CXX_FLAGS="$CXXFLAGS_COMMON"
  ninja -C "$SC_BUILD" -j"$JOBS" install
  # Expose static SPIRV-Cross C API under the pkg-config name libplacebo checks
  cat > "$DIST/lib/pkgconfig/spirv-cross-c-shared.pc" <<EOF
prefix=$DIST
libdir=\${prefix}/lib
includedir=\${prefix}/include/spirv_cross

Name: spirv-cross-c-shared
Description: SPIRV-Cross C API (static)
Version: 0.65.0
Libs: -L\${libdir} -lspirv-cross-c -lspirv-cross-hlsl -lspirv-cross-glsl -lspirv-cross-core -lstdc++
Cflags: -I\${includedir} -DSPIRV_CROSS_C_API_STATIC
EOF
  ok "spirv-cross (static) ✓"
fi

# ── shaderc (static combined, required by mpv D3D11 backend) ────────────────
if [[ ! -f "$DIST/lib/pkgconfig/shaderc.pc" ]]; then
  SH_DIR="$SRC/shaderc"
  rm -rf "$SH_DIR"
  git clone --depth=1 --branch v2025.1 https://github.com/google/shaderc.git "$SH_DIR"
  (cd "$SH_DIR" && python3 utils/git-sync-deps)
  SH_BUILD="$BUILD_DIR/build-shaderc"; rm -rf "$SH_BUILD"; mkdir -p "$SH_BUILD"
  cmake -S "$SH_DIR" -B "$SH_BUILD" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="$CROSS_CMAKE_FILE" \
    -DCMAKE_INSTALL_PREFIX="$DIST" \
    -DCMAKE_BUILD_TYPE=Release \
    -DSHADERC_SKIP_TESTS=ON \
    -DSHADERC_SKIP_EXAMPLES=ON \
    -DSHADERC_SKIP_COPYRIGHT_CHECK=ON \
    -DBUILD_SHARED_LIBS=OFF \
    -DSKIP_GLSLANG_INSTALL=ON \
    -DSPIRV_SKIP_EXECUTABLES=ON \
    -DSPIRV_SKIP_TESTS=ON \
    -DENABLE_GLSLANG_BINARIES=OFF \
    -DENABLE_OPT=OFF \
    -DALLOW_EXTERNAL_SPIRV_TOOLS=OFF \
    -DCMAKE_C_FLAGS="$CFLAGS_COMMON" \
    -DCMAKE_CXX_FLAGS="$CXXFLAGS_COMMON"
  ninja -C "$SH_BUILD" -j"$JOBS" shaderc_combined_genfile shaderc_combined 2>/dev/null || ninja -C "$SH_BUILD" -j"$JOBS" shaderc_combined
  COMBINED="$(find "$SH_BUILD" -name 'libshaderc_combined.a' | head -1)"
  [[ -s "$COMBINED" ]] || die "libshaderc_combined.a not found under $SH_BUILD"
  cp -f "$COMBINED" "$DIST/lib/libshaderc_combined.a"
  cp -rf "$SH_DIR/libshaderc/include/"* "$DIST/include/"
  cat > "$DIST/lib/pkgconfig/shaderc.pc" <<EOF
prefix=$DIST
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: shaderc
Description: Google shaderc combined static library
Version: 2025.1
Libs: -L\${libdir} -lshaderc_combined -lstdc++
Cflags: -I\${includedir}
EOF
  cp -f "$DIST/lib/pkgconfig/shaderc.pc" "$DIST/lib/pkgconfig/shaderc_combined.pc"
  ok "shaderc (static combined) ✓"
fi

# ── libplacebo (OpenGL + D3D11) ──────────────────────────────────────────────
if [[ ! -f "$DIST/lib/libplacebo.a" ]]; then
  LP_DIR="$SRC/libplacebo-git"
  download_git "https://code.videolan.org/videolan/libplacebo.git" "$LP_DIR" "v$LIBPLACEBO_VERSION"
  git -C "$LP_DIR" submodule update --init --recursive
  pushd "$LP_DIR" >/dev/null
  rm -rf build
  meson setup build --cross-file "$CROSS_MESON_FILE" --prefix="$DIST" --libdir=lib \
    --buildtype=release --default-library=static \
    -Dvulkan=disabled -Dshaderc=disabled -Dglslang=disabled \
    -Dopengl=enabled -Dd3d11=enabled -Ddemos=false -Dtests=false \
    -Dc_args="$CFLAGS_COMMON -DPL_STATIC" -Dcpp_args="$CXXFLAGS_COMMON -DPL_STATIC"
  ninja -C build -j"$JOBS" install
  popd >/dev/null; ok "libplacebo ✓"
fi

# ── FFmpeg 9.0.3 (Video + D3D11VA/DXVA2 + muxers + aac + optional libx264) ──
if [[ ! -f "$DIST/lib/libavcodec.a" ]]; then
  FF=$(fetch ffmpeg "https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.gz")
  rm -rf "$SRC/ffmpeg-$FFMPEG_VERSION"; tar -xf "$FF" -C "$SRC"
  FFDIR="$SRC/ffmpeg-$FFMPEG_VERSION"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_codec_longnames.py" "$FFDIR"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_filter_bounds.py" "$FFDIR"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_graph_filters.py" "$FFDIR"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_hls_keepalive.py" "$FFDIR"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_dash_keepalive.py" "$FFDIR"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_advanced_editlist.py" "$FFDIR"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_embed_cacert.py" "$FFDIR"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_tls_extra_ca.py" "$FFDIR"
  grep -q 'FLV_CODECID_X_HEVC' "$FFDIR/libavformat/flv.h" || die "FFmpeg missing FLV_CODECID_X_HEVC=12"

  DECODERS="h264,hevc,vp8,vp9,flv,h263,h263i,h263p,mpeg1video,mpeg2video,mpeg4,msmpeg4v2,msmpeg4v3,wmv1,wmv2,wmv3,vc1,mjpeg,png,webp,gif,bmp,rawvideo,wrapped_avframe,libdav1d,av1,aac,aac_latm,ac3,eac3,dca,opus,vorbis,mp1,mp1float,mp2,mp2float,mp3,mp3float,flac,alac,ape,tta,wavpack,mlp,truehd,pcm_s16le,pcm_s16be,pcm_s24le,pcm_s32le,pcm_f32le,pcm_f64le,pcm_u8,pcm_alaw,pcm_mulaw,adpcm_ima_wav,adpcm_ms,ass,ssa,subrip,srt,webvtt,movtext,pgssub,dvdsub,dvbsub"
  ENCODERS="aac,mjpeg,png,rawvideo,wrapped_avframe,pcm_s16le,pcm_f32le"
  EXTRA_FF=()
  if [[ "$VIDEO_ENABLE_X264" == "1" ]]; then
    ENCODERS+=",libx264"
    EXTRA_FF+=(--enable-gpl --enable-libx264)
  else
    EXTRA_FF+=(--disable-gpl)
  fi
  MUXERS="matroska,flv,mpegts,mp4,mov,webm,spdif,null,image2,rawvideo"
  PARSERS="h264,hevc,av1,vp8,vp9,h263,mpeg4video,mpegvideo,mjpeg,png,bmp,webp,aac,aac_latm,ac3,dca,flac,mpegaudio,opus,vorbis"
  BSFS="h264_mp4toannexb,hevc_mp4toannexb,av1_frame_merge,av1_metadata,vp9_superframe,vp9_metadata,h264_metadata,hevc_metadata,aac_adtstoasc,extract_extradata,filter_units,null,setts"
  FILTERS="acompressor,alimiter,agate,adrc,compand,mcompand,dynaudnorm,speechnorm,deesser,equalizer,bass,treble,highpass,lowpass,highshelf,lowshelf,bandpass,bandreject,allpass,biquad,loudnorm,ebur128,drmeter,aresample,aformat,atempo,asetrate,afade,apad,adelay,amix,asplit,pan,channelmap,volume,volumedetect,astats,anull,acopy,asetpts,asettb,atrim,scale,format,fps,setpts,null,copy,vflip,hflip,transpose,overlay,crop,pad,nullsink,anullsink"
  PROTOCOLS="file,http,https,httpproxy,tcp,udp,rtp,tls,data,pipe,async,cache,crypto,subfile,rtmp,rtmps,rtmpt,rtmpts,ffrtmphttp"

  pushd "$FFDIR" >/dev/null
  ./configure \
    --prefix="$DIST" \
    --enable-static --disable-shared --disable-programs --disable-doc --disable-debug --disable-stripping \
    --disable-nonfree --enable-version3 \
    --enable-avcodec --enable-avfilter --enable-avformat --enable-avutil --enable-swresample --enable-swscale \
    --disable-avdevice --disable-outdevs --disable-indevs \
    --disable-protocols --enable-protocol="$PROTOCOLS" \
    --enable-demuxers \
    --disable-decoders --enable-decoder="$DECODERS" \
    --disable-encoders --enable-encoder="$ENCODERS" \
    --disable-muxers --enable-muxer="$MUXERS" \
    --disable-filters --enable-filter="$FILTERS" \
    --disable-parsers --enable-parser="$PARSERS" \
    --disable-bsfs --enable-bsf="$BSFS" \
    --enable-zlib --enable-bzlib --enable-lzma --disable-iconv --enable-network \
    --enable-libxml2 --enable-libdav1d --enable-openssl --disable-mbedtls \
    --enable-d3d11va --enable-dxva2 --enable-hwaccels \
    --disable-vaapi --disable-vdpau --disable-vulkan --disable-sdl2 --disable-xlib \
    --enable-optimizations --enable-runtime-cpudetect --pkg-config-flags=--static \
    $FFMPEG_CROSS_ARGS \
    "${EXTRA_FF[@]}" \
    --extra-cflags="-I$DIST/include $WIN_FLAGS" \
    --extra-cxxflags="-I$DIST/include $WIN_FLAGS" \
    --extra-ldflags="-L$DIST/lib $STATIC_RUNTIME_LDFLAGS"
  assert_define "config.h" "CONFIG_D3D11VA" "1"
  assert_define "config.h" "CONFIG_DXVA2" "1"
  assert_define "config.h" "CONFIG_LIBDAV1D" "1"
  assert_define "config.h" "CONFIG_SWSCALE" "1"
  [[ "$VIDEO_ENABLE_X264" == "1" ]] && assert_define "config_components.h" "CONFIG_LIBX264_ENCODER" "1"
  assert_define "config_components.h" "CONFIG_MATROSKA_MUXER" "1"
  assert_define "config_components.h" "CONFIG_MP4_MUXER" "1"
  assert_define "config_components.h" "CONFIG_AAC_ENCODER" "1"
  make -j"$JOBS" install
  popd >/dev/null; ok "ffmpeg $FFMPEG_VERSION windows video ($OUT_ARCH) ✓"
fi

# ── mpv 0.42.0 ───────────────────────────────────────────────────────────────
MPV_ARCHIVE=$(fetch mpv "https://github.com/mpv-player/mpv/archive/refs/tags/v${MPV_VERSION}.tar.gz")
rm -rf "$SRC/mpv-$MPV_VERSION"; tar -xf "$MPV_ARCHIVE" -C "$SRC"
pushd "$SRC/mpv-$MPV_VERSION" >/dev/null
printf '%s+golive-%s-win-%s\n' "$MPV_VERSION" "$LIBMPV_RELEASE" "$VIDEO_VARIANT" > MPV_VERSION
python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/windows/patch_windows_deps.py" meson.build
python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/shared/patch_optional_deps.py" meson.build
python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/shared/patch_strip_env.py" .

EXTRA_EXCLUDE_LIBS=""
[[ "$CROSS_TOOLCHAIN_KIND" == "gnu" ]] && EXTRA_EXCLUDE_LIBS="-Wl,--exclude-libs=ALL"
DEF_FILE="$LIBMPV_SCRIPTS_ROOT/patches/video/mpv_windows_video.def"
EXPORT_HYGIENE="-Wl,--exclude-all-symbols $EXTRA_EXCLUDE_LIBS -Wl,--gc-sections $DEF_FILE"
_x264_lib=""
[[ "$VIDEO_ENABLE_X264" == "1" ]] && _x264_lib="-lx264 "
WIN_USR_LIBS="-Wl,--start-group -lass -lfontconfig -lharfbuzz -lfribidi -lfreetype -lpng16 -lexpat -liconv -llua -ldav1d ${_x264_lib}-lplacebo -lshaderc_combined -lspirv-cross-c -lspirv-cross-hlsl -lspirv-cross-glsl -lspirv-cross-core -lxml2 -lz -lbz2 -llzma -lssl -lcrypto -Wl,--end-group"
WIN_SYS_LIBS="-lwinpthread -lws2_32 -lcrypt32 -lavrt -ldwmapi -luxtheme -lgdi32 -limm32 -lntdll -lole32 -luser32 -lwinmm -lshlwapi -lshell32 -lsetupapi -lcfgmgr32 -lversion -lshcore -lpathcch -luuid -ld3d11 -ldxgi -lopengl32"
C_LINK_ARGS="-static -L$DIST/lib -L${WIN_SYSROOT_LIB} $STATIC_RUNTIME_LDFLAGS $EXPORT_HYGIENE $WIN_USR_LIBS -lstdc++ $WIN_SYS_LIBS"
CPP_LINK_ARGS="-static -L$DIST/lib -L${WIN_SYSROOT_LIB} $STATIC_RUNTIME_LDFLAGS_CXX $EXPORT_HYGIENE $WIN_USR_LIBS $WIN_SYS_LIBS"
NO_PARTIAL_INLINING=""
[[ "$CROSS_TOOLCHAIN_KIND" == "gnu" ]] && NO_PARTIAL_INLINING="-fno-partial-inlining"
GPL_FLAG="false"; [[ "$VIDEO_ENABLE_X264" == "1" ]] && GPL_FLAG="true"

rm -rf build
meson setup build --cross-file "$CROSS_MESON_FILE" --prefix="$DIST" --libdir=lib \
  --buildtype=release --default-library=shared \
  -Db_lto=false -Doptimization=s -Dauto_features=disabled \
  -Dgpl="$GPL_FLAG" -Dlibmpv=true -Dcplayer=false -Dbuild-date=false -Dtests=false \
  -Diconv=disabled -Dzlib=enabled -Dlua=enabled \
  -Dgl=enabled -Dgl-win32=enabled -Dgl-dxinterop=enabled -Dgl-dxinterop-d3d9=enabled \
  -Dd3d11=enabled -Dshaderc=enabled -Dspirv-cross=enabled -Dd3d-hwaccel=enabled -Dd3d9-hwaccel=enabled \
  -Dwasapi=enabled -Dwin32-threads=enabled \
  -Dc_args="-O2 -I$DIST/include $WIN_FLAGS -ffunction-sections -fdata-sections $NO_PARTIAL_INLINING" \
  -Dcpp_args="-O2 -I$DIST/include $WIN_FLAGS -ffunction-sections -fdata-sections $NO_PARTIAL_INLINING" \
  -Dc_link_args="$C_LINK_ARGS" -Dcpp_link_args="$CPP_LINK_ARGS"
assert_define "build/config.h" "HAVE_D3D11" "1"
assert_define "build/config.h" "HAVE_D3D_HWACCEL" "1"
assert_define "build/config.h" "HAVE_GL" "1"
assert_define "build/config.h" "HAVE_LUA" "1"
assert_define "build/config.h" "HAVE_LIBASS" "1"
assert_define "build/config.h" "HAVE_LIBPLACEBO" "1"
ninja -C build -j"$JOBS" install
popd >/dev/null; ok "mpv $MPV_VERSION windows video ($OUT_ARCH) ✓"

# ── Package media_kit_libs_windows_video layout ──────────────────────────────
PKG_STAGE="$BUILD_DIR/pkg-stage"
rm -rf "$PKG_STAGE"; mkdir -p "$PKG_STAGE/include/mpv"
cp -f "$DIST/bin/libmpv-2.dll" "$PKG_STAGE/libmpv-2.dll"
"$STRIP" --strip-all "$PKG_STAGE/libmpv-2.dll"
"$DLLTOOL" -D libmpv-2.dll -d "$DEF_FILE" -l "$PKG_STAGE/libmpv.dll.a"
cp -f "$DIST/include/mpv/"*.h "$PKG_STAGE/include/mpv/"

cp -f "$PKG_STAGE/libmpv-2.dll" "$RELEASE_DIR/libmpv_${VIDEO_VARIANT}_windows-${OUT_ARCH}.dll"
ARCHIVE_NAME="mpv-dev-${ARCH}-golive-${LIBMPV_RELEASE}.zip"
pushd "$PKG_STAGE" >/dev/null
zip -qr "$RELEASE_DIR/$ARCHIVE_NAME" libmpv-2.dll libmpv.dll.a include/mpv
popd >/dev/null
if [[ "$ARCH" == "x86_64" ]] && command -v 7z >/dev/null 2>&1; then
  A7Z="mpv-dev-${ARCH}-golive-${LIBMPV_RELEASE}.7z"
  pushd "$PKG_STAGE" >/dev/null
  7z a -t7z -mx=7 "$RELEASE_DIR/$A7Z" libmpv-2.dll libmpv.dll.a include/mpv >/dev/null
  popd >/dev/null
  ARCHIVE_NAME="$A7Z"
fi

COMMIT="${SOURCE_COMMIT:-$(git -c safe.directory='*' -C "$LIBMPV_SCRIPTS_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)}"
LIC_ARGS=(
  --root "$LIBMPV_SCRIPTS_ROOT"
  --src "$SRC"
  --out-dir "$BUILD_DIR/licenses-stage"
  --zip "$RELEASE_DIR/licenses-${VIDEO_VARIANT}-windows-${OUT_ARCH}.zip"
  --target "windows-${OUT_ARCH}"
  --variant "$VIDEO_VARIANT"
  --commit "$COMMIT"
  --license "$VIDEO_LICENSE"
  --lua-version "$LUA_VERSION"
  --component "mpv|${MPV_VERSION}|$([[ "$VIDEO_ENABLE_X264" == "1" ]] && echo GPL-2.0-or-later || echo LGPL-2.1-or-later)|mpv-${MPV_VERSION}|$([[ "$VIDEO_ENABLE_X264" == "1" ]] && echo LICENSE.GPL,Copyright || echo LICENSE.LGPL,Copyright)"
  --component "ffmpeg|${FFMPEG_VERSION}|${VIDEO_LICENSE}|ffmpeg-${FFMPEG_VERSION}|$([[ "$VIDEO_ENABLE_X264" == "1" ]] && echo COPYING.GPLv3,LICENSE.md || echo COPYING.LGPLv3,COPYING.GPLv3,LICENSE.md)"
  --component "dav1d|${DAV1D_COMMIT}|BSD-2-Clause|dav1d|COPYING"
  --component "lua|${LUA_VERSION}|MIT|lua-${LUA_VERSION}"
  --component "libplacebo|${LIBPLACEBO_VERSION}|LGPL-2.1-or-later|libplacebo-git|LICENSE"
  --component "spirv-cross|vulkan-sdk-1.4.309.0|Apache-2.0|spirv-cross|LICENSE"
  --component "shaderc|v2025.1|Apache-2.0|shaderc|LICENSE,third_party/glslang/LICENSE.txt,third_party/spirv-tools/LICENSE"
  --component "openssl|${OPENSSL_VERSION}|Apache-2.0|openssl-*"
  --component "libxml2|${LIBXML2_VERSION}|MIT|libxml2-*"
  --component "zlib|${ZLIB_VERSION}|Zlib|zlib-*"
  --component "bzip2|${BZIP2_VERSION}|bzip2-1.0.6|bzip2-*"
  --component "xz|${XZ_VERSION}|0BSD|xz-*"
  --component "libiconv|${LIBICONV_VERSION}|LGPL-2.1-or-later|libiconv-*"
  --component "expat|${EXPAT_VERSION}|MIT|expat-*"
  --component "libpng|${LIBPNG_VERSION}|libpng-2.0|libpng-*"
  --component "freetype|${FREETYPE_VERSION}|FTL OR GPL-2.0-or-later|freetype-*|LICENSE.TXT,docs/FTL.TXT,docs/GPLv2.TXT"
  --component "fribidi|${FRIBIDI_VERSION}|LGPL-2.1-or-later|fribidi-*"
  --component "harfbuzz|${HARFBUZZ_VERSION}|MIT-Modern-Variant|harfbuzz-*"
  --component "fontconfig|${FONTCONFIG_VERSION}|HPND-sell-variant|fontconfig-*"
  --component "libass|${LIBASS_VERSION}|ISC|libass-*"
)
if [[ "$VIDEO_ENABLE_X264" == "1" ]]; then
  LIC_ARGS+=(--component "x264|${X264_COMMIT}|GPL-2.0-or-later|x264|COPYING")
else
  LIC_ARGS+=(--no-x264-check)
fi
python3 "$LIBMPV_SCRIPTS_ROOT/scripts/video/write_video_licenses.py" "${LIC_ARGS[@]}"

python3 - "$RELEASE_DIR/build_${VIDEO_VARIANT}_windows-${OUT_ARCH}.json" "$VIDEO_VARIANT" "$LIBMPV_RELEASE" \
  "$OUT_ARCH" "$COMMIT" "$VIDEO_LICENSE" "$MPV_VERSION" "$FFMPEG_VERSION" "$LUA_VERSION" \
  "$VIDEO_ENABLE_X264" "$RELEASE_DIR/$ARCHIVE_NAME" "$RELEASE_DIR/libmpv_${VIDEO_VARIANT}_windows-${OUT_ARCH}.dll" \
  "$RELEASE_DIR/licenses-${VIDEO_VARIANT}-windows-${OUT_ARCH}.zip" <<'PY'
import hashlib, json, pathlib, sys
out, variant, rel, arch, commit, lic, mpv, ff, lua, x264, arc, dll, lic_zip = sys.argv[1:]
def info(p):
    fp = pathlib.Path(p)
    return {"name": fp.name, "size": fp.stat().st_size, "sha256": hashlib.sha256(fp.read_bytes()).hexdigest()}
rec = {
    "schema_version": 1,
    "profile": "video",
    "variant": variant,
    "release": rel,
    "target": f"windows-{arch}",
    "source_commit": commit,
    "license": lic,
    "versions": {"mpv": mpv, "ffmpeg": ff, "lua": lua},
    "flags": {"x264": x264 == "1", "d3d11": True, "d3d11va": True, "dxva2": True, "gl": True, "gpl": x264 == "1"},
    "artifacts": {"archive": info(arc), "dll": info(dll), "licenses": info(lic_zip)},
}
pathlib.Path(out).write_text(json.dumps(rec, indent=2) + "\n")
print(f"Wrote build record: {out}")
PY

ok "WINDOWS VIDEO build complete: $RELEASE_DIR/$ARCHIVE_NAME"
