"""Valve Text KeyValues (VDF / ACF) parser for Steam libraryfolders.vdf and appmanifest_*.acf."""

from __future__ import annotations

from typing import Any


def parse_vdf(text: str) -> dict[str, Any]:
    """Parse Valve text KeyValues into nested Python dicts (preserving lowercased keys for lookup helpers)."""
    tokens: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch.isspace():
            i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            nl = text.find("\n", i)
            i = n if nl == -1 else nl + 1
            continue
        if ch in ("{", "}"):
            tokens.append(ch)
            i += 1
            continue
        if ch == '"':
            i += 1
            buf: list[str] = []
            while i < n and text[i] != '"':
                if text[i] == "\\" and i + 1 < n:
                    nxt = text[i + 1]
                    if nxt == "n":
                        buf.append("\n")
                    elif nxt == "t":
                        buf.append("\t")
                    elif nxt == "\\":
                        buf.append("\\")
                    elif nxt == '"':
                        buf.append('"')
                    else:
                        buf.append(nxt)
                    i += 2
                else:
                    buf.append(text[i])
                    i += 1
            i += 1
            tokens.append("".join(buf))
            continue
        start = i
        while i < n and not text[i].isspace() and text[i] not in ('{', '}', '"'):
            i += 1
        tokens.append(text[start:i])

    def parse_group(idx: int) -> tuple[dict[str, Any], int]:
        obj: dict[str, Any] = {}
        while idx < len(tokens):
            tok = tokens[idx]
            if tok == "}":
                return obj, idx + 1
            idx += 1
            if idx >= len(tokens):
                break
            nxt = tokens[idx]
            if nxt == "{":
                child, idx = parse_group(idx + 1)
                if tok in obj and isinstance(obj[tok], dict) and isinstance(child, dict):
                    obj[tok].update(child)
                else:
                    obj[tok] = child
            else:
                obj[tok] = nxt
                idx += 1
        return obj, idx

    root, _ = parse_group(0)
    return root


def get_ci(mapping: dict[str, Any] | None, *keys: str, default: Any = None) -> Any:
    """Case-insensitive nested dict lookup."""
    cur: Any = mapping
    for key in keys:
        if not isinstance(cur, dict):
            return default
        if key in cur:
            cur = cur[key]
            continue
        lower = key.lower()
        found = None
        for k, v in cur.items():
            if k.lower() == lower:
                found = v
                break
        if found is None:
            return default
        cur = found
    return cur
