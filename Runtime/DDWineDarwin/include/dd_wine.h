#ifndef DD_WINE_H
#define DD_WINE_H

#include "dd_fex.h"
#include "dd_graphics_loader.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint16_t buttons;  // XINPUT_GAMEPAD_* bitmask
    uint8_t left_trigger;
    uint8_t right_trigger;
    int16_t thumb_lx;
    int16_t thumb_ly;
    int16_t thumb_rx;
    int16_t thumb_ry;
} DDGamepadState;

typedef struct {
    bool ok;
    int32_t exit_code;
    uint64_t instructions_executed;
    uint64_t guest_memory_bytes;
    bool is_dotnet_assembly;
    char graphics_backend_name[128];
    char status_message[512];
} DDWineLaunchResult;

typedef struct DDWineHost DDWineHost;

typedef bool (*DDDotNetLaunchCallback)(
    const char *assembly_path,
    void *ca_metal_layer,
    uint32_t width,
    uint32_t height,
    int32_t *out_exit_code,
    char *out_status,
    size_t status_cap,
    void *user_ctx
);

DDWineHost *dd_wine_host_create(const char *sandbox_root_path);
void dd_wine_host_destroy(DDWineHost *host);

/// Registers a managed .NET / Mono CIL host callback for CLR executables (e.g. Terraria.exe).
void dd_wine_host_set_dotnet_handler(DDWineHost *host, DDDotNetLaunchCallback cb, void *user_ctx);

/// Maps a Windows path prefix (e.g. "C:\\SteamLibrary") to a Darwin sandbox directory.
void dd_wine_host_map_drive(DDWineHost *host, const char *win_prefix, const char *darwin_path);

/// Updates live controller input from tvOS GCController.
void dd_wine_host_set_gamepad(DDWineHost *host, uint32_t user_index, DDGamepadState state);

/// Launches a PE32+ executable inside the single-process Wine-on-Darwin + no-JIT FEX host,
/// binding opengl32.dll / vulkan-1.dll thunks to the active DDGraphicsDispatch.
DDWineLaunchResult dd_wine_host_launch_pe(
    DDWineHost *host,
    const uint8_t *pe_bytes,
    size_t pe_size,
    DDGraphicsBackendKind gfx_kind,
    void *ca_metal_layer,
    uint32_t width,
    uint32_t height,
    uint64_t max_instructions
);

/// Executes a single-process graphics & runtime smoke test frame via the loaded backend.
bool dd_wine_host_render_test_frame(
    DDWineHost *host,
    DDGraphicsBackendKind gfx_kind,
    void *ca_metal_layer,
    uint32_t width,
    uint32_t height,
    float r,
    float g,
    float b,
    char *out_error,
    size_t error_cap
);

/// Exposes the underlying FEX memory & interpreter for unit testing.
DDFEXMemoryMap *dd_wine_host_memory(DDWineHost *host);
DDFEXInterpreter *dd_wine_host_interpreter(DDWineHost *host);

#ifdef __cplusplus
}
#endif

#endif
