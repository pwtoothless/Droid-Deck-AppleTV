#include "dd_fex.h"
#include "dd_graphics_loader.h"
#include "dd_wine.h"

#include <cassert>
#include <cstdio>
#include <cstring>
#include <vector>

static void test_fex_arithmetic_and_gs_tls() {
    DDFEXMemoryMap *mem = dd_fex_mem_create();
    DDFEXInterpreter *interp = dd_fex_interpreter_create(mem);

    // Map code at 0x10000000, stack at 0x20000000, TEB at 0x7FFE1000
    uint64_t code_addr = dd_fex_mem_alloc(mem, 0x10000000ULL, 4096, DD_FEX_PROT_READ | DD_FEX_PROT_WRITE | DD_FEX_PROT_EXEC);
    uint64_t stack_addr = dd_fex_mem_alloc(mem, 0x20000000ULL, 4096, DD_FEX_PROT_READ | DD_FEX_PROT_WRITE);
    uint64_t teb_addr = dd_fex_mem_alloc(mem, 0x7FFE1000ULL, 4096, DD_FEX_PROT_READ | DD_FEX_PROT_WRITE);
    assert(code_addr && stack_addr && teb_addr);

    uint64_t magic_peb = 0xDEADBEEFCAFEBABEULL;
    assert(dd_fex_mem_write(mem, teb_addr + 0x60, &magic_peb, 8));

    // x86-64 machine code:
    //   mov eax, 10          (B8 0A 00 00 00)
    //   add eax, 32          (83 C0 20)
    //   mov rcx, gs:[0x60]   (65 48 8B 0C 25 60 00 00 00 -> wait: mod=00 rm=4 SIB disp32!)
    //   Use mov rcx, [rbx + 0x60] with gs prefix instead: 65 48 8B 4B 60 (RBX=0)
    //   hlt                  (F4)
    const uint8_t code[] = {
        0xB8, 10, 0, 0, 0,
        0x83, 0xC0, 32,
        0x65, 0x48, 0x8B, 0x4B, 0x60,
        0xF4
    };
    assert(dd_fex_mem_write(mem, code_addr, code, sizeof(code)));

    DDFEXCpuState cpu{};
    dd_fex_cpu_init(&cpu, code_addr, stack_addr + 4000);
    cpu.gs_base = teb_addr;
    cpu.gpr[DD_FEX_REG_RBX] = 0;

    DDFEXStopReason stop = dd_fex_interpreter_run(interp, &cpu, 1000);
    assert(stop == DD_FEX_STOP_HALT);
    assert(cpu.gpr[DD_FEX_REG_RAX] == 42);
    assert(cpu.gpr[DD_FEX_REG_RCX] == magic_peb);
    assert(cpu.instructions_executed == 4);

    dd_fex_interpreter_destroy(interp);
    dd_fex_mem_destroy(mem);
    std::printf("[PASS] test_fex_arithmetic_and_gs_tls\n");
}

static void w16(std::vector<uint8_t> &buf, size_t off, uint16_t v) {
    std::memcpy(buf.data() + off, &v, 2);
}
static void w32(std::vector<uint8_t> &buf, size_t off, uint32_t v) {
    std::memcpy(buf.data() + off, &v, 4);
}
static void w64(std::vector<uint8_t> &buf, size_t off, uint64_t v) {
    std::memcpy(buf.data() + off, &v, 8);
}

static void test_wine_pe_loader_and_dynamic_backends(const char *frameworks_dir) {
    dd_graphics_set_search_dir(frameworks_dir);

    // Build synthetic PE32+ image: mov ecx, 77; mov eax, ecx; ret
    std::vector<uint8_t> pe(0x400, 0);
    w16(pe, 0x00, 0x5A4D);
    w32(pe, 0x3C, 0x80);
    w32(pe, 0x80, 0x00004550);
    w16(pe, 0x84, 0x8664);
    w16(pe, 0x86, 1);
    w16(pe, 0x94, 0xF0);
    const size_t opt = 0x98;
    w16(pe, opt, 0x020B);
    w32(pe, opt + 16, 0x1000);
    w64(pe, opt + 24, 0x140000000ULL);
    w32(pe, opt + 56, 0x2000);
    w32(pe, opt + 60, 0x200);
    w32(pe, opt + 108, 16);

    const size_t sec = opt + 0xF0;
    std::memcpy(pe.data() + sec, ".text", 5);
    w32(pe, sec + 8, 0x200);
    w32(pe, sec + 12, 0x1000);
    w32(pe, sec + 16, 0x200);
    w32(pe, sec + 20, 0x200);
    w32(pe, sec + 36, 0x60000020);

    const uint8_t code[] = {0xB9, 77, 0, 0, 0, 0x89, 0xC8, 0xC3};
    std::memcpy(pe.data() + 0x200, code, sizeof(code));

    DDWineHost *host = dd_wine_host_create("/tmp");
    DDWineLaunchResult res = dd_wine_host_launch_pe(
        host, pe.data(), pe.size(), DD_GFX_BACKEND_OPENGL_ANGLE, nullptr, 1280, 720, 5000
    );
    assert(res.ok);
    assert(res.exit_code == 77);
    assert(dd_graphics_active_backend() == DD_GFX_BACKEND_OPENGL_ANGLE);
    assert(dd_graphics_get_proc_address("glClearColor") != nullptr);
    assert(dd_graphics_get_proc_address("vkCreateInstance") == nullptr);

    // Switch exclusively to Vulkan (MoltenVK)
    char err[256] = {0};
    DDGraphicsDispatch vk_dispatch{};
    bool ok = dd_graphics_load_backend(DD_GFX_BACKEND_VULKAN_MOLTENVK, nullptr, 1280, 720, &vk_dispatch, err, sizeof(err));
    assert(ok);
    assert(dd_graphics_active_backend() == DD_GFX_BACKEND_VULKAN_MOLTENVK);
    assert(dd_graphics_get_proc_address("vkCreateInstance") != nullptr);
    assert(dd_graphics_get_proc_address("glClearColor") == nullptr);

    dd_graphics_unload_backend();
    assert(dd_graphics_active_backend() == DD_GFX_BACKEND_NONE);

    dd_wine_host_destroy(host);
    std::printf("[PASS] test_wine_pe_loader_and_dynamic_backends\n");
}

int main(int argc, char **argv) {
    const char *fw_dir = (argc > 1) ? argv[1] : ".";
    test_fex_arithmetic_and_gs_tls();
    test_wine_pe_loader_and_dynamic_backends(fw_dir);
    return 0;
}
