#ifndef DD_GRAPHICS_LOADER_H
#define DD_GRAPHICS_LOADER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    DD_GFX_BACKEND_NONE = 0,
    DD_GFX_BACKEND_OPENGL_ANGLE = 1,
    DD_GFX_BACKEND_VULKAN_MOLTENVK = 2,
    DD_GFX_BACKEND_METAL_NATIVE = 3
} DDGraphicsBackendKind;

typedef void *(*DDGraphicsProcLookupFn)(const char *symbol_name);

typedef struct {
    DDGraphicsBackendKind kind;
    const char *backend_name;
    uint32_t api_version;
    void (*resize)(uint32_t width, uint32_t height);
    void (*begin_frame)(float r, float g, float b, float a);
    void (*end_frame)(void);
    DDGraphicsProcLookupFn get_proc_address;
    void (*shutdown)(void);
    uint64_t (*frame_count)(void);
} DDGraphicsDispatch;

typedef bool (*DDGraphicsBackendInitFn)(
    void *ca_metal_layer,
    uint32_t width,
    uint32_t height,
    DDGraphicsDispatch *out_dispatch,
    char *out_error,
    size_t error_cap
);

/// Sets an optional directory to search for backend dylibs/frameworks before @rpath.
void dd_graphics_set_search_dir(const char *dir_path);

/// Exclusively loads the requested graphics backend framework via dlopen,
/// unloading any previously loaded backend first so unused translators take 0 RAM.
bool dd_graphics_load_backend(
    DDGraphicsBackendKind kind,
    void *ca_metal_layer,
    uint32_t width,
    uint32_t height,
    DDGraphicsDispatch *out_dispatch,
    char *out_error,
    size_t error_cap
);

/// Unloads the active graphics backend framework via dlclose.
void dd_graphics_unload_backend(void);

/// Returns the currently loaded backend kind, or DD_GFX_BACKEND_NONE.
DDGraphicsBackendKind dd_graphics_active_backend(void);

/// Looks up an OpenGL or Vulkan symbol from the active backend.
void *dd_graphics_get_proc_address(const char *symbol_name);

#ifdef __cplusplus
}
#endif

#endif
