#!/usr/bin/env bash
# Video profile FFmpeg & mpv configuration (Android pilot).
# Sourced by scripts/video/build_android_video.sh.
# Strictly isolated from scripts/shared/_audio_only.sh.

VIDEO_ENABLE_X264="${VIDEO_ENABLE_X264:-1}"
VIDEO_ENABLE_LIBSMB2="${VIDEO_ENABLE_LIBSMB2:-0}"
VIDEO_ENABLE_RUBBERBAND="${VIDEO_ENABLE_RUBBERBAND:-0}"
VIDEO_ENABLE_VULKAN="${VIDEO_ENABLE_VULKAN:-1}"
VIDEO_VARIANT="${VIDEO_VARIANT:-$([[ "$VIDEO_ENABLE_X264" == "1" ]] && echo "video" || echo "video-nox264")}"

# Pinned extra dependency versions/commits (in addition to _versions.sh)
LUA_VERSION="${LUA_VERSION:-5.2.4}"
DAV1D_COMMIT="${DAV1D_COMMIT:-676a864a11af2c0522e1f992e770589543894686}"
X264_COMMIT="${X264_COMMIT:-023112c6f2f575c72e9f26274d183b70996fb542}"
LCMS2_COMMIT="${LCMS2_COMMIT:-5176347635785e53ee5cee92328f76fda766ecc6}"
MEDIA_KIT_HELPER_COMMIT="${MEDIA_KIT_HELPER_COMMIT:-b768ce102cfa9b5ddec618bb939d689d1b0899fa}"

# Video + Audio decoders (no Apple *_at)
VIDEO_DECODERS=""
VIDEO_DECODERS+="h264,hevc,vp8,vp9,flv,h263,h263i,h263p,mpeg1video,mpeg2video,mpeg4,msmpeg4v2,msmpeg4v3,wmv1,wmv2,wmv3,vc1"
VIDEO_DECODERS+=",mjpeg,png,webp,gif,bmp,rawvideo,wrapped_avframe,libdav1d,av1"
VIDEO_DECODERS+=",h264_mediacodec,hevc_mediacodec,av1_mediacodec,vp8_mediacodec,vp9_mediacodec,mpeg4_mediacodec"
# Audio decoders (mirrors upstream AUDIO_DECODERS minus Apple *_at)
VIDEO_DECODERS+=",aac,aac_latm,ac3,eac3,dca,opus,vorbis,mp1,mp1float,mp2,mp2float,mp3,mp3float,mp3adu,mp3adufloat,mp3on4,mp3on4float"
VIDEO_DECODERS+=",cook,sipr,ralf,speex,nellymoser,gsm,gsm_ms,atrac3,atrac3p,atrac9,mpc7,mpc8,wmav1,wmav2,wmapro,wmavoice"
VIDEO_DECODERS+=",alac,flac,ape,tta,wavpack,wmalossless,mlp,truehd,shorten,s302m"
VIDEO_DECODERS+=",dsd_lsbf,dsd_lsbf_planar,dsd_msbf,dsd_msbf_planar"
VIDEO_DECODERS+=",adpcm_ima_qt,adpcm_ima_wav,adpcm_ms"
VIDEO_DECODERS+=",pcm_alaw,pcm_mulaw,pcm_vidc,pcm_bluray,pcm_dvd,pcm_lxf,pcm_s24daud,pcm_f16le,pcm_f24le,pcm_f32be,pcm_f32le,pcm_f64be,pcm_f64le"
VIDEO_DECODERS+=",pcm_s8,pcm_s8_planar,pcm_s16be,pcm_s16be_planar,pcm_s16le,pcm_s16le_planar,pcm_s24be,pcm_s24le,pcm_s24le_planar,pcm_s32be,pcm_s32le,pcm_s32le_planar,pcm_s64be,pcm_s64le"
VIDEO_DECODERS+=",pcm_u8,pcm_u16be,pcm_u16le,pcm_u24be,pcm_u24le,pcm_u32be,pcm_u32le"
# Subtitles
VIDEO_DECODERS+=",ass,ssa,subrip,srt,webvtt,movtext,pgssub,dvdsub,dvbsub"

VIDEO_PARSERS="h264,hevc,av1,vp8,vp9,h263,mpeg4video,mpegvideo,mjpeg,png,bmp,webp,aac,aac_latm,ac3,cook,dca,flac,mpegaudio,opus,vorbis"
VIDEO_BSFS="h264_mp4toannexb,hevc_mp4toannexb,av1_frame_merge,av1_metadata,vp9_superframe,vp9_metadata,h264_metadata,hevc_metadata,aac_adtstoasc,extract_extradata,filter_units,null,setts"

# T12 stream-record (FLV->MKV/FLV, HLS->MKV/MPEG-TS) + T11 transcode (MP4) + screenshot/spdif
VIDEO_MUXERS="matroska,flv,mpegts,mp4,mov,webm,spdif,null,image2,rawvideo"

