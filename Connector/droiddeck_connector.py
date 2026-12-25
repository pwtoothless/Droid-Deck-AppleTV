#!/usr/bin/env python3
"""CLI entry point for DroidDeck Connector (Windows, Linux, macOS)."""

from __future__ import annotations

import argparse
from pathlib import Path

from droiddeck_connector.server import ConnectorServer, DISCOVERY_PORT, get_lan_ip
from droiddeck_connector.steam_discovery import default_connector_library_dir


def main() -> None:
    parser = argparse.ArgumentParser(
        description="DroidDeck Connector: LAN game storage, Steam library bridge, and remote SteamPipe downloader for Apple TV."
    )
    parser.add_argument("--host", default="0.0.0.0", help="Bind address (default: 0.0.0.0)")
    parser.add_argument("--port", type=int, default=8765, help="HTTP server port (default: 8765)")
    parser.add_argument("--discovery-port", type=int, default=DISCOVERY_PORT, help="UDP discovery port (default: 8766)")
    parser.add_argument(
        "--library-dir",
        type=Path,
        default=default_connector_library_dir(),
        help="Folder where Apple TV remote-installed games & saves are stored",
    )
    args = parser.parse_args()

    srv = ConnectorServer(
        host=args.host,
        port=args.port,
        discovery_port=args.discovery_port,
        library_dir=args.library_dir,
    )
    lan_ip = get_lan_ip()
    games = srv.state.games()
    print(f"DroidDeck Connector running on http://{lan_ip}:{srv.port} (UDP discovery :{args.discovery_port})")
    print(f"Connector library: {srv.state.library_dir}")
    print(f"Discovered {len(games)} playable game(s) across local Steam + Connector libraries.")
    for g in games:
        print(f"  - [{g.appID}] {g.name} ({g.source}, {g.totalBytes / (1024 * 1024):.1f} MB)")
    print("Press Ctrl+C to stop.")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        print("\nStopping DroidDeck Connector...")
        srv.stop()


if __name__ == "__main__":
    main()
