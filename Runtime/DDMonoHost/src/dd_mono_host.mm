#include "dd_mono_host.h"

#include <TargetConditionals.h>
#include <dirent.h>
#include <dlfcn.h>
#include <mutex>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_set>
#include <vector>

#if TARGET_OS_TV
#include <atomic>
#include <execinfo.h>
#include <mach/mach.h>
#include <os/proc.h>
#include <signal.h>
#include <thread>

static void dd_crash_signal_handler(int sig) {
    void *frames[64];
    int n = backtrace(frames, 64);
    char hdr[128];
    int hlen = snprintf(hdr, sizeof(hdr), "[DDMono] CRASH signal %d\n", sig);
    if (hlen > 0) {
        ssize_t ignored = write(STDERR_FILENO, hdr, (size_t)hlen);
        (void)ignored;
    }
    backtrace_symbols_fd(frames, n, STDERR_FILENO);
    signal(sig, SIG_DFL);
    raise(sig);
}
#include <mono/jit/jit.h>
#include <mono/jit/mono-private-unstable.h>
#include <mono/metadata/appdomain.h>
#include <mono/metadata/assembly.h>
#include <mono/metadata/class.h>
#include <mono/metadata/exception.h>
#include <mono/metadata/mono-gc.h>
#include <mono/metadata/object.h>
#include <mono/utils/mono-dl-fallback.h>
#include <mono/utils/mono-publib.h>

// Steamworks in-process shims for Terraria's Steamworks.NET / CSteamworks P/Invokes.
extern "C" {
static bool dd_steam_api_init(void) { return true; }
static bool dd_steam_api_restart(uint32_t app_id) { (void)app_id; return false; }
// Modern Steamworks SDK (1.60+) / Steamworks.NET init path:
// ESteamAPIInitResult SteamInternal_SteamAPI_Init(const char* pszInternalCheckInterfaceVersions, char* pOutErrMsg)
// k_ESteamAPIInitResult_OK == 0, FailedGeneric == 1, NoSteamClient == 2, VersionMismatch == 3.
static int32_t dd_steam_internal_init(const char *versions, char *out_err_msg) {
    (void)versions;
    if (out_err_msg) out_err_msg[0] = '\0';
    fprintf(stderr, "[DDMono] SteamInternal_SteamAPI_Init -> OK (0)\n");
    return 0;
}
static uintptr_t g_steam_dummy_iface = 0;
static void *dd_steam_dummy_interface(void) { return (void *)&g_steam_dummy_iface; }

#pragma pack(push, 4)
struct DDSteamUserStatsReceived {
    uint64_t m_nGameID;
    int32_t m_eResult;
    uint64_t m_steamIDUser;
};
struct DDSteamCallbackMsg {
    int32_t m_hSteamUser;
    int32_t m_iCallback;
    uint8_t *m_pubParam;
    int32_t m_cubParam;
};
#pragma pack(pop)

static bool g_steam_stats_cb_pending = false;
static DDSteamUserStatsReceived g_steam_stats_cb_payload = {0, 0, 0};

static bool dd_steam_request_current_stats(void *self) {
    (void)self;
    g_steam_stats_cb_pending = true;
    fprintf(stderr, "[DDMono] steam: RequestCurrentStats -> queued UserStatsReceived_t\n");
    fflush(stderr);
    return true;
}

static bool dd_steam_manual_dispatch_get_next(int32_t pipe, DDSteamCallbackMsg *out_msg) {
    (void)pipe;
    if (g_steam_stats_cb_pending && out_msg) {
        g_steam_stats_cb_pending = false;
        g_steam_stats_cb_payload.m_nGameID = 105600;
        g_steam_stats_cb_payload.m_eResult = 1; // k_EResultOK
        g_steam_stats_cb_payload.m_steamIDUser = 0; // matches noop GetSteamID()
        out_msg->m_hSteamUser = 1;
        out_msg->m_iCallback = 1101; // UserStatsReceived_t.k_iCallback
        out_msg->m_pubParam = (uint8_t *)&g_steam_stats_cb_payload;
        out_msg->m_cubParam = (int32_t)sizeof(g_steam_stats_cb_payload);
        fprintf(stderr, "[DDMono] steam: ManualDispatch delivered UserStatsReceived_t (1101)\n");
        fflush(stderr);
        return true;
    }
    return false;
}

static void dd_steam_api_run_callbacks(void) {}
static void dd_steam_api_shutdown(void) {}
static bool dd_steam_api_is_steam_running(void) { return true; }
static int32_t dd_steam_api_handle(void) { return 1; }
static uint32_t dd_steam_get_app_id(void *self) { (void)self; return 105600; }
static bool dd_steam_is_subscribed_app(void *self, uint32_t app_id) { (void)self; (void)app_id; return true; }
static uintptr_t dd_steam_noop_zero(void) { return 0; }

// SDL3's SDL_GetBasePath() returns the .app bundle resource directory on tvOS,
// but games live in our Caches/SteamLibrary directory. Override it for P/Invokes
// so FNA's TitleLocation.Path points at the game's Content/ folder.
static std::string g_game_base_path;
static const char *dd_sdl_get_base_path(void) {
    return g_game_base_path.empty() ? nullptr : g_game_base_path.c_str();
}
}

static const char *const kSteamDllTag = "DD_STEAMWORKS_SHIM";

struct DDShimSymbol {
    const char *name;
    void *fn;
};

