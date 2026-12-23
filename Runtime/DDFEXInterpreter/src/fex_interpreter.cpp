#include "dd_fex.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <unordered_map>
#include <vector>

uint64_t dd_fex_mem_code_epoch(DDFEXMemoryMap *mem);
bool dd_fex_mem_fetch_exec(DDFEXMemoryMap *mem, uint64_t addr, uint8_t *out_buf, size_t max_len, size_t *out_read);

namespace {

enum class OpKind : uint16_t {
    Invalid = 0,
    Nop,
    Hlt,
    Int3,
    Syscall,
    MovRR,
    MovRM,
    MovMR,
    MovRI,
    MovMI,
    MovZX,
    MovSX,
    MovSXD,
    Lea,
    PushR,
    PushI,
    PopR,
    AluRR,
    AluRM,
    AluMR,
    AluRI,
    AluMI,
    ShiftRI,
    ShiftMI,
    UnaryR,
    UnaryM,
    ImulRR,
    ImulRRI,
    Cdqe,
    Cqo,
    Cmovcc,
    Setcc,
    JmpRel,
    JmpInd,
    JccRel,
    CallRel,
    CallInd,
    Ret,
    Leave,
    RepMovsb,
    RepStosb,
    SseMovRM,
    SseMovMR,
    SseMovRR,
    SseBinRR,
    SseBinRM,
    XchgRR
};

enum class AluOp : uint8_t {
    Add = 0,
    Or  = 1,
    Adc = 2,
    Sbb = 3,
    And = 4,
    Sub = 5,
    Xor = 6,
    Cmp = 7,
    Test = 8
};

enum class ShiftOp : uint8_t {
    Rol = 0,
    Ror = 1,
    Rcl = 2,
    Rcr = 3,
    Shl = 4,
    Shr = 5,
    Sal = 6,
    Sar = 7
};

enum class UnaryOp : uint8_t {
    Neg = 0,
    Not = 1,
    Inc = 2,
    Dec = 3,
    Mul = 4,
    Imul = 5,
    Div = 6,
    Idiv = 7
};

enum class SseOp : uint8_t {
    MovSS = 0,
    MovSD,
    MovUPS,
    MovAPS,
    AddSS,
    AddSD,
    SubSS,
    SubSD,
    MulSS,
    MulSD,
    DivSS,
    DivSD,
    XorPS,
    Pxor
};

enum class SegOverride : uint8_t {
    None = 0,
    FS = 1,
    GS = 2
};

struct DecodedInsn {
    OpKind kind = OpKind::Invalid;
    uint8_t length = 0;
    uint8_t width = 8;      // operand width in bytes (1, 2, 4, 8)
    uint8_t src_width = 8;  // for MOVZX/MOVSX
    uint8_t dst_reg = 0;
    uint8_t src_reg = 0;
    uint8_t base_reg = 0xFF;
    uint8_t index_reg = 0xFF;
    uint8_t scale = 1;
    uint8_t cc = 0;
    AluOp alu_op = AluOp::Add;
    ShiftOp shift_op = ShiftOp::Shl;
    UnaryOp unary_op = UnaryOp::Inc;
    SseOp sse_op = SseOp::MovAPS;
    SegOverride seg = SegOverride::None;
    bool rip_relative = false;
    bool has_rep = false;
    int64_t disp = 0;
    uint64_t imm = 0;
};

static uint64_t width_mask(uint8_t width) {
    switch (width) {
        case 1: return 0xFFULL;
        case 2: return 0xFFFFULL;
        case 4: return 0xFFFFFFFFULL;
        default: return 0xFFFFFFFFFFFFFFFFULL;
    }
}

static uint64_t sign_bit_mask(uint8_t width) {
    switch (width) {
        case 1: return 1ULL << 7;
        case 2: return 1ULL << 15;
        case 4: return 1ULL << 31;
        default: return 1ULL << 63;
    }
}

static int64_t sign_extend(uint64_t val, uint8_t width) {
    switch (width) {
        case 1: return static_cast<int8_t>(val & 0xFF);
        case 2: return static_cast<int16_t>(val & 0xFFFF);
        case 4: return static_cast<int32_t>(val & 0xFFFFFFFF);
        default: return static_cast<int64_t>(val);
    }
}

static uint64_t read_gpr(const DDFEXCpuState *state, uint8_t reg, uint8_t width, bool high_byte_no_rex = false) {
    if (width == 1 && high_byte_no_rex && reg >= 4 && reg <= 7) {
        return (state->gpr[reg - 4] >> 8) & 0xFF;
    }
    return state->gpr[reg & 15] & width_mask(width);
}

static void write_gpr(DDFEXCpuState *state, uint8_t reg, uint8_t width, uint64_t val, bool high_byte_no_rex = false) {
    uint8_t idx = reg & 15;
    if (width == 1 && high_byte_no_rex && reg >= 4 && reg <= 7) {
        uint64_t &r = state->gpr[reg - 4];
        r = (r & ~0xFF00ULL) | ((val & 0xFFULL) << 8);
        return;
    }
    if (width == 4) {
        // 32-bit writes zero-extend to 64 bits on x86-64.
        state->gpr[idx] = val & 0xFFFFFFFFULL;
    } else if (width == 8) {
        state->gpr[idx] = val;
    } else {
        const uint64_t mask = width_mask(width);
        state->gpr[idx] = (state->gpr[idx] & ~mask) | (val & mask);
    }
}

static bool compute_parity(uint8_t low_byte) {
    uint8_t v = low_byte;
    v ^= v >> 4;
    v ^= v >> 2;
    v ^= v >> 1;
    return (v & 1) == 0;
}

static void update_logic_flags(DDFEXCpuState *state, uint64_t res, uint8_t width) {
    const uint64_t masked = res & width_mask(width);
    uint64_t flags = state->rflags & ~(DD_FEX_FLAG_CF | DD_FEX_FLAG_OF | DD_FEX_FLAG_ZF | DD_FEX_FLAG_SF | DD_FEX_FLAG_PF);
    if (masked == 0) flags |= DD_FEX_FLAG_ZF;
    if (masked & sign_bit_mask(width)) flags |= DD_FEX_FLAG_SF;
    if (compute_parity(static_cast<uint8_t>(masked))) flags |= DD_FEX_FLAG_PF;
    state->rflags = flags;
}

static void update_add_flags(DDFEXCpuState *state, uint64_t a, uint64_t b, uint64_t carry_in, uint64_t res, uint8_t width) {
    const uint64_t mask = width_mask(width);
    const uint64_t sbit = sign_bit_mask(width);
    const uint64_t am = a & mask;
    const uint64_t bm = b & mask;
    const uint64_t rm = res & mask;

    uint64_t flags = state->rflags & ~(DD_FEX_FLAG_CF | DD_FEX_FLAG_OF | DD_FEX_FLAG_ZF | DD_FEX_FLAG_SF | DD_FEX_FLAG_PF);
    bool cf = false;
    if (width == 8) {
        const unsigned __int128 sum = static_cast<unsigned __int128>(am) + bm + carry_in;
        cf = (sum >> 64) != 0;
    } else {
        cf = (am + bm + carry_in) > mask;
    }
    const bool of = ((~(am ^ bm) & (am ^ rm)) & sbit) != 0;
    if (cf) flags |= DD_FEX_FLAG_CF;
    if (of) flags |= DD_FEX_FLAG_OF;
    if (rm == 0) flags |= DD_FEX_FLAG_ZF;
    if (rm & sbit) flags |= DD_FEX_FLAG_SF;
    if (compute_parity(static_cast<uint8_t>(rm))) flags |= DD_FEX_FLAG_PF;
    state->rflags = flags;
}

static void update_sub_flags(DDFEXCpuState *state, uint64_t a, uint64_t b, uint64_t borrow_in, uint64_t res, uint8_t width) {
    const uint64_t mask = width_mask(width);
    const uint64_t sbit = sign_bit_mask(width);
    const uint64_t am = a & mask;
    const uint64_t bm = b & mask;
    const uint64_t rm = res & mask;

    uint64_t flags = state->rflags & ~(DD_FEX_FLAG_CF | DD_FEX_FLAG_OF | DD_FEX_FLAG_ZF | DD_FEX_FLAG_SF | DD_FEX_FLAG_PF);
    bool cf = false;
    if (width == 8) {
        cf = static_cast<unsigned __int128>(am) < (static_cast<unsigned __int128>(bm) + borrow_in);
    } else {
        cf = am < (bm + borrow_in);
    }
    const bool of = (((am ^ bm) & (am ^ rm)) & sbit) != 0;
    if (cf) flags |= DD_FEX_FLAG_CF;
    if (of) flags |= DD_FEX_FLAG_OF;
    if (rm == 0) flags |= DD_FEX_FLAG_ZF;
    if (rm & sbit) flags |= DD_FEX_FLAG_SF;
    if (compute_parity(static_cast<uint8_t>(rm))) flags |= DD_FEX_FLAG_PF;
    state->rflags = flags;
}

static bool eval_cc(const DDFEXCpuState *state, uint8_t cc) {
    const bool cf = (state->rflags & DD_FEX_FLAG_CF) != 0;
    const bool zf = (state->rflags & DD_FEX_FLAG_ZF) != 0;
    const bool sf = (state->rflags & DD_FEX_FLAG_SF) != 0;
    const bool of = (state->rflags & DD_FEX_FLAG_OF) != 0;
    const bool pf = (state->rflags & DD_FEX_FLAG_PF) != 0;
    switch (cc & 0xF) {
        case 0x0: return of;
        case 0x1: return !of;
        case 0x2: return cf;
        case 0x3: return !cf;
        case 0x4: return zf;
        case 0x5: return !zf;
        case 0x6: return cf || zf;
        case 0x7: return !cf && !zf;
        case 0x8: return sf;
        case 0x9: return !sf;
        case 0xA: return pf;
        case 0xB: return !pf;
        case 0xC: return sf != of;
        case 0xD: return sf == of;
        case 0xE: return zf || (sf != of);
        case 0xF: return !zf && (sf == of);
        default: return false;
    }
}

static uint64_t read_imm_u(const uint8_t *code, size_t &pos, uint8_t bytes) {
    uint64_t val = 0;
    std::memcpy(&val, code + pos, bytes);
    pos += bytes;
    return val;
}

static int64_t read_imm_s(const uint8_t *code, size_t &pos, uint8_t bytes) {
    return sign_extend(read_imm_u(code, pos, bytes), bytes);
}

struct ModRMResult {
    bool is_reg = false;
    uint8_t reg_field = 0;
    uint8_t rm_reg = 0;
    uint8_t base_reg = 0xFF;
    uint8_t index_reg = 0xFF;
    uint8_t scale = 1;
    bool rip_relative = false;
    int64_t disp = 0;
};

static bool decode_modrm(
    const uint8_t *code,
    size_t max_len,
    size_t &pos,
    uint8_t rex_r,
    uint8_t rex_x,
    uint8_t rex_b,
    ModRMResult &out
) {
    if (pos >= max_len) return false;
    const uint8_t modrm = code[pos++];
    const uint8_t mod = (modrm >> 6) & 3;
    const uint8_t reg = ((modrm >> 3) & 7) | (rex_r << 3);
    const uint8_t rm_low = modrm & 7;
    const uint8_t rm = rm_low | (rex_b << 3);

    out.reg_field = reg;
    if (mod == 3) {
        out.is_reg = true;
        out.rm_reg = rm;
        return true;
    }

    out.is_reg = false;
    if (rm_low == 4) {
        if (pos >= max_len) return false;
        const uint8_t sib = code[pos++];
        const uint8_t scale = static_cast<uint8_t>(1 << ((sib >> 6) & 3));
        const uint8_t index_low = (sib >> 3) & 7;
        const uint8_t index = index_low | (rex_x << 3);
        const uint8_t base_low = sib & 7;
        const uint8_t base = base_low | (rex_b << 3);

        out.scale = scale;
        out.index_reg = (index == 4) ? 0xFF : index;
        if (mod == 0 && base_low == 5) {
            if (pos + 4 > max_len) return false;
            out.base_reg = 0xFF;
            out.disp = read_imm_s(code, pos, 4);
            return true;
        }
        out.base_reg = base;
    } else if (mod == 0 && rm_low == 5) {
        if (pos + 4 > max_len) return false;
        out.rip_relative = true;
        out.disp = read_imm_s(code, pos, 4);
        return true;
    } else {
        out.base_reg = rm;
    }

    if (mod == 1) {
        if (pos + 1 > max_len) return false;
        out.disp = read_imm_s(code, pos, 1);
    } else if (mod == 2) {
        if (pos + 4 > max_len) return false;
        out.disp = read_imm_s(code, pos, 4);
    }
    return true;
}

static void apply_modrm_mem(DecodedInsn &insn, const ModRMResult &m) {
    insn.base_reg = m.base_reg;
    insn.index_reg = m.index_reg;
    insn.scale = m.scale;
    insn.rip_relative = m.rip_relative;
    insn.disp = m.disp;
}

static DecodedInsn decode_instruction(const uint8_t *code, size_t max_len) {
    DecodedInsn insn;
    if (max_len == 0) return insn;

    size_t pos = 0;
    bool op_16 = false;
    bool has_rep = false;
    bool has_repne = false;
    uint8_t rex = 0;
    bool has_rex = false;
    SegOverride seg = SegOverride::None;

    while (pos < max_len) {
        const uint8_t b = code[pos];
        if (b == 0x66) { op_16 = true; ++pos; }
        else if (b == 0x67) { ++pos; }
        else if (b == 0x64) { seg = SegOverride::FS; ++pos; }
        else if (b == 0x65) { seg = SegOverride::GS; ++pos; }
        else if (b == 0xF2) { has_repne = true; ++pos; }
        else if (b == 0xF3) { has_rep = true; ++pos; }
        else if (b == 0xF0 || b == 0x2E || b == 0x3E || b == 0x26 || b == 0x36) { ++pos; }
        else if (b >= 0x40 && b <= 0x4F) { rex = b; has_rex = true; ++pos; }
        else break;
    }
    if (pos >= max_len) return insn;

    const uint8_t rex_w = (rex >> 3) & 1;
    const uint8_t rex_r = (rex >> 2) & 1;
    const uint8_t rex_x = (rex >> 1) & 1;
    const uint8_t rex_b = (rex >> 0) & 1;
    const uint8_t default_w = rex_w ? 8 : (op_16 ? 2 : 4);
    const uint8_t imm_w = (default_w == 8) ? 4 : default_w;

    insn.seg = seg;
    insn.has_rep = has_rep;
    const uint8_t op = code[pos++];

    auto finish = [&](OpKind k) {
        insn.kind = k;
        insn.length = static_cast<uint8_t>(pos);
        return insn;
    };

    // NOP / XCHG EAX, EAX
    if (op == 0x90 && !rex_b) {
        return finish(OpKind::Nop);
    }
    if (op == 0xF4) return finish(OpKind::Hlt);
    if (op == 0xCC) return finish(OpKind::Int3);
    if (op == 0xC3) return finish(OpKind::Ret);
    if (op == 0xC2) {
        if (pos + 2 > max_len) return insn;
        insn.imm = read_imm_u(code, pos, 2);
        return finish(OpKind::Ret);
    }
    if (op == 0xC9) return finish(OpKind::Leave);
    if (op == 0x98) { insn.width = default_w; return finish(OpKind::Cdqe); }
    if (op == 0x99) { insn.width = default_w; return finish(OpKind::Cqo); }
    if (op == 0xA4) return finish(OpKind::RepMovsb);
    if (op == 0xAA) return finish(OpKind::RepStosb);

    // PUSH r64 / POP r64
    if (op >= 0x50 && op <= 0x57) {
        insn.dst_reg = (op - 0x50) | (rex_b << 3);
        insn.width = op_16 ? 2 : 8;
        return finish(OpKind::PushR);
    }
    if (op >= 0x58 && op <= 0x5F) {
        insn.dst_reg = (op - 0x58) | (rex_b << 3);
        insn.width = op_16 ? 2 : 8;
        return finish(OpKind::PopR);
    }
    if (op == 0x68 || op == 0x6A) {
        const uint8_t ib = (op == 0x6A) ? 1 : 4;
        if (pos + ib > max_len) return insn;
        insn.imm = static_cast<uint64_t>(read_imm_s(code, pos, ib));
        insn.width = 8;
        return finish(OpKind::PushI);
    }

    // MOV reg, imm (B0..BF)
    if (op >= 0xB0 && op <= 0xB7) {
        if (pos + 1 > max_len) return insn;
        insn.dst_reg = (op - 0xB0) | (rex_b << 3);
        insn.width = 1;
        insn.imm = read_imm_u(code, pos, 1);
        return finish(OpKind::MovRI);
    }
    if (op >= 0xB8 && op <= 0xBF) {
        const uint8_t w = rex_w ? 8 : (op_16 ? 2 : 4);
        if (pos + w > max_len) return insn;
        insn.dst_reg = (op - 0xB8) | (rex_b << 3);
        insn.width = w;
        insn.imm = read_imm_u(code, pos, w);
        return finish(OpKind::MovRI);
    }

    // XCHG rAX, r
    if (op >= 0x90 && op <= 0x97) {
        insn.dst_reg = 0;
        insn.src_reg = (op - 0x90) | (rex_b << 3);
        insn.width = default_w;
        return finish(OpKind::XchgRR);
    }

    // ALU r/m, r and r, r/m (00..3D)
    if ((op & 0xC4) == 0x00 && (op & 0x07) <= 5) {
        const uint8_t group = (op >> 3) & 7;
        const uint8_t dir = op & 7;
        const uint8_t w = (dir == 0 || dir == 2 || dir == 4) ? 1 : default_w;
        insn.alu_op = static_cast<AluOp>(group);
        insn.width = w;
        if (dir == 4 || dir == 5) {
            const uint8_t iw = (w == 8) ? 4 : w;
            if (pos + iw > max_len) return insn;
            insn.dst_reg = 0;
            insn.imm = static_cast<uint64_t>(read_imm_s(code, pos, iw));
            return finish(OpKind::AluRI);
        }
        ModRMResult m;
        if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m)) return insn;
        const bool reg_is_dst = (dir == 2 || dir == 3);
        if (m.is_reg) {
            insn.dst_reg = reg_is_dst ? m.reg_field : m.rm_reg;
            insn.src_reg = reg_is_dst ? m.rm_reg : m.reg_field;
            return finish(OpKind::AluRR);
        }
        apply_modrm_mem(insn, m);
        if (reg_is_dst) {
            insn.dst_reg = m.reg_field;
            return finish(OpKind::AluRM);
        }
        insn.src_reg = m.reg_field;
        return finish(OpKind::AluMR);
    }

    // TEST r/m, r and TEST rAX, imm
    if (op == 0x84 || op == 0x85) {
        ModRMResult m;
        if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m)) return insn;
        insn.alu_op = AluOp::Test;
        insn.width = (op == 0x84) ? 1 : default_w;
        if (m.is_reg) {
            insn.dst_reg = m.rm_reg;
            insn.src_reg = m.reg_field;
            return finish(OpKind::AluRR);
        }
        apply_modrm_mem(insn, m);
        insn.src_reg = m.reg_field;
        return finish(OpKind::AluMR);
    }
    if (op == 0xA8 || op == 0xA9) {
        const uint8_t w = (op == 0xA8) ? 1 : default_w;
        const uint8_t iw = (w == 8) ? 4 : w;
        if (pos + iw > max_len) return insn;
        insn.alu_op = AluOp::Test;
        insn.width = w;
        insn.dst_reg = 0;
        insn.imm = static_cast<uint64_t>(read_imm_s(code, pos, iw));
        return finish(OpKind::AluRI);
    }

    // Group 1 ALU r/m, imm (80, 81, 83)
    if (op == 0x80 || op == 0x81 || op == 0x83) {
        ModRMResult m;
        if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m)) return insn;
        const uint8_t w = (op == 0x80) ? 1 : default_w;
        const uint8_t iw = (op == 0x80 || op == 0x83) ? 1 : imm_w;
        if (pos + iw > max_len) return insn;
        insn.alu_op = static_cast<AluOp>(m.reg_field & 7);
        insn.width = w;
        insn.imm = static_cast<uint64_t>(read_imm_s(code, pos, iw));
        if (m.is_reg) {
            insn.dst_reg = m.rm_reg;
            return finish(OpKind::AluRI);
        }
        apply_modrm_mem(insn, m);
        return finish(OpKind::AluMI);
    }

    // MOV r/m, r and r, r/m (88..8B)
    if (op >= 0x88 && op <= 0x8B) {
        ModRMResult m;
        if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m)) return insn;
        const uint8_t w = (op == 0x88 || op == 0x8A) ? 1 : default_w;
        const bool reg_is_dst = (op == 0x8A || op == 0x8B);
        insn.width = w;
        if (m.is_reg) {
            insn.dst_reg = reg_is_dst ? m.reg_field : m.rm_reg;
            insn.src_reg = reg_is_dst ? m.rm_reg : m.reg_field;
            return finish(OpKind::MovRR);
        }
        apply_modrm_mem(insn, m);
        if (reg_is_dst) {
            insn.dst_reg = m.reg_field;
            return finish(OpKind::MovRM);
        }
        insn.src_reg = m.reg_field;
        return finish(OpKind::MovMR);
    }

    // MOV r/m, imm (C6 /0, C7 /0)
    if (op == 0xC6 || op == 0xC7) {
        ModRMResult m;
        if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m)) return insn;
        if ((m.reg_field & 7) != 0) return insn;
        const uint8_t w = (op == 0xC6) ? 1 : default_w;
        const uint8_t iw = (op == 0xC6) ? 1 : imm_w;
        if (pos + iw > max_len) return insn;
        insn.width = w;
        insn.imm = static_cast<uint64_t>(read_imm_s(code, pos, iw));
        if (m.is_reg) {
            insn.dst_reg = m.rm_reg;
            return finish(OpKind::MovRI);
        }
        apply_modrm_mem(insn, m);
        return finish(OpKind::MovMI);
    }

    // LEA r, m (8D)
    if (op == 0x8D) {
        ModRMResult m;
        if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m) || m.is_reg) return insn;
        insn.width = default_w;
        insn.dst_reg = m.reg_field;
        apply_modrm_mem(insn, m);
        return finish(OpKind::Lea);
    }

    // MOVSXD r64, r/m32 (63)
    if (op == 0x63) {
        ModRMResult m;
        if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m)) return insn;
        insn.width = default_w;
        insn.src_width = 4;
        insn.dst_reg = m.reg_field;
        if (m.is_reg) {
            insn.src_reg = m.rm_reg;
        } else {
            apply_modrm_mem(insn, m);
        }
        return finish(OpKind::MovSXD);
    }

    // IMUL r, r/m, imm (69, 6B)
    if (op == 0x69 || op == 0x6B) {
        ModRMResult m;
        if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m)) return insn;
        const uint8_t iw = (op == 0x6B) ? 1 : imm_w;
        if (pos + iw > max_len) return insn;
        insn.width = default_w;
        insn.dst_reg = m.reg_field;
        if (m.is_reg) insn.src_reg = m.rm_reg;
        else apply_modrm_mem(insn, m);
        insn.imm = static_cast<uint64_t>(read_imm_s(code, pos, iw));
        return finish(OpKind::ImulRRI);
    }

    // Shifts (C0, C1, D0, D1, D2, D3)
    if (op == 0xC0 || op == 0xC1 || op == 0xD0 || op == 0xD1) {
        ModRMResult m;
        if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m)) return insn;
        const uint8_t w = (op == 0xC0 || op == 0xD0) ? 1 : default_w;
        uint64_t count = 1;
        if (op == 0xC0 || op == 0xC1) {
            if (pos >= max_len) return insn;
            count = code[pos++];
        }
        insn.shift_op = static_cast<ShiftOp>(m.reg_field & 7);
        insn.width = w;
        insn.imm = count;
        if (m.is_reg) {
            insn.dst_reg = m.rm_reg;
            return finish(OpKind::ShiftRI);
        }
        apply_modrm_mem(insn, m);
        return finish(OpKind::ShiftMI);
    }

    // Group 3 (F6, F7) and Group 5 (FE, FF)
    if (op == 0xF6 || op == 0xF7) {
        ModRMResult m;
        if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m)) return insn;
        const uint8_t sub = m.reg_field & 7;
        const uint8_t w = (op == 0xF6) ? 1 : default_w;
        insn.width = w;
        if (sub == 0 || sub == 1) {
            const uint8_t iw = (op == 0xF6) ? 1 : imm_w;
            if (pos + iw > max_len) return insn;
            insn.alu_op = AluOp::Test;
            insn.imm = static_cast<uint64_t>(read_imm_s(code, pos, iw));
            if (m.is_reg) {
                insn.dst_reg = m.rm_reg;
                return finish(OpKind::AluRI);
            }
            apply_modrm_mem(insn, m);
            return finish(OpKind::AluMI);
        }
        switch (sub) {
            case 2: insn.unary_op = UnaryOp::Not; break;
            case 3: insn.unary_op = UnaryOp::Neg; break;
            case 4: insn.unary_op = UnaryOp::Mul; break;
            case 5: insn.unary_op = UnaryOp::Imul; break;
            case 6: insn.unary_op = UnaryOp::Div; break;
            case 7: insn.unary_op = UnaryOp::Idiv; break;
            default: return insn;
        }
        if (m.is_reg) {
            insn.dst_reg = m.rm_reg;
            return finish(OpKind::UnaryR);
        }
        apply_modrm_mem(insn, m);
        return finish(OpKind::UnaryM);
    }

    if (op == 0xFE || op == 0xFF) {
        ModRMResult m;
        if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m)) return insn;
        const uint8_t sub = m.reg_field & 7;
        insn.width = (op == 0xFE) ? 1 : default_w;
        if (sub == 0 || sub == 1) {
            insn.unary_op = (sub == 0) ? UnaryOp::Inc : UnaryOp::Dec;
            if (m.is_reg) {
                insn.dst_reg = m.rm_reg;
                return finish(OpKind::UnaryR);
            }
            apply_modrm_mem(insn, m);
            return finish(OpKind::UnaryM);
        }
        if (op == 0xFF && (sub == 2 || sub == 4)) {
            insn.width = 8;
            if (m.is_reg) insn.dst_reg = m.rm_reg;
            else { insn.dst_reg = 0xFF; apply_modrm_mem(insn, m); }
            return finish(sub == 2 ? OpKind::CallInd : OpKind::JmpInd);
        }
        return insn;
    }

    // Jumps & Calls (rel8/rel32)
    if (op == 0xEB || op == 0xE9 || op == 0xE8) {
        const uint8_t iw = (op == 0xEB) ? 1 : 4;
        if (pos + iw > max_len) return insn;
        insn.disp = read_imm_s(code, pos, iw);
        if (op == 0xE8) return finish(OpKind::CallRel);
        return finish(OpKind::JmpRel);
    }
    if (op >= 0x70 && op <= 0x7F) {
        if (pos + 1 > max_len) return insn;
        insn.cc = op & 0xF;
        insn.disp = read_imm_s(code, pos, 1);
        return finish(OpKind::JccRel);
    }

    // Two-byte opcodes (0F ...)
    if (op == 0x0F) {
        if (pos >= max_len) return insn;
        const uint8_t op2 = code[pos++];

        if (op2 == 0x05) return finish(OpKind::Syscall);
        if (op2 == 0x1F) {
            ModRMResult m;
            if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m)) return insn;
            return finish(OpKind::Nop);
        }
        if (op2 >= 0x80 && op2 <= 0x8F) {
            if (pos + 4 > max_len) return insn;
            insn.cc = op2 & 0xF;
            insn.disp = read_imm_s(code, pos, 4);
            return finish(OpKind::JccRel);
        }
        if (op2 >= 0x40 && op2 <= 0x4F) {
            ModRMResult m;
            if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m)) return insn;
            insn.cc = op2 & 0xF;
            insn.width = default_w;
            insn.dst_reg = m.reg_field;
            if (m.is_reg) insn.src_reg = m.rm_reg;
            else apply_modrm_mem(insn, m);
            return finish(OpKind::Cmovcc);
        }
        if (op2 >= 0x90 && op2 <= 0x9F) {
            ModRMResult m;
            if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m)) return insn;
            insn.cc = op2 & 0xF;
            insn.width = 1;
            if (m.is_reg) insn.dst_reg = m.rm_reg;
            else { insn.dst_reg = 0xFF; apply_modrm_mem(insn, m); }
            return finish(OpKind::Setcc);
        }
        if (op2 == 0xAF) {
            ModRMResult m;
            if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m)) return insn;
            insn.width = default_w;
            insn.dst_reg = m.reg_field;
            if (m.is_reg) insn.src_reg = m.rm_reg;
            else apply_modrm_mem(insn, m);
            return finish(OpKind::ImulRR);
        }
        if (op2 == 0xB6 || op2 == 0xB7 || op2 == 0xBE || op2 == 0xBF) {
            ModRMResult m;
            if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m)) return insn;
            insn.width = default_w;
            insn.src_width = (op2 == 0xB6 || op2 == 0xBE) ? 1 : 2;
            insn.dst_reg = m.reg_field;
            if (m.is_reg) insn.src_reg = m.rm_reg;
            else apply_modrm_mem(insn, m);
            return finish((op2 == 0xB6 || op2 == 0xB7) ? OpKind::MovZX : OpKind::MovSX);
        }

        // Core SSE / SSE2 scalar & vector instructions
        if (op2 == 0x10 || op2 == 0x11 || op2 == 0x28 || op2 == 0x29 ||
            op2 == 0x57 || op2 == 0x58 || op2 == 0x59 || op2 == 0x5C || op2 == 0x5E || op2 == 0xEF) {
            ModRMResult m;
            if (!decode_modrm(code, max_len, pos, rex_r, rex_x, rex_b, m)) return insn;
            const bool store = (op2 == 0x11 || op2 == 0x29);
            if (op2 == 0x10 || op2 == 0x11) {
                insn.sse_op = has_rep ? SseOp::MovSS : (has_repne ? SseOp::MovSD : SseOp::MovUPS);
            } else if (op2 == 0x28 || op2 == 0x29) {
                insn.sse_op = SseOp::MovAPS;
            } else if (op2 == 0x57) {
                insn.sse_op = SseOp::XorPS;
            } else if (op2 == 0xEF) {
                insn.sse_op = SseOp::Pxor;
            } else if (op2 == 0x58) {
                insn.sse_op = has_repne ? SseOp::AddSD : SseOp::AddSS;
            } else if (op2 == 0x5C) {
                insn.sse_op = has_repne ? SseOp::SubSD : SseOp::SubSS;
            } else if (op2 == 0x59) {
                insn.sse_op = has_repne ? SseOp::MulSD : SseOp::MulSS;
            } else if (op2 == 0x5E) {
                insn.sse_op = has_repne ? SseOp::DivSD : SseOp::DivSS;
            }

            if (m.is_reg) {
                insn.dst_reg = store ? m.rm_reg : m.reg_field;
                insn.src_reg = store ? m.reg_field : m.rm_reg;
                if (op2 == 0x10 || op2 == 0x11 || op2 == 0x28 || op2 == 0x29) {
                    return finish(OpKind::SseMovRR);
                }
                return finish(OpKind::SseBinRR);
            }
            apply_modrm_mem(insn, m);
            if (store) {
                insn.src_reg = m.reg_field;
                return finish(OpKind::SseMovMR);
            }
            insn.dst_reg = m.reg_field;
            if (op2 == 0x10 || op2 == 0x28) {
                return finish(OpKind::SseMovRM);
            }
            return finish(OpKind::SseBinRM);
        }
    }

    (void)has_rex;
    return insn;
}

