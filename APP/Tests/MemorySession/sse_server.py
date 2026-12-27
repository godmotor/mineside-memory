#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""验收台用的本地假后端（OpenAI 兼容），只做三件事：

  1. `/v1/vision/chat/completions`     —— 慢速 SSE 流；记录客户端断连（取消是否真到上游）
  2. `/v1/nonvision/chat/completions`  —— 收到 image parts 就回 400（模拟不支持视觉的模型）
  3. `/status`                         —— 诊断 JSON，给验收台读

**为什么要有真 HTTP**：`HTTPLLMService.cancel()` 的判据是「取消后上游真的断连」，
在进程内 stub 上验不到——只能靠一个能观测「写入失败」的真服务端。

用法：python3 -I sse_server.py <port> <status.json>
"""
from __future__ import annotations

import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1])
STATUS_PATH = sys.argv[2]
CHUNK_DELAY = 0.05          # 每 chunk 间隔：够慢，保证取消发生在流中间
MAX_CHUNKS = 4000           # 上限，避免验收台崩了以后服务端永远跑

_state = {
    "chunks_written": 0,     # 真正写进 socket 的 chunk 数
    "client_aborted": False,  # 客户端断连（EPIPE/ECONNRESET）
    "requests": [],          # 每个请求：路径 / 是否带图 / 模型名
    "finished_streams": 0,
}
_lock = threading.Lock()


def dump() -> None:
    with _lock:
        snapshot = json.loads(json.dumps(_state))
    tmp = STATUS_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(snapshot, f, ensure_ascii=False)
    import os
    os.replace(tmp, STATUS_PATH)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args) -> None:      # 静音
        pass

    # ---- 诊断 ----
    def do_GET(self) -> None:
        if self.path == "/status":
            with _lock:
                body = json.dumps(_state).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_error(404)

    # ---- 对话 ----
    def do_POST(self) -> None:
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n)
        try:
            payload = json.loads(raw)
        except Exception:
            payload = {}
        msgs = payload.get("messages") or []
        has_image = any(
            isinstance(m.get("content"), list)
            and any(p.get("type") == "image_url" for p in m["content"])
            for m in msgs
        )
        with _lock:
            _state["requests"].append({
                "path": self.path,
                "has_image": has_image,
                "model": payload.get("model", ""),
                "n_messages": len(msgs),
                "stream": payload.get("stream", False),
            })
        dump()

        vision = "/vision/" in self.path
        if not vision and has_image:
            # 模拟「不支持图片的模型」：明确拒绝，而不是静默丢弃
            body = json.dumps({"error": {"message": "this model does not support images"}}).encode()
            self.send_response(400)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        # SSE：HTTP/1.1 不带 Content-Length，以连接关闭界定 body（够客户端增量读）
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        try:
            for i in range(MAX_CHUNKS):
                chunk = json.dumps({"choices": [{"delta": {"content": f"tok{i} "}}]},
                                   ensure_ascii=False)
                self.wfile.write(f"data: {chunk}\n\n".encode())
                self.wfile.flush()
                with _lock:
                    _state["chunks_written"] += 1
                if i % 4 == 0:
                    dump()
                time.sleep(CHUNK_DELAY)
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
            with _lock:
                _state["finished_streams"] += 1
        except (BrokenPipeError, ConnectionResetError, OSError):
            # ← 这就是「取消真的到了上游」的证据
            with _lock:
                _state["client_aborted"] = True
        finally:
            dump()


def main() -> int:
    dump()
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    server.daemon_threads = True
    server.serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
