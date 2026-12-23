#include "wine_internal.h"

#include <algorithm>
#include <chrono>
#include <cctype>
#include <cstdio>
#include <cstring>
#include <unistd.h>

static std::string to_lower_ascii(std::string s) {
    for (char &c : s) {
        c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    }
    return s;
}

DDWineHost *dd_wine_host_create(const char *sandbox_root_path) {
    auto *host = new DDWineHost();
    host->mem = dd_fex_mem_create();
    host->interp = dd_fex_interpreter_create(host->mem);
    host->sandbox_root = sandbox_root_path ? sandbox_root_path : "/tmp";

    // Initialize Windows TEB and PEB in low guest memory (1 page each).
    host->peb_addr = dd_fex_mem_alloc(host->mem, 0x000000007FFE0000ULL, 4096, DD_FEX_PROT_READ | DD_FEX_PROT_WRITE);
    host->teb_addr = dd_fex_mem_alloc(host->mem, 0x000000007FFE1000ULL, 4096, DD_FEX_PROT_READ | DD_FEX_PROT_WRITE);
    if (host->teb_addr != 0) {
        // TEB self-pointer at GS:[0x30], PEB pointer at GS:[0x60], TID at GS:[0x48]
        uint64_t self_ptr = host->teb_addr;
        uint64_t peb_ptr = host->peb_addr;
        uint32_t pid = 1000;
        uint32_t tid = 1001;
        dd_fex_mem_write(host->mem, host->teb_addr + 0x30, &self_ptr, 8);
        dd_fex_mem_write(host->mem, host->teb_addr + 0x40, &pid, 4);
        dd_fex_mem_write(host->mem, host->teb_addr + 0x48, &tid, 4);
        dd_fex_mem_write(host->mem, host->teb_addr + 0x60, &peb_ptr, 8);
    }

    dd_fex_interpreter_set_thunk_handler(host->interp, dd_wine_dispatch_thunk, host);
    dd_fex_interpreter_set_syscall_handler(host->interp, dd_wine_dispatch_syscall, host);
    return host;
}

void dd_wine_host_destroy(DDWineHost *host) {
    if (!host) return;
    {
        std::lock_guard<std::mutex> g(host->lock);
        for (auto &kv : host->handles) {
            if (kv.second.type == DDHandleType::File && kv.second.fd >= 0) {
                close(kv.second.fd);
            }
        }
        host->handles.clear();
    }
    if (host->has_graphics_dispatch) {
        dd_graphics_unload_backend();
        host->has_graphics_dispatch = false;
    }
    dd_fex_interpreter_destroy(host->interp);
    dd_fex_mem_destroy(host->mem);
    delete host;
}

void dd_wine_host_set_dotnet_handler(DDWineHost *host, DDDotNetLaunchCallback cb, void *user_ctx) {
    if (!host) return;
    std::lock_guard<std::mutex> g(host->lock);
    host->dotnet_cb = cb;
    host->dotnet_ctx = user_ctx;
}

void dd_wine_host_map_drive(DDWineHost *host, const char *win_prefix, const char *darwin_path) {
    if (!host || !win_prefix || !darwin_path) return;
    std::lock_guard<std::mutex> g(host->lock);
    host->drive_mappings.emplace_back(to_lower_ascii(win_prefix), darwin_path);
}

void dd_wine_host_set_gamepad(DDWineHost *host, uint32_t user_index, DDGamepadState state) {
    if (!host || user_index >= 4) return;
    std::lock_guard<std::mutex> g(host->lock);
    host->gamepads[user_index] = state;
}

std::string dd_wine_resolve_path(DDWineHost *host, const std::string &win_path) {
    std::string normalized = win_path;
    for (char &c : normalized) {
        if (c == '\\') c = '/';
    }
    std::string lower = to_lower_ascii(normalized);

    std::lock_guard<std::mutex> g(host->lock);
    for (const auto &mapping : host->drive_mappings) {
        std::string key = mapping.first;
        for (char &c : key) {
            if (c == '\\') c = '/';
        }
        if (lower.rfind(key, 0) == 0) {
            std::string rest = normalized.substr(key.size());
            if (!rest.empty() && rest[0] == '/') {
                return mapping.second + rest;
            }
            return mapping.second + "/" + rest;
        }
    }

    if (normalized.size() >= 2 && normalized[1] == ':') {
        normalized = normalized.substr(2);
    }
    if (!normalized.empty() && normalized[0] == '/') {
        return host->sandbox_root + normalized;
    }
    return host->sandbox_root + "/" + normalized;
}

