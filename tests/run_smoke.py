#!/usr/bin/env python3
"""Run the KOReader-mock smoke test through lupa."""
import os
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent


def main() -> int:
    try:
        from lupa import LuaRuntime
    except ImportError:
        print("lupa is not installed: pip install lupa",
              file=sys.stderr)
        return 2
    os.chdir(ROOT)
    lua = LuaRuntime()
    source = (ROOT / "tests" / "smoke_test.lua").read_text(
        encoding="utf-8")
    try:
        lua.execute(source)
    except Exception as exc:
        message = str(exc)
        if "exit" in message.lower():
            return 1
        print(f"Lua error: {message}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
