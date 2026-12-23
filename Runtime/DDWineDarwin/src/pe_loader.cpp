#include "wine_internal.h"

#include <algorithm>
#include <cstring>
#include <vector>

namespace {

template <typename T>
bool read_pod(const uint8_t *buf, size_t len, size_t offset, T &out) {
    if (offset + sizeof(T) > len) return false;
    std::memcpy(&out, buf + offset, sizeof(T));
    return true;
}

std::string read_cstr_buf(const uint8_t *buf, size_t len, size_t offset) {
    std::string out;
    while (offset < len && buf[offset] != 0 && out.size() < 256) {
        out.push_back(static_cast<char>(buf[offset]));
        ++offset;
    }
    return out;
}

struct ImageDataDirectory {
    uint32_t virtual_address;
    uint32_t size;
};

struct ImageSectionHeader {
    char name[8];
    uint32_t virtual_size;
    uint32_t virtual_address;
    uint32_t size_of_raw_data;
    uint32_t pointer_to_raw_data;
    uint32_t pointer_to_relocations;
    uint32_t pointer_to_linenumbers;
    uint16_t number_of_relocations;
    uint16_t number_of_linenumbers;
    uint32_t characteristics;
};

struct ImageImportDescriptor {
    uint32_t original_first_thunk;
    uint32_t time_date_stamp;
    uint32_t forwarder_chain;
    uint32_t name;
    uint32_t first_thunk;
};

uint32_t rva_to_file_offset(const std::vector<ImageSectionHeader> &sections, uint32_t rva, uint32_t size_of_headers) {
    if (rva < size_of_headers) return rva;
    for (const auto &sec : sections) {
        const uint32_t span = std::max(sec.virtual_size, sec.size_of_raw_data);
        if (rva >= sec.virtual_address && rva < sec.virtual_address + span) {
            return sec.pointer_to_raw_data + (rva - sec.virtual_address);
        }
    }
    return 0;
}

}  // namespace

