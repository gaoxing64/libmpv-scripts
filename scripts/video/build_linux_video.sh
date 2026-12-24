#!/usr/bin/env bash
# Isolated Linux VIDEO profile builder for libmpv-scripts (P5 Batch C).
# Invoked via: LIBMPV_PROFILE=video ./scripts/build_libmpv_linux.sh --arch=x86_64|aarch64
# Runs inside docker/Dockerfile stage `linux` (Ubuntu 20.04, glibc 2.31, gcc-10)
# with X11/GL/EGL/VAAPI dev packages installed.
#
# Packages media_kit_video/linux/CMakeLists.txt layout:
#   libmpv_<arch>.zip         -> libmpv.so.2
#   libmpv_<arch>_header.zip  -> mpv/*.h

set -euo pipefail

VIDEO_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$(cd "$VIDEO_SCRIPT_DIR/.." && pwd)"

source "$SCRIPT_DIR/shared/_helpers.sh"
source "$SCRIPT_DIR/shared/_versions.sh"
export MPV_SONAME="${MPV_SONAME:-libmpv.so.2}"
source "$SCRIPT_DIR/shared/_elf.sh"
source "$SCRIPT_DIR/shared/_cross.sh"
source "$SCRIPT_DIR/build_openssl.sh"

VIDEO_ENABLE_X264="${VIDEO_ENABLE_X264:-1}"
VIDEO_VARIANT="${VIDEO_VARIANT:-$([[ "$VIDEO_ENABLE_X264" == "1" ]] && echo "video" || echo "video-nox264")}"
LUA_VERSION="${LUA_VERSION:-5.2.4}"
DAV1D_COMMIT="${DAV1D_COMMIT:-676a864a11af2c0522e1f992e770589543894686}"
X264_COMMIT="${X264_COMMIT:-023112c6f2f575c72e9f26274d183b70996fb542}"
LIBUNIBREAK_VERSION="8.0.1"
LIBXPRESENT_VERSION="1.0.2"
LIBXPRESENT_SHA256="4e5b21b4812206a4b223013606ae31170502c1043038777a1ef8f70c09d37602"
if [[ "$VIDEO_ENABLE_X264" == "1" ]]; then
  VIDEO_LICENSE="GPL-3.0-or-later"
else
  VIDEO_LICENSE="LGPL-3.0-or-later"
fi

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
[[ "$(uname -m)" == "$ARCH" ]] || die "--arch=$ARCH needs a native $ARCH host (got $(uname -m))"

JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
BUILD_DIR="${BUILD_DIR:-$LIBMPV_SCRIPTS_ROOT/builds/work/Linux-${VIDEO_VARIANT}/$ARCH}"
RELEASE_DIR="${RELEASE_DIR:-$LIBMPV_SCRIPTS_ROOT/builds/release-${VIDEO_VARIANT}-linux}"
PREFIX="$BUILD_DIR/prefix"
SRC="$BUILD_DIR/src"
mkdir -p "$BUILD_DIR" "$SRC" "$BUILD_DIR/build" "$PREFIX/include" "$PREFIX/lib/pkgconfig" "$RELEASE_DIR"

export CROSS_BUILD_DIR="$BUILD_DIR"
export CROSS_PREFIX_DIR="$PREFIX"
cross_setup linux "$ARCH"

export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig:$PREFIX/lib/${CROSS_TRIPLE}/pkgconfig:$PREFIX/lib64/pkgconfig:$PREFIX/share/pkgconfig:/usr/lib/${CROSS_TRIPLE}/pkgconfig:/usr/share/pkgconfig:/usr/${CROSS_TRIPLE}/lib/pkgconfig"
export PKG_CONFIG_PATH="$PKG_CONFIG_LIBDIR"
export CFLAGS="-O2 -fPIC -I$PREFIX/include -ffunction-sections -fdata-sections"
export CXXFLAGS="-O2 -fPIC -I$PREFIX/include -ffunction-sections -fdata-sections"
export CPPFLAGS="-I$PREFIX/include"
export LDFLAGS="-L$PREFIX/lib -L$PREFIX/lib/${CROSS_TRIPLE} -L$PREFIX/lib64 -L/usr/lib/${CROSS_TRIPLE}"

