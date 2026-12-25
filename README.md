# DroidDeck Apple TV

A native **tvOS** SwiftUI Steam client and single-process compatibility runtime designed for **Apple TV 4K (3rd generation)**, inspired by [Droid-Deck/DroidDeck](https://github.com/Droid-Deck/DroidDeck).

> **Status:** Active development. The SwiftUI tvOS client, Steam QR auth, CM WebSocket client, VDF/manifest/PE32+ parsers, no-JIT x86-64 interpreter, single-process Wine-on-Darwin core, and exclusive dynamic OpenGL/Vulkan backend loader are implemented and tested on host/tvOS builds. Upstream `.build-upstream/` and `Vendor/` binaries are excluded from git.

---

## Architecture

Because tvOS forbids unsigned JIT code execution (`MAP_JIT` / `PROT_EXEC`) and child-process spawning (`fork`/`exec`), DroidDeck Apple TV collapses the runtime into a single app sandbox process and keeps Apple TV's 3–4 GB unified memory footprint low by loading **only one** graphics translator framework at a time via `dlopen`/`dlclose`:

- **Pure Swift Steam Client (`Sources/SteamClient/`)**
  - `SteamAuthService`: `IAuthenticationService` QR code login + Keychain JWT storage.
  - `SteamCMClient`: WebSocket CM client (`CMsgClientLogon`, PICS AppInfo/depots, `ContentServerDirectory` service calls, `CMsgMulti`).
  - `SteamContentManifest` & `SteamCDNDownloader`: Manifest parsing, filename decryption, and AES-256-ECB/CBC chunk decryption.
  - `VDFParser` & `PEInspector`: Text/binary KeyValues parsing plus PE32+ import & `.NET` CLR detection (`opengl32.dll`, `vulkan-1.dll`, `mscoree.dll`).
- **SwiftUI tvOS Gaming Mode UI (`Sources/App/`, `Sources/UI/`)**
  - Focus-Engine game library grid (`LibraryHomeView`), QR sign-in screen (`QRSignInView`), per-game graphics backend selector (`GameDetailView`), `CAMetalLayer` session view + `GCController` mapping (`GameSessionView`), and `RuntimeLabView`.
- **Single-Process No-JIT Runtime (`Runtime/`)**
  - `DDFEXInterpreter`: C++20 x86-64 decoder, heap-cached IR blocks (no `PROT_EXEC`), 4 KB software guest MMU, and `FS:`/`GS:` TEB/PEB virtualization.
  - `DDWineDarwin`: In-process PE32+ loader, collapsed `wineserver` handle/sync/drive manager, Win32 & Steamworks shims (`kernel32`, `xinput1_4`, `steam_api64`), and `.NET` host callback hook.
  - `DDGraphicsLoader`: Exclusive `dlopen`/`dlclose` manager ensuring `DDOpenGLBackend.framework` (GL4ES + MetalANGLE) and `DDVulkanBackend.framework` (MoltenVK) are never resident simultaneously.

---

## Repository Layout

| Path | Description |
| --- | --- |
| `Sources/App/` | `DroidDeckTVApp` entry point and `AppViewModel` |
| `Sources/UI/` | SwiftUI tvOS views and OLED theme |
| `Sources/SteamClient/` | Pure Swift Steam Auth, CM, Manifest, CDN, VDF, and PE inspector |
| `Sources/Bridge/` | Objective-C++ bridge (`DDRuntimeBridge`) between Swift and C/C++ |
| `Runtime/DDFEXInterpreter/` | Pure C++20 no-JIT x86-64 interpreter and 4 KB virtual memory map |
| `Runtime/DDWineDarwin/` | In-process PE loader, collapsed `wineserver`, and Win32 thunks |
| `Runtime/DDGraphicsLoader/` | Dynamic `dlopen`/`dlclose` backend switcher |
| `Frameworks/` | `DDOpenGLBackend` and `DDVulkanBackend` embedded tvOS frameworks |
| `Connector/` | Cross-platform (Windows/Linux/macOS) LAN storage, Steam library bridge, & SteamPipe downloader |
| `Tests/` | `DroidDeckTVTests` (XCTest) and `HostRunner` macOS verification tests |
| `Scripts/` | Xcode project generator, host test runner, and upstream tvOS build script |
| `Config/` | App, framework, and test bundle `Info.plist` files |

---

## Building & Running

### 1. Open in Xcode (tvOS)

If you modify project structure or targets, regenerate `DroidDeckTV.xcodeproj`:

```bash
python3 Scripts/generate_xcodeproj.py
```

Open `DroidDeckTV.xcodeproj` in Xcode, set your **Team** (and a unique bundle identifier prefix if needed) under **Signing & Capabilities** on `DroidDeckTV`, `DDOpenGLBackend`, `DDVulkanBackend`, and `DroidDeckTVTests`, then select your Apple TV or tvOS Simulator destination and press **Run**.

### 2. Command-Line Verification

Build for tvOS Simulator or tvOS device from the terminal:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project DroidDeckTV.xcodeproj -scheme DroidDeckTV \
  -destination 'generic/platform=tvOS Simulator' \
  -derivedDataPath /tmp/dd-derived CODE_SIGNING_ALLOWED=NO build-for-testing
```

Run the host C++ runtime and Swift Steam client tests:

```bash
bash Scripts/run_host_tests.sh
```

### 3. Upstream Dependencies (Optional)

`Scripts/build_tvos_backends.sh` prepares upstream **MoltenVK**, **GL4ES**, **ANGLE**, and **FNA3D** builds for tvOS `arm64` (requires `cmake`, `ninja`, `git`, and `python3`).
