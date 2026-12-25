# DroidDeck Apple TV — Agent Handoff

**Repo:** `/Users/michael/Code/Droid-Deck-AppleTV`
**Date:** 2026-12-24
**Status:** Terraria 1.4.6.2 **boots cleanly through Mono → SDL3 → FNA3D (Metal / Apple A15 GPU) → FAudio (CoreAudio), loads full English UI, saves preferences, creates characters (`Test.plr`), generates & saves worlds (`The_Cursed_Crick_of_Compost.wld`, 2.9 MB), and runs in-game on Apple TV 4K** at ~1.25–1.43 GB footprint (~670–840 MB free under the hard 2,098 MB tvOS Jetsam cap). Bluetooth controller hotswap is implemented and installed.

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

### 3.14 Resolved this session — memory limit, Newtonsoft.Json, WindowsBase, tvOS keyboard, & Bluetooth controller hotswap

#### A. Hard tvOS Jetsam limit (2,098 MB) + `B4G4R4A4_UNORM` texture packing + disk swapfile
- **Entitlement check:** Added `Config/DroidDeckTV.entitlements` with `com.apple.developer.kernel.increased-memory-limit = true` and wired `CODE_SIGN_ENTITLEMENTS` in `Scripts/generate_xcodeproj.py`. Verified signed into the app, **but** `os_proc_available_memory() + phys_footprint` confirmed tvOS still enforces a hard **`2098.0 MB`** foreground cap (`increased-memory-limit` is iOS/iPadOS only).
- **Root cause found with `[DDMem]` telemetry & XNB scan:**
  - Mono's SGen heap stayed healthy (325–573 MB, dropping back to 371 MB on GC).
  - Native memory grew monotonically at ~60 MB/2s from 111 MB → 1,569.7 MB because Terraria's 16,005 `.xnb` files decompress to **2,490.4 MB** (`Images/`: 2,099.1 MB across 15,134 files; `Fonts/`: 214.3 MB across 5 files, `Death_Text.xnb` alone is 118.6 MB; `Sounds/`: 176.9 MB).
- **General fix (applies to every FNA/XNA/SDL_GPU indie game) in `.build-upstream/src/FNA3D/src/FNA3D_Driver_SDL.c`:**
  - **16-bit texture packing (`DD_TEX_PACK_16BIT=1`):** Non-render-target `RGBA8` `Texture2D` assets ≥ 4×4 are created as `SDL_GPU_TEXTUREFORMAT_B4G4R4A4_UNORM` (2 B/px, 2× lower GPU RAM; `SDL_gpu_metal.m` uses Metal hardware swizzle on tvOS 13+). `GetTextureData2D` expands back to `RGBA8` on readback. Cut native memory by **~562 MB** immediately.
  - **User-space LRU disk swapfile (`DD_TEX_SWAP_DIR=<Caches>/DroidDeckSwap`, `DD_TEX_SWAP_KEEP_FREE_MB=550`):** Full single-mip non-render-target 2D uploads are written via `pwrite()` to `textures.swap` (wiped fresh on launch). When `os_proc_available_memory()` drops below 550 MB, unbound cold textures are released from Metal (`SDL_ReleaseGPUTexture` + `SDLGPU_INTERNAL_FlushUploadCommands`, zero readback stall) and faulted back via `pread()` on next bind. Sub-rect updates invalidate the swap slot.
  - Result: evicted **~2,164–2,190 textures (~192 MB)** automatically at ~1.50 GB footprint, dropping footprint to **1,243–1,389 MB** (and **1,425–1,428 MB in-game**, ~670 MB free).
- Rebuilt `.build-upstream/build/fna3d-tvos-sdl3/libFNA3D.a` → `Vendor/tvos/lib/libFNA3D.a`.
- **Monitor thread fix:** Removed `mono_gc_get_*` calls from `start_memory_monitor()` in `dd_mono_host.mm` after an unattached `std::thread` crashed inside `sgen_gc_lock` / `copy_stack_data`. Monitor now calls only pure Mach/OS APIs (`task_vm_info`, `os_proc_available_memory()`).