start_build_log "linux-${VIDEO_VARIANT}-${ARCH}" "build_linux_${VIDEO_VARIANT}_*.log" \
  "Profile: video (variant=$VIDEO_VARIANT, x264=$VIDEO_ENABLE_X264, license=$VIDEO_LICENSE)" \
  "FFmpeg:  $FFMPEG_VERSION   mpv: $MPV_VERSION   Lua: $LUA_VERSION   target: linux/$ARCH"

cross_build_zlib
CFLAGS="-O2 -fPIC -D_FILE_OFFSET_BITS=64" cross_build_bzip2
cross_build_xz
cross_build_expat

# ── Font stack (libass + fontconfig + harfbuzz + freetype + fribidi + png + unibreak) ─
if [[ ! -f "$PREFIX/lib/libpng.a" ]]; then
  s="$SRC/libpng-$LIBPNG_VERSION.tar.xz"
  download "https://downloads.sourceforge.net/libpng/libpng-${LIBPNG_VERSION}.tar.xz" "$s"
  d="$(extract "$s" "$SRC")"
  pushd "$d" >/dev/null
  ./configure $CROSS_AUTOTOOLS_HOST --prefix="$PREFIX" --enable-static --disable-shared
  make -j"$JOBS" install; popd >/dev/null; ok "libpng ✓"
fi

if [[ ! -f "$PREFIX/lib/libfreetype.a" ]]; then
  s="$SRC/freetype-$FREETYPE_VERSION.tar.xz"
  download "https://downloads.sourceforge.net/freetype/freetype-${FREETYPE_VERSION}.tar.xz" "$s"
  d="$(extract "$s" "$SRC")"
  b="$BUILD_DIR/build/ft-r1"; rm -rf "$b"; mkdir -p "$b"
  cmake -S "$d" -B "$b" -G Ninja -DCMAKE_TOOLCHAIN_FILE="$CROSS_CMAKE_FILE" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
    -DFT_DISABLE_HARFBUZZ=ON -DFT_REQUIRE_ZLIB=ON -DFT_REQUIRE_PNG=ON -DFT_DISABLE_BROTLI=ON -DFT_DISABLE_BZIP2=ON \
    -DZLIB_INCLUDE_DIR="$PREFIX/include" -DZLIB_LIBRARY="$PREFIX/lib/libz.a" \
    -DPNG_PNG_INCLUDE_DIR="$PREFIX/include" -DPNG_LIBRARY="$PREFIX/lib/libpng.a"
  ninja -C "$b" -j"$JOBS" install; ok "freetype r1 ✓"
fi

if [[ ! -f "$PREFIX/lib/libfribidi.a" ]]; then
  s="$SRC/fribidi-$FRIBIDI_VERSION.tar.xz"
  download "https://github.com/fribidi/fribidi/releases/download/v${FRIBIDI_VERSION}/fribidi-${FRIBIDI_VERSION}.tar.xz" "$s"
  d="$(extract "$s" "$SRC")"
  b="$BUILD_DIR/build/fribidi"; rm -rf "$b"; mkdir -p "$b"
  meson setup "$b" "$d" --cross-file "$CROSS_MESON_FILE" --prefix="$PREFIX" --libdir=lib \
    --buildtype=release --default-library=static -Ddocs=false -Dtests=false
  ninja -C "$b" -j"$JOBS" install; ok "fribidi ✓"
fi

