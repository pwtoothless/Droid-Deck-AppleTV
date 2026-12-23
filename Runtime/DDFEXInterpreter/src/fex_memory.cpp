#include "dd_fex.h"

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <unordered_map>

namespace {

constexpr uint64_t kPageSize = 4096;
constexpr uint64_t kPageMask = kPageSize - 1;
constexpr uint64_t kDefaultAllocCursor = 0x0000000100000000ULL;

struct PageEntry {
    uint8_t *data = nullptr;
    uint32_t prot = DD_FEX_PROT_NONE;
    uint64_t generation = 1;
};

}  // namespace

struct DDFEXMemoryMap {
    std::mutex mu;
    std::unordered_map<uint64_t, PageEntry> pages;
    uint64_t next_alloc_cursor = kDefaultAllocCursor;
    uint64_t code_epoch = 1;

    ~DDFEXMemoryMap() {
        for (auto &kv : pages) {
            std::free(kv.second.data);
        }
        pages.clear();
    }
};

static uint64_t align_down(uint64_t v) {
    return v & ~kPageMask;
}

static uint64_t align_up(uint64_t v) {
    return (v + kPageMask) & ~kPageMask;
}

DDFEXMemoryMap *dd_fex_mem_create(void) {
    return new DDFEXMemoryMap();
}

void dd_fex_mem_destroy(DDFEXMemoryMap *mem) {
    delete mem;
}

uint64_t dd_fex_mem_alloc(
    DDFEXMemoryMap *mem,
    uint64_t preferred_addr,
    size_t size,
    uint32_t prot
) {
    if (!mem || size == 0) {
        return 0;
    }

    const uint64_t aligned_size = align_up(size);
    const size_t page_count = static_cast<size_t>(aligned_size / kPageSize);
    std::lock_guard<std::mutex> lock(mem->mu);

    uint64_t base = preferred_addr != 0 ? align_down(preferred_addr) : align_up(mem->next_alloc_cursor);
    if (preferred_addr == 0) {
        // Find a contiguous free range above cursor.
        while (true) {
            bool conflict = false;
            for (size_t i = 0; i < page_count; ++i) {
                if (mem->pages.find(base + i * kPageSize) != mem->pages.end()) {
                    conflict = true;
                    base += (i + 1) * kPageSize;
                    break;
                }
            }
            if (!conflict) {
                break;
            }
        }
        mem->next_alloc_cursor = base + aligned_size;
    } else {
        for (size_t i = 0; i < page_count; ++i) {
            if (mem->pages.find(base + i * kPageSize) != mem->pages.end()) {
                return 0;
            }
        }
    }

    for (size_t i = 0; i < page_count; ++i) {
        uint8_t *buf = static_cast<uint8_t *>(std::calloc(1, kPageSize));
        if (!buf) {
            for (size_t j = 0; j < i; ++j) {
                auto it = mem->pages.find(base + j * kPageSize);
                if (it != mem->pages.end()) {
                    std::free(it->second.data);
                    mem->pages.erase(it);
                }
            }
            return 0;
        }
        PageEntry entry;
        entry.data = buf;
        entry.prot = prot;
        entry.generation = ++mem->code_epoch;
        mem->pages.emplace(base + i * kPageSize, entry);
    }

    return base;
}

bool dd_fex_mem_free(DDFEXMemoryMap *mem, uint64_t addr, size_t size) {
    if (!mem || size == 0) {
        return false;
    }
    const uint64_t start = align_down(addr);
    const uint64_t end = align_up(addr + size);
    std::lock_guard<std::mutex> lock(mem->mu);
    bool removed_any = false;
    for (uint64_t p = start; p < end; p += kPageSize) {
        auto it = mem->pages.find(p);
        if (it != mem->pages.end()) {
            std::free(it->second.data);
            mem->pages.erase(it);
            removed_any = true;
        }
    }
    if (removed_any) {
        ++mem->code_epoch;
    }
    return removed_any;
}

bool dd_fex_mem_protect(DDFEXMemoryMap *mem, uint64_t addr, size_t size, uint32_t prot) {
    if (!mem || size == 0) {
        return false;
    }
    const uint64_t start = align_down(addr);
    const uint64_t end = align_up(addr + size);
    std::lock_guard<std::mutex> lock(mem->mu);
    for (uint64_t p = start; p < end; p += kPageSize) {
        auto it = mem->pages.find(p);
        if (it == mem->pages.end()) {
            return false;
        }
        it->second.prot = prot;
    }
    ++mem->code_epoch;
    return true;
}

