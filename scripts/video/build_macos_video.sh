#!/usr/bin/env bash
# Isolated macOS VIDEO profile builder for libmpv-scripts (P5 Batch D).
# Produces a single dynamic libmpv_macos.xcframework.zip (macOS 12.0+,
# arm64 + x86_64 Universal by default) with full Video + Lua 5.2.4 + libass +
# dav1d + optional libx264 + VideoToolbox + OpenGL/Cocoa + muxers + loudnorm.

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
MACOS_MIN="${MACOS_MIN:-12.0}"
ARCHS="${ARCHS:-arm64 x86_64}"
HOST_ARCH="$(uname -m)"
if [[ "$VIDEO_ENABLE_X264" == "1" ]]; then
  VIDEO_LICENSE="GPL-3.0-or-later"
else
  VIDEO_LICENSE="LGPL-3.0-or-later"
fi

# Stub patch_on / gpl_build / libass_stripped for shared helpers compatibility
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

BUILD_ROOT="${BUILD_DIR:-$LIBMPV_SCRIPTS_ROOT/builds/work/macOS-${VIDEO_VARIANT}}"
RELEASE_DIR="${RELEASE_DIR:-$LIBMPV_SCRIPTS_ROOT/builds/release-${VIDEO_VARIANT}-macos}"
OUTPUT_DIR="$BUILD_ROOT/xcframework-stage"
mkdir -p "$BUILD_ROOT" "$RELEASE_DIR" "$OUTPUT_DIR"

apple_start_log "macos-${VIDEO_VARIANT}"

arch_flags() {
  local sdk; sdk="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || echo "")"
  local sdk_flags=""; [[ -n "$sdk" ]] && sdk_flags="-isysroot $sdk"
  echo "-arch $ARCH -mmacosx-version-min=$MACOS_MIN $sdk_flags $(lto_deps_cflags) $(vis_deps_cflags)"
}

write_meson_machine() {
  local prefix="$1" extra_c_args="${2:-}"
  local file="$BUILD_DIR/meson_machine_${ARCH}.ini"
  local sdk pkgcfg
  sdk="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || echo "")"
  pkgcfg="$(command -v pkg-config)"
  {
    apple_meson_binaries "$pkgcfg"
    echo
    apple_meson_options "$ARCH" "-mmacosx-version-min=${MACOS_MIN}" "$sdk" "$extra_c_args"
    echo
    echo "[properties]"
    echo "pkg_config_libdir = ['${prefix}/lib/pkgconfig', '${prefix}/lib64/pkgconfig']"
  } > "$file"
  if [[ "$ARCH" == "$HOST_ARCH" ]]; then
    echo "--native-file=${file}"
  else
    local cpu_family="aarch64"
    [[ "$ARCH" == "x86_64" ]] && cpu_family="x86_64"
    cat >> "$file" <<EOF
needs_exe_wrapper = true

[host_machine]
system = 'darwin'
cpu_family = '${cpu_family}'
cpu = '${ARCH}'
endian = 'little'
EOF
    echo "--cross-file=${file}"
  fi
}