static uint64_t compute_ea(const DDFEXCpuState *state, const DecodedInsn &insn, uint64_t next_rip) {
    uint64_t addr = 0;
    if (insn.rip_relative) {
        addr = next_rip + static_cast<uint64_t>(insn.disp);
    } else {
        if (insn.base_reg != 0xFF) {
            addr += state->gpr[insn.base_reg & 15];
        }
        if (insn.index_reg != 0xFF) {
            addr += state->gpr[insn.index_reg & 15] * insn.scale;
        }
        addr += static_cast<uint64_t>(insn.disp);
    }
    if (insn.seg == SegOverride::FS) addr += state->fs_base;
    else if (insn.seg == SegOverride::GS) addr += state->gs_base;
    return addr;
}

static bool mem_read_u(DDFEXMemoryMap *mem, uint64_t addr, uint8_t width, uint64_t &out_val) {
    out_val = 0;
    return dd_fex_mem_read(mem, addr, &out_val, width);
}

static bool mem_write_u(DDFEXMemoryMap *mem, uint64_t addr, uint8_t width, uint64_t val) {
    return dd_fex_mem_write(mem, addr, &val, width);
}

static uint64_t exec_alu(DDFEXCpuState *state, AluOp op, uint64_t a, uint64_t b, uint8_t width, bool &writes_back) {
    const uint64_t mask = width_mask(width);
    const uint64_t carry = (state->rflags & DD_FEX_FLAG_CF) ? 1 : 0;
    writes_back = true;
    switch (op) {
        case AluOp::Add: {
            const uint64_t r = (a + b) & mask;
            update_add_flags(state, a, b, 0, r, width);
            return r;
        }
        case AluOp::Adc: {
            const uint64_t r = (a + b + carry) & mask;
            update_add_flags(state, a, b, carry, r, width);
            return r;
        }
        case AluOp::Sub: {
            const uint64_t r = (a - b) & mask;
            update_sub_flags(state, a, b, 0, r, width);
            return r;
        }
        case AluOp::Sbb: {
            const uint64_t r = (a - b - carry) & mask;
            update_sub_flags(state, a, b, carry, r, width);
            return r;
        }
        case AluOp::Cmp: {
            writes_back = false;
            const uint64_t r = (a - b) & mask;
            update_sub_flags(state, a, b, 0, r, width);
            return r;
        }
        case AluOp::And: {
            const uint64_t r = (a & b) & mask;
            update_logic_flags(state, r, width);
            return r;
        }
        case AluOp::Test: {
            writes_back = false;
            const uint64_t r = (a & b) & mask;
            update_logic_flags(state, r, width);
            return r;
        }
        case AluOp::Or: {
            const uint64_t r = (a | b) & mask;
            update_logic_flags(state, r, width);
            return r;
        }
        case AluOp::Xor: {
            const uint64_t r = (a ^ b) & mask;
            update_logic_flags(state, r, width);
            return r;
        }
    }
    return a;
}