#### B. `Newtonsoft.Json` `ReflectionPermission` `TypeLoadException` & missing localization
- Symptom: Raw fallback UI keys (`UI.New`, `Error.Error`, `Failed to load language file: Terraria.Localization.Content.en-US.Items.json`), `Error.UnableToWritePreferences`, and `Terraria: Error` popup when clicking **New Character**.
- Root cause: Terraria bundles .NET Framework `Newtonsoft.Json 10.0.0.0`. `JsonTypeReflector.get_DynamicCodeGeneration()` is the **only** method in the entire DLL referencing `System.Security.Permissions.ReflectionPermission` (removed in .NET 9). Pre-seeding `_dynamicCodeGeneration = false` alone failed because Mono resolves all `TypeRef`s when loading the method.
- Fix (`dd_mono_host.mm` `extract_embedded_dll_resources`): Matched the exact 16-byte method signatures at `0x20a30` (`get_DynamicCodeGeneration`) and `0x20ab8` (`get_FullyTrusted`) and patched both to 3-byte tiny IL getters: `0A 16 2A` (`ldc.i4.0; ret`) and `0A 17 2A` (`ldc.i4.1; ret`).
- Result: Zero `ReflectionPermission` / `TypeLoadException` errors, full English UI loaded, `config.json`, `input profiles.json`, `favorites.json`, `Test.plr`, and worlds save cleanly.

#### C. Post-world-gen crash: `System.IO.FileFormatException` in `WindowsBase`
- Symptom: After generating & saving `The_Cursed_Crick_of_Compost.wld` (2.9 MB), entering World Select threw `TypeLoadException` for `System.IO.FileFormatException` in `Terraria.Main.LoadWorlds()`.
- Root cause: Same shadowing pattern as `System.Drawing.dll` — `Vendor/Mono/bcl/WindowsBase.dll` is a 16 KB .NET 9 facade (`TypeDefs: ['.<Module>']`), shadowing Terraria's full 164 KB `WindowsBase.dll`.
- Fix (`dd_mono_host.mm` `collect_tpa_assemblies`): Added `"WindowsBase.dll"` to `is_desktop_override`.

#### D. tvOS on-screen keyboard (`UISystemInputViewController`)
- Findings in `.build-upstream/src/SDL3/src/video/uikit/`:
  - Added `controllerUserInteractionEnabled` handoff across all scene windows/VCs + `presentViewController:`/`dismissViewControllerAnimated:` hooks + `keyCommands` suppression + `SDL_uikitview.m` `pressesBegan`/`Ended`/`Cancelled` guard + `SDL_mfijoystick.m` `IOS_JoystickUpdate()` suppression when `SDL_UIKit_IsSystemOverlayActive()`.
  - Confirmed via `[DDSDL]` logs that `UIKit_PumpEvents` ticked 3,000+ times (even with 16 ms `CFRunLoopRunInMode` + `[CATransaction flush]`) while `presentViewController:`'s completion block never fired — proving tvOS's `UISystemInputViewController` requires UIKit's top-level `UIApplicationMain` run loop (currently occupied by `mono_jit_exec` on `@MainActor`).
- Pragmatic workaround for testing (`SDL_uikitviewcontroller.m` `startTextInput`): Suppressed the tvOS system keyboard unless `DD_ENABLE_TVOS_KEYBOARD=1`.

#### E. Bluetooth controller hotswap (post-launch connect/reconnect)
- Fix in `.build-upstream/src/SDL3/src/joystick/apple/SDL_mfijoystick.m`:
  - `GCControllerDidConnectNotification` promotes newly-connected `extendedGamepad` controllers to index 0 ahead of `microGamepad` (Siri Remote) and logs `[DDSDL] controller connected` / `disconnected`.
  - `IOS_JoystickQueryDevices()` syncs live `[GCController controllers]` and sorts `extendedGamepad` ahead of `microGamepad`.
  - `IOS_JoystickUpdate()` mirrors an active `extendedGamepad` (left stick / D-pad / A, B, X, Menu) onto the Siri Remote's slot if the game opened slot 0 with the Remote before the Bluetooth controller connected.
- Fix in `Sources/App/AppViewModel.swift`: Added `.GCControllerDidDisconnect` observer and preferred `extendedGamepad` over `microGamepad` in `bindControllers()`.
- Rebuilt `.build-upstream/build/sdl3-tvos/libSDL3.a` → `Vendor/tvos/lib/libSDL3.a`.

