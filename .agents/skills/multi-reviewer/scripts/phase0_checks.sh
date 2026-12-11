#!/usr/bin/env bash
set -uo pipefail

# Deterministic Phase 0 checks for Offline PDF Toolbox.
# Usage: phase0_checks.sh [--dart] [--rust] [--android] [--android-gradle] [--all]

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
APP_DIR="$ROOT_DIR/app"
RUST_DIR="$APP_DIR/rust_poc"

# Augment PATH with standard local user toolchains if not already present.
for p in "$HOME/development/flutter/bin" "$HOME/flutter/bin" "$HOME/fvm/default/bin" "$HOME/.cargo/bin"; do
  if [[ -d "$p" && ":$PATH:" != *":$p:"* ]]; then
    export PATH="$p:$PATH"
  fi
done

RUN_DART=0
RUN_RUST=0
RUN_ANDROID=0
RUN_ANDROID_GRADLE=0

if [[ $# -eq 0 ]]; then
  RUN_DART=1
  RUN_RUST=1
  RUN_ANDROID=1
else
  for arg in "$@"; do
    case "$arg" in
      --dart) RUN_DART=1 ;;
      --rust) RUN_RUST=1 ;;
      --android) RUN_ANDROID=1 ;;
      --android-gradle) RUN_ANDROID=1; RUN_ANDROID_GRADLE=1 ;;
      --all) RUN_DART=1; RUN_RUST=1; RUN_ANDROID=1 ;;
      *) echo "Unknown flag: $arg" >&2; exit 2 ;;
    esac
  done
fi

FAILURES=0

run_check() {
  local label="$1"
  local workdir="$2"
  shift 2
  echo "=== [Phase0] $label ==="
  if (cd "$workdir" && "$@"); then
    echo "[PASS] $label"
  else
    echo "[FAIL] $label"
    FAILURES=$((FAILURES + 1))
  fi
}

if [[ "$RUN_DART" -eq 1 && -d "$APP_DIR" ]]; then
  if command -v flutter >/dev/null 2>&1; then
    run_check "flutter analyze" "$APP_DIR" flutter analyze --no-pub
  else
    echo "[SKIP] flutter analyze (flutter not on PATH)"
  fi
  if command -v dart >/dev/null 2>&1; then
    run_check "dart format check" "$APP_DIR" dart format --output=none --set-exit-if-changed lib test
  else
    echo "[SKIP] dart format check (dart not on PATH)"
  fi
fi

if [[ "$RUN_RUST" -eq 1 && -d "$RUST_DIR" ]]; then
  if command -v cargo >/dev/null 2>&1; then
    run_check "cargo clippy" "$RUST_DIR" cargo clippy --all-targets -- -D warnings
    if cargo deny --version >/dev/null 2>&1; then
      run_check "cargo deny licenses" "$RUST_DIR" cargo deny --offline check licenses
    else
      echo "[SKIP] cargo deny (cargo-deny subcommand not installed)"
    fi
  else
    echo "[SKIP] cargo clippy / deny (cargo not on PATH)"
  fi
fi

if [[ "$RUN_ANDROID" -eq 1 && -d "$APP_DIR/android" ]]; then
  MANIFEST="$APP_DIR/android/app/src/main/AndroidManifest.xml"
  if [[ -f "$MANIFEST" ]]; then
    echo "=== [Phase0] Manifest offline/backup guard ==="
    if grep -q 'android.permission.INTERNET' "$MANIFEST" && ! grep -q 'tools:node="remove"' "$MANIFEST"; then
      echo "[FAIL] AndroidManifest.xml mentions INTERNET without tools:node=\"remove\""
      FAILURES=$((FAILURES + 1))
    elif ! grep -q 'android:allowBackup="false"' "$MANIFEST"; then
      echo "[FAIL] AndroidManifest.xml missing android:allowBackup=\"false\""
      FAILURES=$((FAILURES + 1))
    else
      echo "[PASS] Manifest offline/backup guard"
    fi
  fi

  if command -v readelf >/dev/null 2>&1; then
    SO_FILES=()
    for abi in arm64-v8a x86_64; do
      while IFS= read -r -d '' f; do
        SO_FILES+=("$f")
      done < <(find "$APP_DIR/android/app/src/main/jniLibs/$abi" -type f -name '*.so' -print0 2>/dev/null || true)
    done
    if [[ ${#SO_FILES[@]} -gt 0 ]]; then
      echo "=== [Phase0] 16 KB ELF alignment check (arm64-v8a, x86_64) ==="
      ALIGN_ERR=0
      for so in "${SO_FILES[@]}"; do
        if readelf -lW "$so" | awk '/^\s*LOAD\s/ { align=$NF; if (align != "0x4000" && align != "0x10000") { exit 1 } }'; then
          :
        else
          echo "[FAIL] Non-16KB LOAD alignment in $so"
          ALIGN_ERR=1
        fi
      done
      if [[ "$ALIGN_ERR" -eq 0 ]]; then
        echo "[PASS] 16 KB ELF alignment (${#SO_FILES[@]} .so files)"
      else
        FAILURES=$((FAILURES + 1))
      fi
    fi
  fi

  if [[ "$RUN_ANDROID_GRADLE" -eq 1 && -x "$APP_DIR/android/gradlew" ]]; then
    run_check "gradlew lintDebug" "$APP_DIR/android" ./gradlew lintDebug --no-daemon
  fi
fi

echo "=== Phase 0 summary: $FAILURES failure(s) ==="
exit "$FAILURES"
