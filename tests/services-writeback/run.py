#!/usr/bin/env python3
"""Build and run the AppKit Services comparison without registering a provider."""

import argparse
import json
import os
from pathlib import Path
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="New directory for the binary, logs and isolated runtime")
    parser.add_argument("--repeat", type=int, default=1)
    args = parser.parse_args()
    if args.repeat < 1:
        parser.error("--repeat must be positive")

    source = Path(__file__).with_name("Probe.swift").resolve()
    output = args.output.resolve()
    output.mkdir(parents=True)
    runtime = output / "runtime"
    runtime.mkdir()
    binary = output / "services-probe"
    with (output / "compile.log").open("wb") as log:
        subprocess.run(["/usr/bin/xcrun", "swiftc", "-parse-as-library", "-module-cache-path",
                        output / "module-cache", source, "-o", binary],
                       stdout=log, stderr=subprocess.STDOUT, check=True, timeout=90)

    user = json.dumps(str(Path.home()))
    inside = json.dumps(str(output))
    writable = json.dumps(str(runtime))
    sandbox = output / "isolation.sb"
    sandbox.write_text("\n".join([
        "(version 1)", "(allow default)", "(deny network*)", "(deny appleevent-send)",
        '(deny mach-lookup (global-name "com.apple.cfprefsd.agent"))',
        '(deny mach-lookup (global-name "com.apple.cfprefsd.daemon"))',
        f"(deny file-read-data (require-all (subpath {user}) (require-not (subpath {inside}))))",
        f"(deny file-write* (require-all (subpath {user}) (require-not (subpath {writable}))))",
    ]) + "\n")
    env = {"HOME": str(runtime), "CFFIXED_USER_HOME": str(runtime), "TMPDIR": str(runtime),
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
    if "LANG" in os.environ:
        env["LANG"] = os.environ["LANG"]
    status = 0
    for index in range(1, args.repeat + 1):
        filename = output / f"run-{index}.log"
        with filename.open("wb") as log:
            result = subprocess.run(["/usr/bin/sandbox-exec", "-f", sandbox, binary], cwd=runtime, env=env,
                                    stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, timeout=30)
        lines = filename.read_text().splitlines()
        passed = sum(" PASS " in line for line in lines)
        failed = sum(" FAIL " in line for line in lines)
        status |= int(result.returncode != 0 or not passed or failed != 0)
        print(f"{filename.name} {passed} passed, {failed} failed, exit {result.returncode}")
    return status


if __name__ == "__main__":
    raise SystemExit(main())
