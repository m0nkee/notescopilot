"""Synthetic HTTP and SSE responses for the offscreen macOS fixture."""
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import json
import sys
import threading
import time

port_file, request_file = map(Path, sys.argv[1:])
counts = Counter()
lock = threading.Lock()


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != "/v1/chat/completions":
            self.send_error(404)
            return
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        user = body["messages"][-1]["content"]
        if isinstance(user, list):
            user = user[0]["text"]
        prompt = user.split("【任务】\n")[-1]
        with lock:
            counts[prompt] += 1
            attempt = counts[prompt]
            with request_file.open("a", encoding="utf-8") as log:
                log.write(json.dumps(body, ensure_ascii=False) + "\n")

        title = ("01 初次翻译 · Lighthouse route" if "合成选区" in user
                 else prompt.replace("请问 ", ""))
        sections = [f"## {title}"]
        for line in range(1, 6):
            sections.append(f"**{line}.** 从松林步道看向白色灯塔。The path curves along the coast, past the harbor and the pines.")
        sections.append(f"{title} · 结尾 / End")
        result = "\n\n".join(sections)
        if prompt == "给我一个保存新鲜罗勒的方法":
            result = "把罗勒的茎插进一杯水里，放在室温下，每天换水。"
        elif prompt == "能放冰箱吗？":
            result = "新鲜罗勒怕冷。想留得更久，可以切碎后加一点橄榄油冷冻。"
        elif prompt == "解冻后还能做沙拉吗？":
            result = "冷冻过的罗勒解冻后会变软，更适合放进意面酱。做沙拉用新鲜叶片更好。"
        elif prompt.startswith("窄窗验证"):
            paragraphs = [f"{line:02d} 香草清单。The coastal market opens just after sunrise." for line in range(1, 31)]
            if prompt == "窄窗验证纯文本":
                result = "\n\n".join(["初答标记", *paragraphs, "FINAL PLAIN LINE"]) + "\n" * 12
            elif prompt == "窄窗验证代码表格":
                code = "```text\nCODE-OVERFLOW-" + "0123456789" * 36 + "\n" + "\n".join(["code line"] * 8) + "\n```"
                table = "| 列名 | " + "长列" * 25 + " |\n| --- | --- |\n| 可见 | 表格右侧 |"
                result = "\n\n".join(["## 第二轮", *paragraphs[:9], code, table, *paragraphs[9:], "末段标记"])
            else:
                result = "\n\n".join(["## 第三轮", *paragraphs, "```text\nFINAL CODE LINE\n```"])

        try:
            if "故障" in prompt and attempt == 1:
                self.send_bytes({"error": {"message": "合成服务错误"}}, status=500)
            elif body["stream"]:
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                for index, section in enumerate(sections):
                    if index > 0 and "慢速" in prompt:
                        time.sleep(0.24)
                    chunk = {"choices": [{"delta": {"content": section if index == 0 else "\n\n" + section}}]}
                    self.wfile.write(("data: " + json.dumps(chunk) + "\n\n").encode())
                    self.wfile.flush()
                self.wfile.write(b"data: [DONE]\n\n")
            else:
                if "慢速" in prompt:
                    time.sleep(0.85)
                self.send_bytes({"choices": [{"message": {"content": result}}]})
        except (BrokenPipeError, ConnectionResetError):
            pass

    def send_bytes(self, response, status=200):
        data = json.dumps(response, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    port_file.write_text(str(server.server_address[1]))
    server.serve_forever()
