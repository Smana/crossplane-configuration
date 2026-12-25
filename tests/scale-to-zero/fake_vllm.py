"""An OpenAI-shaped server with vLLM's two load metrics. `max_tokens` is the answer time in seconds."""
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

running = 0
lock = threading.Lock()


class Handler(BaseHTTPRequestHandler):
    def reply(self, body, kind="application/json"):
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/metrics":
            labels = '{model_name="xplane-proof"}'
            self.reply(f"vllm:num_requests_running{labels} {running}\n"
                       f"vllm:num_requests_waiting{labels} 0\n".encode(), "text/plain")
        else:
            self.reply(b"{}")

    def do_POST(self):
        global running
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        with lock:
            running += 1
        time.sleep(request.get("max_tokens", 0))
        with lock:
            running -= 1
        self.reply(json.dumps({
            "id": "proof", "object": "chat.completion", "created": 0, "model": request["model"],
            "choices": [{"index": 0, "finish_reason": "stop",
                         "message": {"role": "assistant", "content": "ok"}}],
            "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
        }).encode())


ThreadingHTTPServer(("", 8000), Handler).serve_forever()