static uint64_t exec_shift(DDFEXCpuState *state, ShiftOp op, uint64_t a, uint64_t count, uint8_t width) {
    const uint8_t bits = width * 8;
    const uint8_t c = static_cast<uint8_t>(count & (width == 8 ? 0x3F : 0x1F));
    const uint64_t mask = width_mask(width);
    const uint64_t val = a & mask;
    if (c == 0) return val;

    uint64_t res = val;
    bool cf = false;
    switch (op) {
        case ShiftOp::Shl:
        case ShiftOp::Sal:
            cf = ((val >> (bits - c)) & 1) != 0;
            res = (val << c) & mask;
            break;
        case ShiftOp::Shr:
            cf = ((val >> (c - 1)) & 1) != 0;
            res = val >> c;
            break;
        case ShiftOp::Sar: {
            const int64_t sv = sign_extend(val, width);
            cf = ((sv >> (c - 1)) & 1) != 0;
            res = static_cast<uint64_t>(sv >> c) & mask;
            break;
        }
        case ShiftOp::Rol:
            res = ((val << (c % bits)) | (val >> (bits - (c % bits)))) & mask;
            cf = (res & 1) != 0;
            break;
        case ShiftOp::Ror:
            res = ((val >> (c % bits)) | (val << (bits - (c % bits)))) & mask;
            cf = (res & sign_bit_mask(width)) != 0;
            break;
        default:
            break;
    }
    update_logic_flags(state, res, width);
    if (cf) state->rflags |= DD_FEX_FLAG_CF;
    return res;
}