build_arch() {
  local af; af="$(arch_flags)"
  local cflags="$af -O2 $(dep_unwind_cflags)"
  local ldflags="$af"
  export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig:$PREFIX/lib64/pkgconfig"
  export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig:$PREFIX/lib64/pkgconfig"
  export CFLAGS="$cflags"
  export CXXFLAGS="$cflags"
  export LDFLAGS="$ldflags"
  export CC="$CC_BIN"
  export CXX="$CXX_BIN"
  export CROSS_BUILD_DIR="$BUILD_DIR"
  export CROSS_PREFIX_DIR="$PREFIX"
  export CROSS_AUTOTOOLS_HOST="--host=$(apple_host "$ARCH")"
  # shellcheck disable=SC2034
  CROSS_BUILD_SUFFIX="" CROSS_LABEL="$ARCH"
  local mfile; mfile="$(write_meson_machine "$PREFIX")"

  CFLAGS="$af -Oz" apple_build_zlib
  AR=ar RANLIB=ranlib CFLAGS="$af -Oz -D_FILE_OFFSET_BITS=64" cross_build_bzip2
  CFLAGS="$af -Oz" cross_build_xz
  CFLAGS="$af -O2" cross_build_expat

  # Font stack (libass + fontconfig + harfbuzz + freetype + fribidi + png)
  if [[ ! -f "$PREFIX/lib/libpng.a" ]]; then
    local s="$BUILD_DIR/src/libpng-$LIBPNG_VERSION.tar.xz"
    download "https://downloads.sourceforge.net/libpng/libpng-${LIBPNG_VERSION}.tar.xz" "$s"
    local d; d="$(extract "$s" "$BUILD_DIR/src")"
    pushd "$d" >/dev/null
    CFLAGS="$af -O2" LDFLAGS="$af" ./configure --prefix="$PREFIX" --host="$(apple_host "$ARCH")" \
      --enable-static --disable-shared --with-zlib-prefix="$PREFIX"
    make -j"$JOBS" install; popd >/dev/null; ok "libpng ($ARCH) ✓"
  fi
  if [[ ! -f "$PREFIX/lib/libfreetype.a" ]]; then
    local s="$BUILD_DIR/src/freetype-$FREETYPE_VERSION.tar.xz"
    download "https://downloads.sourceforge.net/freetype/freetype-${FREETYPE_VERSION}.tar.xz" "$s"
    local d; d="$(extract "$s" "$BUILD_DIR/src")"
    local b="$BUILD_DIR/build/ft-r1"; rm -rf "$b"; mkdir -p "$b"
    cmake -S "$d" -B "$b" -GNinja \
      -DCMAKE_OSX_ARCHITECTURES="$ARCH" -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN" \
      -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
      -DFT_DISABLE_HARFBUZZ=ON -DFT_DISABLE_BROTLI=ON -DFT_DISABLE_HVF=ON -DFT_DISABLE_BZIP2=OFF \
      -DFT_REQUIRE_ZLIB=ON -DFT_REQUIRE_PNG=ON -DZLIB_ROOT="$PREFIX" -DPNG_ROOT="$PREFIX"
    ninja -C "$b" -j"$JOBS" install; ok "freetype r1 ($ARCH) ✓"
  fi
  if [[ ! -f "$PREFIX/lib/libfribidi.a" ]]; then
    local s="$BUILD_DIR/src/fribidi-$FRIBIDI_VERSION.tar.xz"
    download "https://github.com/fribidi/fribidi/releases/download/v${FRIBIDI_VERSION}/fribidi-${FRIBIDI_VERSION}.tar.xz" "$s"
    local d; d="$(extract "$s" "$BUILD_DIR/src")"
    local b="$BUILD_DIR/build/fribidi"; rm -rf "$b"; mkdir -p "$b"
    apple_meson_setup "$b" "$d" --prefix="$PREFIX" --buildtype=release --default-library=static \
      -Ddocs=false -Dtests=false "$mfile"
    ninja -C "$b" -j"$JOBS" install; ok "fribidi ($ARCH) ✓"
  fi
  if [[ ! -f "$PREFIX/lib/libharfbuzz.a" ]]; then
    local s="$BUILD_DIR/src/harfbuzz-$HARFBUZZ_VERSION.tar.gz"
    download "https://github.com/harfbuzz/harfbuzz/archive/refs/tags/${HARFBUZZ_VERSION}.tar.gz" "$s"
    local d; d="$(extract "$s" "$BUILD_DIR/src")"
    local b="$BUILD_DIR/build/harfbuzz"; rm -rf "$b"; mkdir -p "$b"
    apple_meson_setup "$b" "$d" --prefix="$PREFIX" --buildtype=release --default-library=static \
      -Dfreetype=enabled -Dglib=disabled -Dgobject=disabled -Dicu=disabled -Dgpu=disabled -Dutilities=disabled -Dtests=disabled -Ddocs=disabled "$mfile"
    ninja -C "$b" -j"$JOBS" install; ok "harfbuzz ($ARCH) ✓"
  fi
  if [[ ! -f "$PREFIX/.ft_r2" ]]; then
    local d="$BUILD_DIR/src/freetype-$FREETYPE_VERSION"
    local b="$BUILD_DIR/build/ft-r2"; rm -rf "$b"; mkdir -p "$b"
    cmake -S "$d" -B "$b" -GNinja \
      -DCMAKE_OSX_ARCHITECTURES="$ARCH" -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN" \
      -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
      -DFT_DISABLE_HARFBUZZ=OFF -DFT_DISABLE_BROTLI=ON -DFT_DISABLE_HVF=ON -DFT_REQUIRE_HARFBUZZ=ON \
      -DFT_REQUIRE_ZLIB=ON -DFT_REQUIRE_PNG=ON -DZLIB_ROOT="$PREFIX" -DPNG_ROOT="$PREFIX" \
      -DHarfBuzz_DIR="$PREFIX/lib/cmake/harfbuzz"
    ninja -C "$b" -j"$JOBS" install; touch "$PREFIX/.ft_r2"; ok "freetype r2 ($ARCH) ✓"
  fi
  if [[ ! -f "$PREFIX/lib/libfontconfig.a" ]]; then
    local s="$BUILD_DIR/src/fontconfig-$FONTCONFIG_VERSION.tar.xz"
    download "https://gitlab.freedesktop.org/api/v4/projects/890/packages/generic/fontconfig/${FONTCONFIG_VERSION}/fontconfig-${FONTCONFIG_VERSION}.tar.xz" "$s"
    local d; d="$(extract "$s" "$BUILD_DIR/src")"
    local b="$BUILD_DIR/build/fontconfig"; rm -rf "$b"; mkdir -p "$b"
    apple_meson_setup "$b" "$d" --prefix="$PREFIX" --buildtype=release --default-library=static \
      -Dtests=disabled -Dtools=disabled -Ddoc=disabled -Dnls=disabled "$mfile"
    ninja -C "$b" -j"$JOBS" install; ok "fontconfig ($ARCH) ✓"
  fi
  if [[ ! -f "$PREFIX/lib/libass.a" ]]; then
    local s="$BUILD_DIR/src/libass-$LIBASS_VERSION.tar.gz"
    download "https://github.com/libass/libass/releases/download/${LIBASS_VERSION}/libass-${LIBASS_VERSION}.tar.gz" "$s"
    local d; d="$(extract "$s" "$BUILD_DIR/src")"
    pushd "$d" >/dev/null
    CFLAGS="$af -O2" LDFLAGS="$af -L$PREFIX/lib" ./configure --prefix="$PREFIX" --host="$(apple_host "$ARCH")" \
      --enable-static --disable-shared --disable-require-system-font-provider --with-pic --enable-asm
    make -j"$JOBS" install; popd >/dev/null; ok "libass ($ARCH) ✓"
  fi

  # Lua 5.2.4, dav1d, optional x264, OpenSSL, libxml2, libplacebo
  if [[ ! -f "$PREFIX/lib/liblua.a" ]]; then
    local lua_src="$BUILD_DIR/src/lua-$LUA_VERSION.tar.gz"
    curl -fsSL --retry 3 -o "$lua_src" "https://www.lua.org/ftp/lua-${LUA_VERSION}.tar.gz"
    [[ "$(sha256_of "$lua_src")" == "b9e2e4aad6789b3b63a056d442f7b39f0ecfca3ae0f1fc0ae4e9614401b69f4b" ]] || die "lua SHA-256 mismatch"
    rm -rf "$BUILD_DIR/src/lua-$LUA_VERSION"; tar -xf "$lua_src" -C "$BUILD_DIR/src"
    pushd "$BUILD_DIR/src/lua-$LUA_VERSION" >/dev/null
    make -C src CC="$CC_BIN" AR="ar rcu" RANLIB="ranlib" MYCFLAGS="-O2 $af" PLAT=macosx liblua.a -j"$JOBS"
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
    popd >/dev/null; ok "lua $LUA_VERSION ($ARCH) ✓"
  fi
  if [[ ! -f "$PREFIX/lib/libdav1d.a" ]]; then
    local ddir="$BUILD_DIR/src/dav1d"; rm -rf "$ddir"
    git clone https://code.videolan.org/videolan/dav1d.git "$ddir"
    git -C "$ddir" checkout -q "$DAV1D_COMMIT"
    local db="$BUILD_DIR/build/dav1d"; rm -rf "$db"; mkdir -p "$db"
    apple_meson_setup "$db" "$ddir" --prefix="$PREFIX" --buildtype=release --default-library=static \
      -Denable_tests=false -Denable_tools=false "$mfile"
    ninja -C "$db" -j"$JOBS" install; ok "dav1d ($ARCH) ✓"
  fi
  if [[ "$VIDEO_ENABLE_X264" == "1" && ! -f "$PREFIX/lib/libx264.a" ]]; then
    local xdir="$BUILD_DIR/src/x264"; rm -rf "$xdir"
    git clone https://code.videolan.org/videolan/x264.git "$xdir"
    git -C "$xdir" checkout -q "$X264_COMMIT"
    local xb="$BUILD_DIR/build/x264"; rm -rf "$xb"; mkdir -p "$xb"
    pushd "$xb" >/dev/null
    CC="$CC_BIN" CFLAGS="$af -O2" LDFLAGS="$af" "$xdir/configure" \
      --prefix="$PREFIX" --host="$(apple_host "$ARCH")" \
      --enable-static --disable-shared --disable-cli --enable-pic --disable-asm
    make -j"$JOBS" install; popd >/dev/null; ok "x264 ($ARCH) ✓"
  fi

  build_openssl "$PREFIX" "$BUILD_DIR" "darwin64-${ARCH}-cc"
  CFLAGS="$af -Oz" LDFLAGS="$af" cross_build_libxml2
  apple_build_libplacebo "$mfile"

  # FFmpeg 9.0.3 (VideoToolbox + AudioToolbox + muxers + aac + optional libx264)
  if [[ ! -f "$PREFIX/lib/libavcodec.a" ]]; then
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

    local sdk; sdk="$(xcrun --sdk macosx --show-sdk-path)"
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
      --prefix="$PREFIX" --enable-cross-compile --arch="$ARCH" --target-os=darwin \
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
      --extra-cflags="-arch $ARCH -mmacosx-version-min=$MACOS_MIN -isysroot $sdk -I$PREFIX/include -O2" \
      --extra-ldflags="-arch $ARCH -mmacosx-version-min=$MACOS_MIN -isysroot $sdk -L$PREFIX/lib"
    assert_define "config.h" "CONFIG_VIDEOTOOLBOX" "1"
    assert_define "config.h" "CONFIG_LIBDAV1D" "1"
    assert_define "config.h" "CONFIG_SWSCALE" "1"
    [[ "$VIDEO_ENABLE_X264" == "1" ]] && assert_define "config_components.h" "CONFIG_LIBX264_ENCODER" "1"
    assert_define "config_components.h" "CONFIG_MATROSKA_MUXER" "1"
    assert_define "config_components.h" "CONFIG_MP4_MUXER" "1"
    assert_define "config_components.h" "CONFIG_AAC_ENCODER" "1"
    make -j"$JOBS" install
    popd >/dev/null; ok "ffmpeg $FFMPEG_VERSION macos video ($ARCH) ✓"
  fi

  # mpv 0.42.0
  local mpv_src="$BUILD_DIR/src/mpv-$MPV_VERSION.tar.gz"
  download "https://github.com/mpv-player/mpv/archive/refs/tags/v${MPV_VERSION}.tar.gz" "$mpv_src"
  local mdir="$BUILD_DIR/src/mpv-$ARCH"
  rm -rf "$mdir"; mkdir -p "$mdir"
  tar -xzf "$mpv_src" --strip-components=1 -C "$mdir"
  printf '%s+golive-%s-macos-%s\n' "$MPV_VERSION" "$LIBMPV_RELEASE" "$VIDEO_VARIANT" > "$mdir/MPV_VERSION"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/apple/patch_utils_mac.py" "$mdir/meson.build"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/apple/patch_export_filter.py" \
    "$mdir" "$LIBMPV_SCRIPTS_ROOT/patches/video/mpv_darwin_video.exports" "$PREFIX"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/shared/patch_optional_deps.py" "$mdir/meson.build"
  python3 "$LIBMPV_SCRIPTS_ROOT/patches/mpv/shared/patch_strip_env.py" "$mdir"
  # mpv 0.42.0 compiles player/clipboard/clipboard-mac.m under features['cocoa']
  # even with -Dswift-build=disabled, where osdep/mac/swift.h is not generated.
  python3 - "$mdir" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
mb = root / "meson.build"
t = mb.read_text()
old = "                     'player/clipboard/clipboard-mac.m')\n"
assert old in t, "clipboard-mac.m entry not found in meson.build"
mb.write_text(t.replace(old, "                     )\n", 1))
cb = root / "player/clipboard/clipboard.c"
ct = cb.read_text()
old_cb = "#if HAVE_COCOA\n    &clipboard_backend_mac,\n#endif"
assert old_cb in ct, "HAVE_COCOA clipboard_backend_mac guard not found"
cb.write_text(ct.replace(old_cb, "#if HAVE_COCOA && HAVE_SWIFT\n    &clipboard_backend_mac,\n#endif", 1))
ab = root / "osdep/mac/app_bridge.m"
abt = ab.read_text()
marker = "int cocoa_main(int argc, char *argv[])\n{\n    return [(Application *)[Application sharedApplication] main:argc :argv];\n}\n#endif"
stubs = (
    "int cocoa_main(int argc, char *argv[])\n{\n"
    "    return [(Application *)[Application sharedApplication] main:argc :argv];\n}\n"
    "#else\n"
    "void cocoa_init_media_keys(void) {}\n"
    "void cocoa_uninit_media_keys(void) {}\n"
    "void cocoa_set_input_context(struct input_ctx *input_context) { (void)input_context; }\n"
    "void cocoa_set_mpv_handle(struct mpv_handle *ctx) { (void)ctx; }\n"
    "void cocoa_init_cocoa_cb(void) {}\n"
    "int cocoa_main(int argc, char *argv[]) { (void)argc; (void)argv; return 0; }\n"
    "#endif"
)
assert marker in abt, "app_bridge.m HAVE_SWIFT end marker not found"
ab.write_text(abt.replace(marker, stubs, 1))
# Without HAVE_SWIFT, cocoa_set_mpv_handle() is a no-op; creating the strong
# "mac" client in player/main.c leaves an uninitialized client forever, stalling
# mp_clients_all_initialized() ("Waiting for scripts...") and mpv_terminate_destroy().
pm = root / "player/main.c"
pmt = pm.read_text()
old_pm = (
    "#if HAVE_COCOA\n"
    '    mpv_handle *ctx = mp_new_client(mpctx->clients, "mac");\n'
    "    cocoa_set_mpv_handle(ctx);\n"
    "#endif"
)
assert old_pm in pmt, "HAVE_COCOA cocoa_set_mpv_handle block not found in player/main.c"
pm.write_text(pmt.replace(old_pm, old_pm.replace("#if HAVE_COCOA", "#if HAVE_COCOA && HAVE_SWIFT", 1), 1))
PY

  local gpl_flag="false"; [[ "$VIDEO_ENABLE_X264" == "1" ]] && gpl_flag="true"
  local bdir="$BUILD_DIR/build/mpv-$ARCH"; rm -rf "$bdir"; mkdir -p "$bdir"
  apple_meson_setup "$bdir" "$mdir" \
    --prefix="$PREFIX" --buildtype=release --default-library=shared \
    "$(write_meson_machine "$PREFIX")" \
    -Db_lto=false -Doptimization=s -Dauto_features=disabled \
    -Dgpl="$gpl_flag" -Dlibmpv=true -Dcplayer=false -Dbuild-date=false -Dtests=false \
    -Dswift-build=disabled -Dzlib=enabled -Diconv=enabled -Dlua=enabled \
    -Dgl=enabled -Dcocoa=enabled -Dgl-cocoa=enabled -Dvideotoolbox-gl=enabled \
    -Davfoundation=enabled -Dcoreaudio=enabled
  assert_define "$bdir/config.h" "HAVE_GL" "1"
  assert_define "$bdir/config.h" "HAVE_COCOA" "1"
  assert_define "$bdir/config.h" "HAVE_LUA" "1"
  assert_define "$bdir/config.h" "HAVE_LIBASS" "1"
  ninja -C "$bdir" -j"$JOBS" install

  local out="$BUILD_ROOT/libmpv_macos-$ARCH.dylib"
  cp -L "$PREFIX/lib/libmpv.dylib" "$out"
  chmod +w "$out"
  install_name_tool -id "@rpath/libmpv.framework/libmpv" "$out"
  apple_sign "$out"
  local sz mpvn
  sz=$(stat -f%z "$out")
  mpvn=$(nm -gU "$out" 2>/dev/null | grep -c ' T _mpv_' || true)
  (( sz > 1000000 && mpvn >= 50 )) || die "Stub macOS dylib ($ARCH): $sz bytes, $mpvn mpv_* exports"
  ok "macOS per-arch dylib ($ARCH): $sz bytes, $mpvn mpv_* exports ✓"
}