#### F. Remaining known gaps
- **Slow initial load in pure-C# `LzxDecoder.Decompress` under Mono interpreter** (15,119 / 16,005 `.xnb` files, 55.8 MB compressed).
- **Custom in-app keyboard / background game thread:** Needed to replace the suppressed tvOS OS keyboard (`DD_ENABLE_TVOS_KEYBOARD=1` only works once `mono_jit_exec` runs off `@MainActor`).
- **Steam calls still hitting `dd_steam_noop_zero`:** `GetSteamID`, `IsSteamRunningOnSteamDeck`, `ISteamUGC_*`, `ISteamRemoteStorage_*` (`FileExists`, `GetFileCount`, `FileWriteStream*`), `ISteamNetworking_IsP2PPacketAvailable`, `ISteamInput_RunFrame`, `ISteamInput_GetControllerForGamepadIndex`, `ISteamUserStats_StoreStats`.
- **Minor:** `SDL_uikitviewcontroller.m` / `SDL_uikitevents.m` still carry temporary `[DDSDL] UIKit_PumpEvents overlay tick` logging when `DD_ENABLE_TVOS_KEYBOARD=1`.
- **Sim libs:** `Vendor/tvossim/lib/libSDL3.a` and `Vendor/tvossim/lib/libFNA3D.a` were not rebuilt with this session's edits (only device `Vendor/tvos/lib/`).

---

## 4. Current code state (all uncommitted)

Key files touched this session:
- `Runtime/DDMonoHost/src/dd_mono_host.mm` — all the dl_load/dl_symbol logic,
  Steam shims, exception hook, crash handler, FNA3D driver env + `DD_TEX_PACK_16BIT` / `DD_TEX_SWAP_DIR`,
  `[DDMem]` monitor thread (pure Mach/OS APIs), `Newtonsoft.Json` 3-byte IL patcher,
  `System.Drawing.dll` & `WindowsBase.dll` desktop overrides, `SkipAssemblyLoad = true`,
  `SDL_GetBasePath` override, `MONO_AOT_MODE_INTERP`, `dd_mono_selftest`.
- `Config/DroidDeckTV.entitlements` — added `com.apple.developer.kernel.increased-memory-limit = true`
  (wired into `Scripts/generate_xcodeproj.py`; confirmed tvOS still enforces 2,098 MB cap).
- `.build-upstream/src/FNA3D/src/FNA3D_Driver_SDL.c` — `B4G4R4A4_UNORM` texture packing +
  LRU disk swapfile (`textures.swap`); rebuilt into `Vendor/tvos/lib/libFNA3D.a`.
- `.build-upstream/src/SDL3/src/video/uikit/SDL_uikitviewcontroller.m`,
  `SDL_uikitview.m`, `SDL_uikitevents.m`, and `src/joystick/apple/SDL_mfijoystick.m` —
  tvOS overlay input handoff, `DD_ENABLE_TVOS_KEYBOARD` gate, and Bluetooth controller hotswap;
  rebuilt into `Vendor/tvos/lib/libSDL3.a`.
- `Scripts/generate_xcodeproj.py` — linker flags + `CODE_SIGN_ENTITLEMENTS`, regenerate with
  `python3 Scripts/generate_xcodeproj.py` after editing.
- `Config/Info.plist` — `NSLocalNetworkUsageDescription`, `NSAllowsLocalNetworking`,
  `UIApplicationSupportsIndirectInputEvents`.
- `Sources/App/AppViewModel.swift` — main-thread launch (`Task { @MainActor }`),
  host connection guard before Mono launch, `refreshInstalledStatuses` fixes,
  `.GCControllerDidDisconnect` observer, and `extendedGamepad` preference in `bindControllers()`.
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