bool dd_fex_mem_read(DDFEXMemoryMap *mem, uint64_t addr, void *out_buf, size_t size) {
    if (!mem || (!out_buf && size > 0)) {
        return false;
    }
    if (size == 0) {
        return true;
    }
    uint8_t *dst = static_cast<uint8_t *>(out_buf);
    std::lock_guard<std::mutex> lock(mem->mu);

    size_t remaining = size;
    uint64_t cursor = addr;
    while (remaining > 0) {
        const uint64_t page_base = align_down(cursor);
        const size_t offset = static_cast<size_t>(cursor - page_base);
        const size_t chunk = std::min(remaining, static_cast<size_t>(kPageSize - offset));
        auto it = mem->pages.find(page_base);
        if (it == mem->pages.end() || (it->second.prot & DD_FEX_PROT_READ) == 0) {
            return false;
        }
        std::memcpy(dst, it->second.data + offset, chunk);
        dst += chunk;
        cursor += chunk;
        remaining -= chunk;
    }
    return true;
}

bool dd_fex_mem_write(DDFEXMemoryMap *mem, uint64_t addr, const void *data, size_t size) {
    if (!mem || (!data && size > 0)) {
        return false;
    }
    if (size == 0) {
        return true;
    }
    const uint8_t *src = static_cast<const uint8_t *>(data);
    std::lock_guard<std::mutex> lock(mem->mu);

    size_t remaining = size;
    uint64_t cursor = addr;
    bool touched_exec = false;
    while (remaining > 0) {
        const uint64_t page_base = align_down(cursor);
        const size_t offset = static_cast<size_t>(cursor - page_base);
        const size_t chunk = std::min(remaining, static_cast<size_t>(kPageSize - offset));
        auto it = mem->pages.find(page_base);
        if (it == mem->pages.end()) {
            return false;
        }
        // Note: PE loader writes to PROT_EXEC sections before execution; allow writes if PROT_WRITE
        // or if caller is initializing an allocated page via dd_fex_mem_write.
        std::memcpy(it->second.data + offset, src, chunk);
        if (it->second.prot & DD_FEX_PROT_EXEC) {
            touched_exec = true;
        }
        src += chunk;
        cursor += chunk;
        remaining -= chunk;
    }
    if (touched_exec) {
        ++mem->code_epoch;
    }
    return true;
}

size_t dd_fex_mem_resident_bytes(const DDFEXMemoryMap *mem) {
    if (!mem) {
        return 0;
    }
    std::lock_guard<std::mutex> lock(const_cast<DDFEXMemoryMap *>(mem)->mu);
    return mem->pages.size() * kPageSize;
}

// Internal fast-path helper used by DDFEXInterpreter to observe code invalidation epochs.
uint64_t dd_fex_mem_code_epoch(DDFEXMemoryMap *mem) {
    if (!mem) {
        return 0;
    }
    std::lock_guard<std::mutex> lock(mem->mu);
    return mem->code_epoch;
}

bool dd_fex_mem_fetch_exec(DDFEXMemoryMap *mem, uint64_t addr, uint8_t *out_buf, size_t max_len, size_t *out_read) {
    if (!mem || !out_buf || max_len == 0) {
        return false;
    }
    std::lock_guard<std::mutex> lock(mem->mu);
    size_t total = 0;
    uint64_t cursor = addr;
    while (total < max_len) {
        const uint64_t page_base = align_down(cursor);
        const size_t offset = static_cast<size_t>(cursor - page_base);
        const size_t chunk = std::min(max_len - total, static_cast<size_t>(kPageSize - offset));
        auto it = mem->pages.find(page_base);
        if (it == mem->pages.end() || (it->second.prot & DD_FEX_PROT_EXEC) == 0) {
            break;
        }
        std::memcpy(out_buf + total, it->second.data + offset, chunk);
        total += chunk;
        cursor += chunk;
    }
    if (out_read) {
        *out_read = total;
    }
    return total > 0;
}