static const DDShimSymbol kSteamShims[] = {
    {"SteamAPI_Init", (void *)dd_steam_api_init},
    {"SteamAPI_InitSafe", (void *)dd_steam_api_init},
    {"SteamInternal_SteamAPI_Init", (void *)dd_steam_internal_init},
    {"SteamInternal_CreateInterface", (void *)dd_steam_dummy_interface},
    {"SteamInternal_FindOrCreateUserInterface", (void *)dd_steam_dummy_interface},
    {"SteamInternal_FindOrCreateGameServerInterface", (void *)dd_steam_dummy_interface},
    {"SteamAPI_RestartAppIfNecessary", (void *)dd_steam_api_restart},
    {"SteamAPI_RunCallbacks", (void *)dd_steam_api_run_callbacks},
    {"SteamAPI_Shutdown", (void *)dd_steam_api_shutdown},
    {"SteamAPI_IsSteamRunning", (void *)dd_steam_api_is_steam_running},
    {"SteamAPI_GetHSteamUser", (void *)dd_steam_api_handle},
    {"SteamAPI_GetHSteamPipe", (void *)dd_steam_api_handle},
    {"SteamAPI_ISteamUtils_GetAppID", (void *)dd_steam_get_app_id},
    {"SteamAPI_ISteamApps_BIsSubscribedApp", (void *)dd_steam_is_subscribed_app},
    {"SteamAPI_ISteamUserStats_RequestCurrentStats", (void *)dd_steam_request_current_stats},
    {"SteamAPI_ManualDispatch_GetNextCallback", (void *)dd_steam_manual_dispatch_get_next},
    {"SteamAPI_ManualDispatch_FreeLastCallback", (void *)dd_steam_api_run_callbacks},
};

static void *dd_mono_dl_load(const char *name, int flags, char **err, void *user_data) {
    (void)flags;
    (void)err;
    (void)user_data;
    if (!name) return NULL;
    // Mono probes for AOT image modules by passing full paths such as
    // "..../System.Text.RegularExpressions.dll.dylib". We never ship AOT images for
    // non-CoreLib assemblies, so always return NULL for path-shaped requests.
    // Otherwise the `strstr` matching below would hand back a bogus non-NULL
    // handle, and Mono would fail with "wrong file format version" / g_error.
    if (strchr(name, '/') != NULL) {
        return NULL;
    }
    if (strstr(name, "steam_api") || strstr(name, "CSteamworks")) {
        return (void *)kSteamDllTag;
    }
    if (strstr(name, "FNA3D") || strstr(name, "FAudio") || strstr(name, "SDL2") ||
        strstr(name, "SDL3") || strstr(name, "opengl32") || strstr(name, "vulkan-1")) {
        return (void *)name;
    }
    // Handle additional native libraries used by .NET games (e.g. Terraria's ReLogic.Native).
    // Return the library name as a raw pointer so Mono can dlopen it; the caller
    // (dd_graphics_get_proc_address / dlsym) will resolve symbols from the loaded dylib.
    if (strstr(name, "System.Native") || strstr(name, "libSystem.Native") ||
        strstr(name, "ReLogic") || strstr(name, "Mono.Platform") ||
        strstr(name, "System.Net.Sockets") || strstr(name, "System.Net.Http") ||
        strstr(name, "System.IO.Compression") || strstr(name, "System.Threading") ||
        strstr(name, "System.Runtime") || strstr(name, "System.Collections") ||
        strstr(name, "System.ObjectModel") || strstr(name, "System.Reflection") ||
        strstr(name, "System.Linq") || strstr(name, "System.Array") ||
        strstr(name, "System.Threading.Tasks") || strstr(name, "System.Globalization") ||
        strstr(name, "System.Resources") || strstr(name, "System.TimeSpan") ||
        strstr(name, "System.DayOfWeek") || strstr(name, "System.Version") ||
        strstr(name, "System.Convert") || strstr(name, "System.String") ||
        strstr(name, "System.Char") || strstr(name, "System.Boolean") ||
        strstr(name, "System.Byte") || strstr(name, "System.SByte") ||
        strstr(name, "System.Int16") || strstr(name, "System.Int32") ||
        strstr(name, "System.Int64") || strstr(name, "System.UInt16") ||
        strstr(name, "System.UInt32") || strstr(name, "System.UInt64") ||
        strstr(name, "System.Single") || strstr(name, "System.Double") ||
        strstr(name, "System.Decimal") || strstr(name, "System.Void") ||
        strstr(name, "System.Activator") || strstr(name, "System.MonoType") ||
        strstr(name, "System.Attribute") || strstr(name, "System.Reflection.Emit") ||
        strstr(name, "System.Reflection.Emit.ILGenerator") ||
        strstr(name, "System.Threading.Interlocked") ||
        strstr(name, "System.Linq.Expressions") || strstr(name, "System.Reflection.MethodInfo") ||
        strstr(name, "System.Reflection.PropertyInfo") || strstr(name, "System.Reflection.FieldInfo") ||
        strstr(name, "System.Resources.ResourceManager") || strstr(name, "System.Resources.NamedResourceSet") ||
        strstr(name, "System.Runtime.Serialization") || strstr(name, "System.Runtime.Serialization.Formatters") ||
        strstr(name, "System.Xml") || strstr(name, "System.Xml.Linq") || strstr(name, "System.Xml.XPath") ||
        strstr(name, "System.Xml.XDocument") || strstr(name, "System.Xml.XmlDocument") ||
        strstr(name, "System.IO") || strstr(name, "System.IO.File") ||
        strstr(name, "System.IO.Directory") || strstr(name, "System.IO.Path") ||
        strstr(name, "System.IO.MemoryStream") || strstr(name, "System.IO.FileStream") ||
        strstr(name, "System.IO.IsolatedStorage") ||
        strstr(name, "System.Security") || strstr(name, "System.Security.Cryptography") ||
        strstr(name, "System.Security.Cryptography.Algorithms") ||
        strstr(name, "System.Security.Cryptography.OpenSsl") ||
        strstr(name, "System.Security.Cryptography.Aes") || strstr(name, "System.Security.Cryptography.RSA") ||
        strstr(name, "System.Security.Cryptography.ECDsa") || strstr(name, "System.Security.Cryptography.RandomNumberGenerator") ||
        strstr(name, "System.Text") || strstr(name, "System.Text.Encoding") ||
        strstr(name, "System.Text.Encoding.CodePages") || strstr(name, "System.Text.RegularExpressions") ||
        strstr(name, "System.Security.Cryptography.Primitives") ||
        // FNA-specific native dependencies
        strstr(name, "fnautil") || strstr(name, "fnawin") || strstr(name, "fnaaudio") ||
        strstr(name, "fnafx") || strstr(name, "fnarenderer") || strstr(name, "fnafont") ||
        strstr(name, "fnavideo") || strstr(name, "fnaogg") || strstr(name, "fnaim") ||
        strstr(name, "fna2d") || strstr(name, "fnamera") || strstr(name, "fnaglyph") ||
        strstr(name, "fnafont") || strstr(name, "fnamath") || strstr(name, "fnaaudio") ||
        strstr(name, "fnaopengl") || strstr(name, "fnaogl") || strstr(name, "fnaangle") ||
        strstr(name, "metal") || strstr(name, "OpenGL") || strstr(name, "AGL") || strstr(name, "CGL") ||
        strstr(name, "QuartzCore") || strstr(name, "CoreAnimation") ||
        strstr(name, "CoreGraphics") || strstr(name, "CoreImage") ||
        strstr(name, "CoreMedia") || strstr(name, "CoreVideo") ||
        strstr(name, "AVFoundation") || strstr(name, "CoreMediaIO") ||
        strstr(name, "CoreML") || strstr(name, "CreateML") ||
        strstr(name, "Foundation") || strstr(name, "FoundationNetworking") ||
        strstr(name, "os") || strstr(name, "darwin") || strstr(name, "ios") ||
        strstr(name, "tvos") || strstr(name, "watchos") || strstr(name, "macos") ||
        strstr(name, "linux") || strstr(name, "win") || strstr(name, "win32") ||
        strstr(name, "win64") || strstr(name, "x64") || strstr(name, "x86") ||
        strstr(name, "arm") || strstr(name, "aarch64") || strstr(name, "arm64") ||
        strstr(name, "mips") || strstr(name, "riscv"))
    {
        return (void *)name;
    }
    fprintf(stderr, "[DDMono] dl_load: unrecognized native library '%s' (returning NULL)\n", name);
    return NULL;
}