- ✅ `generic/platform=tvOS` — BUILD SUCCEEDED & installed on `00008110-001A11560EA8201E`
- ✅ Symbol check & embedded DLL extraction: all 10 embedded DLLs extracted into `.dd_extracted_dlls/`
- ✅ Steam init (`SteamInternal_SteamAPI_Init -> OK (0)` + `UserStatsReceived_t` delivered)
- ✅ `SDL_GetBasePath` override → `PixelShader` loaded
- ✅ `SDL_GPU Driver: Metal` (`Apple A15 GPU`), `SDL Audio Driver: coreaudio` (main menu music plays)
- ✅ `ChromaInitializer.Load()` passed (Razer/Corsair/Logitech/SteelSeries skipped/initialized cleanly)
- ✅ `Terraria.Main.SkipAssemblyLoad = true` bypassed `ForceJITOnAssembly` SIGSEGV
- ✅ `System.Drawing.dll` & `WindowsBase.dll` game overrides passed `CaptureManager.DrawTick()` & `Main.LoadWorlds()`
- ✅ `Newtonsoft.Json` IL patch fixed localization (full English UI), `config.json` / `input profiles.json` saving, and character creation
- ✅ `B4G4R4A4_UNORM` packing + `Library/Caches/DroidDeckSwap/textures.swap` LRU swapfile kept Terraria **well under 2,098 MB** (~1.25–1.43 GB, ~670–840 MB free)
- ✅ Character created (`Test.plr`), world generated & saved (`The_Cursed_Crick_of_Compost.wld`, 2.9 MB), **in-game gameplay verified on Apple TV 4K**
- 🟡 Bluetooth controller hotswap implemented & installed (ready to verify mid-game connect/reconnect)
- ⏸ tvOS OS keyboard temporarily suppressed (`DD_ENABLE_TVOS_KEYBOARD != 1`) pending custom in-app keyboard or worker-thread `mono_jit_exec`

---

## 6. Known history of milestone logs (for orientation)

Latest progression on device:
```
[DDMono] IL-patched Newtonsoft.Json (DynamicCodeGeneration=false, FullyTrusted=true)
[DDMono] TPA: preferring game WindowsBase.dll over BCL facade
[DDMono] TPA: preferring game System.Drawing.dll over BCL facade
[DDMono] set Terraria.Main.SkipAssemblyLoad = true
SDL v3005003.SDL-3.5.3-1c9049e / FNA3D v26.12.0 / FAudio v26.12.0
[DDMono] dl_symbol: overriding SDL_GetBasePath -> '.../Terraria/'
SDL Video Driver: uikit | SDL_GPU Driver: Metal (Apple A15 GPU) | SDL Audio Driver: coreaudio
[DDFNA] 16-bit texture packing enabled (RGBA8 -> B4G4R4A4_UNORM)
[DDFNA] texture swapfile active at '.../Library/Caches/DroidDeckSwap/textures.swap' (keep_free=550 MB)
[DDFNA] swap evicted 2164-2190 textures (192.0-192.7 MB); avail=784-818 MB
[DDSDL] startTextInput suppressed on tvOS (DD_ENABLE_TVOS_KEYBOARD != 1)
Creating world - Seed: 1366802485, Width: 4200, Height: 1200, Evil: -1, Difficulty: 0
[DDMem] footprint=1425.0 MB avail=673.0 MB (cap=2098.0 MB) res=1115.4 MB   (in-game!)
```

---

## 7. Next steps for the following agent

1. **Pre-decompress LZX `.xnb` files** (15,119 / 16,005 files, 55.8 MB in `Terraria/Content/`):
   - Bypassing `LzxDecoder.Decompress` (once in `Connector/` or during cache sync) will dramatically cut load time and temporary allocation churn under Mono's interpreter.
2. **Verify Bluetooth controller hotswap mid-game** (and optionally expand `IOS_JoystickUpdate` mirroring if more buttons are needed on Remote-first launches).
3. **Custom in-app keyboard or worker-thread `mono_jit_exec`:**
   - Either build a lightweight in-app keyboard overlay (user-suggested) or move `mono_jit_exec` off `@MainActor` so UIKit owns the top-level run loop and `UISystemInputViewController` works natively (`DD_ENABLE_TVOS_KEYBOARD=1`).
4. **Optional cleanups / parity:**
   - Rebuild `Vendor/tvossim/lib/{libSDL3.a,libFNA3D.a}` if simulator testing is needed.
   - Generalize the `is_desktop_override` list in `dd_mono_host.mm` / `Newtonsoft.Json` IL patch for other indie XNA/FNA games.
   - Remove the temporary `[DDSDL] UIKit_PumpEvents overlay tick` printf when cleaning up SDL3 patches.
   - Note `Terraria/client-crashlog.txt` can be pulled anytime via `xcrun devicectl device copy from --domain-type appDataContainer --domain-identifier com.droiddeck.appletv`.
   - Keep `[DDMono]`, `[DDFNA]`, `[DDMem]`, and `[DDSDL]` diagnostics in place.

