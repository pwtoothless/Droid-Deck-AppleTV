#ifndef DD_MONO_HOST_H
#define DD_MONO_HOST_H

#include "dd_graphics_loader.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    bool ok;
    int32_t exit_code;
    char status_message[512];
} DDMonoRunResult;

/// Launches a managed .NET/XNA/FNA assembly (e.g. Terraria.exe) using Mono's
/// pure-interpreter mode (no JIT) wired to SDL2, FNA3D, FAudio, and the
/// active DDGraphicsLoader backend (GL4ES+MetalANGLE or MoltenVK).
DDMonoRunResult dd_mono_run_assembly(
    const char *assembly_path,
    const char *bcl_dir,
    DDGraphicsBackendKind gfx_kind,
    void *ca_metal_layer,
    uint32_t width,
    uint32_t height
);

/// Boots Mono pure-interpreter mode against `bcl_dir`, opens `System.Private.CoreLib.dll`,
/// and verifies SDL2, FNA3D, FAudio, and Steamworks P/Invoke symbol resolution on device.
bool dd_mono_selftest(const char *bcl_dir, char *out_status, size_t status_cap);

#ifdef __cplusplus
}
#endif

#endif