# T11 encoders (libx264 gated by VIDEO_ENABLE_X264 for T11 negative control)
VIDEO_ENCODERS="aac,mjpeg,png,rawvideo,wrapped_avframe,pcm_s16le,pcm_f32le"
if [[ "$VIDEO_ENABLE_X264" == "1" ]]; then
  VIDEO_ENCODERS+=",libx264"
fi

# Audio filters (includes loudnorm, dynaudnorm, aresample, equalizer, alimiter, acompressor, etc.)
# plus essential video/encode/sync filters.
VIDEO_FILTERS=""
VIDEO_FILTERS+="acompressor,alimiter,agate,adrc,compand,mcompand,dynaudnorm,speechnorm,deesser,adynamicequalizer,adynamicsmooth,apsyclip,asoftclip,acrusher,crystalizer,aexciter"
VIDEO_FILTERS+=",equalizer,anequalizer,superequalizer,firequalizer,bass,treble,highpass,lowpass,highshelf,lowshelf,tiltshelf,bandpass,bandreject,allpass,biquad,aiir,atilt,asubboost,asubcut,asupercut,asuperpass,asuperstop,aemphasis"
VIDEO_FILTERS+=",stereotools,stereowiden,extrastereo,crossfeed,haas,surround,earwax,pan,channelmap,virtualbass,dialoguenhance,adecorrelate"
VIDEO_FILTERS+=",atempo,asetrate,aresample,aformat,adelay,apad,compensationdelay,afade,aphaseshift,afreqshift"
VIDEO_FILTERS+=",aecho,chorus,flanger,aphaser,apulsator,tremolo,vibrato"
VIDEO_FILTERS+=",afftdn,afwtdn,anlmdn,arnndn,adeclick,adeclip,adenorm,aderivative,aintegral,dcshift,hdcd,silenceremove"
VIDEO_FILTERS+=",loudnorm,ebur128,drmeter,aeval,afftfilt,acontrast,amovie,afir,headphone,asplit,amix"
VIDEO_FILTERS+=",volume,volumedetect,astats,anull,acopy,asetpts,asettb,atrim"
VIDEO_FILTERS+=",scale,format,fps,setpts,null,copy,vflip,hflip,transpose,overlay,crop,pad,nullsink,anullsink"

VIDEO_PROTOCOLS="file,http,https,httpproxy,tcp,udp,rtp,tls,data,pipe,async,cache,crypto,subfile,rtmp,rtmps,rtmpt,rtmpts,ffrtmphttp"
[[ "$VIDEO_ENABLE_LIBSMB2" == "1" ]] && VIDEO_PROTOCOLS+=",libsmb2"

if [[ "$VIDEO_ENABLE_X264" == "1" || "$VIDEO_ENABLE_RUBBERBAND" == "1" ]]; then
  VIDEO_LICENSE="GPL-3.0-or-later"
else
  VIDEO_LICENSE="LGPL-3.0-or-later"
fi

video_ffmpeg_common_args() {
  local extra=()
  if [[ "$VIDEO_ENABLE_X264" == "1" ]]; then
    extra+=(--enable-gpl --enable-libx264)
  else
    extra+=(--disable-gpl)
  fi
  [[ "$VIDEO_ENABLE_LIBSMB2" == "1" ]] && extra+=(--enable-libsmb2)
  [[ "$VIDEO_ENABLE_RUBBERBAND" == "1" ]] && extra+=(--enable-librubberband)
  cat <<EOF
--enable-static
--disable-shared
--disable-programs
--disable-doc
--disable-debug
--disable-stripping
--disable-nonfree
--enable-version3
--enable-avcodec
--enable-avfilter
--enable-avformat
--enable-avutil
--enable-swresample
--enable-swscale
--disable-avdevice
--disable-protocols
--enable-protocol=${VIDEO_PROTOCOLS}
--enable-demuxers
--disable-decoders
--enable-decoder=${VIDEO_DECODERS}
--disable-encoders
--enable-encoder=${VIDEO_ENCODERS}
--disable-muxers
--enable-muxer=${VIDEO_MUXERS}
--disable-filters
--enable-filter=${VIDEO_FILTERS}
--disable-parsers
--enable-parser=${VIDEO_PARSERS}
--disable-bsfs
--enable-bsf=${VIDEO_BSFS}
--disable-outdevs
--disable-indevs
--enable-zlib
--enable-bzlib
--enable-lzma
--disable-iconv
--enable-network
--enable-libxml2
--enable-libdav1d
--enable-openssl
--disable-mbedtls
--disable-sdl2
--disable-xlib
--disable-libdrm
--disable-vaapi
--disable-vdpau
--disable-vulkan
--enable-jni
--enable-mediacodec
--enable-hwaccels
--enable-optimizations
--enable-runtime-cpudetect
--pkg-config-flags=--static
${extra[*]}
EOF
}