---

## 8. Quick reference

- Connector health: `curl http://192.168.86.10:8765/api/v1/health`
- Connector logs: `/tmp/droiddeck_connector.log`
- Game install on host: `/Users/michael/DroidDeckLibrary/steamapps/common/Terraria`
- Built app: see DerivedData path at top
- Tests: `cd Connector && python3 -m unittest discover -s tests -v`
- Decompiler helpers (installed transiently in `/tmp/pylibs`): `dnfile`, `dncil`
  via `PYTHONPATH=/tmp/pylibs python3` for inspecting Terraria.exe/Steamworks.NET.dll.

---

## 9. Recent Additions — Full Steam Library Sync, Search/Filters, Uninstall & macOS Depot Guard

Implemented and verified (host unit tests + unsigned `generic/platform=tvOS` build succeeded; **note:** old Connector PID `3493` was stopped — restart the Connector daemon so it serves `DELETE /api/v1/games/<appID>`):

- **Full Steam Library Discovery (`Sources/SteamClient/SteamCMClient.swift`, `Sources/SteamClient/SteamModels.swift`):**
  - `fetchOwnedGames(knownAppIDs:)` now calls `Player.GetOwnedGames#1` (with corrected protobuf fields: `4` = `playtime_forever`, `11` = `rtime_last_played`) and falls back to `ClientLicenseList` → `ClientPICSAccessTokenRequest` (package & app tokens) → `ClientPICSProductInfoRequest` whenever `< 5` games are returned.
  - Fixed `CMsgClientPICSProductInfoResponse` `packages` field number (`3`, not `2` which is `unknown_appids`).
  - Added multi-packet accumulation until `response_pending` (field `6`) is `false`.
  - Handled 4-byte `uint32` prefix header before Binary KeyValues (VDF) in `PackageInfo.buffer`.
  - Added `headerEResult` (field `15`) check on `EMsg.serviceMethodResponse` and `SteamCMError.requestRejected(context:eResult:)` (plus `[DDSteam]` console logs).
  - Verified on device: **266 packages → 734 appIDs → 210 Steam games synced**.
- **Search, Generic Filters, Sorting & Download UI (`Sources/UI/LibraryHomeView.swift`, `Sources/App/AppViewModel.swift`, `Sources/UI/GameDetailView.swift`):**
  - Live search by title, AppID, or install directory with clear button.
  - Horizontal scrollable filter chips: `All Games`, `Installed`, `Not Installed`, `On Host`, `TV Cache`, `.NET / FNA`, `OpenGL → Metal`, `Vulkan → Metal`, `Native Metal`.
  - Sort menu: `Installed First`, `Name A–Z`, `Recently Played`, `Most Played`, `RAM Estimate`.
  - Visible match count, active download progress banner, mini card progress bars, playtime display, empty-state reset view, `lastError` / `libraryStatusMessage` banner, and accented **Refresh** / **Sort** buttons.
- **Uninstall Function:**
  - `Connector/droiddeck_connector/server.py`: `DELETE /api/v1/games/<appID>` (deletes only `connector_library` installs inside `library_dir/steamapps/common` + `appmanifest_<appID>.acf`; preserves `DroidDeckSaves/<appID>`; returns `403` for `steam_desktop` games).
  - `ConnectorClient.uninstallGameOnHost`, `SteamCDNDownloader.uninstallLocalGame`, `AppViewModel.uninstallGame`, and destructive **Uninstall / Clear Cache** button with confirmation alert in `GameDetailView`.
- **Depot Selection & macOS-Only Blocking (`SteamCMClient.swift`):**
  - `fetchDepotPlan` skips `dlcappid` depots, non-global `realm` depots (e.g., `steamchina`), and **macOS-only** depots (`isMacOnlyOSList(_:)` — throws `SteamCMError.macOSOnlyUnsupported(name:)` if no Linux/Windows/shared depot exists).
  - Fixed OS fallback: when no depot explicitly matches `preferOS` (`linux`), selects `windows` + OS-agnostic depots instead of dropping Windows depots.
  - `preferredExecutable` skips macOS-only launch entries and `.app`/`.dmg` paths.

