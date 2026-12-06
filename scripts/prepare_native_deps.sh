#!/usr/bin/env bash
# Hydrates pinned third-party native dependencies dynamically (not stored in git),
# applies local patches, verifies SHA-256 checksums, and builds 16 KB-aligned
# Android Rust JNI libraries.
#
# Usage:
#   ./scripts/prepare_native_deps.sh          # Hydrate/patch/build if missing or patch changed
#   ./scripts/prepare_native_deps.sh --force  # Force clean re-hydration and rebuild

set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
  printf "\033[1;31m[error]\033[0m Run this script as your normal user (not root).\n" >&2
  exit 1
fi

FORCE=0
if [[ "${1:-}" == "--force" ]]; then
  FORCE=1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_DIR="$ROOT_DIR/app"
THIRD_PARTY_DIR="$APP_DIR/third_party"
PATCH_FILE="$SCRIPT_DIR/patches/pdf_oxide_streaming.patch"
JNI_LIBS_DIR="$APP_DIR/android/app/src/main/jniLibs"
PDFIUM_INC_DIR="$APP_DIR/android/app/src/main/cpp/include"

PUB_CACHE_DIR="${PUB_CACHE:-$HOME/.pub-cache}"
PDF_MANIPULATOR_PKG="$PUB_CACHE_DIR/hosted/pub.dev/pdf_manipulator-6.0.9"
DART_BIN="${DART_BIN:-$(command -v dart || echo "$HOME/development/flutter/bin/dart")}"
ANDROID_HOME="${ANDROID_HOME:-$HOME/Android/Sdk}"
ANDROID_NDK_HOME="${ANDROID_NDK_HOME:-$ANDROID_HOME/ndk/28.2.13676358}"

PDFIUM_RELEASE="chromium%2F8125"
PDFIUM_SHA_ARM="ac4ac5319ded88ba5d885747a6b2641e7f712c9797de0770465104abe4dbf7da"
PDFIUM_SHA_ARM64="0495e57163429937caaee1bdd9b07924a7098dbd51d1b97645d124e349f097b4"
PDFIUM_SHA_X64="bd68707f29f2316c20f9d5c793b8731796a4a65408ac4d3c30bc606390354e41"

log() {
  printf "\n\033[1;34m[native-deps]\033[0m %s\n" "$1"
}

# ------------------------------------------------------------------------------
# 1. Hydrate & patch pdf_oxide + tiny_skia (reproducible pinned source)
# ------------------------------------------------------------------------------
PATCH_SHA="$(sha256sum "$PATCH_FILE" | awk '{print $1}')"
STAMP_FILE="$THIRD_PARTY_DIR/pdf_oxide/.patched_wave1"
NEED_RUST_REBUILD=0

if [[ "$FORCE" -eq 1 ]] || [[ ! -f "$STAMP_FILE" ]] || [[ "$(cat "$STAMP_FILE" 2>/dev/null || true)" != "$PATCH_SHA" ]]; then
  if [[ ! -d "$PDF_MANIPULATOR_PKG/vendor/pdf_oxide" ]]; then
    log "pdf_manipulator 6.0.9 not found in $PUB_CACHE_DIR; hydrating via dart pub get..."
    (cd "$ROOT_DIR/tools/spikes/pdf_manipulator_gate1" && "$DART_BIN" pub get)
  fi

  log "Hydrating pdf_oxide + tiny_skia into app/third_party/..."
  rm -rf "$THIRD_PARTY_DIR/pdf_oxide" "$THIRD_PARTY_DIR/tiny_skia"
  mkdir -p "$THIRD_PARTY_DIR/pdf_oxide" "$THIRD_PARTY_DIR/tiny_skia"

  VENDOR_SRC="$PDF_MANIPULATOR_PKG/vendor"
  cp "$VENDOR_SRC/pdf_oxide/Cargo.toml" \
     "$VENDOR_SRC/pdf_oxide/build.rs" \
     "$VENDOR_SRC/pdf_oxide/LICENSE-MIT" \
     "$VENDOR_SRC/pdf_oxide/LICENSE-APACHE" \
     "$VENDOR_SRC/pdf_oxide/NOTICE" \
     "$THIRD_PARTY_DIR/pdf_oxide/"
  cp -r "$VENDOR_SRC/pdf_oxide/src" "$THIRD_PARTY_DIR/pdf_oxide/src"

  cp "$VENDOR_SRC/tiny_skia/Cargo.toml" \
     "$VENDOR_SRC/tiny_skia/LICENSE" \
     "$THIRD_PARTY_DIR/tiny_skia/"
  cp -r "$VENDOR_SRC/tiny_skia/src" "$THIRD_PARTY_DIR/tiny_skia/src"
  cp -r "$VENDOR_SRC/tiny_skia/path" "$THIRD_PARTY_DIR/tiny_skia/path"

  log "Applying scripts/patches/pdf_oxide_streaming.patch..."
  patch -d "$THIRD_PARTY_DIR/pdf_oxide" -p1 --batch < "$PATCH_FILE"
  printf "%s\n" "$PATCH_SHA" > "$STAMP_FILE"
  NEED_RUST_REBUILD=1
else
  log "app/third_party/pdf_oxide already hydrated and patched ($PATCH_SHA)."
fi