bool dd_wine_load_pe_image(
    DDWineHost *host,
    const uint8_t *pe_bytes,
    size_t pe_size,
    DDLoadedModule &out_mod,
    std::string &out_error
) {
    if (!host || !pe_bytes || pe_size < 0x100) {
        out_error = "PE image too small";
        return false;
    }

    uint16_t dos_magic = 0;
    uint32_t pe_offset = 0;
    if (!read_pod(pe_bytes, pe_size, 0, dos_magic) || dos_magic != 0x5A4D ||
        !read_pod(pe_bytes, pe_size, 0x3C, pe_offset)) {
        out_error = "Invalid DOS MZ header";
        return false;
    }

    uint32_t pe_sig = 0;
    if (!read_pod(pe_bytes, pe_size, pe_offset, pe_sig) || pe_sig != 0x00004550U) {
        out_error = "Missing PE00 signature";
        return false;
    }

    const size_t file_hdr_off = pe_offset + 4;
    uint16_t machine = 0;
    uint16_t num_sections = 0;
    uint16_t opt_hdr_size = 0;
    if (!read_pod(pe_bytes, pe_size, file_hdr_off, machine) ||
        !read_pod(pe_bytes, pe_size, file_hdr_off + 2, num_sections) ||
        !read_pod(pe_bytes, pe_size, file_hdr_off + 16, opt_hdr_size)) {
        out_error = "Truncated COFF file header";
        return false;
    }

    if (machine != 0x8664) {
        out_error = "Only PE32+ x86-64 (0x8664) images are supported by DDFEXInterpreter";
        return false;
    }

    const size_t opt_off = file_hdr_off + 20;
    uint16_t opt_magic = 0;
    if (!read_pod(pe_bytes, pe_size, opt_off, opt_magic) || opt_magic != 0x020B) {
        out_error = "Expected PE32+ optional header (0x020B)";
        return false;
    }

    uint32_t entry_rva = 0;
    uint64_t preferred_base = 0;
    uint32_t size_of_image = 0;
    uint32_t size_of_headers = 0;
    uint32_t num_data_dirs = 0;
    read_pod(pe_bytes, pe_size, opt_off + 16, entry_rva);
    read_pod(pe_bytes, pe_size, opt_off + 24, preferred_base);
    read_pod(pe_bytes, pe_size, opt_off + 56, size_of_image);
    read_pod(pe_bytes, pe_size, opt_off + 60, size_of_headers);
    read_pod(pe_bytes, pe_size, opt_off + 108, num_data_dirs);

    if (size_of_image == 0 || size_of_image > 512 * 1024 * 1024) {
        out_error = "Invalid PE SizeOfImage";
        return false;
    }

    std::vector<ImageDataDirectory> dirs(std::min<uint32_t>(num_data_dirs, 16));
    for (size_t i = 0; i < dirs.size(); ++i) {
        read_pod(pe_bytes, pe_size, opt_off + 112 + i * 8, dirs[i]);
    }

    const size_t sec_off = opt_off + opt_hdr_size;
    std::vector<ImageSectionHeader> sections(num_sections);
    for (uint16_t i = 0; i < num_sections; ++i) {
        if (!read_pod(pe_bytes, pe_size, sec_off + i * sizeof(ImageSectionHeader), sections[i])) {
            out_error = "Truncated PE section table";
            return false;
        }
    }

    // Map image into guest virtual memory (prefer preferred_base, else relocate).
    uint64_t base = dd_fex_mem_alloc(host->mem, preferred_base, size_of_image, DD_FEX_PROT_READ | DD_FEX_PROT_WRITE | DD_FEX_PROT_EXEC);
    if (base == 0) {
        base = dd_fex_mem_alloc(host->mem, 0, size_of_image, DD_FEX_PROT_READ | DD_FEX_PROT_WRITE | DD_FEX_PROT_EXEC);
    }
    if (base == 0) {
        out_error = "Failed to allocate guest image address space";
        return false;
    }

    const size_t hdr_copy = std::min<size_t>(size_of_headers, pe_size);
    dd_fex_mem_write(host->mem, base, pe_bytes, hdr_copy);

    for (const auto &sec : sections) {
        if (sec.size_of_raw_data == 0) continue;
        if (sec.pointer_to_raw_data + sec.size_of_raw_data > pe_size) continue;
        dd_fex_mem_write(host->mem, base + sec.virtual_address, pe_bytes + sec.pointer_to_raw_data, sec.size_of_raw_data);

        uint32_t prot = DD_FEX_PROT_READ;
        if (sec.characteristics & 0x80000000U) prot |= DD_FEX_PROT_WRITE;
        if (sec.characteristics & 0x20000000U) prot |= DD_FEX_PROT_EXEC;
        const uint32_t span = std::max(sec.virtual_size, sec.size_of_raw_data);
        if (span > 0) {
            dd_fex_mem_protect(host->mem, base + sec.virtual_address, span, prot);
        }
    }

    // Apply base relocations (.reloc, directory index 5) if image moved.
    const int64_t delta = static_cast<int64_t>(base - preferred_base);
    if (delta != 0 && dirs.size() > 5 && dirs[5].virtual_address != 0 && dirs[5].size > 0) {
        uint32_t reloc_rva = dirs[5].virtual_address;
        uint32_t reloc_end = reloc_rva + dirs[5].size;
        while (reloc_rva + 8 <= reloc_end) {
            uint32_t page_rva = 0;
            uint32_t block_size = 0;
            dd_fex_mem_read(host->mem, base + reloc_rva, &page_rva, 4);
            dd_fex_mem_read(host->mem, base + reloc_rva + 4, &block_size, 4);
            if (block_size < 8) break;
            const uint32_t count = (block_size - 8) / 2;
            for (uint32_t i = 0; i < count; ++i) {
                uint16_t entry = 0;
                dd_fex_mem_read(host->mem, base + reloc_rva + 8 + i * 2, &entry, 2);
                const uint16_t type = entry >> 12;
                const uint16_t offset = entry & 0x0FFF;
                if (type == 10) {  // IMAGE_REL_BASED_DIR64
                    uint64_t val = 0;
                    const uint64_t patch_addr = base + page_rva + offset;
                    if (dd_fex_mem_read(host->mem, patch_addr, &val, 8)) {
                        val += static_cast<uint64_t>(delta);
                        dd_fex_mem_write(host->mem, patch_addr, &val, 8);
                    }
                }
            }
            reloc_rva += block_size;
        }
    }

    // Check .NET CLR header (directory index 14).
    if (dirs.size() > 14 && dirs[14].virtual_address != 0 && dirs[14].size != 0) {
        out_mod.is_dotnet = true;
    }

    // Resolve Import Address Table (directory index 1) to DDWineDarwin thunk stubs.
    if (dirs.size() > 1 && dirs[1].virtual_address != 0) {
        uint32_t imp_rva = dirs[1].virtual_address;
        while (true) {
            const uint32_t imp_file = rva_to_file_offset(sections, imp_rva, size_of_headers);
            ImageImportDescriptor desc{};
            if (imp_file == 0 || !read_pod(pe_bytes, pe_size, imp_file, desc)) break;
            if (desc.name == 0 && desc.first_thunk == 0) break;

            const uint32_t dll_file = rva_to_file_offset(sections, desc.name, size_of_headers);
            const std::string dll_name = dll_file ? read_cstr_buf(pe_bytes, pe_size, dll_file) : "";
            if (dll_name.find("vulkan-1") != std::string::npos) out_mod.imports_vulkan = true;
            if (dll_name.find("opengl32") != std::string::npos) out_mod.imports_opengl = true;
            if (dll_name.find("mscoree") != std::string::npos) out_mod.is_dotnet = true;

            uint32_t ilt_rva = desc.original_first_thunk ? desc.original_first_thunk : desc.first_thunk;
            uint32_t iat_rva = desc.first_thunk;
            for (uint32_t idx = 0;; ++idx) {
                uint64_t thunk_data = 0;
                const uint32_t ilt_off = rva_to_file_offset(sections, ilt_rva + idx * 8, size_of_headers);
                if (ilt_off == 0 || !read_pod(pe_bytes, pe_size, ilt_off, thunk_data) || thunk_data == 0) {
                    break;
                }
                std::string fn_name;
                if (thunk_data & (1ULL << 63)) {
                    fn_name = "Ordinal#" + std::to_string(thunk_data & 0xFFFF);
                } else {
                    const uint32_t name_off = rva_to_file_offset(sections, static_cast<uint32_t>(thunk_data) + 2, size_of_headers);
                    fn_name = name_off ? read_cstr_buf(pe_bytes, pe_size, name_off) : "Unknown";
                }
                const uint32_t tid = dd_wine_register_thunk(host, dll_name.c_str(), fn_name.c_str());
                const uint64_t stub = dd_wine_thunk_stub_addr(tid);
                dd_fex_mem_write(host->mem, base + iat_rva + idx * 8, &stub, 8);
            }
            imp_rva += sizeof(ImageImportDescriptor);
        }
    }

    out_mod.image_base = base;
    out_mod.image_size = size_of_image;
    out_mod.entry_point = base + entry_rva;
    return true;
}