if [[ ! -f "$PREFIX/lib/libharfbuzz.a" ]]; then
  s="$SRC/harfbuzz-$HARFBUZZ_VERSION.tar.gz"
  download "https://github.com/harfbuzz/harfbuzz/archive/refs/tags/${HARFBUZZ_VERSION}.tar.gz" "$s"
  d="$(extract "$s" "$SRC")"
  b="$BUILD_DIR/build/harfbuzz"; rm -rf "$b"; mkdir -p "$b"
  meson setup "$b" "$d" --cross-file "$CROSS_MESON_FILE" --prefix="$PREFIX" --libdir=lib \
    --buildtype=release --default-library=static -Dfreetype=enabled -Dglib=disabled -Dgobject=disabled \
    -Dicu=disabled -Dtests=disabled -Ddocs=disabled
  ninja -C "$b" -j"$JOBS" install; ok "harfbuzz ✓"
fi

if [[ ! -f "$PREFIX/.ft_r2" ]]; then
  d="$SRC/freetype-$FREETYPE_VERSION"
  b="$BUILD_DIR/build/ft-r2"; rm -rf "$b"; mkdir -p "$b"
  cmake -S "$d" -B "$b" -G Ninja -DCMAKE_TOOLCHAIN_FILE="$CROSS_CMAKE_FILE" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
    -DFT_DISABLE_HARFBUZZ=OFF -DFT_REQUIRE_HARFBUZZ=ON -DFT_REQUIRE_ZLIB=ON -DFT_REQUIRE_PNG=ON \
    -DFT_DISABLE_BROTLI=ON -DFT_DISABLE_BZIP2=ON \
    -DZLIB_INCLUDE_DIR="$PREFIX/include" -DZLIB_LIBRARY="$PREFIX/lib/libz.a" \
    -DPNG_PNG_INCLUDE_DIR="$PREFIX/include" -DPNG_LIBRARY="$PREFIX/lib/libpng.a" \
    -DHarfBuzz_DIR="$PREFIX/lib/cmake/harfbuzz"
  ninja -C "$b" -j"$JOBS" install; touch "$PREFIX/.ft_r2"; ok "freetype r2 ✓"
fi

if [[ ! -f "$PREFIX/lib/libfontconfig.a" ]]; then
  s="$SRC/fontconfig-$FONTCONFIG_VERSION.tar.xz"
  download "https://gitlab.freedesktop.org/api/v4/projects/890/packages/generic/fontconfig/${FONTCONFIG_VERSION}/fontconfig-${FONTCONFIG_VERSION}.tar.xz" "$s"
  d="$(extract "$s" "$SRC")"
  b="$BUILD_DIR/build/fontconfig"; rm -rf "$b"; mkdir -p "$b"
  meson setup "$b" "$d" --cross-file "$CROSS_MESON_FILE" --prefix="$PREFIX" --libdir=lib \
    --buildtype=release --default-library=static -Dtests=disabled -Dtools=disabled -Ddoc=disabled -Dcache-build=disabled
  ninja -C "$b" -j"$JOBS" install; ok "fontconfig ✓"
fi

if [[ ! -f "$PREFIX/lib/libunibreak.a" ]]; then
  s="$SRC/libunibreak-$LIBUNIBREAK_VERSION.tar.gz"
  download "https://github.com/adah1972/libunibreak/releases/download/libunibreak_$(echo "$LIBUNIBREAK_VERSION" | tr . _)/libunibreak-${LIBUNIBREAK_VERSION}.tar.gz" "$s"
  d="$(extract "$s" "$SRC")"
  pushd "$d" >/dev/null
  ./configure $CROSS_AUTOTOOLS_HOST --prefix="$PREFIX" --enable-static --disable-shared
  make -j"$JOBS" install; popd >/dev/null; ok "libunibreak ✓"
fi

if [[ ! -f "$PREFIX/lib/libass.a" ]]; then
  s="$SRC/libass-$LIBASS_VERSION.tar.gz"
  download "https://github.com/libass/libass/releases/download/${LIBASS_VERSION}/libass-${LIBASS_VERSION}.tar.gz" "$s"
  d="$(extract "$s" "$SRC")"
  pushd "$d" >/dev/null
  ./configure $CROSS_AUTOTOOLS_HOST --prefix="$PREFIX" --enable-static --disable-shared \
    --disable-require-system-font-provider --with-pic --enable-asm --enable-unibreak
  make -j"$JOBS" install; popd >/dev/null; ok "libass ✓"