uint64_t dd_wine_alloc_handle(DDWineHost *host, DDHandleEntry entry) {
    std::lock_guard<std::mutex> g(host->lock);
    const uint64_t h = host->next_handle;
    host->next_handle += 4;
    host->handles.emplace(h, std::move(entry));
    return h;
}

bool dd_wine_close_handle(DDWineHost *host, uint64_t handle) {
    std::lock_guard<std::mutex> g(host->lock);
    auto it = host->handles.find(handle);
    if (it == host->handles.end()) return false;
    if (it->second.type == DDHandleType::File && it->second.fd >= 0) {
        close(it->second.fd);
    }
    host->handles.erase(it);
    return true;
}

bool dd_wine_set_event(DDWineHost *host, uint64_t handle) {
    std::lock_guard<std::mutex> g(host->lock);
    auto it = host->handles.find(handle);
    if (it == host->handles.end()) return false;
    it->second.signaled = true;
    host->cv.notify_all();
    return true;
}

uint32_t dd_wine_wait_single(DDWineHost *host, uint64_t handle, uint32_t timeout_ms) {
    std::unique_lock<std::mutex> lock(host->lock);
    auto it = host->handles.find(handle);
    if (it == host->handles.end()) {
        return 0xFFFFFFFFU;  // WAIT_FAILED
    }
    auto ready = [&]() {
        auto cur = host->handles.find(handle);
        return cur == host->handles.end() || cur->second.signaled;
    };
    if (timeout_ms == 0xFFFFFFFFU) {
        host->cv.wait(lock, ready);
    } else {
        if (!host->cv.wait_for(lock, std::chrono::milliseconds(timeout_ms), ready)) {
            return 0x00000102U;  // WAIT_TIMEOUT
        }
    }
    auto cur = host->handles.find(handle);
    if (cur == host->handles.end()) return 0xFFFFFFFFU;
    if (!cur->second.manual_reset) {
        cur->second.signaled = false;
    }
    return 0;  // WAIT_OBJECT_0
}

uint32_t dd_wine_register_thunk(DDWineHost *host, const char *dll_name, const char *symbol_name) {
    std::string key = to_lower_ascii(dll_name ? dll_name : "") + "!" + (symbol_name ? symbol_name : "");
    std::lock_guard<std::mutex> g(host->lock);
    auto it = host->thunk_lookup.find(key);
    if (it != host->thunk_lookup.end()) {
        return it->second;
    }
    const uint32_t id = static_cast<uint32_t>(host->thunk_names.size());
    host->thunk_names.push_back(key);
    host->thunk_lookup.emplace(std::move(key), id);
    return id;
}

uint64_t dd_wine_thunk_stub_addr(uint32_t thunk_id) {
    return DD_FEX_THUNK_BASE + static_cast<uint64_t>(thunk_id) * DD_FEX_THUNK_STRIDE;
}

DDFEXMemoryMap *dd_wine_host_memory(DDWineHost *host) {
    return host ? host->mem : nullptr;
}

DDFEXInterpreter *dd_wine_host_interpreter(DDWineHost *host) {
    return host ? host->interp : nullptr;
}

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
) {
    if (!host) return false;
    if (!host->has_graphics_dispatch || host->gfx_dispatch.kind != gfx_kind) {
        DDGraphicsDispatch dispatch{};
        if (!dd_graphics_load_backend(gfx_kind, ca_metal_layer, width, height, &dispatch, out_error, error_cap)) {
            return false;
        }
        host->gfx_dispatch = dispatch;
        host->has_graphics_dispatch = true;
    }
    if (host->gfx_dispatch.begin_frame) {
        host->gfx_dispatch.begin_frame(r, g, b, 1.0f);
    }
    if (host->gfx_dispatch.end_frame) {
        host->gfx_dispatch.end_frame();
    }
    return true;
}