static void *dd_mono_dl_symbol(void *handle, const char *name, char **err, void *user_data) {
    (void)err;
    (void)user_data;
    if (!name) return NULL;

    for (size_t i = 0; i < sizeof(kSteamShims) / sizeof(kSteamShims[0]); ++i) {
        if (strcmp(kSteamShims[i].name, name) == 0) {
            return kSteamShims[i].fn;
        }
    }
    if (strncmp(name, "SteamAPI_ISteamClient_GetISteam", 31) == 0) {
        return (void *)dd_steam_dummy_interface;
    }
    if (handle == (void *)kSteamDllTag) {
        static std::unordered_set<std::string> seen_steam_noop;
        if (seen_steam_noop.insert(name).second) {
            fprintf(stderr, "[DDMono] steam noop: '%s'\n", name);
            fflush(stderr);
        }
        return (void *)dd_steam_noop_zero;
    }

    // Log key graphics/audio entry points once so we can trace startup stage.
    if (strcmp(name, "SDL_GetBasePath") == 0 && !g_game_base_path.empty()) {
        fprintf(stderr, "[DDMono] dl_symbol: overriding SDL_GetBasePath -> '%s'\n", g_game_base_path.c_str());
        fflush(stderr);
        return (void *)dd_sdl_get_base_path;
    }
    if (strcmp(name, "SDL_CreateWindow") == 0 ||
        strcmp(name, "FNA3D_CreateDevice") == 0 ||
        strcmp(name, "FAudioCreate") == 0 ||
        strcmp(name, "SDL_CreateGPUDevice") == 0) {
        fprintf(stderr, "[DDMono] dl_symbol: resolving '%s'\n", name);
        fflush(stderr);
    }

    // Route graphics procs through whichever backend DDGraphicsLoader loaded.
    void *gfx = dd_graphics_get_proc_address(name);
    if (gfx) return gfx;

    // Resolve statically linked SDL2 / FNA3D / FAudio symbols from our image or global scope.
    // (In Xcode Debug builds with ENABLE_DEBUG_DYLIB=YES, these symbols live inside
    // DroidDeckTV.debug.dylib rather than RTLD_MAIN_ONLY.)
    Dl_info self_info{};
    if (dladdr((const void *)&dd_mono_run_assembly, &self_info) && self_info.dli_fname) {
        void *self_handle = dlopen(self_info.dli_fname, RTLD_NOLOAD);
        if (self_handle) {
            if (void *sym = dlsym(self_handle, name)) return sym;
        }
    }
    if (void *sym = dlsym(RTLD_MAIN_ONLY, name)) return sym;
    void *sym = dlsym(RTLD_DEFAULT, name);
    if (!sym) {
        fprintf(stderr, "[DDMono] dl_symbol: missing symbol '%s'\n", name);
    }
    return sym;
}

static void *dd_mono_dl_close(void *handle, void *user_data) {
    (void)handle;
    (void)user_data;
    return NULL;
}

// ---- Embedded .NET DLL resource extractor ----
// Games like Terraria embed helper DLLs (ReLogic, SteelSeriesEngineWrapper,
// Newtonsoft.Json, Steamworks.NET, etc.) as manifest resources and resolve them
// via Assembly.Load(byte[]) without caching. On MonoVM/.NET 9, repeated loads
// produce distinct assembly identities and cause MissingMethodException across
// cross-assembly signatures (e.g. SteelSeriesDeviceGroup..ctor). Extracting
// embedded .dll resources to disk and adding them to TRUSTED_PLATFORM_ASSEMBLIES
// ensures a single canonical copy is loaded.

namespace {

inline uint16_t dd_rd16(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }
inline uint32_t dd_rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
inline uint64_t dd_rd64(const uint8_t *p) {
    return (uint64_t)dd_rd32(p) | ((uint64_t)dd_rd32(p + 4) << 32);
}

struct DDCliView {
    const uint8_t *buf = nullptr;
    size_t len = 0;
    struct Sec { uint32_t va, vsize, raw, rsize; };
    std::vector<Sec> secs;
    uint32_t resources_off = 0;
    uint32_t resources_size = 0;
    const uint8_t *tilde = nullptr;
    uint32_t tilde_size = 0;
    const uint8_t *strings = nullptr;
    uint32_t strings_size = 0;
    uint8_t heap_sizes = 0;
    uint64_t valid = 0;
    uint32_t rows[64] = {};