fi

# ── Lua 5.2.4, dav1d, optional x264, OpenSSL, libxml2, libplacebo ───────────
if [[ ! -f "$PREFIX/lib/liblua.a" ]]; then
  LUA_SRC="$SRC/lua-$LUA_VERSION.tar.gz"
  LUA_SHA="b9e2e4aad6789b3b63a056d442f7b39f0ecfca3ae0f1fc0ae4e9614401b69f4b"
  curl -fsSL --retry 3 -o "$LUA_SRC" "https://www.lua.org/ftp/lua-${LUA_VERSION}.tar.gz"
  [[ "$(sha256_of "$LUA_SRC")" == "$LUA_SHA" ]] || die "lua SHA-256 mismatch"
  rm -rf "$SRC/lua-$LUA_VERSION"; tar -xf "$LUA_SRC" -C "$SRC"
  pushd "$SRC/lua-$LUA_VERSION" >/dev/null
  make -C src CC="$CC" AR="$AR rcu" RANLIB="$RANLIB" MYCFLAGS="-O2 -fPIC" PLAT=linux liblua.a -j"$JOBS"
  install -m 644 src/liblua.a "$PREFIX/lib/"
  install -m 644 src/lua.h src/luaconf.h src/lualib.h src/lauxlib.h src/lua.hpp "$PREFIX/include/"
  cat > "$PREFIX/lib/pkgconfig/lua.pc" <<EOF
prefix=$PREFIX
libdir=\${prefix}/lib
includedir=\${prefix}/include
Name: Lua
Description: An Extensible Extension Language
Version: $LUA_VERSION
Libs: -L\${libdir} -llua -lm
Cflags: -I\${includedir}
EOF
  popd >/dev/null; ok "lua $LUA_VERSION ✓"
fi

if [[ ! -f "$PREFIX/lib/libdav1d.a" ]]; then
  DDIR="$SRC/dav1d"; rm -rf "$DDIR"
  git clone https://code.videolan.org/videolan/dav1d.git "$DDIR"
  git -C "$DDIR" checkout -q "$DAV1D_COMMIT"
  DB="$BUILD_DIR/build/dav1d"; rm -rf "$DB"; mkdir -p "$DB"
  meson setup "$DB" "$DDIR" --cross-file "$CROSS_MESON_FILE" --prefix="$PREFIX" --libdir=lib \
    --buildtype=release --default-library=static -Denable_tests=false -Denable_tools=false
  ninja -C "$DB" -j"$JOBS" install; ok "dav1d ✓"
fi

if [[ "$VIDEO_ENABLE_X264" == "1" && ! -f "$PREFIX/lib/libx264.a" ]]; then
  XDIR="$SRC/x264"; rm -rf "$XDIR"
  git clone https://code.videolan.org/videolan/x264.git "$XDIR"
  git -C "$XDIR" checkout -q "$X264_COMMIT"
  XB="$BUILD_DIR/build/x264"; rm -rf "$XB"; mkdir -p "$XB"
  pushd "$XB" >/dev/null
  "$XDIR/configure" --prefix="$PREFIX" --enable-static --disable-shared --disable-cli --enable-pic --disable-asm
  make -j"$JOBS" install; popd >/dev/null; ok "x264 ✓"
fi

OPENSSL_TARGET="linux-x86_64"
[[ "$ARCH" == "aarch64" ]] && OPENSSL_TARGET="linux-aarch64"
build_openssl "$PREFIX" "$BUILD_DIR" "$OPENSSL_TARGET"
cross_build_libxml2