DDWineLaunchResult dd_wine_host_launch_pe(
    DDWineHost *host,
    const uint8_t *pe_bytes,
    size_t pe_size,
    DDGraphicsBackendKind gfx_kind,
    void *ca_metal_layer,
    uint32_t width,
    uint32_t height,
    uint64_t max_instructions
) {
    DDWineLaunchResult result{};
    if (!host || !pe_bytes || pe_size < 64) {
        std::snprintf(result.status_message, sizeof(result.status_message), "Invalid host or PE buffer");
        return result;
    }

    if (gfx_kind != DD_GFX_BACKEND_NONE) {
        char err[256] = {0};
        DDGraphicsDispatch dispatch{};
        if (dd_graphics_load_backend(gfx_kind, ca_metal_layer, width, height, &dispatch, err, sizeof(err))) {
            host->gfx_dispatch = dispatch;
            host->has_graphics_dispatch = true;
            if (dispatch.backend_name) {
                std::snprintf(result.graphics_backend_name, sizeof(result.graphics_backend_name), "%s", dispatch.backend_name);
            }
        } else {
            std::snprintf(result.graphics_backend_name, sizeof(result.graphics_backend_name), "Unavailable (%s)", err);
        }
    }
    host->active_metal_layer = ca_metal_layer;
    host->active_width = width;
    host->active_height = height;

    DDLoadedModule mod;
    std::string load_err;
    if (!dd_wine_load_pe_image(host, pe_bytes, pe_size, mod, load_err)) {
        std::snprintf(result.status_message, sizeof(result.status_message), "%s", load_err.c_str());
        return result;
    }

    result.is_dotnet_assembly = mod.is_dotnet;

    // Allocate 256 KB guest stack
    const size_t stack_size = 256 * 1024;
    const uint64_t stack_base = dd_fex_mem_alloc(host->mem, 0, stack_size, DD_FEX_PROT_READ | DD_FEX_PROT_WRITE);
    if (stack_base == 0) {
        std::snprintf(result.status_message, sizeof(result.status_message), "Failed to allocate guest stack");
        return result;
    }

    // Push sentinel return address (ExitProcess thunk) on guest stack
    const uint32_t exit_thunk = dd_wine_register_thunk(host, "kernel32.dll", "ExitProcess");
    const uint64_t sentinel_ret = dd_wine_thunk_stub_addr(exit_thunk);
    const uint64_t stack_top = stack_base + stack_size - 64;
    dd_fex_mem_write(host->mem, stack_top, &sentinel_ret, 8);

    DDFEXCpuState cpu{};
    dd_fex_cpu_init(&cpu, mod.entry_point, stack_top);
    cpu.gs_base = host->teb_addr;
    cpu.gpr[DD_FEX_REG_RCX] = mod.image_base;  // hInstance / PEB

    const DDFEXStopReason stop = dd_fex_interpreter_run(host->interp, &cpu, max_instructions);
    result.instructions_executed = cpu.instructions_executed;
    result.guest_memory_bytes = dd_fex_mem_resident_bytes(host->mem);
    result.exit_code = cpu.exit_code;

    if (stop == DD_FEX_STOP_EXIT || stop == DD_FEX_STOP_HALT || stop == DD_FEX_STOP_STEP_LIMIT) {
        result.ok = true;
        std::snprintf(
            result.status_message,
            sizeof(result.status_message),
            "Executed %llu x86-64 instructions (stop=%d, exit=%d)",
            static_cast<unsigned long long>(cpu.instructions_executed),
            static_cast<int>(stop),
            cpu.exit_code
        );
    } else {
        result.ok = false;
        std::snprintf(
            result.status_message,
            sizeof(result.status_message),
            "Stopped with reason=%d at RIP=0x%llx (fault=0x%llx)",
            static_cast<int>(stop),
            static_cast<unsigned long long>(cpu.rip),
            static_cast<unsigned long long>(cpu.fault_address)
        );
    }
    return result;
}
