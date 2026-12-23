#include "dd_graphics_loader.h"

#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

static void *g_active_handle = NULL;
static DDGraphicsBackendKind g_active_kind = DD_GFX_BACKEND_NONE;
static DDGraphicsDispatch g_active_dispatch = {0};
static char g_search_dir[1024] = {0};

static void write_error(char *buf, size_t cap, const char *msg) {
    if (!buf || cap == 0) {
        return;
    }
    snprintf(buf, cap, "%s", msg ? msg : "Unknown graphics loader error");
}

static const char *framework_relpath(DDGraphicsBackendKind kind) {
    switch (kind) {
        case DD_GFX_BACKEND_OPENGL_ANGLE:
            return "DDOpenGLBackend.framework/DDOpenGLBackend";
        case DD_GFX_BACKEND_VULKAN_MOLTENVK:
            return "DDVulkanBackend.framework/DDVulkanBackend";
        case DD_GFX_BACKEND_METAL_NATIVE:
            return "DDVulkanBackend.framework/DDVulkanBackend";
        case DD_GFX_BACKEND_NONE:
        default:
            return NULL;
    }
}

void dd_graphics_set_search_dir(const char *dir_path) {
    if (!dir_path) {
        g_search_dir[0] = '\0';
        return;
    }
    snprintf(g_search_dir, sizeof(g_search_dir), "%s", dir_path);
}

void dd_graphics_unload_backend(void) {
    if (g_active_dispatch.shutdown) {
        g_active_dispatch.shutdown();
    }
    memset(&g_active_dispatch, 0, sizeof(g_active_dispatch));

    if (g_active_handle) {
        dlclose(g_active_handle);
        g_active_handle = NULL;
    }
    g_active_kind = DD_GFX_BACKEND_NONE;
}

bool dd_graphics_load_backend(
    DDGraphicsBackendKind kind,
    void *ca_metal_layer,
    uint32_t width,
    uint32_t height,
    DDGraphicsDispatch *out_dispatch,
    char *out_error,
    size_t error_cap
) {
    if (kind == DD_GFX_BACKEND_NONE) {
        dd_graphics_unload_backend();
        write_error(out_error, error_cap, "Cannot load DD_GFX_BACKEND_NONE");
        return false;
    }

    // Enforce exclusive single-backend residency in RAM.
    if (g_active_kind != DD_GFX_BACKEND_NONE) {
        dd_graphics_unload_backend();
    }

    const char *rel = framework_relpath(kind);
    if (!rel) {
        write_error(out_error, error_cap, "Unsupported graphics backend kind");
        return false;
    }

    char candidate[1280];
    void *handle = NULL;

    if (g_search_dir[0] != '\0') {
        snprintf(candidate, sizeof(candidate), "%s/%s", g_search_dir, rel);
        handle = dlopen(candidate, RTLD_LOCAL | RTLD_NOW);
    }

    if (!handle) {
        snprintf(candidate, sizeof(candidate), "@rpath/%s", rel);
        handle = dlopen(candidate, RTLD_LOCAL | RTLD_NOW);
    }

    if (!handle) {
        const char *dl_err = dlerror();
        char msg[512];
        snprintf(msg, sizeof(msg), "dlopen(%s) failed: %s", candidate, dl_err ? dl_err : "unknown");
        write_error(out_error, error_cap, msg);
        return false;
    }

    DDGraphicsBackendInitFn init_fn =
        (DDGraphicsBackendInitFn)dlsym(handle, "dd_graphics_backend_init");
    if (!init_fn) {
        dlclose(handle);
        write_error(out_error, error_cap, "Missing dd_graphics_backend_init symbol");
        return false;
    }

    DDGraphicsDispatch dispatch = {0};
    if (!init_fn(ca_metal_layer, width, height, &dispatch, out_error, error_cap)) {
        dlclose(handle);
        return false;
    }

    dispatch.kind = kind;
    g_active_handle = handle;
    g_active_kind = kind;
    g_active_dispatch = dispatch;

    if (out_dispatch) {
        *out_dispatch = dispatch;
    }
    return true;
}

DDGraphicsBackendKind dd_graphics_active_backend(void) {
    return g_active_kind;
}

void *dd_graphics_get_proc_address(const char *symbol_name) {
    if (!symbol_name || !g_active_dispatch.get_proc_address) {
        return NULL;
    }
    return g_active_dispatch.get_proc_address(symbol_name);
}