if [[ ! -f "$PREFIX/lib/libplacebo.a" ]]; then
  LP_DIR="$SRC/libplacebo-git"
  download_git "https://code.videolan.org/videolan/libplacebo.git" "$LP_DIR" "v$LIBPLACEBO_VERSION"
  git -C "$LP_DIR" submodule update --init --recursive
  b="$BUILD_DIR/build/libplacebo"; rm -rf "$b"; mkdir -p "$b"
  meson setup "$b" "$LP_DIR" --cross-file "$CROSS_MESON_FILE" --prefix="$PREFIX" --libdir=lib \
    --buildtype=release --default-library=static \
    -Dvulkan=disabled -Dshaderc=disabled -Dglslang=disabled -Dd3d11=disabled -Dopengl=enabled \
    -Ddemos=false -Dtests=false
  ninja -C "$b" -j"$JOBS" install; ok "libplacebo ✓"
fi

# ── Modern nasm (>= 2.15) on x86_64 Ubuntu 20.04 for FFmpeg 9.0.3 vp8dsp.asm ─
if [[ "$ARCH" == "x86_64" && ! -x "$PREFIX/bin/nasm" ]]; then
  NASM_VER="2.16.03"
  NASM_SRC="$SRC/nasm-${NASM_VER}.tar.xz"
  curl -fsSL --retry 3 -o "$NASM_SRC" "https://www.nasm.us/pub/nasm/releasebuilds/${NASM_VER}/nasm-${NASM_VER}.tar.xz"
  rm -rf "$SRC/nasm-${NASM_VER}"; tar -xf "$NASM_SRC" -C "$SRC"
  pushd "$SRC/nasm-${NASM_VER}" >/dev/null
  ./configure --prefix="$PREFIX"
  make -j"$JOBS" install
  popd >/dev/null
  export PATH="$PREFIX/bin:$PATH"
  ok "nasm $NASM_VER ✓ ($("$PREFIX/bin/nasm" -v))"
fi

# ── FFmpeg 9.0.3 ─────────────────────────────────────────────────────────────
if [[ ! -f "$PREFIX/lib/libavcodec.a" ]]; then
  FF="$SRC/ffmpeg-$FFMPEG_VERSION.tar.gz"
  download "https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.gz" "$FF"
  rm -rf "$SRC/ffmpeg-$FFMPEG_VERSION"; FFDIR="$(extract "$FF" "$SRC")"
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
    --prefix="$PREFIX" \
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
    --enable-vaapi --enable-hwaccels --disable-vdpau --disable-vulkan --disable-sdl2 \
    --enable-optimizations --enable-runtime-cpudetect --pkg-config-flags=--static \
    "${EXTRA_FF[@]}" \
    --extra-cflags="-O2 -fPIC -I$PREFIX/include" \
    --extra-ldflags="-L$PREFIX/lib" \
    --extra-libs="-lm -lpthread -ldl"
  assert_define "config.h" "CONFIG_LIBDAV1D" "1"
  assert_define "config.h" "CONFIG_SWSCALE" "1"
  [[ "$VIDEO_ENABLE_X264" == "1" ]] && assert_define "config_components.h" "CONFIG_LIBX264_ENCODER" "1"
  assert_define "config_components.h" "CONFIG_MATROSKA_MUXER" "1"
  assert_define "config_components.h" "CONFIG_MP4_MUXER" "1"
  assert_define "config_components.h" "CONFIG_AAC_ENCODER" "1"
  make -j"$JOBS" install
  popd >/dev/null; ok "ffmpeg $FFMPEG_VERSION linux video ($ARCH) ✓"
fi

