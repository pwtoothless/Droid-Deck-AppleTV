#ifndef DD_FEX_H
#define DD_FEX_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Software guest page protection bits (never mapped with host PROT_EXEC).
enum {
    DD_FEX_PROT_NONE  = 0,
    DD_FEX_PROT_READ  = 1 << 0,
    DD_FEX_PROT_WRITE = 1 << 1,
    DD_FEX_PROT_EXEC  = 1 << 2
};

enum {
    DD_FEX_REG_RAX = 0,
    DD_FEX_REG_RCX = 1,
    DD_FEX_REG_RDX = 2,
    DD_FEX_REG_RBX = 3,
    DD_FEX_REG_RSP = 4,
    DD_FEX_REG_RBP = 5,
    DD_FEX_REG_RSI = 6,
    DD_FEX_REG_RDI = 7,
    DD_FEX_REG_R8  = 8,
    DD_FEX_REG_R9  = 9,
    DD_FEX_REG_R10 = 10,
    DD_FEX_REG_R11 = 11,
    DD_FEX_REG_R12 = 12,
    DD_FEX_REG_R13 = 13,
    DD_FEX_REG_R14 = 14,
    DD_FEX_REG_R15 = 15
};

enum {
    DD_FEX_FLAG_CF = 1ull << 0,
    DD_FEX_FLAG_PF = 1ull << 2,
    DD_FEX_FLAG_AF = 1ull << 4,
    DD_FEX_FLAG_ZF = 1ull << 6,
    DD_FEX_FLAG_SF = 1ull << 7,
    DD_FEX_FLAG_DF = 1ull << 10,
    DD_FEX_FLAG_OF = 1ull << 11
};

typedef enum {
    DD_FEX_STOP_NONE = 0,
    DD_FEX_STOP_HALT = 1,
    DD_FEX_STOP_EXIT = 2,
    DD_FEX_STOP_FAULT = 3,
    DD_FEX_STOP_UNSUPPORTED_INSN = 4,
    DD_FEX_STOP_STEP_LIMIT = 5
} DDFEXStopReason;

typedef struct alignas(16) {
    uint64_t lo;
    uint64_t hi;
} DDFEXXmmReg;

typedef struct {
    uint64_t gpr[16];
    uint64_t rip;
    uint64_t rflags;
    uint64_t fs_base;
    uint64_t gs_base;
    DDFEXXmmReg xmm[16];
    DDFEXStopReason stop_reason;
    int32_t exit_code;
    uint64_t fault_address;
    uint64_t instructions_executed;
} DDFEXCpuState;

typedef struct DDFEXMemoryMap DDFEXMemoryMap;
typedef struct DDFEXInterpreter DDFEXInterpreter;

typedef bool (*DDFEXThunkCallback)(
    DDFEXCpuState *state,
    DDFEXMemoryMap *mem,
    uint32_t thunk_id,
    void *user_ctx
);

typedef bool (*DDFEXSyscallCallback)(
    DDFEXCpuState *state,
    DDFEXMemoryMap *mem,
    void *user_ctx
);

// Dedicated high virtual range for Win32/POSIX import thunk stubs.
static const uint64_t DD_FEX_THUNK_BASE = 0x7FFF00000000ULL;
static const uint64_t DD_FEX_THUNK_STRIDE = 16ULL;
static const uint64_t DD_FEX_THUNK_LIMIT = 0x7FFF01000000ULL;

DDFEXMemoryMap *dd_fex_mem_create(void);
void dd_fex_mem_destroy(DDFEXMemoryMap *mem);

uint64_t dd_fex_mem_alloc(
    DDFEXMemoryMap *mem,
    uint64_t preferred_addr,
    size_t size,
    uint32_t prot
);
bool dd_fex_mem_free(DDFEXMemoryMap *mem, uint64_t addr, size_t size);
bool dd_fex_mem_protect(DDFEXMemoryMap *mem, uint64_t addr, size_t size, uint32_t prot);
bool dd_fex_mem_read(DDFEXMemoryMap *mem, uint64_t addr, void *out_buf, size_t size);
bool dd_fex_mem_write(DDFEXMemoryMap *mem, uint64_t addr, const void *data, size_t size);
size_t dd_fex_mem_resident_bytes(const DDFEXMemoryMap *mem);

DDFEXInterpreter *dd_fex_interpreter_create(DDFEXMemoryMap *mem);
void dd_fex_interpreter_destroy(DDFEXInterpreter *interp);
void dd_fex_interpreter_set_thunk_handler(
    DDFEXInterpreter *interp,
    DDFEXThunkCallback cb,
    void *user_ctx
);
void dd_fex_interpreter_set_syscall_handler(
    DDFEXInterpreter *interp,
    DDFEXSyscallCallback cb,
    void *user_ctx
);

void dd_fex_cpu_init(DDFEXCpuState *state, uint64_t entry_rip, uint64_t stack_top);
DDFEXStopReason dd_fex_interpreter_run(
    DDFEXInterpreter *interp,
    DDFEXCpuState *state,
    uint64_t max_instructions
);
void dd_fex_interpreter_invalidate_cache(DDFEXInterpreter *interp);

#ifdef __cplusplus
}
#endif

#endif
