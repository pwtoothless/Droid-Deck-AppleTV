# DroidDeck Apple TV — Agent Handoff

**Repo:** `/Users/michael/Code/Droid-Deck-AppleTV`
**Date:** 2026-12-24
**Status:** Terraria 1.4.6.2 gets all the way into Mono → SDL3 → FNA3D → FAudio → SDL window creation.
Last fix (Steam init shim) is built but **NOT yet tested on the Apple TV**.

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

### 3.7 Benign warnings observed (ignore)
- `Error reading file .../com.apple.CoreMotion.plist (Operation not permitted)` — SDL motion
  probe, harmless on tvOS.
- `Failed to load language file: Terraria.Localization.Content.en-US.Items.json` — printed
  by Terraria at startup; did not stop progress. (Possibly missing in Linux depot; watch if
  in-game text is blank.)
- `You need UIApplicationSupportsIndirectInputEvents in your Info.plist for mouse support`
  — fixed by the Info.plist key above.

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
SteamAPI_Init / SteamAPI_InitSafe           -> dd_steam_api_init (returns true)
SteamInternal_SteamAPI_Init                 -> dd_steam_internal_init (returns true)  [NEW]
SteamAPI_RestartAppIfNecessary              -> dd_steam_api_restart (returns false)
SteamAPI_RunCallbacks / SteamAPI_Shutdown   -> no-op
SteamAPI_IsSteamRunning                     -> returns true
SteamAPI_GetHSteamUser / GetHSteamPipe      -> returns 1
other symbols on the kSteamDllTag handle    -> dd_steam_noop_zero (returns 0)
```
If later Steam code path breaks on a missing `SteamInternal_*`/`SteamAPI_ISteam*` function,
the console `dl_symbol` log will not show it (generic noop catches), so look for wrong
behaviour rather than exceptions. `SteamInternal_ContextInit` is a likely next one to need a shim.

---

## 5. What was verified for the last build

- ✅ `generic/platform=tvOS` — BUILD SUCCEEDED
- ✅ `generic/platform=tvOS Simulator` — BUILD SUCCEEDED
- ✅ Symbol check in `DroidDeckTV.debug.dylib`: `SDL_Init`, `SDL_GetVersion`,
  `SDL_GetWindowSizeInPixels`, `FNA3D_CreateDevice`, `FAudioCreate`,
  `SystemNative_*` (241), etc.
- ❌ **Not yet run on device after the `SteamInternal_SteamAPI_Init` shim was added.**

---

## 6. Known history of milestone logs (for orientation)

Successful progression on device before the last fix:
```
LIBGL: Initialising gl4es ... (GL4ES over MetalANGLE)
[DDMono] dl_load: unrecognized native library 'data-0x...dylib' (returning NULL)   (normal)
SDL v3005003.SDL-3.5.3-1c9049e
FNA3D v26.12.0
FAudio v26.12.0
Error Logging Enabled.
Failed to load language file: Terraria.Localization.Content.en-US.Items.json
Controller 0: Pro Controller ...
Controller 1: Remote ...
SDL Video Driver: uikit
```
Then (before last fix) the Terraria dialog `Error.Error` / `Error.LaunchFromSteam`.

---

## 7. Next steps for the following agent

1. **Reinstall the built app and launch Terraria with console attached.**
   - Expect the Steam init dialog to disappear.
   - Possible next Steam-related failure: a `SteamInternal_*` / `SteamAPI_ISteam*` function
     returning 0 from the generic noop that needs a real shim. Watch for wrong behaviour or
     exceptions.
2. If `SDL_GPU` Metal fails at runtime, check the `SDL_LOGGING` output (`video=debug,gpu=debug`).
   Fallback idea: patch SDL3 uikit to create GL contexts via the MetalANGLE EGL backend
   (`Frameworks/DDOpenGLBackend` already sets up EGL/GLES with gl4es).
3. Remaining likely gaps:
   - `dav1dfile` (in `FNA.dll.config`) — needed only for intro/video playback; will show
     `DllNotFoundException: dav1dfile` if reached.
   - Any further missing P/Invoke or `[DDMono]` error — will be explicit in the log.
   - The Linux depot's Content case sensitivity could be behind the missing
     `en-US.Items.json` message (shows `/Content/...` exists).
4. Rebuild tips:
   - After any change to `Scripts/generate_xcodeproj.py`: re-run it, then xcodebuild.
   - If a new Vendor lib is added, add it to `app_ldflags_tvos` with `-Wl,-force_load`
     (and re-run the generator; sim variant gets path substitution automatically).
5. Keep `[DDMono]` diagnostics in place; they were essential across rounds.

---

## 8. Quick reference

- Connector health: `curl http://192.168.86.10:8765/api/v1/health`
- Connector logs: `/tmp/droiddeck_connector.log`
- Game install on host: `/Users/michael/DroidDeckLibrary/steamapps/common/Terraria`
- Built app: see DerivedData path at top
- Tests: `cd Connector && python3 -m unittest discover -s tests -v`
- Decompiler helpers (installed transiently in `/tmp/pylibs`): `dnfile`, `dncil`
  via `PYTHONPATH=/tmp/pylibs python3` for inspecting Terraria.exe/Steamworks.NET.dll.
