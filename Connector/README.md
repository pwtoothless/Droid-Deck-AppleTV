# DroidDeck Connector (Windows / Linux / macOS)

Companion LAN storage, Steam library bridge, and remote SteamPipe downloader for **DroidDeck Apple TV**.

Because tvOS caps guaranteed persistent local storage at **500 KB** and marks `Library/Caches` and `Application Support` as purgeable by the OS (especially after a crash or low-memory event), DroidDeck Connector keeps your games and save files safely on your Windows, Linux, or macOS device and delivers them to Apple TV over your local network.

## Features

1. **Auto-Discovers Local Steam Games**: Scans Steam's `libraryfolders.vdf` and `appmanifest_*.acf` on Windows, macOS, and Linux so any compatible game you download with Steam on your computer immediately shows up as playable on your Apple TV.
2. **Remote Steam Install from Apple TV**: When you click **Install to Host** on Apple TV using your Apple TV Steam login, Apple TV resolves the depot plan and decryption keys and instructs DroidDeck Connector to download, decrypt, verify, and store the game on your computer's disk.
3. **LAN Game Streaming & Staging + Save Sync**: Serves game files over HTTP (with `Range` support) and backs up/restores `Saves/` on your computer so worlds and characters are never lost if tvOS clears its cache.
4. **Automatic LAN Discovery + Web Dashboard**: Responds to Apple TV UDP discovery broadcasts (port `8766`) and exposes a local status dashboard at `http://localhost:8765`.

## Quick Start

Requires **Python 3.9+** (zero required packages to start; on Python < 3.14, install `pip install -r requirements.txt` for faster AES and Zstandard chunk decompression).

### macOS / Linux
```bash
cd Connector
./start_connector.sh
```

### Windows
Double-click `start_connector.bat` or run in Command Prompt / PowerShell:
```bat
cd Connector
py -3 droiddeck_connector.py
```

### Options
- `--port 8765` — HTTP port (default `8765`)
- `--discovery-port 8766` — UDP LAN discovery port (default `8766`)
- `--library-dir /path/to/DroidDeckLibrary` — Custom storage folder for remote-installed games and save backups (default `~/DroidDeckLibrary`)