# ── Static libXpresent (avoids DT_NEEDED libXpresent.so.1 missing on Ubuntu/Flatpak) ─
if [[ "$VIDEO_ENABLE_X264" == "1" && ! -f "$PREFIX/lib/libXpresent.a" ]]; then
  XP_SRC="$SRC/libXpresent-${LIBXPRESENT_VERSION}.tar.xz"
  curl -fsSL --retry 3 -o "$XP_SRC" "https://xorg.freedesktop.org/archive/individual/lib/libXpresent-${LIBXPRESENT_VERSION}.tar.xz"
  [[ "$(sha256_of "$XP_SRC")" == "$LIBXPRESENT_SHA256" ]] || die "libXpresent SHA-256 mismatch"
  rm -rf "$SRC/libXpresent-${LIBXPRESENT_VERSION}"
  XP_DIR="$(extract "$XP_SRC" "$SRC")"
  pushd "$XP_DIR" >/dev/null
  ./configure $CROSS_AUTOTOOLS_HOST --prefix="$PREFIX" --enable-static --disable-shared --with-pic
  make -j"$JOBS" install
  popd >/dev/null
  [[ -f "$PREFIX/lib/libXpresent.a" && ! -e "$PREFIX/lib/libXpresent.so" ]] || die "Expected static-only libXpresent.a"
  ok "libXpresent $LIBXPRESENT_VERSION (static) ✓"
fi

# ── mpv 0.42.0 ───────────────────────────────────────────────────────────────
MPV_SRC="$SRC/mpv-$MPV_VERSION"
download "https://github.com/mpv-player/mpv/archive/refs/tags/v${MPV_VERSION}.tar.gz" "$MPV_SRC.tar.gz"
rm -rf "$MPV_SRC"; MDIR="$(extract "$MPV_SRC.tar.gz" "$SRC")"
printf '%s+golive-%s-linux-%s\n' "$MPV_VERSION" "$LIBMPV_RELEASE" "$VIDEO_VARIANT" > "$MDIR/MPV_VERSION"
python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/shared/patch_optional_deps.py" "$MDIR/meson.build"
python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/shared/patch_strip_env.py" "$MDIR"

GPL_FLAG="false"; VIDEO_OUT_OPTS=(-Dgl=disabled -Degl=disabled -Dx11=disabled -Degl-x11=disabled -Dvaapi=disabled -Dvaapi-x11=disabled)
if [[ "$VIDEO_ENABLE_X264" == "1" ]]; then
  GPL_FLAG="true"
  VIDEO_OUT_OPTS=(-Dgl=enabled -Degl=enabled -Dx11=enabled -Degl-x11=enabled -Dvaapi=enabled -Dvaapi-x11=enabled)
fi
LD_ARGS="-Wl,--gc-sections,--exclude-libs=ALL,--no-undefined,-Bsymbolic,-soname,libmpv.so.2,--version-script=$LIBMPV_SCRIPTS_ROOT/patches/video/mpv_linux_video.ver"
EXTRA_LIBS="-lssl -lcrypto -lxml2 -lbz2 -llzma"
BDIR="$BUILD_DIR/build/mpv"; rm -rf "$BDIR"; mkdir -p "$BDIR"
meson setup "$BDIR" "$MDIR" --cross-file "$CROSS_MESON_FILE" --prefix="$PREFIX" --libdir=lib \
  --buildtype=release --default-library=shared \
  -Db_lto=false -Doptimization=s -Dauto_features=disabled \
  -Dgpl="$GPL_FLAG" -Dlibmpv=true -Dcplayer=false -Dbuild-date=false -Dtests=false \
  -Diconv=disabled -Dzlib=enabled -Dlua=enabled \
  "${VIDEO_OUT_OPTS[@]}" \
  -Dalsa=enabled -Dpulse=enabled \
  -Dc_args="-O2 -fPIC -I$PREFIX/include" \
  -Dc_link_args="$LD_ARGS $EXTRA_LIBS" \
  -Dcpp_link_args="$LD_ARGS $EXTRA_LIBS"
if [[ "$VIDEO_ENABLE_X264" == "1" ]]; then
  assert_define "$BDIR/config.h" "HAVE_GL" "1"
  assert_define "$BDIR/config.h" "HAVE_EGL" "1"
  assert_define "$BDIR/config.h" "HAVE_X11" "1"