static void exec_sse_bin(DDFEXXmmReg &dst, const DDFEXXmmReg &src, SseOp op) {
    auto as_f32 = [](const DDFEXXmmReg &r) {
        float v;
        std::memcpy(&v, &r.lo, sizeof(float));
        return v;
    };
    auto as_f64 = [](const DDFEXXmmReg &r) {
        double v;
        std::memcpy(&v, &r.lo, sizeof(double));
        return v;
    };
    auto set_f32 = [](DDFEXXmmReg &r, float v) {
        uint32_t bits = 0;
        std::memcpy(&bits, &v, sizeof(bits));
        r.lo = (r.lo & ~0xFFFFFFFFULL) | bits;
    };
    auto set_f64 = [](DDFEXXmmReg &r, double v) {
        std::memcpy(&r.lo, &v, sizeof(double));
    };

    switch (op) {
        case SseOp::AddSS: set_f32(dst, as_f32(dst) + as_f32(src)); break;
        case SseOp::SubSS: set_f32(dst, as_f32(dst) - as_f32(src)); break;
        case SseOp::MulSS: set_f32(dst, as_f32(dst) * as_f32(src)); break;
        case SseOp::DivSS: set_f32(dst, as_f32(dst) / as_f32(src)); break;
        case SseOp::AddSD: set_f64(dst, as_f64(dst) + as_f64(src)); break;
        case SseOp::SubSD: set_f64(dst, as_f64(dst) - as_f64(src)); break;
        case SseOp::MulSD: set_f64(dst, as_f64(dst) * as_f64(src)); break;
        case SseOp::DivSD: set_f64(dst, as_f64(dst) / as_f64(src)); break;
        case SseOp::XorPS:
        case SseOp::Pxor:
            dst.lo ^= src.lo;
            dst.hi ^= src.hi;
            break;
        default:
            break;
    }
}

