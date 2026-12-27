#!/usr/bin/env python3
"""Run the production classifier against an isolated Ollama and installed weights."""

import argparse
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request


ROOT = Path(__file__).resolve().parents[2]


def available_port():
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        return reservation.getsockname()[1]


def run(weights, model, port, native_output=None):
    with tempfile.TemporaryDirectory(prefix="nc-adaptive-ollama-") as path:
        root = Path(path).resolve()
        home = root / "home"
        home.mkdir()
        isolation = root / "ollama.sb"
        isolation.write_text(f'''(version 1)
(allow default)
(deny network*)
(allow network-bind (local ip "localhost:*"))
(allow network-inbound (local ip "localhost:*"))
(allow network-outbound (remote ip "localhost:*"))
(deny file-write* (subpath {json.dumps(str(weights))}))
(deny file-write* (subpath {json.dumps(str(Path.home()))}))
(deny file-read-data (require-all (subpath {json.dumps(str(Path.home()))})
    (require-not (subpath {json.dumps(str(weights))}))
    (require-not (literal {json.dumps(str(Path(shutil.which('ollama')).resolve()))}))))
''')
        env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(root) + "/",
                   OLLAMA_MODELS=str(weights), OLLAMA_HOST=f"127.0.0.1:{port}", OLLAMA_NO_CLOUD="1",
                   OLLAMA_NOPRUNE="true", OLLAMA_NUM_PARALLEL="1", OLLAMA_KEEP_ALIVE="30s",
                   HTTP_PROXY="", HTTPS_PROXY="", ALL_PROXY="", NO_PROXY="127.0.0.1")
        server_log = root / "server.log"
        with server_log.open("w") as log:
            server = subprocess.Popen(["/usr/bin/sandbox-exec", "-f", str(isolation),
                                       shutil.which("ollama"), "serve"], env=env, stdout=log,
                                      stderr=subprocess.STDOUT, start_new_session=True)
            try:
                probe = urllib.request.build_opener(urllib.request.ProxyHandler({}))
                for _ in range(60):
                    if server.poll() is not None:
                        raise RuntimeError("Isolated Ollama exited before readiness")
                    try:
                        with probe.open(f"http://127.0.0.1:{port}/api/tags", timeout=1) as response:
                            names = {entry["name"] for entry in json.load(response)["models"]}
                        if model not in names:
                            raise RuntimeError("The requested model is absent from the installed catalog")
                        break
                    except (urllib.error.URLError, TimeoutError):
                        time.sleep(0.2)
                else:
                    raise RuntimeError("Isolated Ollama did not become ready")
                print(f"Isolated Ollama on loopback port {port}, model {model}", flush=True)
                subprocess.run([str(ROOT / "tests/local-draft/check-sqlite.sh"), "--model", str(port), model],
                               cwd=ROOT, env=env, check=True, timeout=240)
                if native_output:
                    # The native fixture creates its own sandbox. Pass the
                    # port explicitly while keeping its actual-user-home deny.
                    subprocess.run([sys.executable, "-B", str(ROOT / "tests/local-draft/run.py"), str(native_output),
                                    "--shared-memory", "--ollama", str(port), model], cwd=ROOT, check=True, timeout=300)
            except (RuntimeError, subprocess.SubprocessError):
                diagnostics = server_log.read_text().splitlines()[-16:]
                for line in diagnostics:
                    print(line.replace(str(weights), "$INSTALLED_OLLAMA_WEIGHTS").replace(str(root), "$ISOLATION"))
                raise
            finally:
                if server.poll() is None:
                    os.killpg(server.pid, signal.SIGTERM)
                    try:
                        server.wait(timeout=8)
                    except subprocess.TimeoutExpired:
                        os.killpg(server.pid, signal.SIGKILL)
                        server.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--weights", type=Path, default=Path.home() / ".ollama/models")
    parser.add_argument("--model", default="qwen2.5-coder:7b")
    parser.add_argument("--port", type=int)
    parser.add_argument("--native-output", type=Path)
    args = parser.parse_args()
    if not shutil.which("ollama") or not args.weights.is_dir():
        parser.error("Ollama and an existing model directory are required")
    run(args.weights.resolve(), args.model, args.port or available_port(),
        args.native_output.resolve() if args.native_output else None)
