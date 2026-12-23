#include "wine_internal.h"

#include <chrono>
#include <cstring>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <string>
#include <thread>
#include <unistd.h>

namespace {

std::string read_guest_cstr(DDFEXMemoryMap *mem, uint64_t addr) {
    if (addr == 0) return {};
    std::string out;
    char c = 0;
    for (size_t i = 0; i < 1024; ++i) {
        if (!dd_fex_mem_read(mem, addr + i, &c, 1) || c == '\0') break;
        out.push_back(c);
    }
    return out;
}

uint64_t read_stack_arg(DDFEXCpuState *state, DDFEXMemoryMap *mem, size_t arg_index_from_0) {
    // Microsoft x64 ABI: args 0..3 in RCX, RDX, R8, R9; arg 4+ at [RSP + 8 + 8*i].
    switch (arg_index_from_0) {
        case 0: return state->gpr[DD_FEX_REG_RCX];
        case 1: return state->gpr[DD_FEX_REG_RDX];
        case 2: return state->gpr[DD_FEX_REG_R8];
        case 3: return state->gpr[DD_FEX_REG_R9];
        default: {
            uint64_t val = 0;
            dd_fex_mem_read(mem, state->gpr[DD_FEX_REG_RSP] + 8 + arg_index_from_0 * 8, &val, 8);
            return val;
        }
    }
}

uint64_t current_ticks_ms() {
    const auto now = std::chrono::steady_clock::now().time_since_epoch();
    return static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::milliseconds>(now).count());
}

}  // namespace

