#!/usr/bin/env bash
# Isolated iOS VIDEO profile builder for libmpv-scripts (P5 Batch D).
# Produces a single dynamic libmpv_ios.xcframework.zip (iOS 15.0+,
# iphoneos:arm64 + iphonesimulator:SIM_ARCHS) with full Video + Lua 5.2.4 +
# libass + dav1d + optional libx264 + VideoToolbox + OpenGL ES + muxers + loudnorm.

set -euo pipefail

VIDEO_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$(cd "$VIDEO_SCRIPT_DIR/.." && pwd)"

source "$SCRIPT_DIR/shared/_helpers.sh"
source "$SCRIPT_DIR/shared/_versions.sh"
source "$SCRIPT_DIR/shared/_elf.sh"
source "$SCRIPT_DIR/shared/_record.sh"
source "$SCRIPT_DIR/shared/_cross.sh"
source "$SCRIPT_DIR/shared/_apple.sh"
source "$SCRIPT_DIR/build_openssl.sh"

VIDEO_ENABLE_X264="${VIDEO_ENABLE_X264:-1}"
VIDEO_VARIANT="${VIDEO_VARIANT:-$([[ "$VIDEO_ENABLE_X264" == "1" ]] && echo "video" || echo "video-nox264")}"
LUA_VERSION="${LUA_VERSION:-5.2.4}"
DAV1D_COMMIT="${DAV1D_COMMIT:-676a864a11af2c0522e1f992e770589543894686}"
X264_COMMIT="${X264_COMMIT:-023112c6f2f575c72e9f26274d183b70996fb542}"
ENABLE_LTO_DEPS="${ENABLE_LTO_DEPS:-0}"
VIS_HIDDEN="${VIS_HIDDEN:-1}"
IOS_MIN="${IOS_MIN:-15.0}"
SIM_ARCHS="${SIM_ARCHS:-arm64 x86_64}"
DEVICE_SDK="iphoneos"
SIM_SDK="iphonesimulator"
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
gpl_build() { [[ "$VIDEO_ENABLE_X264" == "1" ]]; }
libass_stripped() { return 1; }