    bool rva_to_off(uint32_t rva, uint32_t *out_off) const {
        for (const auto &s : secs) {
            uint32_t span = s.vsize > s.rsize ? s.vsize : s.rsize;
            if (rva >= s.va && rva < s.va + span) {
                uint32_t off = s.raw + (rva - s.va);
                if (off < len) {
                    *out_off = off;
                    return true;
                }
            }
        }
        return false;
    }

    uint32_t str_sz() const { return (heap_sizes & 1) ? 4 : 2; }
    uint32_t guid_sz() const { return (heap_sizes & 2) ? 4 : 2; }
    uint32_t blob_sz() const { return (heap_sizes & 4) ? 4 : 2; }
    uint32_t tbl_sz(int t) const { return (t < 64 && rows[t] >= 65536) ? 4 : 2; }
    uint32_t coded_sz(std::initializer_list<int> tables, uint32_t tag_bits) const {
        uint32_t max_rows = 0;
        for (int t : tables) {
            if (t >= 0 && t < 64 && rows[t] > max_rows) max_rows = rows[t];
        }
        return (max_rows >= (1u << (16 - tag_bits))) ? 4 : 2;
    }

    const char *get_string(uint32_t idx) const {
        if (!strings || idx >= strings_size) return nullptr;
        return (const char *)(strings + idx);
    }

    uint32_t read_idx(const uint8_t *p, uint32_t sz) const {
        return sz == 4 ? dd_rd32(p) : dd_rd16(p);
    }

    bool parse(const uint8_t *data, size_t size) {
        buf = data;
        len = size;
        if (len < 0x40 || buf[0] != 'M' || buf[1] != 'Z') return false;
        uint32_t pe_off = dd_rd32(buf + 0x3C);
        if (pe_off + 24 > len || dd_rd32(buf + pe_off) != 0x00004550) return false;
        uint16_t num_secs = dd_rd16(buf + pe_off + 6);
        uint16_t opt_sz = dd_rd16(buf + pe_off + 20);
        uint32_t opt_off = pe_off + 24;
        if (opt_off + opt_sz > len || opt_sz < 96) return false;
        uint16_t magic = dd_rd16(buf + opt_off);
        uint32_t dd_off = opt_off + (magic == 0x20B ? 112 : 96);
        if (dd_off + 15 * 8 > opt_off + opt_sz) return false;

        uint32_t sec_off = opt_off + opt_sz;
        if (sec_off + (size_t)num_secs * 40 > len) return false;
        secs.reserve(num_secs);
        for (uint16_t i = 0; i < num_secs; ++i) {
            const uint8_t *sp = buf + sec_off + i * 40;
            Sec s{dd_rd32(sp + 12), dd_rd32(sp + 8), dd_rd32(sp + 20), dd_rd32(sp + 16)};
            secs.push_back(s);
        }

        uint32_t clr_rva = dd_rd32(buf + dd_off + 14 * 8);
        uint32_t clr_off = 0;
        if (!clr_rva || !rva_to_off(clr_rva, &clr_off) || clr_off + 32 > len) return false;
        uint32_t md_rva = dd_rd32(buf + clr_off + 8);
        uint32_t res_rva = dd_rd32(buf + clr_off + 24);
        resources_size = dd_rd32(buf + clr_off + 28);
        if (res_rva) rva_to_off(res_rva, &resources_off);

        uint32_t md_off = 0;
        if (!md_rva || !rva_to_off(md_rva, &md_off) || md_off + 16 > len) return false;
        if (dd_rd32(buf + md_off) != 0x424A5342) return false; // "BSJB"
        uint32_t ver_len = dd_rd32(buf + md_off + 12);
        uint32_t pos = md_off + 16 + ((ver_len + 3) & ~3u);
        if (pos + 4 > len) return false;
        uint16_t num_streams = dd_rd16(buf + pos + 2);
        pos += 4;
        for (uint16_t i = 0; i < num_streams; ++i) {
            if (pos + 8 > len) return false;
            uint32_t s_off = dd_rd32(buf + pos);
            uint32_t s_sz = dd_rd32(buf + pos + 4);
            pos += 8;
            const char *sname = (const char *)(buf + pos);
            size_t snlen = strnlen(sname, len - pos);
            pos += (uint32_t)((snlen + 1 + 3) & ~3u);
            if (md_off + s_off + s_sz > len) return false;
            if (strcmp(sname, "#~") == 0 || strcmp(sname, "#-") == 0) {
                tilde = buf + md_off + s_off;
                tilde_size = s_sz;
            } else if (strcmp(sname, "#Strings") == 0) {
                strings = buf + md_off + s_off;
                strings_size = s_sz;
            }
        }
        if (!tilde || !strings || tilde_size < 24) return false;
        heap_sizes = tilde[6];
        valid = dd_rd64(tilde + 8);
        uint32_t rpos = 24;
        for (int t = 0; t < 64; ++t) {
            if (valid & (1ULL << t)) {
                if (rpos + 4 > tilde_size) return false;
                rows[t] = dd_rd32(tilde + rpos);
                rpos += 4;
            }
        }
        return true;
    }