fi
assert_define "$BDIR/config.h" "HAVE_LUA" "1"
assert_define "$BDIR/config.h" "HAVE_LIBASS" "1"
assert_define "$BDIR/config.h" "HAVE_LIBPLACEBO" "1"
ninja -C "$BDIR" -j"$JOBS" install
ok "mpv $MPV_VERSION linux video ($ARCH) ✓"

# ── Package media_kit_video/linux/CMakeLists.txt layout ──────────────────────
STAGE="$BUILD_DIR/pkg-stage"
rm -rf "$STAGE"; mkdir -p "$STAGE/lib" "$STAGE/hdr/mpv"
SO_FOUND="$(find "$PREFIX" -name 'libmpv.so.*' -type f | sort -V | tail -1)"
[[ -s "$SO_FOUND" ]] || die "libmpv.so.* not found under $PREFIX"
cp -f "$SO_FOUND" "$STAGE/lib/libmpv.so.2"
"$STRIP" --strip-unneeded "$STAGE/lib/libmpv.so.2"
assert_soname "$STAGE/lib/libmpv.so.2"
assert_no_relr "$STAGE/lib/libmpv.so.2"
assert_glibc_floor "$STAGE/lib/libmpv.so.2" "$LINUX_GLIBC_FLOOR"
readelf -d "$STAGE/lib/libmpv.so.2" | grep -E 'NEEDED|SONAME' || true
if readelf -d "$STAGE/lib/libmpv.so.2" | grep -q 'libXpresent'; then
  die "Audit failed: libmpv.so.2 must not dynamically depend on libXpresent"
fi
cp -f "$PREFIX/include/mpv/"*.h "$STAGE/hdr/mpv/"

cp -f "$STAGE/lib/libmpv.so.2" "$RELEASE_DIR/libmpv_${VIDEO_VARIANT}_linux-${ARCH}.so"
(cd "$STAGE/lib" && zip -q "$RELEASE_DIR/libmpv_${ARCH}.zip" libmpv.so.2)
(cd "$STAGE/hdr" && zip -qr "$RELEASE_DIR/libmpv_${ARCH}_header.zip" mpv)

COMMIT="${SOURCE_COMMIT:-$(git -c safe.directory='*' -C "$LIBMPV_SCRIPTS_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)}"
LIC_ARGS=(
  --root "$LIBMPV_SCRIPTS_ROOT"
  --src "$SRC"
  --out-dir "$BUILD_DIR/licenses-stage"
  --zip "$RELEASE_DIR/licenses-${VIDEO_VARIANT}-linux-${ARCH}.zip"
  --target "linux-${ARCH}"
  --variant "$VIDEO_VARIANT"
  --commit "$COMMIT"
  --license "$VIDEO_LICENSE"
  --lua-version "$LUA_VERSION"
  --component "mpv|${MPV_VERSION}|$([[ "$VIDEO_ENABLE_X264" == "1" ]] && echo GPL-2.0-or-later || echo LGPL-2.1-or-later)|mpv-${MPV_VERSION}|$([[ "$VIDEO_ENABLE_X264" == "1" ]] && echo LICENSE.GPL,Copyright || echo LICENSE.LGPL,Copyright)"
  --component "ffmpeg|${FFMPEG_VERSION}|${VIDEO_LICENSE}|ffmpeg-${FFMPEG_VERSION}|$([[ "$VIDEO_ENABLE_X264" == "1" ]] && echo COPYING.GPLv3,LICENSE.md || echo COPYING.LGPLv3,COPYING.GPLv3,LICENSE.md)"
  --component "dav1d|${DAV1D_COMMIT}|BSD-2-Clause|dav1d|COPYING"
  --component "lua|${LUA_VERSION}|MIT|lua-${LUA_VERSION}"
  --component "libplacebo|${LIBPLACEBO_VERSION}|LGPL-2.1-or-later|libplacebo-git|LICENSE"
  --component "openssl|${OPENSSL_VERSION}|Apache-2.0|openssl-*"
  --component "libxml2|${LIBXML2_VERSION}|MIT|libxml2-*"
  --component "zlib|${ZLIB_VERSION}|Zlib|zlib-*"
  --component "bzip2|${BZIP2_VERSION}|bzip2-1.0.6|bzip2-*"
  --component "xz|${XZ_VERSION}|0BSD|xz-*"
  --component "expat|${LIBEXPAT_VERSION}|MIT|expat-*"
  --component "libpng|${LIBPNG_VERSION}|libpng-2.0|libpng-*"
  --component "freetype|${FREETYPE_VERSION}|FTL OR GPL-2.0-or-later|freetype-*|LICENSE.TXT,docs/FTL.TXT,docs/GPLv2.TXT"
  --component "fribidi|${FRIBIDI_VERSION}|LGPL-2.1-or-later|fribidi-*"
  --component "harfbuzz|${HARFBUZZ_VERSION}|MIT-Modern-Variant|harfbuzz-*"
  --component "fontconfig|${FONTCONFIG_VERSION}|HPND-sell-variant|fontconfig-*"
  --component "libunibreak|${LIBUNIBREAK_VERSION}|Zlib|libunibreak-*"
  --component "libass|${LIBASS_VERSION}|ISC|libass-*"
)
if [[ "$VIDEO_ENABLE_X264" == "1" ]]; then
  LIC_ARGS+=(
    --component "x264|${X264_COMMIT}|GPL-2.0-or-later|x264|COPYING"
    --component "libxpresent|${LIBXPRESENT_VERSION}|MIT AND HPND-sell-variant|libXpresent-*|COPYING"
  )
