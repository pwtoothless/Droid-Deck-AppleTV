#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="/tmp/dd-host-tests"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR/DDOpenGLBackend.framework" "$OUT_DIR/DDVulkanBackend.framework"

SDK="$(DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun --sdk macosx --show-sdk-path)"
CLANGXX="DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun --sdk macosx clang++"
CLANG="DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun --sdk macosx clang"
SWIFTC="DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun --sdk macosx swiftc"

echo "Building macOS host copies of dynamic graphics backend frameworks..."
eval $CLANGXX -std=c++20 -fobjc-arc -dynamiclib -isysroot "$SDK" \
  -I"$ROOT_DIR/Runtime/DDGraphicsLoader/include" \
  -framework Foundation -framework Metal -framework QuartzCore \
  "$ROOT_DIR/Frameworks/DDOpenGLBackend/DDOpenGLBackend.mm" \
  -o "$OUT_DIR/DDOpenGLBackend.framework/DDOpenGLBackend"

eval $CLANGXX -std=c++20 -fobjc-arc -dynamiclib -isysroot "$SDK" \
  -I"$ROOT_DIR/Runtime/DDGraphicsLoader/include" \
  -framework Foundation -framework Metal -framework QuartzCore \
  "$ROOT_DIR/Frameworks/DDVulkanBackend/DDVulkanBackend.mm" \
  -o "$OUT_DIR/DDVulkanBackend.framework/DDVulkanBackend"

echo "Building C++ runtime host test..."
eval $CLANG -std=c11 -isysroot "$SDK" \
  -I"$ROOT_DIR/Runtime/DDGraphicsLoader/include" \
  -c "$ROOT_DIR/Runtime/DDGraphicsLoader/dd_graphics_loader.c" \
  -o "$OUT_DIR/dd_graphics_loader.o"

eval $CLANGXX -std=c++20 -isysroot "$SDK" \
  -I"$ROOT_DIR/Runtime/DDFEXInterpreter/include" \
  -I"$ROOT_DIR/Runtime/DDWineDarwin/include" \
  -I"$ROOT_DIR/Runtime/DDGraphicsLoader/include" \
  -I/opt/homebrew/include \
  "$ROOT_DIR/Runtime/DDFEXInterpreter/src/fex_memory.cpp" \
  "$ROOT_DIR/Runtime/DDFEXInterpreter/src/fex_interpreter.cpp" \
  "$ROOT_DIR/Runtime/DDWineDarwin/src/wine_server.cpp" \
  "$ROOT_DIR/Runtime/DDWineDarwin/src/pe_loader.cpp" \
  "$ROOT_DIR/Runtime/DDWineDarwin/src/win32_thunks.cpp" \
  "$ROOT_DIR/Runtime/DDWineDarwin/src/steam_chunk.cpp" \
  "$OUT_DIR/dd_graphics_loader.o" \
  "$ROOT_DIR/Tests/HostRunner/runtime_host_test.cpp" \
  -L/opt/homebrew/lib -lzstd -llzma \
  -o "$OUT_DIR/runtime_host_test"

"$OUT_DIR/runtime_host_test" "$OUT_DIR"

echo "Building and running Swift SteamClient & PEInspector host test..."
mkdir -p "$OUT_DIR/ModuleCache"
eval $SWIFTC -sdk "$SDK" -module-cache-path "$OUT_DIR/ModuleCache" -parse-as-library \
  "$ROOT_DIR/Sources/SteamClient/ProtoWire.swift" \
  "$ROOT_DIR/Sources/SteamClient/SteamModels.swift" \
  "$ROOT_DIR/Sources/SteamClient/VDFParser.swift" \
  "$ROOT_DIR/Sources/SteamClient/PEInspector.swift" \
  "$ROOT_DIR/Sources/SteamClient/SteamAuthService.swift" \
  "$ROOT_DIR/Sources/SteamClient/SteamCMClient.swift" \
  "$ROOT_DIR/Sources/SteamClient/SteamContentManifest.swift" \
  "$ROOT_DIR/Sources/SteamClient/SteamCDNDownloader.swift" \
  "$ROOT_DIR/Sources/SteamClient/ConnectorClient.swift" \
  "$ROOT_DIR/Tests/HostRunner/steam_host_test.swift" \
  -o "$OUT_DIR/steam_host_test"

"$OUT_DIR/steam_host_test"
