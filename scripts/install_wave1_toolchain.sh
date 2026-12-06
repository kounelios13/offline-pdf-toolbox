#!/usr/bin/env bash
# Wave-1 Toolchain Installer for Offline PDF Toolbox (Pop!_OS / Ubuntu 24.04 x86_64)
# Installs:
#   - APT tools: qpdf, exiftool (libimage-exiftool-perl), xz-utils, python3-venv
#   - Flutter SDK (stable, includes Dart) + Android precache
#   - Rust toolchain (rustup, cargo, rustc) + Android ABI targets + cargo-deny, cargo-audit, cargo-ndk
#   - PATH exports in ~/.bashrc (Flutter, Cargo, Android build-tools 36.1.0 for aapt2/zipalign)

set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
  printf "\033[1;31m[error]\033[0m Do not run this script with sudo or as root.\n" >&2
  printf "Run it as your normal user (./scripts/install_wave1_toolchain.sh); it invokes sudo only for apt.\n" >&2
  exit 1
fi

FLUTTER_DIR="${FLUTTER_DIR:-$HOME/development/flutter}"
ANDROID_HOME="${ANDROID_HOME:-$HOME/Android/Sdk}"
ANDROID_BUILD_TOOLS_VER="${ANDROID_BUILD_TOOLS_VER:-36.1.0}"
BASHRC_FILE="$HOME/.bashrc"

log() {
  printf "\n\033[1;34m[wave1-setup]\033[0m %s\n" "$1"
}

warn() {
  printf "\033[1;33m[warn]\033[0m %s\n" "$1"
}

if [[ "$(uname -s)" != "Linux" || "$(uname -m)" != "x86_64" ]]; then
  warn "This script targets Linux x86_64. Detected $(uname -s) $(uname -m)."
fi

# ------------------------------------------------------------------------------
# 1. System packages (qpdf, exiftool, python3-venv, xz-utils)
# ------------------------------------------------------------------------------
if command -v qpdf >/dev/null 2>&1 && command -v exiftool >/dev/null 2>&1; then
  log "qpdf and exiftool already installed; skipping apt."
else
  log "Installing system packages via apt (requires sudo)..."
  sudo apt-get update
  sudo apt-get install -y \
    qpdf \
    libimage-exiftool-perl \
    python3-venv \
    xz-utils \
    libglu1-mesa
fi

# ------------------------------------------------------------------------------
# 2. Flutter SDK (stable channel — bundles Dart SDK)
# ------------------------------------------------------------------------------
if [[ ! -x "$FLUTTER_DIR/bin/flutter" ]]; then
  log "Cloning Flutter SDK (stable) into $FLUTTER_DIR..."
  mkdir -p "$(dirname "$FLUTTER_DIR")"
  git clone https://github.com/flutter/flutter.git --depth 1 -b stable "$FLUTTER_DIR"
else
  log "Flutter already present at $FLUTTER_DIR; skipping clone."
fi

export PATH="$FLUTTER_DIR/bin:$PATH"

log "Configuring Flutter with Android SDK ($ANDROID_HOME) and precaching Android artifacts..."
if [[ -d "$ANDROID_HOME" ]]; then
  flutter config --android-sdk "$ANDROID_HOME"
else
  warn "ANDROID_HOME ($ANDROID_HOME) not found. Configure Android SDK path manually later."
fi
flutter precache --android

# ------------------------------------------------------------------------------
# 3. Rust toolchain + Android targets + cargo-deny / cargo-audit / cargo-ndk
# ------------------------------------------------------------------------------
if ! command -v rustup >/dev/null 2>&1 && [[ ! -x "$HOME/.cargo/bin/rustup" ]]; then
  log "Installing Rust via rustup..."
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain stable
else
  log "rustup already installed; ensuring stable toolchain is up to date..."
fi

# shellcheck disable=SC1091
source "$HOME/.cargo/env"
rustup toolchain install stable
rustup default stable

log "Adding Rust Android ABI targets (arm64-v8a, armeabi-v7a, x86_64)..."
rustup target add \
  aarch64-linux-android \
  armv7-linux-androideabi \
  x86_64-linux-android

install_cargo_tool() {
  local bin_name="$1"
  local pkg_name="${2:-$1}"
  if command -v "$bin_name" >/dev/null 2>&1; then
    log "$bin_name already installed; skipping."
  else
    log "Installing $pkg_name (this may take a few minutes)..."
    cargo install --locked "$pkg_name"
  fi
}

install_cargo_tool cargo-deny
install_cargo_tool cargo-audit
install_cargo_tool cargo-ndk

# ------------------------------------------------------------------------------
# 4. Persist PATH entries in ~/.bashrc (idempotent)
# ------------------------------------------------------------------------------
append_if_missing() {
  local line="$1"
  local file="$2"
  if ! grep -Fqx "$line" "$file" 2>/dev/null; then
    printf "%s\n" "$line" >> "$file"
  fi
}

log "Updating $BASHRC_FILE with Flutter, Cargo, and Android build-tools PATH..."
touch "$BASHRC_FILE"
append_if_missing "" "$BASHRC_FILE"
append_if_missing "# Offline PDF Toolbox Wave-1 toolchain" "$BASHRC_FILE"
append_if_missing "export FLUTTER_HOME=\"$FLUTTER_DIR\"" "$BASHRC_FILE"
append_if_missing "export PATH=\"\$FLUTTER_HOME/bin:\$HOME/.cargo/bin:\$PATH\"" "$BASHRC_FILE"

if [[ -d "$ANDROID_HOME/build-tools/$ANDROID_BUILD_TOOLS_VER" ]]; then
  append_if_missing "export PATH=\"$ANDROID_HOME/build-tools/$ANDROID_BUILD_TOOLS_VER:\$PATH\"" "$BASHRC_FILE"
  export PATH="$ANDROID_HOME/build-tools/$ANDROID_BUILD_TOOLS_VER:$PATH"
fi

# ------------------------------------------------------------------------------
# 5. Verification summary
# ------------------------------------------------------------------------------
log "Verifying installed versions..."
flutter --version
dart --version
rustc --version
cargo --version
cargo deny --version
cargo audit --version
cargo ndk --version
qpdf --version | head -n 1
exiftool -ver
command -v aapt2 >/dev/null 2>&1 && aapt2 version || warn "aapt2 not on PATH"

log "Running flutter doctor -v..."
flutter doctor -v || true

cat <<'EOF'

========================================================================
Wave-1 toolchain setup complete!
Next steps:
  1. Reload your shell environment:
       source ~/.bashrc
  2. If flutter doctor reports unaccepted Android SDK licenses, run:
       flutter doctor --android-licenses
  3. Confirm a Tier-1 (3 GB) emulator or Android 13 / Android 16 device is connected:
       adb devices
========================================================================
EOF