assemble_xcframework() {
  local xcfw="$OUTPUT_DIR/libmpv.xcframework"
  rm -rf "$xcfw"
  local universal="$BUILD_ROOT/libmpv_universal.dylib"
  local lipo_args=()
  for arch in $ARCHS; do lipo_args+=("$BUILD_ROOT/libmpv_macos-$arch.dylib"); done
  if [[ ${#lipo_args[@]} -eq 1 ]]; then cp "${lipo_args[0]}" "$universal"; else lipo -create "${lipo_args[@]}" -output "$universal"; fi
  strip -x "$universal"

  local fw="$BUILD_ROOT/libmpv.framework_macos/libmpv.framework"
  local ver="$fw/Versions/A"
  rm -rf "$fw"; mkdir -p "$ver/Headers" "$ver/Modules" "$ver/Resources"
  cp "$universal" "$ver/libmpv"; chmod +w "$ver/libmpv"
  install_name_tool -id "@rpath/libmpv.framework/libmpv" "$ver/libmpv"
  apple_sign "$ver/libmpv"
  local first_arch="${ARCHS%% *}"
  cp -r "$BUILD_ROOT/$first_arch/prefix/include/mpv/"* "$ver/Headers/"
  rm -f "$ver/Headers/render_d3d11.h"
  cat > "$ver/Modules/module.modulemap" <<'EOF'
framework module libmpv {
  header "client.h"
  header "render.h"
  header "render_gl.h"
  header "stream_cb.h"
  export *
}
EOF
  apple_write_info_plist "$ver/Resources/Info.plist" LSMinimumSystemVersion "$MACOS_MIN"
  apple_write_privacy_manifest "$ver/Resources/PrivacyInfo.xcprivacy"
  ln -s A "$fw/Versions/Current"
  ln -s Versions/Current/libmpv "$fw/libmpv"
  ln -s Versions/Current/Headers "$fw/Headers"
  ln -s Versions/Current/Modules "$fw/Modules"
  ln -s Versions/Current/Resources "$fw/Resources"

  local total_syms; total_syms="$(nm -gU "$fw/libmpv" 2>/dev/null | grep -c ' T ' || true)"
  (( total_syms <= 200 )) || die "Export-filter regression: $total_syms exported T symbols"
  local ext; ext="$(otool -L "$fw/libmpv" | grep -E '/opt/homebrew|/usr/local' || true)"
  [[ -z "$ext" ]] || die "Unexpected Homebrew/local dylib dependency: $ext"

  xcodebuild -create-xcframework -framework "$fw" -output "$xcfw"
  codesign -s - --force --deep "$xcfw" 2>/dev/null || true

  local out_zip="$RELEASE_DIR/libmpv_${VIDEO_VARIANT}_macos.xcframework.zip"
  rm -f "$out_zip"
  (cd "$OUTPUT_DIR" && zip -y -qr "$out_zip" "libmpv.xcframework")

  local commit="${SOURCE_COMMIT:-$(git -c safe.directory='*' -C "$LIBMPV_SCRIPTS_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)}"
  local src_dir="$BUILD_ROOT/$first_arch/src"
  local lic_zip="$RELEASE_DIR/licenses-${VIDEO_VARIANT}-macos.zip"
  local LIC_ARGS=(
    --root "$LIBMPV_SCRIPTS_ROOT" --src "$src_dir" --out-dir "$BUILD_ROOT/licenses-stage"
    --zip "$lic_zip" --target "macos" --variant "$VIDEO_VARIANT" --commit "$commit"
    --license "$VIDEO_LICENSE" --lua-version "$LUA_VERSION"
    --component "mpv|${MPV_VERSION}|$([[ "$VIDEO_ENABLE_X264" == "1" ]] && echo GPL-2.0-or-later || echo LGPL-2.1-or-later)|mpv-${first_arch}|$([[ "$VIDEO_ENABLE_X264" == "1" ]] && echo LICENSE.GPL,Copyright || echo LICENSE.LGPL,Copyright)"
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

  python3 - "$RELEASE_DIR/build_${VIDEO_VARIANT}_macos.json" "$VIDEO_VARIANT" "$LIBMPV_RELEASE" \
    "$commit" "$VIDEO_LICENSE" "$MPV_VERSION" "$FFMPEG_VERSION" "$LUA_VERSION" "$MACOS_MIN" \
    "$ARCHS" "$VIDEO_ENABLE_X264" "$out_zip" "$lic_zip" <<'PY'
import hashlib, json, pathlib, sys
out, variant, rel, commit, lic, mpv, ff, lua, min_os, archs, x264, arc, lzip = sys.argv[1:]
def info(p):
    fp = pathlib.Path(p)
    return {"name": fp.name, "size": fp.stat().st_size, "sha256": hashlib.sha256(fp.read_bytes()).hexdigest()}
rec = {
    "schema_version": 1,
    "profile": "video",
    "variant": variant,
    "release": rel,
    "target": "macos",
    "source_commit": commit,
    "license": lic,
    "versions": {"mpv": mpv, "ffmpeg": ff, "lua": lua, "min_macos": min_os},
    "archs": archs.split(),
    "flags": {"x264": x264 == "1", "videotoolbox": True, "gl_cocoa": True, "gpl": x264 == "1"},
    "artifacts": {"xcframework_zip": info(arc), "licenses": info(lzip)},
}
pathlib.Path(out).write_text(json.dumps(rec, indent=2) + "\n")
print(f"Wrote build record: {out}")
PY
  ok "MACOS VIDEO build complete: $out_zip (symbols=$total_syms)"
}

apple_check_tools meson ninja nasm cmake pkg-config python3 autoconf automake libtool git xcodebuild
apple_toolchain_notes macosx
for arch in $ARCHS; do
  case "$arch" in arm64|x86_64) ;; *) die "Unsupported macOS arch: $arch" ;; esac
  ARCH="$arch"
  BUILD_DIR="$BUILD_ROOT/$ARCH"
  PREFIX="$BUILD_DIR/prefix"
  mkdir -p "$BUILD_DIR/src" "$BUILD_DIR/build" "$PREFIX/include" "$PREFIX/lib/pkgconfig"
  log "═══ macOS VIDEO slice: $ARCH (variant=$VIDEO_VARIANT, x264=$VIDEO_ENABLE_X264) ═══"
  build_arch
done
assemble_xcframework
