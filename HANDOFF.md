# DroidDeck Apple TV — Agent Handoff

**Repo:** `/Users/michael/Code/Droid-Deck-AppleTV`
**Date:** 2026-12-24
**Status:** Terraria 1.4.6.2 boots through Mono → SDL3 → FNA3D (**Metal / Apple A15 GPU**) → FAudio (**CoreAudio**), plays main menu music, renders the spinning sunflower loading animation (~14 FPS), passes Steam/RGB/Content/CaptureManager init, and hits the **tvOS Jetsam memory limit (2.05 GB / 2098 MB `EXC_RESOURCE`)** right after `SteamAPI_ISteamRemoteStorage_FileExists` / `SteamAPI_ISteamNetworking_IsP2PPacketAvailable`.

---

## 1. Hardware / Host info

- **Mac host:** `Peytons-MacBook-Air.local`, LAN IP `192.168.86.10`
- **Apple TV device id:** `00008110-001A11560EA8201E` (Peyton's Apple TV)
- **Xcode:** installed at `/Applications/Xcode.app` but `xcode-select` points at
  CommandLineTools. Either `sudo xcode-select -switch /Applications/Xcode.app/Contents/Developer`
  or prefix every command with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.
- **Derived data path:**
  `/Users/michael/Library/Developer/Xcode/DerivedData/DroidDeckTV-ccaujgvdpxfnwxbveesxzvzjynqp/Build/Products/Debug-appletvos/DroidDeckTV.app`

### Build
```bash
cd /Users/michael/Code/Droid-Deck-AppleTV
python3 Scripts/generate_xcodeproj.py      # regenerate pbxproj after adding files or ldflags
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -scheme DroidDeckTV -configuration Debug \
  -destination "generic/platform=tvOS" build
# Simulator:
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -scheme DroidDeckTV -configuration Debug \
  -destination "generic/platform=tvOS Simulator" build
```

### Install / run / logs
Install via Xcode (Destination = Apple TV, ⌘R) or:
```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcrun devicectl device install --device 00008110-001A11560EA8201E \
  --path <DerivedData>/Build/Products/Debug-appletvos/DroidDeckTV.app
```
Run with console attached (to get `[DDMono]` / `LIBGL` / SDL / managed exception logs):
```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcrun devicectl device process launch --device 00008110-001A11560EA8201E \
  --console com.droiddeck.appletv
```
(Or just run from Xcode and read the Xcode console.)

---

## 2. Connector server (LAN host storage)

Running on the Mac as a daemon:
```
python3 Connector/droiddeck_connector.py --library-dir /Users/michael/DroidDeckLibrary
```
- HTTP: `http://192.168.86.10:8765` (health: `GET /api/v1/health`)
- UDP discovery port: 8766
- Terraria (appID 105600, buildID 27049944 — **v1.4.6.2**, Linux depot) is already at
  `/Users/michael/DroidDeckLibrary/steamapps/common/Terraria`
- The Apple TV app downloads/streams the Linux depot into its Caches at:
  `.../Library/Caches/DroidDeckTV/SteamLibrary/steamapps/common/Terraria/`
- Tests: `cd Connector && python3 -m unittest discover -s tests -v` (4 tests, all pass).
- If the connector daemon is not running: `cd Connector && nohup python3 droiddeck_connector.py --library-dir /Users/michael/DroidDeckLibrary > /tmp/droiddeck_connector.log 2>&1 &`

---

## 3. Debugging timeline — every root cause found & fixed this session

Earlier (pre-session) work is in the original handoff. This session's fixes, in order:

### 3.1 `System.Native` P/Invoke failed → `FailFast` / infinite recursion
Symptom: after GL4ES init, Xcode log showed
`Encountered infinite recursion while looking up resource 'Arg_DllNotFoundException' in System.Private.CoreLib`
and `ves_icall_System_Environment_FailFast`.

Two causes:
1. `dd_mono_dl_load` did not recognize the .NET library name `libSystem.Native`
   (CoreLib's P/Invoke name — verified with `strings Vendor/Mono/bcl/System.Private.CoreLib.dll`).
2. Even with a handle, none of the `SystemNative_*` symbols were in the app binary:
   `libSystem.Native.a` was linked without `-force_load`, so `nm` showed 0 `SystemNative_` symbols.

Fix:
- `dd_mono_dl_load` matches `System.Native`.
- `Scripts/generate_xcodeproj.py`: `-Wl,-force_load` on
  `libSystem.Native.a`, `libSystem.IO.Compression.Native.a`,
  `libSystem.Globalization.Native.a`, `libSystem.Security.Cryptography.Native.Apple.a`,
  `libbrotlicommon.a`, `libbrotlidec.a`, `libbrotlienc.a`.
- Force-loading Globalization.Native pulls unevaluated ICU symbols
  (`u_toupper`, `uidna_openUTS46`, ...) → added `-licucore` (Apple system ICU `libicucore.tbd`
  in the tvOS SDK exports them; verified).
- After: `nm` shows SystemNative_ 241, CompressionNative_ 8, GlobalizationNative_ 60, AppleCryptoNative_ 102.

### 3.2 `dl_load` returned a fake AOT module handle for `System.*.dll.dylib`
Symptom: `Failed to load AOT module '.../System.Text.RegularExpressions.dll.dylib' ... wrong file format version (expected 187 got -1)`.

Cause: Mono probes for AOT images by calling `dl_load` with full paths.
Our broad `strstr` list matched the path for `System.Text.RegularExpressions.dll.dylib`
(substring `System.Text`) and returned a non-NULL handle → Mono thought a corrupt AOT
image existed. Other assemblies' `.dylib` probes correctly returned NULL and were interpreted.

Fix: at the top of `dd_mono_dl_load`, reject path-shaped names:
```c
if (strchr(name, '/') != NULL) return NULL;
```
(Mono then interprets those assemblies via the IL interpreter — `mono_use_interpreter` is enabled by `MONO_AOT_MODE_INTERP`.)

### 3.3 Terraria 1.4.6.2 needs SDL3 (we only had SDL2)
Symptom: `System.DllNotFoundException: SDL3` from `Terraria.Program.LogFNANativeLibVersions()`.
`FNA.dll.config` maps `SDL3`. The Linux depot ships SDL3 + FNA3D/FAudio built against SDL3.

Fix: built **SDL 3.5.3** for tvOS and tvOS-sim, and rebuilt FNA3D/FAudio/mojoshader against SDL3:
- Source: `.build-upstream/src/SDL3` (cloned from https://github.com/libsdl-org/SDL)
  and existing `.build-upstream/src/{FNA3D,FAudio}` (they already have `BUILD_SDL3` CMake option).
- SDL3 build commands used (also for sim with `--sdk appletvsimulator` and separate build dir):
  ```bash
  SDK=$(DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun --sdk appletvos --show-sdk-path)
  cmake -S .build-upstream/src/SDL3 -B .build-upstream/build/sdl3-tvos -G Ninja \
    -DCMAKE_SYSTEM_NAME=tvOS -DCMAKE_OSX_SYSROOT="$SDK" -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 -DSDL_SHARED=OFF -DSDL_STATIC=ON -DSDL_TESTS=OFF -DSDL_TEST_LIBRARY=OFF
  cmake --build .build-upstream/build/sdl3-tvos
  ```
- FNA3D / FAudio rebuilt with `-DBUILD_SDL3=ON` and
  `-DSDL3_INCLUDE_DIRS=<repo>/.build-upstream/src/SDL3/include`
  `-DSDL3_LIBRARIES=<repo>/.build-upstream/build/sdl3-tvos/libSDL3.a`
  (build dirs: `.build-upstream/build/{fna3d,faudio}-tvos-sdl3` and `...-tvossim-sdl3`)
- Copied into `Vendor/tvos/lib/` and `Vendor/tvossim/lib/`:
  `libSDL3.a`, `libFNA3D.a`, `libFAudio.a`, `libmojoshader.a` (replaced the SDL2-built ones).
- `generate_xcodeproj.py`: force-load `libSDL3.a`, removed `libSDL2.a` force-load
  (SDL2 and SDL3 share symbol names → 881 duplicate symbols if both force-loaded),
  added `-framework UserNotifications` (required by SDL3's pkg-config link flags).
- `dd_mono_dl_load` also accepts `SDL3`.
- `Config/Info.plist` added `UIApplicationSupportsIndirectInputEvents = true`
  (removes SDL3's mouse-support warning).

### 3.4 SDL3 uikit on tvOS has no OpenGL → `NoSuitableGraphicsDeviceException`
Symptom: `Microsoft.Xna.Framework.Graphics.NoSuitableGraphicsDeviceException: OpenGL support is either not configured in SDL or not available in current SDL video driver (uikit) or platform` from `SDL3_FNAPlatform.CreateWindow()`.

Cause: tvOS has no OpenGL/GLES; SDL3 compiles out its EAGL backend there, so
`SDL_CreateWindow` with `SDL_WINDOW_OPENGL` fails. FNA3D defaults to its OpenGL driver.

Fix: route FNA3D to its **SDL_GPU (Metal)** driver, which SDL3's uikit driver supports.
In `dd_mono_host.mm` `dd_mono_run_assembly`:
```c
setenv("FNA3D_FORCE_DRIVER", "SDLGPU", 1);
setenv("SDL_GPU_DRIVER", "metal", 1);   // SDL_HINT_GPU_DRIVER
```
(The previous `FNA3D_FORCE_DRIVER=OpenGL` / `Vulkan` logic was replaced.)

### 3.5 Steam init failed → Terraria error dialog `Error.Error` / `Error.LaunchFromSteam`
Symptom: Apple TV showed a dialog with `Error.Error` / `Error.LaunchFromSteam`.

Analysis (done with `dnfile` + `dncil` on `Terraria.exe` and the embedded Steamworks.NET):
- `Terraria.Social.Steam.CoreSocialModule.Initialize` shows that dialog when
  `SteamAPI.Init()` returns false (IL: `call RestartAppIfNecessary` → `brfalse` →
  `call Init` → `brtrue` → else show dialog + `Environment.Exit(1)`).
- Terraria's `Steamworks.NET.dll` is embedded inside `Terraria.exe` as a resource
  (`Terraria.Libraries.Steamworks.NET.Linux.Steamworks.NET.dll`), extracted at runtime.
- Modern Steamworks.NET `SteamAPI.Init()` → `InitEx(...)` → native
  `SteamInternal_SteamAPI_Init(pszInternalCheckInterfaceVersions, pOutErrMsg)` (returns bool).
  Our shim table had no entry for `SteamInternal_SteamAPI_Init`, so it fell through to
  `dd_steam_noop_zero` → returned 0 → "Init failed".

Fix (in `dd_mono_host.mm`):
```c
static bool dd_steam_internal_init(const char *versions, char *out_err_msg) {
    (void)versions;
    if (out_err_msg) out_err_msg[0] = '\0';
    return true;
}
// in kSteamShims:
{"SteamInternal_SteamAPI_Init", (void *)dd_steam_internal_init},
```
**This last fix is built but not yet verified on the Apple TV — that is the next step.**

### 3.6 Diagnostics added (keep them)
- `dd_mono_host.mm` now logs to stderr:
  - `[DDMono] dl_load: unrecognized native library '<name>' (returning NULL)`
  - `[DDMono] dl_symbol: missing symbol '<name>'`
  - `[DDMono] Unhandled <Namespace.Type>: <message>` (via
    `mono_install_unhandled_exception_hook`; also folded into launch `status_message`)
  - `[DDMono] CRASH signal N` + `backtrace_symbols_fd` for SIGSEGV/SIGBUS/SIGILL/SIGABRT
    (installed in `ensure_mono_initialized`)
  - `SDL_LOGGING=video=debug,gpu=debug` env var set in `dd_mono_run_assembly`.
- Note: the "Encountered infinite recursion ... Arg_DllNotFoundException" recursion
  was caused by missing `libSystem.Native`; it is gone now.

### 3.8 `SteamInternal_SteamAPI_Init` returned `bool` (`true` = `FailedGeneric`) & `CSteamAPIContext.Init` null-pointer checks
Symptom: Apple TV still showed `Error.Error` / `Error.LaunchFromSteam` even after shimming `SteamInternal_SteamAPI_Init`.

Root cause (verified with `dnfile` + `dncil` on embedded `Steamworks.NET.dll`):
1. `SteamInternal_SteamAPI_Init` returns `ESteamAPIInitResult` (`k_ESteamAPIInitResult_OK = 0`, `FailedGeneric = 1`, `NoSteamClient = 2`, `VersionMismatch = 3`). Returning `true` (`1`) meant `FailedGeneric`.
2. `CSteamAPIContext.Init()` checks every returned pointer from `SteamInternal_CreateInterface`, `SteamInternal_FindOrCreateUserInterface`, `SteamInternal_FindOrCreateGameServerInterface`, and all `SteamAPI_ISteamClient_GetISteam*` against `IntPtr.Zero`.

Fix (`dd_mono_host.mm`):
- Changed `dd_steam_internal_init` to return `int32_t` `0` (`OK`).
- Returned a non-NULL dummy pointer (`&g_steam_dummy_iface`) for `SteamInternal_CreateInterface`, `SteamInternal_FindOrCreateUserInterface`, `SteamInternal_FindOrCreateGameServerInterface`, and any `SteamAPI_ISteamClient_GetISteam*` prefix match.
- Also added `dd_steam_get_app_id` (`105600`) and `dd_steam_is_subscribed_app` (`true`).

### 3.9 Hang in `AchievementsSocialModule.Initialize()` waiting for `UserStatsReceived_t`
Symptom: black screen with only status text, no error dialog, console stopped after `SteamAPI_ISteamUserStats_RequestCurrentStats`.

Root cause (decompiled `Terraria.Social.Steam.AchievementsSocialModule.Initialize` & `OnUserStatsReceived`):
- Registers `Callback<UserStatsReceived_t>.Create(OnUserStatsReceived)` via `SteamAPI_ManualDispatch_*`, calls `SteamUserStats.RequestCurrentStats()`, and loops `while (!_areStatsReceived) { CoreSocialModule.Pulse(); Thread.Sleep(10); }`.
- `OnUserStatsReceived` checks `m_nGameID == 105600` and `m_steamIDUser == SteamUser.GetSteamID()` (both `0` with noop `GetSteamID`).

Fix (`dd_mono_host.mm`):
- Verified `Pack = 4` layout for `UserStatsReceived_t` (`k_iCallback = 1101`) and `CallbackMsg_t` in `Steamworks.NET.dll`.
- `SteamAPI_ISteamUserStats_RequestCurrentStats` sets `g_steam_stats_cb_pending = true` and returns `true`.
- `SteamAPI_ManualDispatch_GetNextCallback` delivers the synthetic `UserStatsReceived_t` (`m_nGameID = 105600`, `m_eResult = 1`, `m_steamIDUser = 0`).
- Added `SteamAPI_ManualDispatch_FreeLastCallback` as a no-op.

### 3.10 `Failed to load asset: "PixelShader"` (wrong `Content/` path)
Symptom: `DirectoryNotFoundException: .../DroidDeckTV.app/...` when loading `PixelShader`.

Root cause (decompiled `FNA.dll` `SDL3_FNAPlatform.GetBaseDirectory()`):
- Only uses `AppDomain.CurrentDomain.BaseDirectory` on `Windows`, `Mac OS X`, `Linux`, `FreeBSD`, `OpenBSD`, and `NetBSD`. On `tvOS` it calls `SDL_GetBasePath()`, which returns the `.app` bundle directory.

Fix (`dd_mono_host.mm`):
- Populated `g_game_base_path = game_dir + "/"` in `dd_mono_run_assembly`.
- Overrode `SDL_GetBasePath` in `dd_mono_dl_symbol` to return `g_game_base_path.c_str()`.
- Result: `PixelShader` loaded, `SDL_GPU Driver: Metal` / `Apple A15 GPU` and `SDL Audio Driver: coreaudio` initialized.

### 3.11 `MissingMethodException: SteelSeriesDeviceGroup..ctor(..., IconColor)` in `ChromaInitializer.Load()`
Symptom: `System.MissingMethodException` in `Terraria.Initializers.ChromaInitializer.Load()` → `Main.LoadContent()`.

Root cause (decompiled `Terraria.LinuxLaunch.Main` lambda `<Main>b__0_0`):
- Terraria embeds 10 helper DLLs (`ReLogic.dll`, `SteelSeriesEngineWrapper.dll`, `Newtonsoft.Json.dll`, `Steamworks.NET.dll`, `Ionic.Zip.CF.dll`, `CsvHelper.dll`, `NVorbis.dll`, `System.ValueTuple.dll`, `MP3Sharp.dll`, `RailSDK.Net.dll`) as manifest resources in `Terraria.exe` and resolves them via `Assembly.Load(byte[])` with **zero caching**.
- `ReLogic.dll` and `Terraria.exe` received distinct copies of `SteelSeriesEngineWrapper.dll`, so `SteelSeries.GameSense.IconColor` type identity mismatched.

Fix (`dd_mono_host.mm`):
- Added a pure C++ PE/CLI `ManifestResource` extractor (`extract_embedded_dll_resources`) that runs before `monovm_initialize`, writes each embedded `.dll` to `<game_dir>/.dd_extracted_dlls/<AssemblyDef.Name>.dll`, and adds that folder to `TRUSTED_PLATFORM_ASSEMBLIES`.
- Verified all 10 embedded DLLs extracted cleanly and `ChromaInitializer.Load()` completed (Razer/Corsair/Logitech skipped cleanly via `DllNotFoundException`).

### 3.12 SIGSEGV in `Terraria.Program.ForceJITOnAssembly`
Symptom: background `ForceLoadThread` crashed with SIGSEGV inside `ves_icall_RuntimeMethodInfo_get_IsGenericMethod_raw`.

Root cause: `Program.StartForceLoad()` checks `Terraria.Main.SkipAssemblyLoad` (owner class is `Terraria.Main`, not `Terraria.Program`). Pre-JITting methods does nothing in Mono's interpreter mode and hits a Mono interpreter bug.

Fix (`dd_mono_host.mm`):
- After `mono_domain_assembly_open`, set `Terraria.Main.SkipAssemblyLoad = true` via `mono_class_from_name` + `mono_class_get_field_from_name` + `mono_class_vtable` + `mono_field_static_set_value`.
- **Important:** do **not** call `mono_runtime_class_init(vt)` before `mono_jit_exec` — it triggers a Mono cooperative-GC state abort (`mono_threads_enter_gc_safe_region_unbalanced_with_info`). `Main..cctor` never writes `SkipAssemblyLoad`.

### 3.13 `TypeLoadException: System.Drawing.Imaging.ImageFormat` in `CaptureManager.DrawTick()`
Symptom: Terraria played main menu music and rendered the sunflower splash, then threw `TypeLoadException` for `System.Drawing.Imaging.ImageFormat` inside `CaptureManager.DrawTick()` → `Main.DoDraw()`.

Root cause: `Vendor/Mono/bcl/System.Drawing.dll` is a 20 KB .NET 9 facade without `ImageFormat`, and `collect_tpa_assemblies()` scanned `bcl_dir` before `game_dir`, shadowing Terraria's full 491 KB `System.Drawing.dll`.

Fix (`dd_mono_host.mm`):
- Updated `collect_tpa_assemblies()` to prefer the game's `System.Drawing.dll` over the BCL facade when present (while keeping core .NET 9 facades like `mscorlib.dll` / `System.dll` / `System.Core.dll` from `bcl_dir`).

### 3.14 Current blockers discovered in Xcode (unfixed)
1. **tvOS Jetsam memory limit (`EXC_RESOURCE: high watermark memory limit exceeded`, 2.05 GB / 2098 MB):**
   - Observed right after `SteamAPI_ISteamRemoteStorage_FileExists` and `SteamAPI_ISteamNetworking_IsP2PPacketAvailable`, while running at ~14 FPS in `mono_interp_exec_method` → `_platform_memmove`.
   - `Config/` currently has no entitlements plist (so `com.apple.developer.kernel.increased-memory-limit` is not enabled).
   - Investigate *why* Terraria uses 2.05 GB (SGen heap vs `LzxDecoder` allocations vs `SDL_GPU` Metal staging/textures) before relying on increased memory limit.
2. **Slow loading in pure-C# `LzxDecoder.Decompress` under Mono interpreter:**
   - LLDB confirmed `imethod` during the sunflower stutter/pause was `Microsoft.Xna.Framework.Content.LzxDecoder:Decompress(Stream,int,Stream,int)`.
   - Checked `/Users/michael/DroidDeckLibrary/steamapps/common/Terraria/Content`: **15,119 of 16,005 `.xnb` files (55.8 MB) are LZX-compressed.**
   - Pre-decompressing `.xnb` files (once on the Mac connector or during cache sync) will bypass `LzxDecoder.Decompress` completely because FNA reads uncompressed `.xnb` natively.
3. **Non-fatal warning / remaining gaps:**
   - `Newtonsoft.Json` throws `TypeLoadException: System.Security.Permissions.ReflectionPermission` in `Terraria.IO.Preferences.Save` (config.json save fails, does not block boot).
   - `Failed to load language file: Terraria.Localization.Content.en-US.Items.json` still prints at startup.
   - Steam calls still hitting `dd_steam_noop_zero`: `GetSteamID`, `IsSteamRunningOnSteamDeck`, `ISteamUGC_*`, `ISteamRemoteStorage_FileExists`, `ISteamNetworking_IsP2PPacketAvailable`.
   - Note: temporary `SIGUSR2` heartbeat/sampler was removed from `dd_mono_host.mm` after confirming `LzxDecoder.Decompress` (rebuild/reinstall needed so Xcode doesn't pause on `SIGUSR2` from the previous binary).

---

## 4. Current code state (all uncommitted)

Key files touched this session:
- `Runtime/DDMonoHost/src/dd_mono_host.mm` — all the dl_load/dl_symbol logic,
  Steam shims, exception hook, crash handler, FNA3D driver env, SDL logging,
  AOT module registration (`mono_aot_module_System_Private_CoreLib_info`),
  TPA collection/dedup, `MONO_AOT_MODE_INTERP`, `dd_mono_selftest`.
- `Scripts/generate_xcodeproj.py` — linker flags (see below), regenerate with
  `python3 Scripts/generate_xcodeproj.py` after editing.
- `Config/Info.plist` — `NSLocalNetworkUsageDescription`, `NSAllowsLocalNetworking`,
  `UIApplicationSupportsIndirectInputEvents`.
- `Sources/App/AppViewModel.swift` — main-thread launch (Task { @MainActor }),
  host connection guard before Mono launch, refreshInstalledStatuses fixes.
- `Sources/UI/GameSessionView.swift` — launchErrorMessage display.
- `Connector/` — companion server (unchanged this session).
- `Vendor/tvos/lib` & `Vendor/tvossim/lib` — binary vendor libs updated
  (`libSDL3.a`, `libFNA3D.a`, `libFAudio.a`, `libmojoshader.a` are SDL3 builds; SDL2 libs remain on disk but are not linked).

### Current `app_ldflags_tvos` in `Scripts/generate_xcodeproj.py` (device variant; sim replaces paths)
```
-lc++ -liconv -lz -lzstd -llzma -Wl,-export_dynamic
-Wl,-force_load,$(SRCROOT)/Vendor/tvos/lib/libSDL3.a
-Wl,-force_load,$(SRCROOT)/Vendor/tvos/lib/libFNA3D.a
-Wl,-force_load,$(SRCROOT)/Vendor/tvos/lib/libFAudio.a
-lmojoshader
$(SRCROOT)/Vendor/Mono/tvos/libmonosgen-2.0.a
$(SRCROOT)/Vendor/Mono/tvos/libSystem.Private.CoreLib.dll.a
-Wl,-force_load,$(SRCROOT)/Vendor/Mono/tvos/libSystem.Native.a
-Wl,-force_load,$(SRCROOT)/Vendor/Mono/tvos/libSystem.IO.Compression.Native.a
-Wl,-force_load,$(SRCROOT)/Vendor/Mono/tvos/libSystem.Globalization.Native.a
-Wl,-force_load,$(SRCROOT)/Vendor/Mono/tvos/libSystem.Security.Cryptography.Native.Apple.a
-Wl,-force_load,$(SRCROOT)/Vendor/Mono/tvos/libbrotlicommon.a
-Wl,-force_load,$(SRCROOT)/Vendor/Mono/tvos/libbrotlidec.a
-Wl,-force_load,$(SRCROOT)/Vendor/Mono/tvos/libbrotlienc.a
-licucore
-lmono-component-marshal-ilgen-static -lmono-component-hot_reload-stub-static
-lmono-component-diagnostics_tracing-stub-static -lmono-component-debugger-stub-static
-framework AudioToolbox -framework AVFoundation -framework CoreAudio -framework CoreBluetooth
-framework CoreGraphics -framework CoreHaptics -framework CoreImage -framework GameController
-framework Metal -framework Network -framework QuartzCore -framework Security -framework UIKit
-framework UserNotifications
```

### Current Steam shim list (`kSteamShims` in dd_mono_host.mm)
```
SteamAPI_Init / SteamAPI_InitSafe                -> dd_steam_api_init (returns true)
SteamInternal_SteamAPI_Init                      -> dd_steam_internal_init (returns int32_t 0 = k_ESteamAPIInitResult_OK)
SteamInternal_CreateInterface                    -> dd_steam_dummy_interface (non-NULL &g_steam_dummy_iface)
SteamInternal_FindOrCreateUserInterface          -> dd_steam_dummy_interface
SteamInternal_FindOrCreateGameServerInterface    -> dd_steam_dummy_interface
SteamAPI_ISteamClient_GetISteam* (prefix match)  -> dd_steam_dummy_interface
SteamAPI_RestartAppIfNecessary                   -> dd_steam_api_restart (returns false)
SteamAPI_RunCallbacks / SteamAPI_Shutdown        -> no-op
SteamAPI_IsSteamRunning                          -> returns true
SteamAPI_GetHSteamUser / GetHSteamPipe           -> returns 1
SteamAPI_ISteamUtils_GetAppID                    -> returns 105600
SteamAPI_ISteamApps_BIsSubscribedApp             -> returns true
SteamAPI_ISteamUserStats_RequestCurrentStats     -> queues UserStatsReceived_t (1101)
SteamAPI_ManualDispatch_GetNextCallback          -> delivers queued UserStatsReceived_t (Pack=4)
SteamAPI_ManualDispatch_FreeLastCallback         -> no-op
other symbols on the kSteamDllTag handle         -> logged once ("[DDMono] steam noop"), returns 0
```
`dd_mono_dl_symbol` also overrides `SDL_GetBasePath` to return `<game_dir>/` and logs one-time resolutions of `SDL_CreateWindow`, `FNA3D_CreateDevice`, `FAudioCreate`, and `SDL_CreateGPUDevice`.

---

## 5. What was verified on device

- ✅ `generic/platform=tvOS` — BUILD SUCCEEDED (note: rebuild needed after removing temporary `SIGUSR2` sampler)
- ✅ Symbol check & embedded DLL extraction: all 10 embedded DLLs extracted into `.dd_extracted_dlls/`
- ✅ Steam init (`SteamInternal_SteamAPI_Init -> OK (0)` + `UserStatsReceived_t` delivered)
- ✅ `SDL_GetBasePath` override → `PixelShader` loaded
- ✅ `SDL_GPU Driver: Metal` (`Apple A15 GPU`), `SDL Audio Driver: coreaudio` (main menu music plays)
- ✅ `ChromaInitializer.Load()` passed (Razer/Corsair/Logitech/SteelSeries skipped/initialized cleanly)
- ✅ `Terraria.Main.SkipAssemblyLoad = true` bypassed `ForceJITOnAssembly` SIGSEGV
- ✅ `System.Drawing.dll` game override passed `CaptureManager.DrawTick()` `ImageFormat` check
- ✅ Spinning sunflower splash renders on Apple TV (~14 FPS in Xcode gauge)
- ❌ Hits **tvOS Jetsam 2098 MB memory limit (`EXC_RESOURCE`)** at 2.05 GB after `SteamAPI_ISteamNetworking_IsP2PPacketAvailable`

---

## 6. Known history of milestone logs (for orientation)

Latest progression on device:
```
[DDMono] TPA: preferring game System.Drawing.dll over BCL facade
[DDMono] set Terraria.Main.SkipAssemblyLoad = true
SDL v3005003.SDL-3.5.3-1c9049e
FNA3D v26.12.0
FAudio v26.12.0
[DDMono] dl_symbol: overriding SDL_GetBasePath -> '.../Library/Caches/DroidDeckTV/SteamLibrary/steamapps/common/Terraria/'
SDL Video Driver: uikit
[DDMono] SteamInternal_SteamAPI_Init -> OK (0)
[DDMono] steam: RequestCurrentStats -> queued UserStatsReceived_t
[DDMono] steam: ManualDispatch delivered UserStatsReceived_t (1101)
SDL_GPU Driver: Metal
Metal Device: Apple A15 GPU
SDL Audio Driver: coreaudio
Razer Chroma / Corsair / Logitech RGB not supported (skipped cleanly)
[DDMono] steam noop: 'SteamAPI_ISteamRemoteStorage_FileExists'
[DDMono] steam noop: 'SteamAPI_ISteamNetworking_IsP2PPacketAvailable'
-> Xcode: EXC_RESOURCE (RESOURCE_TYPE_MEMORY: high watermark memory limit exceeded) (limit=2098 MB) at 2.05 GB, 14 FPS
```

---

## 7. Next steps for the following agent

1. **Rebuild and reinstall `DroidDeckTV.app`** (the temporary `SIGUSR2` sampler was removed from `dd_mono_host.mm` after confirming `LzxDecoder.Decompress`).
2. **Investigate & fix the 2.05 GB memory spike (tvOS 2098 MB Jetsam limit):**
   - Profile memory growth during startup in Xcode Instruments (**Allocations** / **VM Tracker** / **Metal System Trace**) to separate Mono SGen heap vs `LzxDecoder` managed buffers vs `SDL_GPU` Metal textures/staging buffers.
   - Check `FNA3D` `SDL_GPU` driver staging/transfer buffer reuse and SGen GC aggressiveness (`MONO_GC_PARAMS`).
   - Optionally evaluate adding `com.apple.developer.kernel.increased-memory-limit` in a tvOS entitlements plist (only after understanding the 2.05 GB usage).
3. **Pre-decompress LZX `.xnb` files** (15,119 / 16,005 files, 55.8 MB in `Terraria/Content/`):
   - Unblocking/speeding up `LzxDecoder.Decompress` (e.g. decompress once in `Connector/` or cache sync) will dramatically cut load time and temporary allocation churn under Mono's interpreter.
4. **Optional cleanups:**
   - Look into `Newtonsoft.Json` `ReflectionPermission` `TypeLoadException` in `Terraria.IO.Preferences.Save`.
   - Note `Terraria/client-crashlog.txt` can be pulled anytime via `xcrun devicectl device copy from --domain-type appDataContainer --domain-identifier com.droiddeck.appletv`.
   - Keep `[DDMono]` diagnostics in place; they were essential across rounds.

---

## 8. Quick reference

- Connector health: `curl http://192.168.86.10:8765/api/v1/health`
- Connector logs: `/tmp/droiddeck_connector.log`
- Game install on host: `/Users/michael/DroidDeckLibrary/steamapps/common/Terraria`
- Built app: see DerivedData path at top
- Tests: `cd Connector && python3 -m unittest discover -s tests -v`
- Decompiler helpers (installed transiently in `/tmp/pylibs`): `dnfile`, `dncil`
  via `PYTHONPATH=/tmp/pylibs python3` for inspecting Terraria.exe/Steamworks.NET.dll.