_v_upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }

verify_video_ffmpeg_config() {
  local dir="$1"
  local cfg="$dir/config.h"
  local cmp="$dir/config_components.h"
  [[ -f "$cfg" && -f "$cmp" ]] || die "verify_video_ffmpeg_config: missing config.h/config_components.h in $dir"
  log "Auditing VIDEO FFmpeg config (variant=$VIDEO_VARIANT, x264=$VIDEO_ENABLE_X264)..."

  assert_define "$cfg" "CONFIG_VERSION3" "1"
  assert_define "$cfg" "CONFIG_NONFREE" "0"
  assert_define "$cfg" "CONFIG_OPENSSL" "1"
  assert_define "$cfg" "CONFIG_LIBXML2" "1"
  assert_define "$cfg" "CONFIG_LIBDAV1D" "1"
  assert_define "$cfg" "CONFIG_JNI" "1"
  assert_define "$cfg" "CONFIG_MEDIACODEC" "1"
  assert_define "$cfg" "CONFIG_SWSCALE" "1"

  if [[ "$VIDEO_ENABLE_X264" == "1" ]]; then
    assert_define "$cfg" "CONFIG_GPL" "1"
    assert_define "$cfg" "CONFIG_LIBX264" "1"
    assert_define "$cmp" "CONFIG_LIBX264_ENCODER" "1"
  else
    assert_define "$cfg" "CONFIG_LIBX264" "0"
    assert_define "$cmp" "CONFIG_LIBX264_ENCODER" "0"
    assert_define "$cmp" "CONFIG_H264_MEDIACODEC_ENCODER" "0"
  fi

  local tok
  for tok in h264 hevc libdav1d av1 vp8 vp9 h264_mediacodec hevc_mediacodec av1_mediacodec aac opus flac mp3; do
    assert_define "$cmp" "CONFIG_$(_v_upper "$tok")_DECODER" "1"
  done
  for tok in h264 hevc av1 vp9 aac opus; do
    assert_define "$cmp" "CONFIG_$(_v_upper "$tok")_PARSER" "1"
  done
  for tok in matroska flv mpegts mp4 mov spdif; do
    assert_define "$cmp" "CONFIG_$(_v_upper "$tok")_MUXER" "1"
  done
  for tok in aac mjpeg png rawvideo wrapped_avframe; do
    assert_define "$cmp" "CONFIG_$(_v_upper "$tok")_ENCODER" "1"
  done
  for tok in loudnorm dynaudnorm aresample equalizer alimiter acompressor scale format; do
    assert_define "$cmp" "CONFIG_$(_v_upper "$tok")_FILTER" "1"
  done
  for tok in h264_mp4toannexb hevc_mp4toannexb aac_adtstoasc extract_extradata; do
    assert_define "$cmp" "CONFIG_$(_v_upper "$tok")_BSF" "1"
  done
  for tok in flv hls dash matroska mov mpegts; do
    assert_define "$cmp" "CONFIG_$(_v_upper "$tok")_DEMUXER" "1"
  done
  for tok in https tls httpproxy rtmp; do
    assert_define "$cmp" "CONFIG_$(_v_upper "$tok")_PROTOCOL" "1"
  done
  ok "VIDEO FFmpeg config audit passed ($VIDEO_VARIANT)"
}

verify_video_mpv_config() {
  local dir="$1"
  local cfg="$dir/config.h"
  [[ -f "$cfg" ]] || die "verify_video_mpv_config: missing $cfg"
  log "Auditing VIDEO mpv config.h..."
  assert_define "$cfg" "HAVE_LIBPLACEBO" "1"
  assert_define "$cfg" "HAVE_LIBASS" "1"
  assert_define "$cfg" "HAVE_LUA" "1"
  assert_define "$cfg" "HAVE_GL" "1"
  assert_define "$cfg" "HAVE_EGL_ANDROID" "1"
  assert_define "$cfg" "HAVE_ANDROID_MEDIA_NDK" "1"
  assert_define "$cfg" "HAVE_AUDIOTRACK" "1"
  assert_define "$cfg" "HAVE_AAUDIO" "1"
  assert_define "$cfg" "HAVE_OPENSLES" "1"
  assert_define "$cfg" "HAVE_ZLIB" "1"
  assert_define "$cfg" "HAVE_LIBCURL" "0"
  if [[ "$VIDEO_ENABLE_VULKAN" == "1" ]]; then
    assert_define "$cfg" "HAVE_VULKAN" "1"
  fi
  if [[ "$VIDEO_ENABLE_X264" == "1" ]]; then
    assert_define "$cfg" "HAVE_GPL" "1"
  else
    assert_define "$cfg" "HAVE_GPL" "0"
  fi
  ok "VIDEO mpv config audit passed ($VIDEO_VARIANT)"
}