else
  LIC_ARGS+=(--no-x264-check)
fi
python3 "$LIBMPV_SCRIPTS_ROOT/scripts/video/write_video_licenses.py" "${LIC_ARGS[@]}"

python3 - "$RELEASE_DIR/build_${VIDEO_VARIANT}_linux-${ARCH}.json" "$VIDEO_VARIANT" "$LIBMPV_RELEASE" \
  "$ARCH" "$COMMIT" "$VIDEO_LICENSE" "$MPV_VERSION" "$FFMPEG_VERSION" "$LUA_VERSION" \
  "$VIDEO_ENABLE_X264" "$RELEASE_DIR/libmpv_${ARCH}.zip" "$RELEASE_DIR/libmpv_${ARCH}_header.zip" \
  "$RELEASE_DIR/libmpv_${VIDEO_VARIANT}_linux-${ARCH}.so" "$RELEASE_DIR/licenses-${VIDEO_VARIANT}-linux-${ARCH}.zip" <<'PY'
import hashlib, json, pathlib, sys
out, variant, rel, arch, commit, lic, mpv, ff, lua, x264, libz, hdrz, so, lic_zip = sys.argv[1:]
def info(p):
    fp = pathlib.Path(p)
    return {"name": fp.name, "size": fp.stat().st_size, "sha256": hashlib.sha256(fp.read_bytes()).hexdigest()}
rec = {
    "schema_version": 1,
    "profile": "video",
    "variant": variant,
    "release": rel,
    "target": f"linux-{arch}",
    "source_commit": commit,
    "license": lic,
    "versions": {"mpv": mpv, "ffmpeg": ff, "lua": lua, "glibc_floor": "2.31"},
    "flags": {"x264": x264 == "1", "gl": True, "egl_x11": True, "x11": True, "vaapi": True, "gpl": x264 == "1"},
    "artifacts": {"lib_zip": info(libz), "header_zip": info(hdrz), "so": info(so), "licenses": info(lic_zip)},
}
pathlib.Path(out).write_text(json.dumps(rec, indent=2) + "\n")
print(f"Wrote build record: {out}")
PY

ok "LINUX VIDEO build complete: $RELEASE_DIR/libmpv_${ARCH}.zip"