    uint32_t table_row_size(int t) const {
        const uint32_t S = str_sz(), G = guid_sz(), B = blob_sz();
        const uint32_t T01 = tbl_sz(0x01), T02 = tbl_sz(0x02), T04 = tbl_sz(0x04),
                       T06 = tbl_sz(0x06), T08 = tbl_sz(0x08), T09 = tbl_sz(0x09),
                       T0C = tbl_sz(0x0C), T14 = tbl_sz(0x14), T17 = tbl_sz(0x17),
                       T1A = tbl_sz(0x1A), T23 = tbl_sz(0x23), T2A = tbl_sz(0x2A);
        const uint32_t rs = coded_sz({0x00, 0x1A, 0x23, 0x01}, 2);
        const uint32_t tdor = coded_sz({0x02, 0x01, 0x1B}, 2);
        const uint32_t hc = coded_sz({0x04, 0x08, 0x17}, 2);
        const uint32_t hca = coded_sz({0x06, 0x04, 0x01, 0x02, 0x08, 0x09, 0x0A, 0x00, 0x0E, 0x17, 0x14, 0x11, 0x1A, 0x1B, 0x20, 0x23, 0x26, 0x27, 0x28, 0x2A, 0x2C, 0x2B}, 5);
        const uint32_t hfm = coded_sz({0x04, 0x08}, 1);
        const uint32_t hds = coded_sz({0x02, 0x06, 0x20}, 2);
        const uint32_t mrp = coded_sz({0x02, 0x01, 0x1A, 0x06, 0x1B}, 3);
        const uint32_t hs = coded_sz({0x14, 0x17}, 1);
        const uint32_t mdor = coded_sz({0x06, 0x0A}, 1);
        const uint32_t mf = coded_sz({0x04, 0x06}, 1);
        const uint32_t impl = coded_sz({0x26, 0x23, 0x27}, 2);
        const uint32_t cat = coded_sz({0x06, 0x0A}, 3);
        const uint32_t topd = coded_sz({0x02, 0x06}, 1);
        switch (t) {
            case 0x00: return 2 + S + 3 * G;
            case 0x01: return rs + 2 * S;
            case 0x02: return 4 + 2 * S + tdor + T04 + T06;
            case 0x04: return 2 + S + B;
            case 0x06: return 4 + 2 + 2 + S + B + T08;
            case 0x08: return 2 + 2 + S;
            case 0x09: return T02 + tdor;
            case 0x0A: return mrp + S + B;
            case 0x0B: return 2 + hc + B;
            case 0x0C: return hca + cat + B;
            case 0x0D: return hfm + B;
            case 0x0E: return 2 + hds + B;
            case 0x0F: return 2 + 4 + T02;
            case 0x10: return 4 + T04;
            case 0x11: return B;
            case 0x12: return T02 + T14;
            case 0x14: return 2 + S + tdor;
            case 0x15: return T02 + T17;
            case 0x17: return 2 + S + B;
            case 0x18: return 2 + T06 + hs;
            case 0x19: return T02 + 2 * mdor;
            case 0x1A: return S;
            case 0x1B: return B;
            case 0x1C: return 2 + mf + S + T1A;
            case 0x1D: return 4 + T04;
            case 0x20: return 4 + 8 + 4 + B + 2 * S;
            case 0x21: return 4;
            case 0x22: return 12;
            case 0x23: return 8 + 4 + B + 2 * S + B;
            case 0x24: return 4 + T23;
            case 0x25: return 12 + T23;
            case 0x26: return 4 + S + B;
            case 0x27: return 4 + 4 + 2 * S + impl;
            case 0x28: return 4 + 4 + S + impl;
            case 0x29: return T02 + T02;
            case 0x2A: return 2 + 2 + topd + S;
            case 0x2B: return mdor + B;
            case 0x2C: return T2A + tdor;
            default: (void)T01; (void)T09; (void)T0C; return 0;
        }
    }

    uint32_t table_offset(int target) const {
        uint32_t pos = 24;
        for (int t = 0; t < 64; ++t) {
            if (valid & (1ULL << t)) pos += 4;
        }
        for (int t = 0; t < target; ++t) {
            if (valid & (1ULL << t)) {
                uint32_t rsz = table_row_size(t);
                if (rsz == 0 && rows[t] > 0) return 0;
                pos += rsz * rows[t];
            }
        }
        return pos;
    }

