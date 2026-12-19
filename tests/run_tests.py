#!/usr/bin/env python3
"""Run the Lua host tests through lupa (no system Lua needed).

Usage: python3 tests/run_tests.py [fixture.pbf]
Requires: pip install lupa
Exit code mirrors the Lua test result.
"""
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
    lua = LuaRuntime()
    # os.exit in Lua raises in lupa; translate to exit code.
    fixture = sys.argv[1] if len(sys.argv) > 1 else \
        "phase0/tiles/10_897_407.pbf"
    lua.execute(
        "arg = { [1] = %r }" % fixture)
    source = (ROOT / "tests" / "run_tests.lua").read_text(
        encoding="utf-8")
    import os
    os.chdir(ROOT)
    try:
        lua.execute(source)
    except Exception as exc:  # os.exit(1) or a Lua error
        message = str(exc)
        if "exit" in message.lower():
            return 1
        print(f"Lua error: {message}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