struct CachedBlock {
    uint64_t start_rip = 0;
    uint64_t end_rip = 0;
    std::vector<DecodedInsn> insns;
};

}  // namespace

struct DDFEXInterpreter {
    DDFEXMemoryMap *mem = nullptr;
    DDFEXThunkCallback thunk_cb = nullptr;
    void *thunk_ctx = nullptr;
    DDFEXSyscallCallback syscall_cb = nullptr;
    void *syscall_ctx = nullptr;
    uint64_t cached_epoch = 0;
    std::unordered_map<uint64_t, CachedBlock> block_cache;
};

DDFEXInterpreter *dd_fex_interpreter_create(DDFEXMemoryMap *mem) {
    auto *interp = new DDFEXInterpreter();
    interp->mem = mem;
    return interp;
}

void dd_fex_interpreter_destroy(DDFEXInterpreter *interp) {
    delete interp;
}

void dd_fex_interpreter_set_thunk_handler(DDFEXInterpreter *interp, DDFEXThunkCallback cb, void *user_ctx) {
    if (!interp) return;
    interp->thunk_cb = cb;
    interp->thunk_ctx = user_ctx;
}

void dd_fex_interpreter_set_syscall_handler(DDFEXInterpreter *interp, DDFEXSyscallCallback cb, void *user_ctx) {
    if (!interp) return;
    interp->syscall_cb = cb;
    interp->syscall_ctx = user_ctx;
}

void dd_fex_cpu_init(DDFEXCpuState *state, uint64_t entry_rip, uint64_t stack_top) {
    if (!state) return;
    std::memset(state, 0, sizeof(*state));
    state->rip = entry_rip;
    state->gpr[DD_FEX_REG_RSP] = stack_top;
    state->rflags = 0x202;  // IF | reserved bit 1
}

void dd_fex_interpreter_invalidate_cache(DDFEXInterpreter *interp) {
    if (!interp) return;
    interp->block_cache.clear();
}

static const DecodedInsn *fetch_or_decode_insn(DDFEXInterpreter *interp, uint64_t rip, DecodedInsn &scratch) {
    const uint64_t epoch = dd_fex_mem_code_epoch(interp->mem);
    if (epoch != interp->cached_epoch) {
        interp->block_cache.clear();
        interp->cached_epoch = epoch;
    }

    auto it = interp->block_cache.find(rip);
    if (it != interp->block_cache.end() && !it->second.insns.empty()) {
        scratch = it->second.insns[0];
        return &scratch;
    }

    uint8_t bytes[64];
    size_t n = 0;
    if (!dd_fex_mem_fetch_exec(interp->mem, rip, bytes, sizeof(bytes), &n) || n == 0) {
        return nullptr;
    }

    CachedBlock blk;
    blk.start_rip = rip;
    size_t offset = 0;
    while (offset < n && blk.insns.size() < 16) {
        DecodedInsn di = decode_instruction(bytes + offset, n - offset);
        if (di.kind == OpKind::Invalid || di.length == 0) {
            break;
        }
        blk.insns.push_back(di);
        offset += di.length;
        if (di.kind == OpKind::JmpRel || di.kind == OpKind::JmpInd || di.kind == OpKind::JccRel ||
            di.kind == OpKind::CallRel || di.kind == OpKind::CallInd || di.kind == OpKind::Ret ||
            di.kind == OpKind::Hlt || di.kind == OpKind::Int3 || di.kind == OpKind::Syscall) {
            break;
        }
    }

    if (blk.insns.empty()) {
        return nullptr;
    }
    blk.end_rip = rip + offset;
    scratch = blk.insns[0];
    interp->block_cache.emplace(rip, std::move(blk));
    return &scratch;
}