    std::string read_assembly_name() const {
        if (!(valid & (1ULL << 0x20)) || rows[0x20] == 0) return "";
        uint32_t off = table_offset(0x20);
        const uint32_t B = blob_sz(), S = str_sz();
        if (!off || off + 16 + B + S > tilde_size) return "";
        uint32_t name_idx = read_idx(tilde + off + 16 + B, S);
        const char *name = get_string(name_idx);
        return name ? std::string(name) : "";
    }
};

static std::string extract_embedded_dll_resources(const char *assembly_path, const char *game_dir) {
    if (!assembly_path || !game_dir) return "";
    FILE *fp = fopen(assembly_path, "rb");
    if (!fp) return "";
    fseek(fp, 0, SEEK_END);
    long sz = ftell(fp);
    if (sz <= 0 || sz > 256 * 1024 * 1024) {
        fclose(fp);
        return "";
    }
    fseek(fp, 0, SEEK_SET);
    std::vector<uint8_t> data((size_t)sz);
    size_t got = fread(data.data(), 1, data.size(), fp);
    fclose(fp);
    if (got != data.size()) return "";

    DDCliView view;
    if (!view.parse(data.data(), data.size())) return "";
    if (!(view.valid & (1ULL << 0x28)) || view.rows[0x28] == 0 || !view.resources_off) return "";

    const uint32_t off = view.table_offset(0x28);
    if (!off) return "";
    const uint32_t S = view.str_sz();
    const uint32_t impl_sz = view.coded_sz({0x26, 0x23, 0x27}, 2);
    const uint32_t rsz = 8 + S + impl_sz;

    std::string out_dir = std::string(game_dir) + "/.dd_extracted_dlls";
    mkdir(out_dir.c_str(), 0755);

    int extracted_count = 0;
    for (uint32_t i = 0; i < view.rows[0x28]; ++i) {
        uint32_t ro = off + i * rsz;
        if (ro + rsz > view.tilde_size) break;
        uint32_t res_off = dd_rd32(view.tilde + ro);
        uint32_t name_idx = view.read_idx(view.tilde + ro + 8, S);
        uint32_t impl = view.read_idx(view.tilde + ro + 8 + S, impl_sz);
        if (impl != 0) continue;
        const char *rname = view.get_string(name_idx);
        if (!rname) continue;
        std::string rstr(rname);
        if (rstr.size() <= 4 || rstr.substr(rstr.size() - 4) != ".dll") continue;
        uint32_t file_pos = view.resources_off + res_off;
        if (file_pos + 4 > data.size()) continue;
        uint32_t rlen = dd_rd32(data.data() + file_pos);
        if (file_pos + 4 + rlen > data.size() || rlen < 64) continue;
        const uint8_t *rdata = data.data() + file_pos + 4;

        // Read the embedded DLL's true AssemblyDef.Name so TPA matches references cleanly.
        DDCliView inner;
        std::string asm_name = inner.parse(rdata, rlen) ? inner.read_assembly_name() : "";
        if (asm_name.empty()) continue;

        std::string out_path = out_dir + "/" + asm_name + ".dll";
        std::vector<uint8_t> patched;
        const uint8_t *write_data = rdata;
        bool force_rewrite = false;

        // Legacy .NET Framework Newtonsoft.Json 10.0.x references
        // System.Security.Permissions.ReflectionPermission inside
        // JsonTypeReflector.get_DynamicCodeGeneration(), which causes Mono to
        // throw TypeLoadException on .NET 9 even if the branch is never taken.
        // Rewrite get_DynamicCodeGeneration() -> `ldc.i4.0; ret` and
        // get_FullyTrusted() -> `ldc.i4.1; ret` (tiny 3-byte IL method bodies).
        if (asm_name == "Newtonsoft.Json" && rlen > 0x20ad0) {
            static const uint8_t kDynSig[16] = {
                0x1b, 0x30, 0x01, 0x00, 0x69, 0x00, 0x00, 0x00,
                0x00, 0x00, 0x00, 0x00, 0x7f, 0x1a, 0x03, 0x00
            };
            static const uint8_t kTrustSig[16] = {
                0x13, 0x30, 0x01, 0x00, 0x38, 0x00, 0x00, 0x00,
                0x7b, 0x01, 0x00, 0x11, 0x7f, 0x1b, 0x03, 0x00
            };
            if (memcmp(rdata + 0x20a30, kDynSig, sizeof(kDynSig)) == 0 &&
                memcmp(rdata + 0x20ab8, kTrustSig, sizeof(kTrustSig)) == 0) {
                patched.assign(rdata, rdata + rlen);
                // Tiny method header: (codeSize=2 << 2) | 0x2 = 0x0A
                patched[0x20a30] = 0x0A; patched[0x20a31] = 0x16; patched[0x20a32] = 0x2A; // false
                patched[0x20ab8] = 0x0A; patched[0x20ab9] = 0x17; patched[0x20aba] = 0x2A; // true
                write_data = patched.data();
                force_rewrite = true;
                fprintf(stderr, "[DDMono] IL-patched Newtonsoft.Json (DynamicCodeGeneration=false, FullyTrusted=true)\n");
                fflush(stderr);
            }
        }

        struct stat st{};
        if (!force_rewrite && stat(out_path.c_str(), &st) == 0 && (size_t)st.st_size == (size_t)rlen) {
            ++extracted_count;
            continue;
        }
        FILE *of = fopen(out_path.c_str(), "wb");
        if (of) {
            fwrite(write_data, 1, rlen, of);
            fclose(of);
            ++extracted_count;
            fprintf(stderr, "[DDMono] extracted embedded DLL: %s (%u bytes)\n", (asm_name + ".dll").c_str(), rlen);
            fflush(stderr);
        }
    }
    return extracted_count > 0 ? out_dir : "";
}

} // namespace

static std::string collect_tpa_assemblies(const char *bcl_dir, const char *game_dir, const char *extra_dir) {
    std::string out;
    std::unordered_set<std::string> seen;
    auto is_desktop_override = [](const std::string &fname) {
        // .NET 9 tvOS BCL ships minimal facades for desktop assemblies that lack
        // types Terraria uses directly (e.g. System.Drawing.Imaging.ImageFormat,
        // WindowsBase's System.IO.FileFormatException). Prefer the game's full
        // copy when present.
        return fname == "System.Drawing.dll" || fname == "WindowsBase.dll";
    };
    auto scan = [&](const char *dir_path, bool is_bcl) {
        if (!dir_path || dir_path[0] == '\0') return;
        DIR *d = opendir(dir_path);
        if (!d) return;
        struct dirent *ent = nullptr;
        while ((ent = readdir(d)) != nullptr) {
            std::string fname = ent->d_name;
            if (fname.size() > 4 && fname.substr(fname.size() - 4) == ".dll") {
                if (is_bcl && is_desktop_override(fname) && game_dir) {
                    struct stat st{};
                    std::string gpath = std::string(game_dir) + "/" + fname;
                    if (stat(gpath.c_str(), &st) == 0 && st.st_size > 0) {
                        fprintf(stderr, "[DDMono] TPA: preferring game %s over BCL facade\n", fname.c_str());
                        fflush(stderr);
                        continue;
                    }
                }
                if (!seen.insert(fname).second) continue;
                if (!out.empty()) out.push_back(':');
                out += dir_path;
                out.push_back('/');
                out += fname;
            }
        }
        closedir(d);
    };
    scan(bcl_dir, true);
    scan(game_dir, false);
    scan(extra_dir, false);
    return out;
}
#endif

static std::mutex g_mono_mutex;
static bool g_mono_initialized = false;
#if TARGET_OS_TV
static std::atomic<bool> g_mem_monitor_started{false};

static void start_memory_monitor() {
    bool expected = false;
    if (!g_mem_monitor_started.compare_exchange_strong(expected, true)) return;
    std::thread([]() {
        while (true) {
            task_vm_info_data_t vm{};
            mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
            double fp_mb = 0.0, res_mb = 0.0;
            if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) == KERN_SUCCESS) {
                fp_mb = (double)vm.phys_footprint / (1024.0 * 1024.0);
                res_mb = (double)vm.resident_size / (1024.0 * 1024.0);
            }
            double avail_mb = (double)os_proc_available_memory() / (1024.0 * 1024.0);
            // Only call pure OS/Mach APIs from an unattached std::thread —
            // calling Mono SGen APIs here crashes in copy_stack_data.
            fprintf(stderr,
                    "[DDMem] footprint=%.1f MB avail=%.1f MB (cap=%.1f MB) res=%.1f MB\n",
                    fp_mb, avail_mb, fp_mb + avail_mb, res_mb);
            fflush(stderr);
            sleep(2);
        }
    }).detach();
}
#endif
#if TARGET_OS_TV
static MonoDomain *g_mono_domain = nullptr;
extern "C" void *mono_aot_module_System_Private_CoreLib_info;