bool dd_wine_dispatch_thunk(DDFEXCpuState *state, DDFEXMemoryMap *mem, uint32_t thunk_id, void *user_ctx) {
    auto *host = static_cast<DDWineHost *>(user_ctx);
    if (!host) return false;

    std::string full_name;
    {
        std::lock_guard<std::mutex> g(host->lock);
        if (thunk_id < host->thunk_names.size()) {
            full_name = host->thunk_names[thunk_id];
        }
    }

    const uint64_t arg0 = read_stack_arg(state, mem, 0);
    const uint64_t arg1 = read_stack_arg(state, mem, 1);
    const uint64_t arg2 = read_stack_arg(state, mem, 2);
    const uint64_t arg3 = read_stack_arg(state, mem, 3);

    if (full_name == "kernel32.dll!ExitProcess" || full_name == "ntdll.dll!RtlExitUserProcess") {
        state->exit_code = static_cast<int32_t>(arg0);
        state->stop_reason = DD_FEX_STOP_EXIT;
        return false;
    }

    if (full_name == "kernel32.dll!VirtualAlloc") {
        const uint64_t addr = dd_fex_mem_alloc(mem, arg0, static_cast<size_t>(arg1), DD_FEX_PROT_READ | DD_FEX_PROT_WRITE | DD_FEX_PROT_EXEC);
        state->gpr[DD_FEX_REG_RAX] = addr;
        return true;
    }

    if (full_name == "kernel32.dll!VirtualFree") {
        const bool ok = dd_fex_mem_free(mem, arg0, static_cast<size_t>(arg1));
        state->gpr[DD_FEX_REG_RAX] = ok ? 1 : 0;
        return true;
    }

    if (full_name == "kernel32.dll!GetProcessHeap") {
        state->gpr[DD_FEX_REG_RAX] = 0x0000000001000000ULL;
        return true;
    }

    if (full_name == "kernel32.dll!HeapAlloc" || full_name == "ntdll.dll!RtlAllocateHeap") {
        const size_t bytes = static_cast<size_t>(arg2);
        const uint64_t ptr = dd_fex_mem_alloc(mem, 0, bytes ? bytes : 16, DD_FEX_PROT_READ | DD_FEX_PROT_WRITE);
        state->gpr[DD_FEX_REG_RAX] = ptr;
        return true;
    }

    if (full_name == "kernel32.dll!HeapFree" || full_name == "ntdll.dll!RtlFreeHeap") {
        state->gpr[DD_FEX_REG_RAX] = 1;
        return true;
    }

    if (full_name == "kernel32.dll!GetCurrentProcessId") {
        state->gpr[DD_FEX_REG_RAX] = 1000;
        return true;
    }

    if (full_name == "kernel32.dll!GetCurrentThreadId") {
        state->gpr[DD_FEX_REG_RAX] = 1001;
        return true;
    }

    if (full_name == "kernel32.dll!GetTickCount64" || full_name == "kernel32.dll!GetTickCount") {
        state->gpr[DD_FEX_REG_RAX] = current_ticks_ms();
        return true;
    }

    if (full_name == "kernel32.dll!QueryPerformanceFrequency") {
        const uint64_t freq = 1000000000ULL;
        dd_fex_mem_write(mem, arg0, &freq, 8);
        state->gpr[DD_FEX_REG_RAX] = 1;
        return true;
    }

    if (full_name == "kernel32.dll!QueryPerformanceCounter") {
        const uint64_t now = mach_absolute_time();
        dd_fex_mem_write(mem, arg0, &now, 8);
        state->gpr[DD_FEX_REG_RAX] = 1;
        return true;
    }

    if (full_name == "kernel32.dll!Sleep") {
        const uint32_t ms = static_cast<uint32_t>(arg0);
        if (ms > 0 && ms < 5000) {
            std::this_thread::sleep_for(std::chrono::milliseconds(ms));
        }
        state->gpr[DD_FEX_REG_RAX] = 0;
        return true;
    }

    if (full_name == "kernel32.dll!CreateEventA") {
        DDHandleEntry entry;
        entry.type = DDHandleType::Event;
        entry.manual_reset = (arg1 != 0);
        entry.signaled = (arg2 != 0);
        state->gpr[DD_FEX_REG_RAX] = dd_wine_alloc_handle(host, std::move(entry));
        return true;
    }

    if (full_name == "kernel32.dll!SetEvent") {
        state->gpr[DD_FEX_REG_RAX] = dd_wine_set_event(host, arg0) ? 1 : 0;
        return true;
    }

    if (full_name == "kernel32.dll!WaitForSingleObject") {
        state->gpr[DD_FEX_REG_RAX] = dd_wine_wait_single(host, arg0, static_cast<uint32_t>(arg1));
        return true;
    }

    if (full_name == "kernel32.dll!CloseHandle") {
        state->gpr[DD_FEX_REG_RAX] = dd_wine_close_handle(host, arg0) ? 1 : 0;
        return true;
    }

    if (full_name == "kernel32.dll!CreateFileA" || full_name == "kernel32.dll!CreateFileW") {
        const std::string win_path = read_guest_cstr(mem, arg0);
        const std::string host_path = dd_wine_resolve_path(host, win_path);
        const uint32_t access = static_cast<uint32_t>(arg1);
        const int flags = (access & 0x40000000U) ? (O_RDWR | O_CREAT) : O_RDONLY;
        const int fd = open(host_path.c_str(), flags, 0644);
        if (fd < 0) {
            host->last_error = 2;  // ERROR_FILE_NOT_FOUND
            state->gpr[DD_FEX_REG_RAX] = 0xFFFFFFFFFFFFFFFFULL;
            return true;
        }
        DDHandleEntry entry;
        entry.type = DDHandleType::File;
        entry.fd = fd;
        entry.path = host_path;
        state->gpr[DD_FEX_REG_RAX] = dd_wine_alloc_handle(host, std::move(entry));
        return true;
    }

    if (full_name == "kernel32.dll!ReadFile") {
        int fd = -1;
        {
            std::lock_guard<std::mutex> g(host->lock);
            auto it = host->handles.find(arg0);
            if (it != host->handles.end() && it->second.type == DDHandleType::File) fd = it->second.fd;
        }
        if (fd < 0) {
            host->last_error = 6;  // ERROR_INVALID_HANDLE
            state->gpr[DD_FEX_REG_RAX] = 0;
            return true;
        }
        const uint32_t to_read = static_cast<uint32_t>(arg2);
        std::string buf(to_read, '\0');
        const ssize_t n = read(fd, buf.data(), to_read);
        if (n < 0) {
            state->gpr[DD_FEX_REG_RAX] = 0;
            return true;
        }
        if (n > 0) dd_fex_mem_write(mem, arg1, buf.data(), static_cast<size_t>(n));
        if (arg3 != 0) {
            uint32_t written_count = static_cast<uint32_t>(n);
            dd_fex_mem_write(mem, arg3, &written_count, 4);
        }
        state->gpr[DD_FEX_REG_RAX] = 1;
        return true;
    }

    if (full_name == "kernel32.dll!WriteFile") {
        int fd = -1;
        {
            std::lock_guard<std::mutex> g(host->lock);
            auto it = host->handles.find(arg0);
            if (it != host->handles.end() && it->second.type == DDHandleType::File) fd = it->second.fd;
        }
        if (fd < 0) {
            state->gpr[DD_FEX_REG_RAX] = 0;
            return true;
        }
        const uint32_t to_write = static_cast<uint32_t>(arg2);
        std::string buf(to_write, '\0');
        dd_fex_mem_read(mem, arg1, buf.data(), to_write);
        const ssize_t n = write(fd, buf.data(), to_write);
        if (arg3 != 0 && n >= 0) {
            uint32_t nw = static_cast<uint32_t>(n);
            dd_fex_mem_write(mem, arg3, &nw, 4);
        }
        state->gpr[DD_FEX_REG_RAX] = (n >= 0) ? 1 : 0;
        return true;
    }

    if (full_name == "kernel32.dll!GetLastError") {
        state->gpr[DD_FEX_REG_RAX] = host->last_error;
        return true;
    }

    if (full_name == "kernel32.dll!SetLastError") {
        host->last_error = static_cast<uint32_t>(arg0);
        state->gpr[DD_FEX_REG_RAX] = 0;
        return true;
    }

    if (full_name == "kernel32.dll!TlsAlloc") {
        std::lock_guard<std::mutex> g(host->lock);
        const uint32_t idx = host->next_tls_index++;
        host->tls_slots[idx] = 0;
        state->gpr[DD_FEX_REG_RAX] = idx;
        return true;
    }

    if (full_name == "kernel32.dll!TlsGetValue") {
        std::lock_guard<std::mutex> g(host->lock);
        auto it = host->tls_slots.find(static_cast<uint32_t>(arg0));
        state->gpr[DD_FEX_REG_RAX] = (it != host->tls_slots.end()) ? it->second : 0;
        return true;
    }

    if (full_name == "kernel32.dll!TlsSetValue") {
        std::lock_guard<std::mutex> g(host->lock);
        host->tls_slots[static_cast<uint32_t>(arg0)] = arg1;
        state->gpr[DD_FEX_REG_RAX] = 1;
        return true;
    }

    if (full_name == "kernel32.dll!InitializeCriticalSection" ||
        full_name == "kernel32.dll!InitializeCriticalSectionEx" ||
        full_name == "kernel32.dll!EnterCriticalSection" ||
        full_name == "kernel32.dll!LeaveCriticalSection" ||
        full_name == "kernel32.dll!DeleteCriticalSection") {
        state->gpr[DD_FEX_REG_RAX] = 1;
        return true;
    }

    if (full_name == "kernel32.dll!GetModuleFileNameA") {
        const std::string path = host->active_assembly_path.empty()
            ? "C:\\SteamLibrary\\Terraria\\Terraria.exe"
            : host->active_assembly_path;
        const size_t n = std::min<size_t>(path.size(), static_cast<size_t>(arg2 ? arg2 - 1 : 0));
        if (arg1 && n > 0) {
            dd_fex_mem_write(mem, arg1, path.data(), n);
            const char z = '\0';
            dd_fex_mem_write(mem, arg1 + n, &z, 1);
        }
        state->gpr[DD_FEX_REG_RAX] = n;
        return true;
    }

    // In-process Steamworks API shim so Terraria doesn't fail IPC with desktop Steam.
    if (full_name == "steam_api64.dll!SteamAPI_Init" ||
        full_name == "steam_api.dll!SteamAPI_Init") {
        state->gpr[DD_FEX_REG_RAX] = 1;
        return true;
    }

    if (full_name == "steam_api64.dll!SteamAPI_RestartAppIfNecessary" ||
        full_name == "steam_api.dll!SteamAPI_RestartAppIfNecessary") {
        state->gpr[DD_FEX_REG_RAX] = 0;  // Do not restart
        return true;
    }

    if (full_name == "steam_api64.dll!SteamAPI_RunCallbacks" ||
        full_name == "steam_api64.dll!SteamAPI_Shutdown") {
        state->gpr[DD_FEX_REG_RAX] = 0;
        return true;
    }

    if (full_name == "kernel32.dll!GetProcAddress") {
        const std::string proc = read_guest_cstr(mem, arg1);
        if (host->has_graphics_dispatch && host->gfx_dispatch.get_proc_address) {
            if (host->gfx_dispatch.get_proc_address(proc.c_str()) != nullptr) {
                const uint32_t tid = dd_wine_register_thunk(host, "graphics", proc.c_str());
                state->gpr[DD_FEX_REG_RAX] = dd_wine_thunk_stub_addr(tid);
                return true;
            }
        }
        const uint32_t tid = dd_wine_register_thunk(host, "dynamic", proc.c_str());
        state->gpr[DD_FEX_REG_RAX] = dd_wine_thunk_stub_addr(tid);
        return true;
    }

    if (full_name == "kernel32.dll!OutputDebugStringA") {
        host->last_log = read_guest_cstr(mem, arg0);
        state->gpr[DD_FEX_REG_RAX] = 0;
        return true;
    }

    if (full_name == "xinput1_4.dll!XInputGetState" || full_name == "xinput1_3.dll!XInputGetState") {
        if (arg0 >= 4 || arg1 == 0) {
            state->gpr[DD_FEX_REG_RAX] = 1167;  // ERROR_DEVICE_NOT_CONNECTED
            return true;
        }
        struct GuestXInputState {
            uint32_t packet_number;
            DDGamepadState gamepad;
        } xstate{};
        xstate.packet_number = 1;
        {
            std::lock_guard<std::mutex> g(host->lock);
            xstate.gamepad = host->gamepads[arg0];
        }
        dd_fex_mem_write(mem, arg1, &xstate, sizeof(xstate));
        state->gpr[DD_FEX_REG_RAX] = 0;
        return true;
    }

    if (full_name == "opengl32.dll!wglSwapBuffers" || full_name == "gdi32.dll!SwapBuffers") {
        if (host->has_graphics_dispatch && host->gfx_dispatch.end_frame) {
            host->gfx_dispatch.end_frame();
        }
        state->gpr[DD_FEX_REG_RAX] = 1;
        return true;
    }

    if (full_name == "mscoree.dll!_CorExeMain") {
        if (host->dotnet_cb) {
            int32_t exit_code = 0;
            char status_buf[512] = {0};
            const char *asm_path = host->active_assembly_path.empty()
                ? "Terraria.exe"
                : host->active_assembly_path.c_str();
            host->dotnet_cb(
                asm_path,
                host->active_metal_layer,
                host->active_width,
                host->active_height,
                &exit_code,
                status_buf,
                sizeof(status_buf),
                host->dotnet_ctx
            );
            host->last_log = status_buf;
            state->exit_code = exit_code;
        } else {
            host->last_log = "CLR _CorExeMain entered (Mono/FNA host ready)";
            state->exit_code = 0;
        }
        state->stop_reason = DD_FEX_STOP_EXIT;
        return false;
    }

    // Default stub: return 0 cleanly so non-critical queries don't crash.
    state->gpr[DD_FEX_REG_RAX] = 0;
    return true;
}

bool dd_wine_dispatch_syscall(DDFEXCpuState *state, DDFEXMemoryMap *mem, void *user_ctx) {
    (void)mem;
    (void)user_ctx;
    // Direct x86-64 SYSCALL fallback: treat RAX=60/231 (exit/exit_group) cleanly.
    if (state->gpr[DD_FEX_REG_RAX] == 60 || state->gpr[DD_FEX_REG_RAX] == 231) {
        state->exit_code = static_cast<int32_t>(state->gpr[DD_FEX_REG_RDI]);
        state->stop_reason = DD_FEX_STOP_EXIT;
        return false;
    }
    state->gpr[DD_FEX_REG_RAX] = 0;
    return true;
}