# ------------------------------------------------------------------------------
# 2. Hydrate pinned chromium/8125 libpdfium.so + headers (SHA-256 verified)
# ------------------------------------------------------------------------------
PDFIUM_STAMP="$PDFIUM_INC_DIR/.pdfium_chromium_8125"
if [[ "$FORCE" -eq 1 ]] || \
   [[ ! -f "$PDFIUM_STAMP" ]] || \
   [[ ! -f "$JNI_LIBS_DIR/arm64-v8a/libpdfium.so" ]] || \
   [[ ! -f "$JNI_LIBS_DIR/armeabi-v7a/libpdfium.so" ]] || \
   [[ ! -f "$JNI_LIBS_DIR/x86_64/libpdfium.so" ]]; then
  TMP_PDFIUM="$(mktemp -d /tmp/pdfium_hydrate_XXXXXX)"
  trap 'rm -rf "$TMP_PDFIUM"' EXIT

  fetch_pdfium_abi() {
    local tgz_name="$1"
    local expected_sha="$2"
    local abi_dir="$3"
    local copy_headers="$4"

    log "Downloading $tgz_name ($PDFIUM_RELEASE)..."
    if ! curl -fsSL --retry 3 --retry-delay 2 -o "$TMP_PDFIUM/$tgz_name" \
      "https://github.com/bblanchon/pdfium-binaries/releases/download/$PDFIUM_RELEASE/$tgz_name"; then
      echo "ERROR: curl download failed for $tgz_name" >&2
      rm -f "$TMP_PDFIUM/$tgz_name"
      exit 1
    fi
    if ! printf "%s  %s\n" "$expected_sha" "$TMP_PDFIUM/$tgz_name" | sha256sum -c -; then
      echo "ERROR: sha256 mismatch for $tgz_name (size: $(wc -c < "$TMP_PDFIUM/$tgz_name" 2>/dev/null || echo unknown), actual: $(sha256sum "$TMP_PDFIUM/$tgz_name" 2>/dev/null || true))" >&2
      exit 1
    fi

    mkdir -p "$TMP_PDFIUM/$abi_dir" "$JNI_LIBS_DIR/$abi_dir"
    tar -xzf "$TMP_PDFIUM/$tgz_name" -C "$TMP_PDFIUM/$abi_dir"
    cp "$TMP_PDFIUM/$abi_dir/lib/libpdfium.so" "$JNI_LIBS_DIR/$abi_dir/libpdfium.so"

    if [[ "$copy_headers" -eq 1 ]]; then
      rm -rf "$PDFIUM_INC_DIR"
      mkdir -p "$PDFIUM_INC_DIR"
      cp "$TMP_PDFIUM/$abi_dir/include/"*.h "$PDFIUM_INC_DIR/"
    fi
  }

  fetch_pdfium_abi "pdfium-android-arm64.tgz" "$PDFIUM_SHA_ARM64" "arm64-v8a" 1
  fetch_pdfium_abi "pdfium-android-arm.tgz" "$PDFIUM_SHA_ARM" "armeabi-v7a" 0
  fetch_pdfium_abi "pdfium-android-x64.tgz" "$PDFIUM_SHA_X64" "x86_64" 0
  printf "%s\n" "$PDFIUM_RELEASE" > "$PDFIUM_STAMP"
else
  log "Pinned chromium/8125 libpdfium.so + headers already hydrated."
fi

# ------------------------------------------------------------------------------
# 3. Build 16 KB-aligned libpdf_poc_rust.so across Android ABIs
# ------------------------------------------------------------------------------
if [[ "$NEED_RUST_REBUILD" -eq 1 ]] || \
   [[ "$FORCE" -eq 1 ]] || \
   [[ ! -f "$JNI_LIBS_DIR/arm64-v8a/libpdf_poc_rust.so" ]] || \
   [[ ! -f "$JNI_LIBS_DIR/armeabi-v7a/libpdf_poc_rust.so" ]] || \
   [[ ! -f "$JNI_LIBS_DIR/x86_64/libpdf_poc_rust.so" ]]; then
  export PATH="$HOME/.cargo/bin:$PATH"
  export ANDROID_NDK_HOME
  log "Building libpdf_poc_rust.so with cargo ndk (NDK: $ANDROID_NDK_HOME)..."
  (
    cd "$APP_DIR/rust_poc"
    cargo ndk -t arm64-v8a -t x86_64 -t armeabi-v7a -P 31 -o "$JNI_LIBS_DIR" build --release --features android-jni
  )
  # pdf_oxide is statically linked into libpdf_poc_rust.so; remove redundant cdylib copies.
  rm -f "$JNI_LIBS_DIR"/*/libpdf_oxide.so
else
  log "libpdf_poc_rust.so already built for all ABIs."
fi

# ------------------------------------------------------------------------------
# 4. Verify 16 KB ELF alignment (ALIGN 0x4000) across hydrated .so binaries
# ------------------------------------------------------------------------------
log "Verifying 16 KB ELF LOAD segment alignment (readelf -l)..."
for abi in arm64-v8a x86_64; do
  for so in "$JNI_LIBS_DIR/$abi/libpdfium.so" "$JNI_LIBS_DIR/$abi/libpdf_poc_rust.so"; do
    if readelf -l "$so" | grep -A1 "LOAD" | grep -qE "0x4000|0x10000"; then
      printf "  OK (16 KB aligned): %s\n" "$so"
    else
      printf "  FAIL (missing 16 KB alignment): %s\n" "$so" >&2
      exit 1
    fi
  done
done

log "Native dependencies ready!"