static char g_last_exception_message[512] = {0};

static void dd_unhandled_exception_hook(MonoObject *exc, void *user_data) {
    (void)user_data;
    if (!exc) {
        snprintf(g_last_exception_message, sizeof(g_last_exception_message), "Unhandled managed exception (null)");
        return;
    }
    MonoClass *klass = mono_object_get_class(exc);
    const char *type_name = klass ? mono_class_get_name(klass) : "Unknown";
    const char *ns = klass ? mono_class_get_namespace(klass) : "";
    char message[384] = {0};
    MonoString *msg_str = nullptr;
    // Exception.Message property via mono_object_to_string fallback
    MonoMethod *to_string = klass ? mono_class_get_method_from_name(klass, "ToString", 0) : nullptr;
    if (to_string) {
        MonoObject *tmp = mono_runtime_invoke(to_string, exc, nullptr, nullptr);
        if (tmp) {
            MonoString *s = (MonoString *)tmp;
            char *utf8 = mono_string_to_utf8(s);
            if (utf8) {
                snprintf(message, sizeof(message), "%s", utf8);
                mono_free(utf8);
            }
        }
    }
    snprintf(g_last_exception_message, sizeof(g_last_exception_message),
             "Unhandled %s%s%s: %s",
             (ns && ns[0]) ? ns : "", (ns && ns[0]) ? "." : "",
             type_name ? type_name : "Exception", message);
    fprintf(stderr, "[DDMono] %s\n", g_last_exception_message);
}

static bool ensure_mono_initialized(const char *bcl_dir, const char *app_dir, const char *extra_tpa_dir) {
    if (g_mono_initialized) {
        return g_mono_domain != nullptr;
    }
    const std::string tpa = collect_tpa_assemblies(bcl_dir, app_dir, extra_tpa_dir);
    if (tpa.empty()) {
        return false;
    }
    // Register CoreLib's interp AOT trampolines (interp_to_native, exception, etc.)
    // so DISABLE_JIT tvOS Mono boots cleanly and interprets Terraria/FNA assemblies.
    signal(SIGSEGV, dd_crash_signal_handler);
    signal(SIGBUS, dd_crash_signal_handler);
    signal(SIGILL, dd_crash_signal_handler);
    signal(SIGABRT, dd_crash_signal_handler);
    mono_aot_register_module((void **)mono_aot_module_System_Private_CoreLib_info);
    mono_jit_set_aot_mode(MONO_AOT_MODE_INTERP);
    mono_dl_fallback_register(dd_mono_dl_load, dd_mono_dl_symbol, dd_mono_dl_close, nullptr);
    mono_install_unhandled_exception_hook(dd_unhandled_exception_hook, nullptr);

    const char *base_dir = (app_dir && app_dir[0] != '\0') ? app_dir : (bcl_dir ? bcl_dir : ".");
    const char *keys[] = {"TRUSTED_PLATFORM_ASSEMBLIES", "APP_PATHS", "APP_CONTEXT_BASE_DIRECTORY"};
    const char *vals[] = {tpa.c_str(), base_dir, base_dir};
    monovm_initialize(3, keys, vals);
    g_mono_domain = mono_jit_init("DroidDeckTV");
    g_mono_initialized = true;
    return g_mono_domain != nullptr;
}
#endif

