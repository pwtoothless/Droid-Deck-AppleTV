#ifndef DD_WINE_INTERNAL_H
#define DD_WINE_INTERNAL_H

#include "dd_wine.h"

#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

enum class DDHandleType : uint8_t {
    Event = 1,
    Mutex = 2,
    File = 3
};

struct DDHandleEntry {
    DDHandleType type = DDHandleType::Event;
    bool manual_reset = false;
    bool signaled = false;
    int fd = -1;
    std::string path;
};

struct DDLoadedModule {
    std::string name;
    uint64_t image_base = 0;
    uint32_t image_size = 0;
    uint64_t entry_point = 0;
    bool is_dotnet = false;
    bool imports_vulkan = false;
    bool imports_opengl = false;
};

struct DDWineHost {
    DDFEXMemoryMap *mem = nullptr;
    DDFEXInterpreter *interp = nullptr;
    std::string sandbox_root;
    std::vector<std::pair<std::string, std::string>> drive_mappings;

    std::mutex lock;
    std::condition_variable cv;
    uint64_t next_handle = 0x100;
    std::unordered_map<uint64_t, DDHandleEntry> handles;
    DDGamepadState gamepads[4]{};

    // Thunk registry: thunk_id -> "dll!symbol"
    std::vector<std::string> thunk_names;
    std::unordered_map<std::string, uint32_t> thunk_lookup;

    uint64_t teb_addr = 0;
    uint64_t peb_addr = 0;
    uint64_t process_heap_cursor = 0;
    uint32_t last_error = 0;
    uint32_t next_tls_index = 1;
    std::unordered_map<uint32_t, uint64_t> tls_slots;
    std::unordered_map<std::string, std::string> env_vars;
    bool has_graphics_dispatch = false;
    DDGraphicsDispatch gfx_dispatch{};
    DDDotNetLaunchCallback dotnet_cb = nullptr;
    void *dotnet_ctx = nullptr;
    void *active_metal_layer = nullptr;
    uint32_t active_width = 1920;
    uint32_t active_height = 1080;
    std::string active_assembly_path;
    std::string last_log;
};

uint32_t dd_wine_register_thunk(DDWineHost *host, const char *dll_name, const char *symbol_name);
uint64_t dd_wine_thunk_stub_addr(uint32_t thunk_id);
bool dd_wine_dispatch_thunk(DDFEXCpuState *state, DDFEXMemoryMap *mem, uint32_t thunk_id, void *user_ctx);
bool dd_wine_dispatch_syscall(DDFEXCpuState *state, DDFEXMemoryMap *mem, void *user_ctx);

bool dd_wine_load_pe_image(
    DDWineHost *host,
    const uint8_t *pe_bytes,
    size_t pe_size,
    DDLoadedModule &out_mod,
    std::string &out_error
);

std::string dd_wine_resolve_path(DDWineHost *host, const std::string &win_path);
uint64_t dd_wine_alloc_handle(DDWineHost *host, DDHandleEntry entry);
bool dd_wine_close_handle(DDWineHost *host, uint64_t handle);
bool dd_wine_set_event(DDWineHost *host, uint64_t handle);
uint32_t dd_wine_wait_single(DDWineHost *host, uint64_t handle, uint32_t timeout_ms);

#endif
