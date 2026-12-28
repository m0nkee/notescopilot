#!/usr/bin/env python3
"""Build and exercise the native feature with synthetic isolated loopback fixtures."""
import argparse
import contextlib
import http.server
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[2]


def run(output, fixture, shared_memory=False, ollama=None, recall_wording=False):
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="local-draft-") as temporary:
        work = Path(temporary)
        home = work / "home"
        home.mkdir()
        capture = work / "capture.jsonl"
        alternate = work / "secondary.jsonl"
        mode = work / "mode"
        wait = threading.Event()

        class Server(http.server.ThreadingHTTPServer):
            daemon_threads = False

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def handle_request(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                entry = {"method": self.command, "path": self.path, "headers": dict(self.headers), "body": body.decode()}
                secondary = self.server is not primary
                with (alternate if secondary else capture).open("a") as log:
                    log.write(json.dumps(entry) + "\n")
                if shared_memory and not secondary and self.path.startswith("/api/"):
                    self.handle_extraction(body)
                    return
                response = "success" if secondary or not mode.exists() else mode.read_text()
                status = 200
                headers = {}
                finish = "stop"
                message = {"role": "assistant", "content": "Could you confirm the price, freight and ship date for the requested quantity?"}
                if response == "redirect":
                    status = 307
                    headers["Location"] = f"http://127.0.0.1:{other.server_port}/follow"
                if response == "disconnect":
                    self.close_connection = True
                    return
                if response == "delay":
                    wait.wait(2)
                if response == "auth":
                    status = 401
                    headers["WWW-Authenticate"] = 'Basic realm="fixture"'
                if response == "missing":
                    status = 404
                if response == "empty":
                    message["content"] = ""
                if response == "truncate":
                    finish = "length"
                if response == "tools":
                    message["tool_calls"] = [{"function": {"name": "write_notes"}}]
                if response == "long-text":
                    message["content"] = "x" * 16385
                if response == "large":
                    message["content"] = "x" * 262145
                payload = json.dumps({"choices": [{"message": message, "finish_reason": finish}]}).encode()
                request = json.loads(body)
                if shared_memory:
                    messages = request.get("messages", [])
                    if response == "fail-second-template" and "Second slot" in messages[-1]["content"]:
                        status = 404
                    selected = [item["content"].split("\n", 1)[1] for item in messages
                                if isinstance(item.get("content"), str) and
                                item["content"].startswith("Saved memory snippets (JSON)\n")]
                    message["content"] = "Synthetic reply" + (" · prior-draft marker " + " ".join(selected) if selected else "")
                    payload = json.dumps({"choices": [{"message": message, "finish_reason": finish}]}).encode()
                is_stream = request.get("stream") is True
                if is_stream:
                    stream_content = message["content"] if shared_memory else "Synthetic panel reply"
                    stream = {"choices": [{"delta": {"content": stream_content}, "finish_reason": "stop"}]}
                    payload = ("data: " + json.dumps(stream) + "\n\ndata: [DONE]\n\n").encode()
                    if response == "partial-stream":
                        stream["choices"][0]["finish_reason"] = "length"
                        payload = ("data: " + json.dumps(stream) + "\n\n").encode()
                try:
                    self.send_response(status)
                    self.send_header("Content-Type", "text/event-stream" if is_stream else "application/json")
                    self.send_header("Content-Length", str(len(payload)))
                    self.send_header("Connection", "close")
                    for key, value in headers.items():
                        self.send_header(key, value)
                    self.end_headers()
                    self.wfile.write(payload)
                except (BrokenPipeError, ConnectionResetError):
                    pass
                self.close_connection = True

            def handle_extraction(self, body):
                if self.path == "/api/tags":
                    response = {"models": [{"name": "fixture:latest", "size": 33554432, "digest": "synthetic"}]}
                elif self.path == "/api/show":
                    response = {"capabilities": ["completion"]}
                elif (work / "no-schema-support").exists():
                    self.send_error(400, "Structured output format is unsupported")
                    return
                else:
                    request = json.loads(body)
                    statement = json.loads(request["prompt"])
                    if statement == "I prefer plain paragraphs for routine updates.":
                        (work / "extraction-started").touch()
                        wait.wait(1)
                    scope = request["format"]["properties"]["scope"]["enum"][0]
                    classification = {"scope": scope, "quote": statement}
                    if statement == "I prefer formal headings for weekly reports.":
                        classification["action"] = "forget"
                    response = {"response": json.dumps(classification), "done": True}
                payload = json.dumps(response).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Connection", "close")
                self.end_headers()
                try:
                    self.wfile.write(payload)
                except (BrokenPipeError, ConnectionResetError):
                    pass

            do_GET = handle_request
            do_HEAD = handle_request
            do_POST = handle_request

        with contextlib.ExitStack() as cleanup:
            other = cleanup.enter_context(Server(("127.0.0.1", 0), Handler))
            primary = cleanup.enter_context(Server(("127.0.0.1", 0), Handler))
            for server in [other, primary]:
                thread = threading.Thread(target=server.serve_forever, daemon=True)
                thread.start()
                cleanup.callback(thread.join)
                cleanup.callback(server.shutdown)
            cleanup.callback(wait.set)
            bundle = work / "LocalDraftFixture.app" / "Contents"
            binary = bundle / "MacOS" / "fixture"
            binary.parent.mkdir(parents=True)
            (bundle / "Info.plist").write_text("""<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>CFBundleIdentifier</key>
<string>local.notescopilot.local-draft-fixture</string><key>CFBundleExecutable</key>
<string>fixture</string><key>CFBundlePackageType</key><string>APPL</string>
<key>LSBackgroundOnly</key><true/></dict></plist>""")
            shutil.copytree(ROOT / "resources", bundle / "Resources")
            shutil.copytree(ROOT / "src", work / "src")
            shutil.copy2(ROOT / "tools/AppDelegateStub.swift", work)
            shutil.copy2(ROOT / "tests/local-draft/Fixture.swift", work)
            shutil.copy2(ROOT / "tests/local-draft/SlashAcceptance.swift", work)
            shutil.copy2(ROOT / "tests/local-draft/SharedMemory.swift", work)
            shutil.copy2(ROOT / "tests/local-draft/LegacyMemoryFixture.swift", work)
            sdk = subprocess.check_output(["xcrun", "--show-sdk-path"], text=True).strip()
            sources = [str(p) for p in sorted((work / "src").glob("*.swift")) if p.name != "main.swift"]
            flags = ["-D", "NC_CHROME_FIELD_DEVELOPMENT"]
            test_sources = [str(work / name) for name in ("Fixture.swift", "SlashAcceptance.swift", "LegacyMemoryFixture.swift")]
            if shared_memory:
                flags += ["-D", "NC_APP"]
                delegate, marker, _ = (work / "src" / "main.swift").read_text().partition("// MARK: - 入口")
                assert marker
                (work / "AppDelegate.swift").write_text(delegate)
                test_sources = [str(work / name) for name in ("SharedMemory.swift", "LegacyMemoryFixture.swift")]
            subprocess.run(["swiftc", "-parse-as-library", "-D", "NC_LOCAL_DRAFT_TEST", "-D", "NC_APP_TEST",
                            *flags,
                            "-sdk", sdk, "-target", "arm64-apple-macos13", "-module-cache-path", str(work / "modules"),
                            "-o", str(binary), *sources,
                            str(work / ("AppDelegate.swift" if shared_memory else "AppDelegateStub.swift")),
                            *test_sources], check=True)
            sandbox = work / "isolation.sb"
            sandbox.write_text("\n".join([
                "(version 1)", "(allow default)", "(deny network*)",
                f'(allow network-outbound (remote ip "localhost:{primary.server_port}"))',
                f'(allow network-outbound (remote ip "localhost:{other.server_port}"))',
                *([f'(allow network-outbound (remote ip "localhost:{ollama[0]}"))'] if ollama else []),
                "(deny appleevent-send)",
                '(deny mach-lookup (global-name "com.apple.cfprefsd.agent"))',
                '(deny mach-lookup (global-name "com.apple.cfprefsd.daemon"))',
                f"(deny file-read-data (require-all (subpath {json.dumps(str(Path.home()))}) "
                f"(require-not (subpath {json.dumps(str(ROOT))}))))",
                f"(deny file-write* (require-all (subpath {json.dumps(str(Path.home()))}) "
                f"(require-not (subpath {json.dumps(str(work))})) "
                f"(require-not (subpath {json.dumps(str(output))}))))",
            ]) + "\n")
            # Stage the read-only acceptance data inside the fixture sandbox.
            acceptance = []
            if fixture is not None and not shared_memory:
                staged = work / "acceptance.json"
                shutil.copyfile(fixture, staged)
                acceptance.append(str(staged))
            env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(work) + "/",
                       HTTP_PROXY=f"http://127.0.0.1:{other.server_port}",
                       HTTPS_PROXY=f"http://127.0.0.1:{other.server_port}", NO_PROXY="")
            try:
                runtime_limit = 175 if ollama else 95 if shared_memory else 50
                subprocess.run(["/usr/bin/sandbox-exec", "-f", str(sandbox), str(binary),
                                str(work), str(output), str(primary.server_port), *acceptance,
                                *(["--recall-wording"] if recall_wording else []),
                                *([str(ollama[0]), ollama[1]] if ollama else [])],
                               env=env, check=True, timeout=runtime_limit)
            finally:
                if capture.exists():
                    shutil.copyfile(capture, output / "synthetic-requests.jsonl")
                if alternate.exists():
                    shutil.copyfile(alternate, output / "unexpected-requests.jsonl")
            assert not alternate.exists(), "redirect or proxy received an unexpected request"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("fixture", type=Path, nargs="?")
    parser.add_argument("--shared-memory", action="store_true")
    parser.add_argument("--recall-wording", action="store_true", help="run the separate native recall wording cases")
    parser.add_argument("--ollama", nargs=2, metavar=("PORT", "MODEL"))
    args = parser.parse_args()
    ollama = None
    if args.ollama:
        if not args.shared_memory or not args.ollama[0].isdigit() or not 1 <= int(args.ollama[0]) <= 65535:
            parser.error("--ollama requires --shared-memory and a valid loopback port")
        ollama = (int(args.ollama[0]), args.ollama[1])
    run(args.output.resolve(), args.fixture.resolve() if args.fixture else None,
        args.shared_memory or args.recall_wording, ollama, args.recall_wording)