assert_define() {
  local file="$1" key="$2" expected="$3" actual
  actual=$(awk -v k="$key" '$1=="#define" && $2==k {print $3; found=1; exit}
                        END { if (!found) print "0" }' "$file")
  [[ "$actual" == "$expected" ]] || die "Config audit: $(basename "$file"): $key=$actual (expected $expected)"
}

BUILD_DIR="${BUILD_DIR:-$LIBMPV_SCRIPTS_ROOT/builds/work/iOS-${VIDEO_VARIANT}}"
RELEASE_DIR="${RELEASE_DIR:-$LIBMPV_SCRIPTS_ROOT/builds/release-${VIDEO_VARIANT}-ios}"
PREFIX_BASE="$BUILD_DIR/prefix"
OUTPUT_DIR="$BUILD_DIR/xcframework-stage"
mkdir -p "$BUILD_DIR/src" "$BUILD_DIR/build" "$RELEASE_DIR" "$OUTPUT_DIR"

apple_start_log "ios-${VIDEO_VARIANT}"

sdk_path() { xcrun --sdk "$1" --show-sdk-path; }
min_flag_for() { [[ "$1" == "$DEVICE_SDK" ]] && echo "-miphoneos-version-min=$IOS_MIN" || echo "-mios-simulator-version-min=$IOS_MIN"; }
cflags_for() {
  local sdk="$1" arch="$2"
  echo "-arch $arch $(min_flag_for "$sdk") -isysroot $(sdk_path "$sdk") $(lto_deps_cflags) $(vis_deps_cflags)"
}

write_ios_cross() {
  local sdk="$1" arch="$2"
  local file="$BUILD_DIR/meson_cross_${sdk}_${arch}.ini"
  local sysroot; sysroot="$(sdk_path "$sdk")"
  local mf; mf="$(min_flag_for "$sdk")"
  local cpu_family="aarch64"; [[ "$arch" == "x86_64" ]] && cpu_family="x86_64"
  {
    apple_meson_binaries "$(command -v pkg-config)"
    echo
    apple_meson_options "$arch" "$mf" "$sysroot"
    echo
  } > "$file"
  local build_cpu; build_cpu="$(uname -m)"
  local build_family="aarch64"; [[ "$build_cpu" == "x86_64" ]] && build_family="x86_64"
  cat >> "$file" <<EOF
[host_machine]
system = 'ios'
cpu_family = '${cpu_family}'
cpu = '${arch}'
endian = 'little'

[build_machine]
system = 'darwin'
cpu_family = '${build_family}'
cpu = '${build_cpu}'
endian = 'little'
EOF
  echo "$file"
}

write_native_file() {
  local file="$BUILD_DIR/meson_native.ini"
  [[ -f "$file" ]] && { echo "$file"; return; }
  apple_meson_binaries "$(command -v pkg-config)" > "$file"
  echo "$file"
}

build_slice() {
  local sdk="$1" arch="$2"
  local prefix="$PREFIX_BASE/${sdk}_${arch}"
  local sysroot; sysroot="$(sdk_path "$sdk")"
  local cf; cf="$(cflags_for "$sdk" "$arch")"
  local mf; mf="$(min_flag_for "$sdk")"
  local host; host="$(apple_host "$arch")"
  mkdir -p "$prefix/include" "$prefix/lib/pkgconfig"

  cat > "$prefix/lib/pkgconfig/iconv.pc" <<EOF
prefix=/usr
exec_prefix=\${prefix}
libdir=\${exec_prefix}/lib
includedir=\${prefix}/include
Name: iconv
Description: Character encoding conversion library
Version: 1.11
Libs: -liconv
Cflags: -I\${includedir}
EOF

  export PKG_CONFIG_PATH="$prefix/lib/pkgconfig"
  export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
  export CFLAGS="$cf -O2 $(dep_unwind_cflags)"
  export CXXFLAGS="$cf -O2 $(dep_unwind_cflags)"
  export LDFLAGS="$cf"
  export CC="$CC_BIN"
  export CXX="$CXX_BIN"
  export CROSS_BUILD_DIR="$BUILD_DIR"
  export CROSS_PREFIX_DIR="$prefix"
  export CROSS_AUTOTOOLS_HOST="--host=$host"
  # shellcheck disable=SC2034
  CROSS_BUILD_SUFFIX="-${sdk}-${arch}" CROSS_LABEL="$sdk/$arch"

  local xfile; xfile="$(write_ios_cross "$sdk" "$arch")"
  local nfile; nfile="$(write_native_file)"
  local machine=(--cross-file="$xfile" --native-file="$nfile")

  CFLAGS="$cf -Oz" apple_build_zlib
  AR=ar RANLIB=ranlib CFLAGS="$cf -Oz -D_FILE_OFFSET_BITS=64" cross_build_bzip2
  CFLAGS="$cf -Oz" cross_build_xz
  CFLAGS="$cf -O2" cross_build_expat

  cmake_static() {
    local srcdir="$1"; shift
    local bdir="$BUILD_DIR/build/$(basename "$srcdir")-${sdk}-${arch}"; rm -rf "$bdir"; mkdir -p "$bdir"
    cmake -S "$srcdir" -B "$bdir" -GNinja \
      -DCMAKE_OSX_ARCHITECTURES="$arch" -DCMAKE_OSX_SYSROOT="$sysroot" \
      -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_MIN" -DCMAKE_SYSTEM_NAME="iOS" \
      -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF "$@"
    ninja -C "$bdir" -j"$JOBS" install
  }

  if [[ ! -f "$prefix/lib/libpng.a" ]]; then
    local s="$BUILD_DIR/src/libpng-$LIBPNG_VERSION.tar.xz"
    download "https://downloads.sourceforge.net/libpng/libpng-${LIBPNG_VERSION}.tar.xz" "$s"
    local d; d="$(extract "$s" "$BUILD_DIR/src")"
    pushd "$d" >/dev/null; make distclean 2>/dev/null || true
    CFLAGS="$cf -O2" LDFLAGS="$cf" ./configure --prefix="$prefix" --host="$host" --enable-static --disable-shared
    make -j"$JOBS" install; popd >/dev/null; ok "libpng ($sdk/$arch) ✓"
  fi
  if [[ ! -f "$prefix/lib/libfreetype.a" ]]; then
    local s="$BUILD_DIR/src/freetype-$FREETYPE_VERSION.tar.xz"
    download "https://downloads.sourceforge.net/freetype/freetype-${FREETYPE_VERSION}.tar.xz" "$s"
    local d; d="$(extract "$s" "$BUILD_DIR/src")"
    cmake_static "$d" -DFT_DISABLE_HARFBUZZ=ON -DFT_DISABLE_BROTLI=ON -DFT_DISABLE_HVF=ON -DFT_REQUIRE_ZLIB=ON -DFT_REQUIRE_PNG=ON \
      -DZLIB_LIBRARY="$prefix/lib/libz.a" -DZLIB_INCLUDE_DIR="$prefix/include" \
      -DPNG_LIBRARY="$prefix/lib/libpng.a" -DPNG_PNG_INCLUDE_DIR="$prefix/include" \
      -DCMAKE_POLICY_DEFAULT_CMP0074=NEW
    ok "freetype r1 ($sdk/$arch) ✓"
  fi
  if [[ ! -f "$prefix/lib/libfribidi.a" ]]; then
    local s="$BUILD_DIR/src/fribidi-$FRIBIDI_VERSION.tar.xz"
    download "https://github.com/fribidi/fribidi/releases/download/v${FRIBIDI_VERSION}/fribidi-${FRIBIDI_VERSION}.tar.xz" "$s"
    local d; d="$(extract "$s" "$BUILD_DIR/src")"
    local b="$BUILD_DIR/build/fribidi-${sdk}-${arch}"; rm -rf "$b"; mkdir -p "$b"
    apple_meson_setup "$b" "$d" --prefix="$prefix" --buildtype=release --default-library=static \
      -Ddocs=false -Dtests=false "${machine[@]}"
    ninja -C "$b" -j"$JOBS" install; ok "fribidi ($sdk/$arch) ✓"
  fi
  if [[ ! -f "$prefix/lib/libharfbuzz.a" ]]; then
    local s="$BUILD_DIR/src/harfbuzz-$HARFBUZZ_VERSION.tar.gz"
    download "https://github.com/harfbuzz/harfbuzz/archive/refs/tags/${HARFBUZZ_VERSION}.tar.gz" "$s"
    local d; d="$(extract "$s" "$BUILD_DIR/src")"
    local b="$BUILD_DIR/build/harfbuzz-${sdk}-${arch}"; rm -rf "$b"; mkdir -p "$b"
    apple_meson_setup "$b" "$d" --prefix="$prefix" --buildtype=release --default-library=static \
      -Dfreetype=enabled -Dglib=disabled -Dgobject=disabled -Dicu=disabled -Dgpu=disabled -Dutilities=disabled -Dtests=disabled -Ddocs=disabled "${machine[@]}"
    ninja -C "$b" -j"$JOBS" install
    mkdir -p "$prefix/lib/cmake/harfbuzz"
    cat > "$prefix/lib/cmake/harfbuzz/harfbuzz-config-version.cmake" <<EOF
set(PACKAGE_VERSION "${HARFBUZZ_VERSION}")
if (PACKAGE_VERSION VERSION_LESS PACKAGE_FIND_VERSION)
  set(PACKAGE_VERSION_COMPATIBLE FALSE)
else ()
  set(PACKAGE_VERSION_COMPATIBLE TRUE)
  if (PACKAGE_VERSION VERSION_EQUAL PACKAGE_FIND_VERSION)
    set(PACKAGE_VERSION_EXACT TRUE)
  endif ()
endif ()
EOF
    ok "harfbuzz ($sdk/$arch) ✓"
  fi
  if [[ ! -f "$prefix/.ft_r2_${sdk}_${arch}" ]]; then
    local d="$BUILD_DIR/src/freetype-$FREETYPE_VERSION"
    cmake_static "$d" -DFT_DISABLE_HARFBUZZ=OFF -DFT_DISABLE_BROTLI=ON -DFT_DISABLE_HVF=ON -DFT_REQUIRE_HARFBUZZ=ON \
      -DFT_REQUIRE_ZLIB=ON -DFT_REQUIRE_PNG=ON \
      -DZLIB_LIBRARY="$prefix/lib/libz.a" -DZLIB_INCLUDE_DIR="$prefix/include" \
      -DPNG_LIBRARY="$prefix/lib/libpng.a" -DPNG_PNG_INCLUDE_DIR="$prefix/include" \
      -DHarfBuzz_INCLUDE_DIR="$prefix/include/harfbuzz" -DHarfBuzz_LIBRARY="$prefix/lib/libharfbuzz.a" \
      -DHarfBuzz_FOUND=ON -DHarfBuzz_VERSION="$HARFBUZZ_VERSION" -DPC_HarfBuzz_VERSION="$HARFBUZZ_VERSION" \
      -DPC_HarfBuzz_FOUND=1 -DCMAKE_PREFIX_PATH="$prefix" -DCMAKE_POLICY_DEFAULT_CMP0074=NEW
    touch "$prefix/.ft_r2_${sdk}_${arch}"; ok "freetype r2 ($sdk/$arch) ✓"
  fi
  if [[ ! -f "$prefix/lib/libfontconfig.a" ]]; then
    local s="$BUILD_DIR/src/fontconfig-$FONTCONFIG_VERSION.tar.xz"
    download "https://gitlab.freedesktop.org/api/v4/projects/890/packages/generic/fontconfig/${FONTCONFIG_VERSION}/fontconfig-${FONTCONFIG_VERSION}.tar.xz" "$s"
    local d; d="$(extract "$s" "$BUILD_DIR/src")"
    local b="$BUILD_DIR/build/fontconfig-${sdk}-${arch}"; rm -rf "$b"; mkdir -p "$b"
    apple_meson_setup "$b" "$d" --prefix="$prefix" --buildtype=release --default-library=static \
      -Dtests=disabled -Dtools=disabled -Ddoc=disabled -Dnls=disabled "${machine[@]}"
    ninja -C "$b" -j"$JOBS" install; ok "fontconfig ($sdk/$arch) ✓"
  fi
  if [[ ! -f "$prefix/lib/libass.a" ]]; then
    local s="$BUILD_DIR/src/libass-$LIBASS_VERSION.tar.gz"
    download "https://github.com/libass/libass/releases/download/${LIBASS_VERSION}/libass-${LIBASS_VERSION}.tar.gz" "$s"
    local d; d="$(extract "$s" "$BUILD_DIR/src")"
    pushd "$d" >/dev/null; make distclean 2>/dev/null || true
    CFLAGS="$cf -O2" LDFLAGS="$cf -L$prefix/lib" ./configure --prefix="$prefix" --host="$host" \
      --enable-static --disable-shared --disable-require-system-font-provider --with-pic --enable-asm
    make -j"$JOBS" install; popd >/dev/null; ok "libass ($sdk/$arch) ✓"
  fi

  if [[ ! -f "$prefix/lib/liblua.a" ]]; then
    local lua_src="$BUILD_DIR/src/lua-$LUA_VERSION.tar.gz"
    [[ -f "$lua_src" ]] || curl -fsSL --retry 3 -o "$lua_src" "https://www.lua.org/ftp/lua-${LUA_VERSION}.tar.gz"
    [[ "$(sha256_of "$lua_src")" == "b9e2e4aad6789b3b63a056d442f7b39f0ecfca3ae0f1fc0ae4e9614401b69f4b" ]] || die "lua SHA-256 mismatch"
    rm -rf "$BUILD_DIR/src/lua-$LUA_VERSION"; tar -xf "$lua_src" -C "$BUILD_DIR/src"
    pushd "$BUILD_DIR/src/lua-$LUA_VERSION" >/dev/null
    # iOS SDK marks system() unavailable; os.execute() is unsupported in sandboxed apps.
    python3 -c 'from pathlib import Path; p=Path("src/loslib.c"); s=p.read_text(); assert "int stat = system(cmd);" in s; p.write_text(s.replace("int stat = system(cmd);", "int stat = -1;"))'
    make -C src CC="$CC_BIN" AR="ar rcu" RANLIB="ranlib" MYCFLAGS="-O2 $cf -DLUA_USE_POSIX" PLAT=generic liblua.a -j"$JOBS"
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
    popd >/dev/null; ok "lua $LUA_VERSION ($sdk/$arch) ✓"
  fi
  if [[ ! -f "$prefix/lib/libdav1d.a" ]]; then
    local ddir="$BUILD_DIR/src/dav1d"
    [[ -d "$ddir/.git" ]] || { git clone https://code.videolan.org/videolan/dav1d.git "$ddir"; git -C "$ddir" checkout -q "$DAV1D_COMMIT"; }
    local db="$BUILD_DIR/build/dav1d-${sdk}-${arch}"; rm -rf "$db"; mkdir -p "$db"
    apple_meson_setup "$db" "$ddir" --prefix="$prefix" --buildtype=release --default-library=static \
      -Denable_tests=false -Denable_tools=false "${machine[@]}"
    ninja -C "$db" -j"$JOBS" install; ok "dav1d ($sdk/$arch) ✓"
  fi
  if [[ "$VIDEO_ENABLE_X264" == "1" && ! -f "$prefix/lib/libx264.a" ]]; then
    local xdir="$BUILD_DIR/src/x264"
    [[ -d "$xdir/.git" ]] || { git clone https://code.videolan.org/videolan/x264.git "$xdir"; git -C "$xdir" checkout -q "$X264_COMMIT"; }
    local xb="$BUILD_DIR/build/x264-${sdk}-${arch}"; rm -rf "$xb"; mkdir -p "$xb"
    pushd "$xb" >/dev/null
    CC="$CC_BIN" CFLAGS="$cf -O2" LDFLAGS="$cf" "$xdir/configure" \
      --prefix="$prefix" --host="$host" \
      --enable-static --disable-shared --disable-cli --enable-pic --disable-asm
    make -j"$JOBS" install; popd >/dev/null; ok "x264 ($sdk/$arch) ✓"
  fi

  local openssl_target="ios64-cross"
  [[ "$sdk" == "$SIM_SDK" ]] && openssl_target="iossimulator-xcrun"
  build_openssl "$prefix" "$BUILD_DIR" "$openssl_target"
  CFLAGS="$cf -Oz" LDFLAGS="$cf" cross_build_libxml2
  apple_build_libplacebo "${machine[@]}"

  if [[ ! -f "$prefix/lib/libavcodec.a" ]]; then
    local ff_src="$BUILD_DIR/src/ffmpeg-$FFMPEG_VERSION.tar.gz"
    download "https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.gz" "$ff_src"
    rm -rf "$BUILD_DIR/src/ffmpeg-$FFMPEG_VERSION"
    local ffdir; ffdir="$(extract "$ff_src" "$BUILD_DIR/src")"
    python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_codec_longnames.py" "$ffdir"
    python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_filter_bounds.py" "$ffdir"
    python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_graph_filters.py" "$ffdir"
    python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_hls_keepalive.py" "$ffdir"
    python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_dash_keepalive.py" "$ffdir"
    python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_advanced_editlist.py" "$ffdir"
    python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_embed_cacert.py" "$ffdir"
    python3 "$LIBMPV_SCRIPTS_ROOT/patches/ffmpeg/patch_ffmpeg_tls_extra_ca.py" "$ffdir"
    grep -q 'FLV_CODECID_X_HEVC' "$ffdir/libavformat/flv.h" || die "FFmpeg missing FLV_CODECID_X_HEVC=12"

    local DECODERS="h264,hevc,vp8,vp9,flv,h263,h263i,h263p,mpeg1video,mpeg2video,mpeg4,msmpeg4v2,msmpeg4v3,wmv1,wmv2,wmv3,vc1,mjpeg,png,webp,gif,bmp,rawvideo,wrapped_avframe,libdav1d,av1,aac,aac_latm,ac3,eac3,dca,opus,vorbis,mp1,mp1float,mp2,mp2float,mp3,mp3float,flac,alac,ape,tta,wavpack,mlp,truehd,pcm_s16le,pcm_s16be,pcm_s24le,pcm_s32le,pcm_f32le,pcm_f64le,pcm_u8,pcm_alaw,pcm_mulaw,adpcm_ima_wav,adpcm_ms,ass,ssa,subrip,srt,webvtt,movtext,pgssub,dvdsub,dvbsub"
    local ENCODERS="aac,mjpeg,png,rawvideo,wrapped_avframe,pcm_s16le,pcm_f32le"
    local EXTRA_FF=()
    if [[ "$VIDEO_ENABLE_X264" == "1" ]]; then
      ENCODERS+=",libx264"
      EXTRA_FF+=(--enable-gpl --enable-libx264)
    else
      EXTRA_FF+=(--disable-gpl)
    fi
    local MUXERS="matroska,flv,mpegts,mp4,mov,webm,spdif,null,image2,rawvideo"
    local PARSERS="h264,hevc,av1,vp8,vp9,h263,mpeg4video,mpegvideo,mjpeg,png,bmp,webp,aac,aac_latm,ac3,dca,flac,mpegaudio,opus,vorbis"
    local BSFS="h264_mp4toannexb,hevc_mp4toannexb,av1_frame_merge,av1_metadata,vp9_superframe,vp9_metadata,h264_metadata,hevc_metadata,aac_adtstoasc,extract_extradata,filter_units,null,setts"
    local FILTERS="acompressor,alimiter,agate,adrc,compand,mcompand,dynaudnorm,speechnorm,deesser,equalizer,bass,treble,highpass,lowpass,highshelf,lowshelf,bandpass,bandreject,allpass,biquad,loudnorm,ebur128,drmeter,aresample,aformat,atempo,asetrate,afade,apad,adelay,amix,asplit,pan,channelmap,volume,volumedetect,astats,anull,acopy,asetpts,asettb,atrim,scale,format,fps,setpts,null,copy,vflip,hflip,transpose,overlay,crop,pad,nullsink,anullsink"
    local PROTOCOLS="file,http,https,httpproxy,tcp,udp,rtp,tls,data,pipe,async,cache,crypto,subfile,rtmp,rtmps,rtmpt,rtmpts,ffrtmphttp"
    pushd "$ffdir" >/dev/null
    ./configure \
      --prefix="$prefix" --enable-cross-compile --arch="$arch" --target-os=darwin \
      --cc="$CC_BIN" --cxx="$CXX_BIN" \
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
      --enable-zlib --enable-bzlib --enable-lzma --enable-network \
      --enable-libxml2 --enable-libdav1d --enable-openssl --disable-mbedtls \
      --enable-videotoolbox --enable-audiotoolbox --enable-hwaccels \
      --disable-vaapi --disable-vdpau --disable-vulkan --disable-sdl2 --disable-xlib --disable-libpulse \
      --enable-optimizations --pkg-config-flags=--static \
      "${EXTRA_FF[@]}" \
      --extra-cflags="-arch $arch $mf -isysroot $sysroot -I$prefix/include -O2" \
      --extra-ldflags="-arch $arch $mf -isysroot $sysroot -L$prefix/lib"
    assert_define "config.h" "CONFIG_VIDEOTOOLBOX" "1"
    assert_define "config.h" "CONFIG_LIBDAV1D" "1"
    assert_define "config.h" "CONFIG_SWSCALE" "1"
    [[ "$VIDEO_ENABLE_X264" == "1" ]] && assert_define "config_components.h" "CONFIG_LIBX264_ENCODER" "1"
    assert_define "config_components.h" "CONFIG_MATROSKA_MUXER" "1"
    assert_define "config_components.h" "CONFIG_MP4_MUXER" "1"
    assert_define "config_components.h" "CONFIG_AAC_ENCODER" "1"
    make -j"$JOBS" install
    popd >/dev/null; ok "ffmpeg $FFMPEG_VERSION ios video ($sdk/$arch) ✓"
  fi

  local mpv_src="$BUILD_DIR/src/mpv-$MPV_VERSION.tar.gz"
  download "https://github.com/mpv-player/mpv/archive/refs/tags/v${MPV_VERSION}.tar.gz" "$mpv_src"
  local mdir="$BUILD_DIR/src/mpv-${sdk}_${arch}"
  rm -rf "$mdir"; mkdir -p "$mdir"
  tar -xzf "$mpv_src" --strip-components=1 -C "$mdir"
  printf '%s+golive-%s-ios-%s\n' "$MPV_VERSION" "$LIBMPV_RELEASE" "$VIDEO_VARIANT" > "$mdir/MPV_VERSION"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/ios/patch_ios_platform.py" "$mdir" "$sdk"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/ios/patch_ios_audio_stubs.py" "$mdir"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/apple/patch_utils_mac.py" "$mdir/meson.build"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/ios/patch_compat_apple.py" "$mdir"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/apple/patch_export_filter.py" \
    "$mdir" "$LIBMPV_SCRIPTS_ROOT/patches/video/mpv_darwin_video.exports" "$prefix"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/shared/patch_optional_deps.py" "$mdir/meson.build"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/shared/patch_strip_env.py" "$mdir"

  local gpl_flag="false"; [[ "$VIDEO_ENABLE_X264" == "1" ]] && gpl_flag="true"
  # Link OpenGLES (EAGLContext in hwdec_ios_gl.m) and libc++ (libplacebo convert.cc) for mpv only.
  # Patch all four *_link_args entries because Meson selects objc_link_args when .m sources are present.
  local mpv_xfile="$BUILD_DIR/meson_cross_mpv_${sdk}_${arch}.ini"
  python3 - "$xfile" "$mpv_xfile" <<'PY'
from pathlib import Path
import re, sys
t = Path(sys.argv[1]).read_text()
nt, n = re.subn(r"^((?:c|cpp|objc|objcpp)_link_args = \[)", r"\1'-framework', 'OpenGLES', '-lc++', ", t, flags=re.M)
assert n == 4, f"Expected 4 *_link_args lines, patched {n}"
Path(sys.argv[2]).write_text(nt)
print(f"Patched {n} *_link_args lines in {sys.argv[2]}")
PY
  local bdir="$BUILD_DIR/build/mpv-${sdk}-${arch}"; rm -rf "$bdir"; mkdir -p "$bdir"
  apple_meson_setup "$bdir" "$mdir" \
    --prefix="$prefix" --buildtype=release --default-library=shared \
    --cross-file="$mpv_xfile" --native-file="$nfile" \
    -Db_lto=false -Doptimization=s -Dauto_features=disabled \
    -Dgpl="$gpl_flag" -Dlibmpv=true -Dcplayer=false -Dbuild-date=false -Dtests=false \
    -Dswift-build=disabled -Dzlib=enabled -Diconv=enabled -Dlua=enabled \
    -Dgl=enabled -Dplain-gl=enabled -Dios-gl=enabled -Dvideotoolbox-gl=disabled \
    -Davfoundation=enabled -Daudiounit=enabled
  assert_define "$bdir/config.h" "HAVE_GL" "1"
  assert_define "$bdir/config.h" "HAVE_IOS_GL" "1"
  assert_define "$bdir/config.h" "HAVE_LUA" "1"
  assert_define "$bdir/config.h" "HAVE_LIBASS" "1"
  ninja -C "$bdir" -j"$JOBS" install
  ok "mpv shared ($sdk/$arch) ✓"
}

assemble_xcframework() {
  local xcfw="$OUTPUT_DIR/libmpv.xcframework"
  rm -rf "$xcfw"

  build_fw() {
    local dylib="$1" headers="$2" fw="$3"
    rm -rf "$fw"; mkdir -p "$fw/Headers" "$fw/Modules"
    cp "$dylib" "$fw/libmpv"; chmod +w "$fw/libmpv"
    install_name_tool -id "@rpath/libmpv.framework/libmpv" "$fw/libmpv"
    xcrun bitcode_strip -r "$fw/libmpv" -o "$fw/libmpv" 2>/dev/null || true
    strip -x "$fw/libmpv" 2>/dev/null || true
    apple_sign "$fw/libmpv"
    local total_syms; total_syms="$(nm -gU "$fw/libmpv" 2>/dev/null | grep -c ' T ' || true)"
    (( total_syms <= 200 )) || die "Export-filter regression: $total_syms exported T symbols in $fw"
    cp -r "$headers/"* "$fw/Headers/"
    rm -f "$fw/Headers/render_d3d11.h"
    cat > "$fw/Modules/module.modulemap" <<'EOF'
framework module libmpv {
  header "client.h"
  header "render.h"
  header "render_gl.h"
  header "stream_cb.h"
  export *
}
EOF
    apple_write_info_plist "$fw/Info.plist" MinimumOSVersion "$IOS_MIN"
    apple_write_privacy_manifest "$fw/PrivacyInfo.xcprivacy"
  }

  local xc_args=("-create-xcframework")
  local dev_fw="$BUILD_DIR/libmpv.framework_device/libmpv.framework"
  local dev_dylib="$BUILD_DIR/libmpv_device.dylib"
  cp -L "$PREFIX_BASE/${DEVICE_SDK}_arm64/lib/libmpv.dylib" "$dev_dylib"
  build_fw "$dev_dylib" "$PREFIX_BASE/${DEVICE_SDK}_arm64/include/mpv" "$dev_fw"
  xc_args+=("-framework" "$dev_fw")

  local sim_fw="$BUILD_DIR/libmpv.framework_sim/libmpv.framework"
  local sim_dylib="$BUILD_DIR/libmpv_sim.dylib"
  local lipo_args=()
  for a in $SIM_ARCHS; do lipo_args+=("$PREFIX_BASE/${SIM_SDK}_${a}/lib/libmpv.dylib"); done
  if [[ ${#lipo_args[@]} -eq 1 ]]; then cp -L "${lipo_args[0]}" "$sim_dylib"; else lipo -create "${lipo_args[@]}" -output "$sim_dylib"; fi
  local first_sim="${SIM_ARCHS%% *}"
  build_fw "$sim_dylib" "$PREFIX_BASE/${SIM_SDK}_${first_sim}/include/mpv" "$sim_fw"
  xc_args+=("-framework" "$sim_fw")

  xc_args+=("-output" "$xcfw")
  xcodebuild "${xc_args[@]}"
  codesign -s - --force --deep "$xcfw" 2>/dev/null || true

  local out_zip="$RELEASE_DIR/libmpv_${VIDEO_VARIANT}_ios.xcframework.zip"
  rm -f "$out_zip"
  (cd "$OUTPUT_DIR" && zip -qr "$out_zip" "libmpv.xcframework")

  local commit="${SOURCE_COMMIT:-$(git -c safe.directory='*' -C "$LIBMPV_SCRIPTS_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)}"
  local lic_zip="$RELEASE_DIR/licenses-${VIDEO_VARIANT}-ios.zip"
  local LIC_ARGS=(
    --root "$LIBMPV_SCRIPTS_ROOT" --src "$BUILD_DIR/src" --out-dir "$BUILD_DIR/licenses-stage"
    --zip "$lic_zip" --target "ios" --variant "$VIDEO_VARIANT" --commit "$commit"
    --license "$VIDEO_LICENSE" --lua-version "$LUA_VERSION"
    --component "mpv|${MPV_VERSION}|$([[ "$VIDEO_ENABLE_X264" == "1" ]] && echo GPL-2.0-or-later || echo LGPL-2.1-or-later)|mpv-${DEVICE_SDK}_arm64|$([[ "$VIDEO_ENABLE_X264" == "1" ]] && echo LICENSE.GPL,Copyright || echo LICENSE.LGPL,Copyright)"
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
    --component "libass|${LIBASS_VERSION}|ISC|libass-*"
  )
  if [[ "$VIDEO_ENABLE_X264" == "1" ]]; then
    LIC_ARGS+=(--component "x264|${X264_COMMIT}|GPL-2.0-or-later|x264|COPYING")
  else
    LIC_ARGS+=(--no-x264-check)
  fi
  python3 "$LIBMPV_SCRIPTS_ROOT/scripts/video/write_video_licenses.py" "${LIC_ARGS[@]}"

  python3 - "$RELEASE_DIR/build_${VIDEO_VARIANT}_ios.json" "$VIDEO_VARIANT" "$LIBMPV_RELEASE" \
    "$commit" "$VIDEO_LICENSE" "$MPV_VERSION" "$FFMPEG_VERSION" "$LUA_VERSION" "$IOS_MIN" \
    "$SIM_ARCHS" "$VIDEO_ENABLE_X264" "$out_zip" "$lic_zip" <<'PY'
import hashlib, json, pathlib, sys
out, variant, rel, commit, lic, mpv, ff, lua, min_os, sim_archs, x264, arc, lzip = sys.argv[1:]
def info(p):
    fp = pathlib.Path(p)
    return {"name": fp.name, "size": fp.stat().st_size, "sha256": hashlib.sha256(fp.read_bytes()).hexdigest()}
rec = {
    "schema_version": 1,
    "profile": "video",
    "variant": variant,
    "release": rel,
    "target": "ios",
    "source_commit": commit,
    "license": lic,
    "versions": {"mpv": mpv, "ffmpeg": ff, "lua": lua, "min_ios": min_os},
    "slices": {"device": ["arm64"], "simulator": sim_archs.split()},
    "flags": {"x264": x264 == "1", "videotoolbox": True, "ios_gl": True, "gpl": x264 == "1"},
    "artifacts": {"xcframework_zip": info(arc), "licenses": info(lzip)},
}
pathlib.Path(out).write_text(json.dumps(rec, indent=2) + "\n")
print(f"Wrote build record: {out}")
PY
  ok "IOS VIDEO build complete: $out_zip"
}

apple_check_tools meson ninja nasm cmake pkg-config python3 autoconf automake libtool git xcodebuild
apple_toolchain_notes "$DEVICE_SDK" "$SIM_SDK"
log "═══ iOS VIDEO device: $DEVICE_SDK/arm64 (variant=$VIDEO_VARIANT, x264=$VIDEO_ENABLE_X264) ═══"
build_slice "$DEVICE_SDK" "arm64"
for sim_arch in $SIM_ARCHS; do
  log "═══ iOS VIDEO simulator: $SIM_SDK/$sim_arch ═══"
  build_slice "$SIM_SDK" "$sim_arch"
done
assemble_xcframework