DDFEXStopReason dd_fex_interpreter_run(
    DDFEXInterpreter *interp,
    DDFEXCpuState *state,
    uint64_t max_instructions
) {
    if (!interp || !interp->mem || !state) {
        return DD_FEX_STOP_FAULT;
    }

    state->stop_reason = DD_FEX_STOP_NONE;
    uint64_t steps = 0;

    auto push64 = [&](uint64_t val) -> bool {
        state->gpr[DD_FEX_REG_RSP] -= 8;
        return mem_write_u(interp->mem, state->gpr[DD_FEX_REG_RSP], 8, val);
    };

    auto pop64 = [&](uint64_t &val) -> bool {
        if (!mem_read_u(interp->mem, state->gpr[DD_FEX_REG_RSP], 8, val)) {
            return false;
        }
        state->gpr[DD_FEX_REG_RSP] += 8;
        return true;
    };

    while (max_instructions == 0 || steps < max_instructions) {
        // Intercept thunk stub addresses before instruction fetch.
        if (state->rip >= DD_FEX_THUNK_BASE && state->rip < DD_FEX_THUNK_LIMIT) {
            const uint32_t thunk_id = static_cast<uint32_t>((state->rip - DD_FEX_THUNK_BASE) / DD_FEX_THUNK_STRIDE);
            if (!interp->thunk_cb) {
                state->stop_reason = DD_FEX_STOP_FAULT;
                state->fault_address = state->rip;
                return state->stop_reason;
            }
            const bool keep_going = interp->thunk_cb(state, interp->mem, thunk_id, interp->thunk_ctx);
            if (!keep_going) {
                if (state->stop_reason == DD_FEX_STOP_NONE) {
                    state->stop_reason = DD_FEX_STOP_EXIT;
                }
                return state->stop_reason;
            }
            uint64_t ret_addr = 0;
            if (!pop64(ret_addr)) {
                state->stop_reason = DD_FEX_STOP_FAULT;
                state->fault_address = state->gpr[DD_FEX_REG_RSP];
                return state->stop_reason;
            }
            state->rip = ret_addr;
            continue;
        }

        DecodedInsn insn;
        if (!fetch_or_decode_insn(interp, state->rip, insn)) {
            uint8_t probe = 0;
            if (!dd_fex_mem_read(interp->mem, state->rip, &probe, 1)) {
                state->stop_reason = DD_FEX_STOP_FAULT;
                state->fault_address = state->rip;
            } else {
                state->stop_reason = DD_FEX_STOP_UNSUPPORTED_INSN;
                state->fault_address = state->rip;
            }
            return state->stop_reason;
        }

        const uint64_t next_rip = state->rip + insn.length;
        state->rip = next_rip;
        ++steps;
        ++state->instructions_executed;

        switch (insn.kind) {
            case OpKind::Nop:
                break;

            case OpKind::Hlt:
            case OpKind::Int3:
                state->stop_reason = DD_FEX_STOP_HALT;
                return state->stop_reason;

            case OpKind::Syscall:
                if (!interp->syscall_cb || !interp->syscall_cb(state, interp->mem, interp->syscall_ctx)) {
                    if (state->stop_reason == DD_FEX_STOP_NONE) {
                        state->stop_reason = DD_FEX_STOP_EXIT;
                    }
                    return state->stop_reason;
                }
                break;

            case OpKind::MovRR:
                write_gpr(state, insn.dst_reg, insn.width, read_gpr(state, insn.src_reg, insn.width));
                break;

            case OpKind::MovRM: {
                const uint64_t ea = compute_ea(state, insn, next_rip);
                uint64_t v = 0;
                if (!mem_read_u(interp->mem, ea, insn.width, v)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = ea;
                    return state->stop_reason;
                }
                write_gpr(state, insn.dst_reg, insn.width, v);
                break;
            }

            case OpKind::MovMR: {
                const uint64_t ea = compute_ea(state, insn, next_rip);
                const uint64_t v = read_gpr(state, insn.src_reg, insn.width);
                if (!mem_write_u(interp->mem, ea, insn.width, v)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = ea;
                    return state->stop_reason;
                }
                break;
            }

            case OpKind::MovRI:
                write_gpr(state, insn.dst_reg, insn.width, insn.imm);
                break;

            case OpKind::MovMI: {
                const uint64_t ea = compute_ea(state, insn, next_rip);
                if (!mem_write_u(interp->mem, ea, insn.width, insn.imm)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = ea;
                    return state->stop_reason;
                }
                break;
            }

            case OpKind::MovZX:
            case OpKind::MovSX:
            case OpKind::MovSXD: {
                uint64_t raw = 0;
                if (insn.base_reg == 0xFF && insn.index_reg == 0xFF && !insn.rip_relative) {
                    raw = read_gpr(state, insn.src_reg, insn.src_width);
                } else {
                    const uint64_t ea = compute_ea(state, insn, next_rip);
                    if (!mem_read_u(interp->mem, ea, insn.src_width, raw)) {
                        state->stop_reason = DD_FEX_STOP_FAULT;
                        state->fault_address = ea;
                        return state->stop_reason;
                    }
                }
                const uint64_t out = (insn.kind == OpKind::MovZX)
                    ? (raw & width_mask(insn.src_width))
                    : static_cast<uint64_t>(sign_extend(raw, insn.src_width));
                write_gpr(state, insn.dst_reg, insn.width, out);
                break;
            }

            case OpKind::Lea: {
                const uint64_t ea = compute_ea(state, insn, next_rip);
                write_gpr(state, insn.dst_reg, insn.width, ea);
                break;
            }

            case OpKind::PushR:
                if (!push64(state->gpr[insn.dst_reg & 15])) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = state->gpr[DD_FEX_REG_RSP];
                    return state->stop_reason;
                }
                break;

            case OpKind::PushI:
                if (!push64(insn.imm)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = state->gpr[DD_FEX_REG_RSP];
                    return state->stop_reason;
                }
                break;

            case OpKind::PopR: {
                uint64_t v = 0;
                if (!pop64(v)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = state->gpr[DD_FEX_REG_RSP];
                    return state->stop_reason;
                }
                write_gpr(state, insn.dst_reg, insn.width, v);
                break;
            }

            case OpKind::XchgRR: {
                const uint64_t a = read_gpr(state, insn.dst_reg, insn.width);
                const uint64_t b = read_gpr(state, insn.src_reg, insn.width);
                write_gpr(state, insn.dst_reg, insn.width, b);
                write_gpr(state, insn.src_reg, insn.width, a);
                break;
            }

            case OpKind::AluRR: {
                bool wb = false;
                const uint64_t a = read_gpr(state, insn.dst_reg, insn.width);
                const uint64_t b = read_gpr(state, insn.src_reg, insn.width);
                const uint64_t r = exec_alu(state, insn.alu_op, a, b, insn.width, wb);
                if (wb) write_gpr(state, insn.dst_reg, insn.width, r);
                break;
            }

            case OpKind::AluRM: {
                const uint64_t ea = compute_ea(state, insn, next_rip);
                uint64_t b = 0;
                if (!mem_read_u(interp->mem, ea, insn.width, b)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = ea;
                    return state->stop_reason;
                }
                bool wb = false;
                const uint64_t a = read_gpr(state, insn.dst_reg, insn.width);
                const uint64_t r = exec_alu(state, insn.alu_op, a, b, insn.width, wb);
                if (wb) write_gpr(state, insn.dst_reg, insn.width, r);
                break;
            }

            case OpKind::AluMR: {
                const uint64_t ea = compute_ea(state, insn, next_rip);
                uint64_t a = 0;
                if (!mem_read_u(interp->mem, ea, insn.width, a)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = ea;
                    return state->stop_reason;
                }
                bool wb = false;
                const uint64_t b = read_gpr(state, insn.src_reg, insn.width);
                const uint64_t r = exec_alu(state, insn.alu_op, a, b, insn.width, wb);
                if (wb && !mem_write_u(interp->mem, ea, insn.width, r)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = ea;
                    return state->stop_reason;
                }
                break;
            }

            case OpKind::AluRI: {
                bool wb = false;
                const uint64_t a = read_gpr(state, insn.dst_reg, insn.width);
                const uint64_t r = exec_alu(state, insn.alu_op, a, insn.imm, insn.width, wb);
                if (wb) write_gpr(state, insn.dst_reg, insn.width, r);
                break;
            }

            case OpKind::AluMI: {
                const uint64_t ea = compute_ea(state, insn, next_rip);
                uint64_t a = 0;
                if (!mem_read_u(interp->mem, ea, insn.width, a)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = ea;
                    return state->stop_reason;
                }
                bool wb = false;
                const uint64_t r = exec_alu(state, insn.alu_op, a, insn.imm, insn.width, wb);
                if (wb && !mem_write_u(interp->mem, ea, insn.width, r)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = ea;
                    return state->stop_reason;
                }
                break;
            }

            case OpKind::ShiftRI: {
                const uint64_t a = read_gpr(state, insn.dst_reg, insn.width);
                write_gpr(state, insn.dst_reg, insn.width, exec_shift(state, insn.shift_op, a, insn.imm, insn.width));
                break;
            }

            case OpKind::ShiftMI: {
                const uint64_t ea = compute_ea(state, insn, next_rip);
                uint64_t a = 0;
                if (!mem_read_u(interp->mem, ea, insn.width, a)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = ea;
                    return state->stop_reason;
                }
                const uint64_t r = exec_shift(state, insn.shift_op, a, insn.imm, insn.width);
                if (!mem_write_u(interp->mem, ea, insn.width, r)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = ea;
                    return state->stop_reason;
                }
                break;
            }

            case OpKind::UnaryR: {
                const uint64_t a = read_gpr(state, insn.dst_reg, insn.width);
                const uint64_t mask = width_mask(insn.width);
                switch (insn.unary_op) {
                    case UnaryOp::Not:
                        write_gpr(state, insn.dst_reg, insn.width, (~a) & mask);
                        break;
                    case UnaryOp::Neg: {
                        const uint64_t r = (0 - a) & mask;
                        update_sub_flags(state, 0, a, 0, r, insn.width);
                        write_gpr(state, insn.dst_reg, insn.width, r);
                        break;
                    }
                    case UnaryOp::Inc: {
                        const uint64_t old_cf = state->rflags & DD_FEX_FLAG_CF;
                        const uint64_t r = (a + 1) & mask;
                        update_add_flags(state, a, 1, 0, r, insn.width);
                        state->rflags = (state->rflags & ~DD_FEX_FLAG_CF) | old_cf;
                        write_gpr(state, insn.dst_reg, insn.width, r);
                        break;
                    }
                    case UnaryOp::Dec: {
                        const uint64_t old_cf = state->rflags & DD_FEX_FLAG_CF;
                        const uint64_t r = (a - 1) & mask;
                        update_sub_flags(state, a, 1, 0, r, insn.width);
                        state->rflags = (state->rflags & ~DD_FEX_FLAG_CF) | old_cf;
                        write_gpr(state, insn.dst_reg, insn.width, r);
                        break;
                    }
                    case UnaryOp::Imul: {
                        const __int128 prod = static_cast<__int128>(sign_extend(read_gpr(state, 0, insn.width), insn.width)) *
                                              static_cast<__int128>(sign_extend(a, insn.width));
                        write_gpr(state, 0, insn.width, static_cast<uint64_t>(prod) & mask);
                        write_gpr(state, 2, insn.width, static_cast<uint64_t>(prod >> (insn.width * 8)) & mask);
                        break;
                    }
                    case UnaryOp::Mul: {
                        const unsigned __int128 prod = static_cast<unsigned __int128>(read_gpr(state, 0, insn.width)) *
                                                       static_cast<unsigned __int128>(a);
                        write_gpr(state, 0, insn.width, static_cast<uint64_t>(prod) & mask);
                        write_gpr(state, 2, insn.width, static_cast<uint64_t>(prod >> (insn.width * 8)) & mask);
                        break;
                    }
                    case UnaryOp::Idiv: {
                        const __int128 dividend = (static_cast<__int128>(sign_extend(read_gpr(state, 2, insn.width), insn.width)) << (insn.width * 8)) |
                                                  static_cast<unsigned __int128>(read_gpr(state, 0, insn.width));
                        const __int128 divisor = sign_extend(a, insn.width);
                        if (divisor == 0) {
                            state->stop_reason = DD_FEX_STOP_FAULT;
                            return state->stop_reason;
                        }
                        write_gpr(state, 0, insn.width, static_cast<uint64_t>(dividend / divisor) & mask);
                        write_gpr(state, 2, insn.width, static_cast<uint64_t>(dividend % divisor) & mask);
                        break;
                    }
                    case UnaryOp::Div: {
                        const unsigned __int128 dividend = (static_cast<unsigned __int128>(read_gpr(state, 2, insn.width)) << (insn.width * 8)) |
                                                           static_cast<unsigned __int128>(read_gpr(state, 0, insn.width));
                        if (a == 0) {
                            state->stop_reason = DD_FEX_STOP_FAULT;
                            return state->stop_reason;
                        }
                        write_gpr(state, 0, insn.width, static_cast<uint64_t>(dividend / a) & mask);
                        write_gpr(state, 2, insn.width, static_cast<uint64_t>(dividend % a) & mask);
                        break;
                    }
                }
                break;
            }

            case OpKind::UnaryM: {
                const uint64_t ea = compute_ea(state, insn, next_rip);
                uint64_t a = 0;
                if (!mem_read_u(interp->mem, ea, insn.width, a)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = ea;
                    return state->stop_reason;
                }
                const uint64_t mask = width_mask(insn.width);
                uint64_t r = a;
                if (insn.unary_op == UnaryOp::Not) r = (~a) & mask;
                else if (insn.unary_op == UnaryOp::Neg) { r = (0 - a) & mask; update_sub_flags(state, 0, a, 0, r, insn.width); }
                else if (insn.unary_op == UnaryOp::Inc) {
                    const uint64_t old_cf = state->rflags & DD_FEX_FLAG_CF;
                    r = (a + 1) & mask;
                    update_add_flags(state, a, 1, 0, r, insn.width);
                    state->rflags = (state->rflags & ~DD_FEX_FLAG_CF) | old_cf;
                } else if (insn.unary_op == UnaryOp::Dec) {
                    const uint64_t old_cf = state->rflags & DD_FEX_FLAG_CF;
                    r = (a - 1) & mask;
                    update_sub_flags(state, a, 1, 0, r, insn.width);
                    state->rflags = (state->rflags & ~DD_FEX_FLAG_CF) | old_cf;
                }
                if (!mem_write_u(interp->mem, ea, insn.width, r)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = ea;
                    return state->stop_reason;
                }
                break;
            }

            case OpKind::ImulRR:
            case OpKind::ImulRRI: {
                uint64_t rhs = 0;
                if (insn.base_reg == 0xFF && insn.index_reg == 0xFF && !insn.rip_relative) {
                    rhs = read_gpr(state, insn.src_reg, insn.width);
                } else {
                    const uint64_t ea = compute_ea(state, insn, next_rip);
                    if (!mem_read_u(interp->mem, ea, insn.width, rhs)) {
                        state->stop_reason = DD_FEX_STOP_FAULT;
                        state->fault_address = ea;
                        return state->stop_reason;
                    }
                }
                const int64_t lhs = (insn.kind == OpKind::ImulRRI)
                    ? static_cast<int64_t>(insn.imm)
                    : sign_extend(read_gpr(state, insn.dst_reg, insn.width), insn.width);
                const __int128 prod = static_cast<__int128>(lhs) * static_cast<__int128>(sign_extend(rhs, insn.width));
                write_gpr(state, insn.dst_reg, insn.width, static_cast<uint64_t>(prod));
                break;
            }

            case OpKind::Cdqe:
                if (insn.width == 8) {
                    state->gpr[0] = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(state->gpr[0] & 0xFFFFFFFFULL)));
                } else if (insn.width == 4) {
                    write_gpr(state, 0, 4, static_cast<uint64_t>(static_cast<int32_t>(static_cast<int16_t>(state->gpr[0] & 0xFFFFULL))));
                }
                break;

            case OpKind::Cqo:
                if (insn.width == 8) {
                    state->gpr[2] = (static_cast<int64_t>(state->gpr[0]) < 0) ? 0xFFFFFFFFFFFFFFFFULL : 0ULL;
                } else {
                    write_gpr(state, 2, 4, (static_cast<int32_t>(state->gpr[0] & 0xFFFFFFFFULL) < 0) ? 0xFFFFFFFFULL : 0ULL);
                }
                break;

            case OpKind::Cmovcc:
                if (eval_cc(state, insn.cc)) {
                    uint64_t v = 0;
                    if (insn.base_reg == 0xFF && insn.index_reg == 0xFF && !insn.rip_relative) {
                        v = read_gpr(state, insn.src_reg, insn.width);
                    } else {
                        const uint64_t ea = compute_ea(state, insn, next_rip);
                        if (!mem_read_u(interp->mem, ea, insn.width, v)) {
                            state->stop_reason = DD_FEX_STOP_FAULT;
                            state->fault_address = ea;
                            return state->stop_reason;
                        }
                    }
                    write_gpr(state, insn.dst_reg, insn.width, v);
                }
                break;

            case OpKind::Setcc: {
                const uint64_t val = eval_cc(state, insn.cc) ? 1ULL : 0ULL;
                if (insn.dst_reg != 0xFF) {
                    write_gpr(state, insn.dst_reg, 1, val);
                } else {
                    const uint64_t ea = compute_ea(state, insn, next_rip);
                    if (!mem_write_u(interp->mem, ea, 1, val)) {
                        state->stop_reason = DD_FEX_STOP_FAULT;
                        state->fault_address = ea;
                        return state->stop_reason;
                    }
                }
                break;
            }

            case OpKind::JmpRel:
                state->rip = next_rip + static_cast<uint64_t>(insn.disp);
                break;

            case OpKind::JmpInd: {
                uint64_t target = 0;
                if (insn.dst_reg != 0xFF) {
                    target = state->gpr[insn.dst_reg & 15];
                } else {
                    const uint64_t ea = compute_ea(state, insn, next_rip);
                    if (!mem_read_u(interp->mem, ea, 8, target)) {
                        state->stop_reason = DD_FEX_STOP_FAULT;
                        state->fault_address = ea;
                        return state->stop_reason;
                    }
                }
                state->rip = target;
                break;
            }

            case OpKind::JccRel:
                if (eval_cc(state, insn.cc)) {
                    state->rip = next_rip + static_cast<uint64_t>(insn.disp);
                }
                break;

            case OpKind::CallRel:
                if (!push64(next_rip)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = state->gpr[DD_FEX_REG_RSP];
                    return state->stop_reason;
                }
                state->rip = next_rip + static_cast<uint64_t>(insn.disp);
                break;

            case OpKind::CallInd: {
                uint64_t target = 0;
                if (insn.dst_reg != 0xFF) {
                    target = state->gpr[insn.dst_reg & 15];
                } else {
                    const uint64_t ea = compute_ea(state, insn, next_rip);
                    if (!mem_read_u(interp->mem, ea, 8, target)) {
                        state->stop_reason = DD_FEX_STOP_FAULT;
                        state->fault_address = ea;
                        return state->stop_reason;
                    }
                }
                if (!push64(next_rip)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = state->gpr[DD_FEX_REG_RSP];
                    return state->stop_reason;
                }
                state->rip = target;
                break;
            }

            case OpKind::Ret: {
                uint64_t ret_addr = 0;
                if (!pop64(ret_addr)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = state->gpr[DD_FEX_REG_RSP];
                    return state->stop_reason;
                }
                state->gpr[DD_FEX_REG_RSP] += insn.imm;
                state->rip = ret_addr;
                break;
            }

            case OpKind::Leave: {
                state->gpr[DD_FEX_REG_RSP] = state->gpr[DD_FEX_REG_RBP];
                uint64_t old_rbp = 0;
                if (!pop64(old_rbp)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = state->gpr[DD_FEX_REG_RSP];
                    return state->stop_reason;
                }
                state->gpr[DD_FEX_REG_RBP] = old_rbp;
                break;
            }

            case OpKind::RepMovsb: {
                const uint64_t count = insn.has_rep ? state->gpr[DD_FEX_REG_RCX] : 1;
                const int64_t step = (state->rflags & DD_FEX_FLAG_DF) ? -1 : 1;
                for (uint64_t i = 0; i < count; ++i) {
                    uint8_t byte = 0;
                    if (!dd_fex_mem_read(interp->mem, state->gpr[DD_FEX_REG_RSI], &byte, 1) ||
                        !dd_fex_mem_write(interp->mem, state->gpr[DD_FEX_REG_RDI], &byte, 1)) {
                        state->stop_reason = DD_FEX_STOP_FAULT;
                        return state->stop_reason;
                    }
                    state->gpr[DD_FEX_REG_RSI] += step;
                    state->gpr[DD_FEX_REG_RDI] += step;
                }
                if (insn.has_rep) state->gpr[DD_FEX_REG_RCX] = 0;
                break;
            }

            case OpKind::RepStosb: {
                const uint64_t count = insn.has_rep ? state->gpr[DD_FEX_REG_RCX] : 1;
                const int64_t step = (state->rflags & DD_FEX_FLAG_DF) ? -1 : 1;
                const uint8_t byte = static_cast<uint8_t>(state->gpr[DD_FEX_REG_RAX] & 0xFF);
                for (uint64_t i = 0; i < count; ++i) {
                    if (!dd_fex_mem_write(interp->mem, state->gpr[DD_FEX_REG_RDI], &byte, 1)) {
                        state->stop_reason = DD_FEX_STOP_FAULT;
                        return state->stop_reason;
                    }
                    state->gpr[DD_FEX_REG_RDI] += step;
                }
                if (insn.has_rep) state->gpr[DD_FEX_REG_RCX] = 0;
                break;
            }

            case OpKind::SseMovRR:
                if (insn.sse_op == SseOp::MovSS) {
                    state->xmm[insn.dst_reg & 15].lo =
                        (state->xmm[insn.dst_reg & 15].lo & ~0xFFFFFFFFULL) |
                        (state->xmm[insn.src_reg & 15].lo & 0xFFFFFFFFULL);
                } else if (insn.sse_op == SseOp::MovSD) {
                    state->xmm[insn.dst_reg & 15].lo = state->xmm[insn.src_reg & 15].lo;
                } else {
                    state->xmm[insn.dst_reg & 15] = state->xmm[insn.src_reg & 15];
                }
                break;

            case OpKind::SseMovRM: {
                const uint64_t ea = compute_ea(state, insn, next_rip);
                const size_t sz = (insn.sse_op == SseOp::MovSS) ? 4 : (insn.sse_op == SseOp::MovSD ? 8 : 16);
                DDFEXXmmReg tmp{0, 0};
                if (!dd_fex_mem_read(interp->mem, ea, &tmp, sz)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = ea;
                    return state->stop_reason;
                }
                state->xmm[insn.dst_reg & 15] = tmp;
                break;
            }

            case OpKind::SseMovMR: {
                const uint64_t ea = compute_ea(state, insn, next_rip);
                const size_t sz = (insn.sse_op == SseOp::MovSS) ? 4 : (insn.sse_op == SseOp::MovSD ? 8 : 16);
                if (!dd_fex_mem_write(interp->mem, ea, &state->xmm[insn.src_reg & 15], sz)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = ea;
                    return state->stop_reason;
                }
                break;
            }

            case OpKind::SseBinRR:
                exec_sse_bin(state->xmm[insn.dst_reg & 15], state->xmm[insn.src_reg & 15], insn.sse_op);
                break;

            case OpKind::SseBinRM: {
                const uint64_t ea = compute_ea(state, insn, next_rip);
                const size_t sz = (insn.sse_op == SseOp::XorPS || insn.sse_op == SseOp::Pxor) ? 16 :
                                  ((insn.sse_op == SseOp::AddSD || insn.sse_op == SseOp::SubSD ||
                                    insn.sse_op == SseOp::MulSD || insn.sse_op == SseOp::DivSD) ? 8 : 4);
                DDFEXXmmReg tmp{0, 0};
                if (!dd_fex_mem_read(interp->mem, ea, &tmp, sz)) {
                    state->stop_reason = DD_FEX_STOP_FAULT;
                    state->fault_address = ea;
                    return state->stop_reason;
                }
                exec_sse_bin(state->xmm[insn.dst_reg & 15], tmp, insn.sse_op);
                break;
            }

            case OpKind::Invalid:
                state->stop_reason = DD_FEX_STOP_UNSUPPORTED_INSN;
                return state->stop_reason;
        }
    }

    state->stop_reason = DD_FEX_STOP_STEP_LIMIT;
    return state->stop_reason;
}
