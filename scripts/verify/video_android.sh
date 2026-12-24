#!/usr/bin/env bash
# T02 Video Android ARM64 artifact verifier (with built-in negative tests).
# Usage:
#   video_android.sh [--expect-nox264] <jar> [build_record.json]
#   video_android.sh --test-negatives <jar> <build_record.json>

set -euo pipefail

EXPECT_NOX264=0
TEST_NEG=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --expect-nox264) EXPECT_NOX264=1; shift ;;
    --test-negatives) TEST_NEG=1; shift ;;
    *) break ;;
  esac
done

JAR="${1:?missing jar path}"
RECORD="${2:-}"
NDK_ROOT="${ANDROID_NDK_ROOT:-$HOME/work/ndk/android-ndk-r30}"
TC="$NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin"
READELF="${TC}/llvm-readelf"
NM="${TC}/llvm-nm"
OBJDUMP="${TC}/llvm-objdump"

FAILS=0
pass() { printf "  [PASS] %s\n" "$*"; }
fail() { printf "  [FAIL] %s\n" "$*" >&2; FAILS=$((FAILS + 1)); }

verify_jar() {
  local jar="$1" rec="$2" expect_nox264="$3"
  FAILS=0
  local tmp; tmp="$(mktemp -d)"
  trap "rm -rf '$tmp'" RETURN

  echo "=== Verifying Video JAR: $jar ==="
  [[ -s "$jar" ]] || { fail "JAR missing or empty: $jar"; return 1; }

  # 1. SHA-256 check against build record
  if [[ -n "$rec" && -f "$rec" ]]; then
    local got_sha want_sha
    got_sha="$(sha256sum "$jar" | awk '{print $1}')"
    want_sha="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["artifacts"]["jar"]["sha256"])' "$rec")"
    if [[ "$got_sha" == "$want_sha" ]]; then pass "JAR SHA-256 matches build record ($got_sha)"
    else fail "JAR SHA-256 mismatch: got=$got_sha want=$want_sha"; fi
  fi

  # 2. Layout check: strictly lib/arm64-v8a/{libmediakitandroidhelper.so,libmpv.so}
  local entries
  entries="$(unzip -Z1 "$jar" | sort | tr '\n' ' ')"
  if [[ "$entries" == "lib/arm64-v8a/libmediakitandroidhelper.so lib/arm64-v8a/libmpv.so " ]]; then
    pass "JAR layout exact (2 arm64-v8a .so files)"
  else
    fail "JAR layout invalid: got [$entries]"
    return 1
  fi

  unzip -qo "$jar" -d "$tmp"
  local mpv="$tmp/lib/arm64-v8a/libmpv.so"
  local helper="$tmp/lib/arm64-v8a/libmediakitandroidhelper.so"

  # 3. Format/arch, SONAME, no DT_RELR, 16KB alignment
  local hdr; hdr="$("$READELF" -h "$mpv")"
  grep -q "ELF64" <<<"$hdr" && grep -q "AArch64" <<<"$hdr" && pass "libmpv.so is ELF64 AArch64" || fail "libmpv.so arch mismatch"

  local soname; soname="$(LC_ALL=C "$READELF" -dW "$mpv" | sed -n 's/.*(SONAME).*\[\(.*\)\].*/\1/p')"
  [[ "$soname" == "libmpv.so" ]] && pass "SONAME is libmpv.so" || fail "SONAME is '$soname', expected 'libmpv.so'"

  if LC_ALL=C "$READELF" -dW "$mpv" | grep -qE '^ *0x0*(24|6fffe000) '; then
    fail "DT_RELR present in libmpv.so"
  else
    pass "No DT_RELR in libmpv.so"
  fi

  local align_ok=1 a
  for a in $(LC_ALL=C "$READELF" -lW "$mpv" | awk '$1=="LOAD"{print $NF}'); do
    (( a >= 16384 )) || align_ok=0
  done
  (( align_ok == 1 )) && pass "libmpv.so LOAD alignment >= 16384" || fail "libmpv.so LOAD alignment < 16384"

  # 4. DT_NEEDED allowlist (no libstdc++.so!)
  local allowed='^(libc|libm|libdl|liblog|libOpenSLES|libaaudio|libandroid|libnativewindow|libmediandk|libEGL|libGLESv2|libGLESv3|libvulkan|libz)\.so$'
  local bad_needed="" d
  for d in $(LC_ALL=C "$READELF" -dW "$mpv" | sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p'); do
    grep -qE "$allowed" <<<"$d" || bad_needed+="$d "
  done
  [[ -z "$bad_needed" ]] && pass "DT_NEEDED allowlist clean" || fail "Unexpected DT_NEEDED: $bad_needed"

  # 5. Exported symbols: mpv_lavc_set_java_vm, JNI_OnLoad, no leaks
  local syms
  syms="$("$NM" -D --defined-only "$mpv" | awk '$2=="T"{print $3}')"
  grep -qx "mpv_lavc_set_java_vm" <<<"$syms" && pass "Exported: mpv_lavc_set_java_vm" || fail "Missing export: mpv_lavc_set_java_vm"
  grep -qx "JNI_OnLoad" <<<"$syms" && pass "Exported: JNI_OnLoad" || fail "Missing export: JNI_OnLoad"
  grep -qx "mpv_create" <<<"$syms" && pass "Exported: mpv_create" || fail "Missing export: mpv_create"
  local leaks
  leaks="$(grep -vE '^(mpv_|JNI_OnLoad$)' <<<"$syms" || true)"
  [[ -z "$leaks" ]] && pass "No symbol leaks from static deps" || fail "Leaked exports: $(head -n 5 <<<"$leaks" | tr '\n' ' ')"

  # 6. Helper symbols
  local hsyms
  hsyms="$("$NM" -D --defined-only "$helper" | awk '$2=="T"{print $3}')"
  for s in MediaKitAndroidHelperGetJavaVM MediaKitAndroidHelperGetFilesDir MediaKitAndroidHelperIsEmulator MediaKitAndroidHelperGetAPILevel; do
    grep -qx "$s" <<<"$hsyms" && pass "Helper exported: $s" || fail "Helper missing: $s"
  done

  # 7. JNI_OnLoad -> av_jni_set_java_vm stub check
  # Avoid early `exit` in awk downstream of LLVM tools (NDK r30 exits 74 / EX_IOERR on EPIPE).
  local jni_addr target n_insns
  jni_addr=$("$NM" -D --defined-only "$mpv" | awk '!found && $3=="JNI_OnLoad"{print "0x"$1; found=1}')
  if [[ -n "$jni_addr" ]]; then
    target=$("$OBJDUMP" -d --start-address=$((jni_addr)) --stop-address=$((jni_addr + 64)) "$mpv" | awk '!found && (/\tbl\t/ || /\tbl /){for(i=1;i<=NF;i++) if($i=="bl"){v=$(i+1); sub(/^0x/,"",v); sub(/<.*/,"",v); print "0x"v; found=1; break}}')
    if [[ -n "$target" ]]; then
      n_insns=$("$OBJDUMP" -d --start-address=$((target)) --stop-address=$((target + 256)) "$mpv" | awk '!found && /^[[:space:]]*[0-9a-f]+:/{n++; if($0 ~ /[[:space:]]ret([[:space:]]|$)/){print n; found=1}}')
      if [[ -n "$n_insns" ]] && (( n_insns >= 5 )); then
        pass "JNI_OnLoad -> av_jni_set_java_vm is real ($n_insns insns)"
      else
        fail "JNI_OnLoad target looks like a stub (${n_insns:-0} insns)"
      fi
    else
      fail "JNI_OnLoad has no branch instruction"
    fi
  fi

  # 8. Binary markers (stats.lua, codecs, filters, muxers, x264)
  local strs; strs="$(strings -a "$mpv")"
  for mk in display-stats-toggle display-page-1-toggle loudnorm dynaudnorm h264 hevc dav1d mediacodec; do
    grep -qF "$mk" <<<"$strs" && pass "Marker present: $mk" || fail "Marker missing: $mk"
  done
  if (( expect_nox264 == 1 )); then
    grep -qF "libx264" <<<"$strs" && fail "Negative control should NOT contain libx264" || pass "Negative control lacks libx264 as expected"
  else
    grep -qF "libx264" <<<"$strs" && pass "Marker present: libx264" || fail "Marker missing: libx264"
  fi

  (( FAILS == 0 ))
}

if (( TEST_NEG == 1 )); then
  echo "=== Running T02 negative tests ==="
  neg_tmp="$(mktemp -d)"
  trap "rm -rf '$neg_tmp'" EXIT

  # Neg 1: valid JAR against wrong SHA-256 record
  bad_rec="$neg_tmp/bad_sha.json"
  python3 - "$RECORD" "$bad_rec" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["artifacts"]["jar"]["sha256"] = "0" * 64
open(sys.argv[2], "w").write(json.dumps(d))
PY
  if verify_jar "$JAR" "$bad_rec" "$EXPECT_NOX264" >/dev/null 2>&1; then
    echo "  [FAIL] Negative test 1 (bad SHA-256) unexpectedly PASSED" >&2; exit 1
  else
    echo "  [PASS] Negative test 1 (bad SHA-256) correctly FAILED"
  fi

  # Neg 2: JAR missing libmediakitandroidhelper.so (with its OWN matching SHA-256)
  no_helper="$neg_tmp/no_helper.jar"
  no_helper_rec="$neg_tmp/no_helper.json"
  python3 - "$JAR" "$no_helper" "$RECORD" "$no_helper_rec" <<'PY'
import hashlib, json, sys, zipfile
src, dst, rec_in, rec_out = sys.argv[1:]
with zipfile.ZipFile(src, "r") as zi, zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED) as zo:
    for info in zi.infolist():
        if "libmediakitandroidhelper" in info.filename:
            continue
        zo.writestr(info, zi.read(info.filename))
d = json.load(open(rec_in))
d["artifacts"]["jar"]["sha256"] = hashlib.sha256(open(dst, "rb").read()).hexdigest()
open(rec_out, "w").write(json.dumps(d))
PY
  if verify_jar "$no_helper" "$no_helper_rec" "$EXPECT_NOX264" >/dev/null 2>&1; then
    echo "  [FAIL] Negative test 2 (missing helper) unexpectedly PASSED" >&2; exit 1
  else
    echo "  [PASS] Negative test 2 (missing helper) correctly FAILED"
  fi
  echo "=== Negative tests passed ==="
  exit 0
fi

verify_jar "$JAR" "$RECORD" "$EXPECT_NOX264"
