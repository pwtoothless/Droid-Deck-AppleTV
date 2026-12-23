#!/usr/bin/env bash
set -euo pipefail

# Phase 2: Cross-compile upstream tvOS ARM64 runtimes for Terraria on Apple TV 4K (3rd gen).
# Prerequisites: Xcode, cmake, ninja, python3, meson (via Homebrew).

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/.build-upstream"
SDK_PATH="$(DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun --sdk appletvos --show-sdk-path)"
TVOS_MIN="17.0"

for tool in cmake ninja git python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "Missing required tool: $tool (install with: brew install cmake ninja)" >&2
    exit 1
  fi
done

mkdir -p "$BUILD_DIR/src" "$BUILD_DIR/out"
echo "Using tvOS SDK: $SDK_PATH"

echo "[1/4] MoltenVK (Vulkan -> Metal for tvOS)"
if [ ! -d "$BUILD_DIR/src/MoltenVK" ]; then
  git clone --depth 1 https://github.com/KhronosGroup/MoltenVK.git "$BUILD_DIR/src/MoltenVK"
fi
(
  cd "$BUILD_DIR/src/MoltenVK"
  ./fetchDependencies --tvos
  make tvos
)

echo "[2/4] GL4ES (Desktop OpenGL -> GLES for tvOS ARM64)"
if [ ! -d "$BUILD_DIR/src/gl4es" ]; then
  git clone --depth 1 https://github.com/ptitSeb/gl4es.git "$BUILD_DIR/src/gl4es"
fi
cmake -S "$BUILD_DIR/src/gl4es" -B "$BUILD_DIR/gl4es-tvos" -G Ninja \
  -DCMAKE_SYSTEM_NAME=tvOS \
  -DCMAKE_OSX_SYSROOT="$SDK_PATH" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$TVOS_MIN" \
  -DSTATICLIB=ON -DNOEGL=ON
cmake --build "$BUILD_DIR/gl4es-tvos"

echo "[3/4] Google ANGLE (Metal backend for tvOS) & FNA3D"
echo "See Chromium/ANGLE GN instructions (target_os=\"ios\", ios_deployment_target=\"$TVOS_MIN\", angle_enable_metal=true)."
echo "Clone FNA + FNA3D + FAudio for Terraria's managed XNA replacement:"
if [ ! -d "$BUILD_DIR/src/FNA3D" ]; then
  git clone --depth 1 --recursive https://github.com/FNA-XNA/FNA3D.git "$BUILD_DIR/src/FNA3D"
fi

echo "[4/4] Upstream FEXCore (No-JIT IR Interpreter) & Mono Runtime"
echo "Link static archives into Frameworks/DDVulkanBackend.framework and Frameworks/DDOpenGLBackend.framework."
echo "Prepared upstream build workspace in $BUILD_DIR"