DDMonoRunResult dd_mono_run_assembly(
    const char *assembly_path,
    const char *bcl_dir,
    DDGraphicsBackendKind gfx_kind,
    void *ca_metal_layer,
    uint32_t width,
    uint32_t height
) {
    DDMonoRunResult result{};
    if (!assembly_path || assembly_path[0] == '\0') {
        snprintf(result.status_message, sizeof(result.status_message), "Missing assembly path");
        return result;
    }

    char gfxErr[256] = {0};
    DDGraphicsDispatch dispatch{};
    if (gfx_kind != DD_GFX_BACKEND_NONE) {
        if (!dd_graphics_load_backend(gfx_kind, ca_metal_layer, width, height, &dispatch, gfxErr, sizeof(gfxErr))) {
            snprintf(result.status_message, sizeof(result.status_message), "Graphics init failed: %s", gfxErr);
            return result;
        }
    }

#if TARGET_OS_TV
    std::lock_guard<std::mutex> lock(g_mono_mutex);
    std::string asm_str = assembly_path;
    const size_t slash = asm_str.find_last_of('/');
    const std::string game_dir = (slash != std::string::npos) ? asm_str.substr(0, slash) : ".";
    if (!game_dir.empty()) {
        chdir(game_dir.c_str());
        g_game_base_path = game_dir;
        if (g_game_base_path.back() != '/') g_game_base_path.push_back('/');
        const std::string saves_dir = game_dir + "/Saves";
        mkdir(saves_dir.c_str(), 0755);
        setenv("HOME", saves_dir.c_str(), 1);
        setenv("XDG_DATA_HOME", saves_dir.c_str(), 1);
    }

    // tvOS has no OpenGL/GLES driver in SDL3, so route FNA3D through its
    // SDL_GPU backend, which uses Metal via SDL3's GPU API.
    setenv("FNA3D_FORCE_DRIVER", "SDLGPU", 1);
    setenv("SDL_GPU_DRIVER", "metal", 1);
    // Pack RGBA8 textures into B4G4R4A4_UNORM (2x lower GPU RAM) and spill cold
    // textures to a temporary swapfile inside Library/Caches/DroidDeckSwap.
    setenv("DD_TEX_PACK_16BIT", "1", 1);
    {
        std::string swap_dir = game_dir + "/.dd_swap";
        const std::string caches_marker = "/Library/Caches/";
        const size_t cpos = game_dir.find(caches_marker);
        if (cpos != std::string::npos) {
            swap_dir = game_dir.substr(0, cpos + caches_marker.size()) + "DroidDeckSwap";
        }
        mkdir(swap_dir.c_str(), 0755);
        setenv("DD_TEX_SWAP_DIR", swap_dir.c_str(), 1);
        setenv("DD_TEX_SWAP_KEEP_FREE_MB", "550", 1);
    }
    // Verbose SDL logging for video/GPU so a startup failure is traceable.
    setenv("SDL_LOGGING", "video=debug,gpu=debug", 1);

    const std::string extracted_dir = extract_embedded_dll_resources(assembly_path, game_dir.c_str());
    if (!ensure_mono_initialized(bcl_dir, game_dir.c_str(), extracted_dir.empty() ? nullptr : extracted_dir.c_str())) {
        snprintf(result.status_message, sizeof(result.status_message), "mono_jit_init failed");
        return result;
    }

    MonoAssembly *assembly = mono_domain_assembly_open(g_mono_domain, assembly_path);
    if (!assembly) {
        snprintf(result.status_message, sizeof(result.status_message), "Failed to open managed assembly: %s", assembly_path);
        return result;
    }

    // In INTERP mode, Terraria's background ForceJITOnAssembly thread is both
    // unnecessary and triggers a Mono interpreter SIGSEGV in
    // ves_icall_RuntimeMethodInfo_get_IsGenericMethod_raw. Disable it if present.
    if (MonoImage *img = mono_assembly_get_image(assembly)) {
        if (MonoClass *main_cls = mono_class_from_name(img, "Terraria", "Main")) {
            if (MonoClassField *skip_fld = mono_class_get_field_from_name(main_cls, "SkipAssemblyLoad")) {
                if (MonoVTable *vt = mono_class_vtable(g_mono_domain, main_cls)) {
                    uint8_t yes = 1;
                    mono_field_static_set_value(vt, skip_fld, &yes);
                    fprintf(stderr, "[DDMono] set Terraria.Main.SkipAssemblyLoad = true\n");
                    fflush(stderr);
                }
            }
        }
    }

    char *argv[] = {const_cast<char *>(assembly_path), nullptr};
    start_memory_monitor();
    const int rc = mono_jit_exec(g_mono_domain, assembly, 1, argv);
    result.ok = (rc == 0);
    result.exit_code = rc;
    const char *backendLabel = dispatch.backend_name
        ? dispatch.backend_name
        : (gfx_kind == DD_GFX_BACKEND_VULKAN_MOLTENVK
            ? "MoltenVK (Vulkan -> Metal)"
            : (gfx_kind == DD_GFX_BACKEND_OPENGL_ANGLE ? "GL4ES + MetalANGLE (Metal)" : "No GPU"));
    if (g_last_exception_message[0] != '\0') {
        snprintf(
            result.status_message,
            sizeof(result.status_message),
            "Mono exited with code %d (%s): %s",
            rc,
            backendLabel,
            g_last_exception_message
        );
    } else {
        snprintf(
            result.status_message,
            sizeof(result.status_message),
            "Mono interpreter exited with code %d (%s)",
            rc,
            backendLabel
        );
    }
    return result;
#else
    (void)bcl_dir;
    result.ok = true;
    result.exit_code = 0;
    snprintf(result.status_message, sizeof(result.status_message), "Mono host available on tvOS target");
    return result;
#endif
}

bool dd_mono_selftest(const char *bcl_dir, char *out_status, size_t status_cap) {
#if TARGET_OS_TV
    std::lock_guard<std::mutex> lock(g_mono_mutex);
    if (!bcl_dir || bcl_dir[0] == '\0') {
        if (out_status && status_cap) snprintf(out_status, status_cap, "Missing BCL directory");
        return false;
    }

    if (!ensure_mono_initialized(bcl_dir, nullptr, nullptr)) {
        if (out_status && status_cap) snprintf(out_status, status_cap, "mono_jit_init failed (or missing BCL assemblies in %s)", bcl_dir);
        return false;
    }

    std::string corelib = std::string(bcl_dir) + "/System.Private.CoreLib.dll";
    MonoAssembly *asmCore = mono_domain_assembly_open(g_mono_domain, corelib.c_str());
    if (!asmCore) {
        if (out_status && status_cap) snprintf(out_status, status_cap, "Failed to open %s", corelib.c_str());
        return false;
    }

    void *sdlFn = dd_mono_dl_symbol((void *)"SDL2", "SDL_Init", nullptr, nullptr);
    void *fnaFn = dd_mono_dl_symbol((void *)"FNA3D", "FNA3D_CreateDevice", nullptr, nullptr);
    void *audFn = dd_mono_dl_symbol((void *)"FAudio", "FAudioCreate", nullptr, nullptr);
    void *stmFn = dd_mono_dl_symbol((void *)kSteamDllTag, "SteamAPI_InitSafe", nullptr, nullptr);
    void *stmFb = dd_mono_dl_symbol((void *)kSteamDllTag, "SteamInternal_CreateInterface", nullptr, nullptr);
    if (!sdlFn || !fnaFn || !audFn || !stmFn || !stmFb) {
        if (out_status && status_cap) {
            snprintf(
                out_status,
                status_cap,
                "Missing P/Invoke symbol(s): SDL=%d FNA3D=%d FAudio=%d Steam=%d Fallback=%d",
                sdlFn != nullptr, fnaFn != nullptr, audFn != nullptr, stmFn != nullptr, stmFb != nullptr
            );
        }
        return false;
    }

    if (out_status && status_cap) {
        snprintf(
            out_status,
            status_cap,
            "Mono INTERP_ONLY ready (CoreLib loaded; SDL2/FNA3D/FAudio/Steamworks resolved)"
        );
    }
    return true;
#else
    (void)bcl_dir;
    if (out_status && status_cap) snprintf(out_status, status_cap, "Mono selftest host stub");
    return true;
#endif
}