---

## 10. Roadmap & Implementation Plan — 2D DX8/DX9 (`PE32` x86-32) Support

### Goal & Realistic Feasibility on Apple TV 4K (3rd gen / A15)

The **A15 GPU + Metal** can easily render DX9. The real bottlenecks are **tvOS's no-JIT restriction (`W^X`)**, **32-bit x86 (`PE32`)** binaries (current `DDFEXInterpreter` targets x86-64 `PE32+`), and the **hard 2,098 MB tvOS Jetsam RAM cap**.

| Target Game | Engine / API | Arch | Est. RAM | Feasibility on No-JIT tvOS |
| :--- | :--- | :--- | :--- | :--- |
| **Peggle Deluxe** | PopCap Framework (DX8/DX9, 2D) | x86-32 | ~100 MB | **Realistic** — minimal 2D draw loop, low CPU load |
| **Plants vs. Zombies GOTY** | PopCap Framework (DX8/DX9, 2D) | x86-32 | ~150–250 MB | **Realistic** — lightweight 2D sprites & audio |
| **FNAF: Pizzeria Simulator** | Clickteam Fusion 2.5 (DX9, 2D) | x86-32 | ~250–500 MB | **Realistic** — simple 2D scene/video/audio, modest CPU |
| **Fallout 3** | Gamebryo + Havok (DX9, 3D) | x86-32 | Tight vs. 2,098 MB | **Deferred / unlikely playable** — heavy Havok physics, AI, & streaming under no-JIT x86-32 interpretation will likely be single-digit FPS |

### Phased Implementation Plan

#### Phase 1 — `PE32` Loader & x86-32 Support in `DDFEXInterpreter`
- **Inspect target binaries first:** Dump the import tables (`PEInspector.swift` / `pefile` / `llvm-objdump`) of *Peggle Deluxe*, *PvZ GOTY*, and *FNAF: Pizzeria Simulator* to get the exact DLL/API allowlist and confirm whether each uses `d3d8.dll`, `d3d9.dll`, or `ddraw.dll`.
- **PE32 loading (`Runtime/DDWineDarwin/src/pe_loader.cpp`):**
  - Support `IMAGE_FILE_MACHINE_I386` (`0x014C`) and `PE32` optional header (`0x010B`).
  - Handle 32-bit base relocations (`IMAGE_REL_BASED_HIGHLOW`), 32-bit IAT/INT thunks, and TLS callbacks (`IMAGE_TLS_DIRECTORY32`).
  - Map 32-bit `FS:[0]` TEB/SEH chain (required by MSVC CRT startup and exception handling in PopCap/Clickteam binaries).
- **x86-32 CPU execution (`Runtime/DDFEXInterpreter/`):**
  - Add 32-bit compatibility mode decoding (32-bit default operand/address size, `PUSH`/`POP` 32-bit, `CALL`/`RET` rel32, `LEA`, string ops `REP MOVSB/STOSD`).
  - Implement essential `x87` FPU stack operations and `SSE`/`SSE2` scalar instructions used by MSVC 32-bit math/physics/sprite transforms.
  - Support 32-bit calling conventions (`__stdcall`, `__cdecl`, `__thiscall`, `__fastcall`) in thunk dispatch.

