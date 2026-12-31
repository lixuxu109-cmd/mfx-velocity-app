#!/usr/bin/env python3
"""Run the offline regression suites used by the behavior-acceptance gate.

Suites (names match `docs/BEHAVIOR-ACCEPTANCE.md` and the JSON record):

* `swiftTest`  — `swift test` (MFXCore/engine/recorder/auto-set/labeling/recovery)
* `benchTests` — `python -m unittest discover -s bench/tests -v`
* `toolsTests` — `python -m unittest discover -s Tools/tests -v`

Usage:
    .venv/bin/python Tools/behavior_regression.py --out /tmp/behavior-regression.json

Exit codes: 0 = all selected suites passed; 1 = at least one failed;
2 = invocation / missing-tool error.
"""

from __future__ import annotations

import argparse
import json
import shutil
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Optional

ROOT = Path(__file__).resolve().parents[1]


def default_tools_python() -> str:
    venv_python = ROOT / ".venv" / "bin" / "python"
    return str(venv_python) if venv_python.exists() else sys.executable


def build_suites(tools_python: str) -> list[dict[str, Any]]:
    swift = shutil.which("swift") or "swift"
    return [
        {
            "name": "swiftTest",
            "command": [swift, "test"],
            "cwd": str(ROOT),
        },
        {
            "name": "benchTests",
            "command": [tools_python, "-m", "unittest", "discover", "-s", "bench/tests", "-v"],
            "cwd": str(ROOT),
        },
        {
            "name": "toolsTests",
            "command": [tools_python, "-m", "unittest", "discover", "-s", "Tools/tests", "-v"],
            "cwd": str(ROOT),
        },
    ]


def _tail(text: str, limit: int = 6000) -> str:
    return text if len(text) <= limit else text[-limit:]


def run_suites(
    suites: list[dict[str, Any]], timeout: float, tail_chars: int = 6000
) -> dict[str, Any]:
    results: list[dict[str, Any]] = []
    for suite in suites:
        print(f"== {suite['name']}: {' '.join(suite['command'])}", flush=True)
        started = time.monotonic()
        try:
            proc = subprocess.run(
                suite["command"],
                cwd=suite["cwd"],
                capture_output=True,
                text=True,
                check=False,
                timeout=timeout,
            )
            returncode = proc.returncode
            stdout = proc.stdout
            stderr = proc.stderr
        except subprocess.TimeoutExpired as error:
            returncode = 124
            stdout = error.stdout if isinstance(error.stdout, str) else ""
            stderr = f"timed out after {timeout:g} s"
        except OSError as error:
            returncode = 127
            stdout = ""
            stderr = str(error)
        duration = round(time.monotonic() - started, 3)
        passed = returncode == 0
        results.append(
            {
                "name": suite["name"],
                "command": suite["command"],
                "cwd": suite["cwd"],
                "returncode": returncode,
                "passed": passed,
                "durationSeconds": duration,
                "stdoutTail": _tail(stdout, tail_chars),
                "stderrTail": _tail(stderr, tail_chars),
            }
        )
        print(f"   -> {'PASS' if passed else 'FAIL'} (rc={returncode}, {duration:.1f} s)", flush=True)
    return {
        "schema": 1,
        "generatedAt": datetime.now(timezone.utc).isoformat(),
        "allPassed": all(item["passed"] for item in results) if results else False,
        "suites": results,
    }


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", default=None, help="write the regression result JSON here")
    parser.add_argument("--timeout", type=float, default=1800.0, help="per-suite timeout in seconds")
    parser.add_argument(
        "--only",
        default="all",
        help="comma-separated suite names (swiftTest,benchTests,toolsTests) or 'all'",
    )
    args = parser.parse_args(argv)

    suites = build_suites(default_tools_python())
    if args.only != "all":
        wanted = {part.strip() for part in args.only.split(",") if part.strip()}
        known = {suite["name"] for suite in suites}
        unknown = wanted - known
        if unknown:
            print(f"error: unknown suite(s): {', '.join(sorted(unknown))}", file=sys.stderr)
            return 2
        suites = [suite for suite in suites if suite["name"] in wanted]
        if not suites:
            print("error: no suites selected", file=sys.stderr)
            return 2

    result = run_suites(suites, timeout=args.timeout)
    if args.out:
        path = Path(args.out)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
        print(f"wrote {path}")
    print(f"overall: {'PASS' if result['allPassed'] else 'FAIL'}")
    return 0 if result["allPassed"] else 1


if __name__ == "__main__":
    sys.exit(main())