#### Phase 2 — Minimal Win32 / Audio / Input Thunk Layer (`DDWineDarwin`)
Implement only the APIs actually imported by the target 2D games (avoid full Wine bloat):
- **`kernel32.dll`:** File I/O (`CreateFileA/W`, `ReadFile`, `WriteFile`, `SetFilePointer`, `GetFileSize`), heap/virtual memory (`VirtualAlloc`, `HeapAlloc`, `HeapCreate`), threads/sync (`CreateThread`, `InitializeCriticalSection`, `Enter/LeaveCriticalSection`, `WaitForSingleObject`), timing (`QueryPerformanceCounter`, `timeGetTime`, `GetTickCount`, `Sleep`), module/TLS/CRT helpers (`GetProcAddress`, `LoadLibraryA/W`, `TlsAlloc/Get/Set`).
- **`user32.dll` & `gdi32.dll`:** Window creation/message pump (`RegisterClassA/W`, `CreateWindowExA/W`, `PeekMessageA/W`, `GetMessageA/W`, `TranslateMessage`, `DispatchMessageA/W`, `DefWindowProcA/W`), cursor/rect/monitor queries, minimal GDI stubs (`GetDC`, `ReleaseDC`, `CreateCompatibleDC`, `BitBlt` if needed by splash/cursor).
- **`winmm.dll` / `dsound.dll`:** Route PCM buffers and sound playback to **FAudio / CoreAudio** (reusing existing `libFAudio.a` already linked in the app).
- **`ole32.dll` / `advapi32.dll` / `shell32.dll`:** Minimal COM init (`CoInitialize`, `CoCreateInstance` stubs), registry stubs (in-memory or JSON-backed inside app container/Connector saves), and save path redirection (`SHGetFolderPathA/W` → game `Saves/` folder synced with Connector).
- **`steam_api.dll`:** Reuse/port the existing `kSteamShims` table from `dd_mono_host.mm` for 32-bit `cdecl` imports (AppID, stats callbacks, ownership = true).
- **tvOS Input Mapping:** Map Bluetooth `GCController` / Siri Remote left stick + A/B buttons to synthetic Win32 cursor movement + `WM_LBUTTONDOWN`/`WM_LBUTTONUP` (essential for mouse-driven games like *Peggle* and *PvZ*).

#### Phase 3 — Direct D3D8/D3D9 → Metal Graphics Backend
Prefer a **thin direct backend** over `WineD3D → OpenGL → GL4ES/ANGLE → Metal` to minimize per-draw CPU overhead under no-JIT interpretation:
- **Option A (recommended for 2D targets):** Implement a minimal `d3d9.dll` (and thin `d3d8.dll` → `d3d9.dll` shim) backed directly by **SDL_GPU (Metal)** or **Metal** (`DDVulkanBackend`-style exclusive framework loaded via `dlopen`).
  - Cover the 2D core surface: `Direct3DCreate9`, `CreateDevice`, `CreateTexture`, `LockRect`/`UnlockRect`, `CreateVertexBuffer`/`IndexBuffer`, `SetTexture`, `SetTextureStageState`, `SetRenderState` (alpha blend, scissor, cull), `SetTransform`/`SetFVF`, `DrawPrimitiveUP`/`DrawIndexedPrimitiveUP`, `Clear`, `BeginScene`/`EndScene`, `Present`.
  - Reuse a simple fixed-function Metal shader pair (position + diffuse color + optional texture) for PopCap/Clickteam 2D quads.
- **Option B (if 3D/SM2+ shaders are later needed):** Evaluate **D9VK (DXVK D3D9) → MoltenVK → Metal** as an optional backend, keeping exclusive `dlopen` loading to stay within tvOS RAM limits.
- **Memory safety:** Keep texture swap/16-bit packing option available for larger titles if RAM climbs past ~1.2 GB.

#### Phase 4 — Incremental Bring-Up & Verification Order
1. **Host tests first:** Add synthetic `PE32` x86-32 unit tests (`Tests/HostRunner/runtime_host_test.cpp`) verifying `stdcall`/`cdecl`, `FS:[0]` SEH, `x87`/SSE2 ops, and a stubbed `Direct3DCreate9` → `Present` loop.
2. **Peggle Deluxe:** First real target — simplest PopCap loop, validates PE32 + x86-32 + 2D D3D8/D3D9→Metal + cursor mapping + audio.
3. **Plants vs. Zombies GOTY:** Validates richer PopCap sprites/audio, Steamworks wrapper (`steam_api.dll`), and Connector save sync.
4. **FNAF: Pizzeria Simulator:** Validates Clickteam Fusion 2.5 runtime, DX9 rendering, fullscreen video/audio playback, and memory stability over extended sessions.
5. **Fallout 3 (stretch / deferred):** Only evaluate after Phases 1–4 succeed and profiling shows interpreter throughput is viable; expect heavy Havok/Gamebryo CPU bottlenecks under no-JIT tvOS and likely tight 2,098 MB Jetsam margins.
