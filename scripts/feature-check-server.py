"""A model server that keeps each question's body and refuses it, or, while
reply.json is there ({"text": ..., "command": ...}), answers with it: first a
background run_shell call when it names a command, then the text. "delay"
waits that many seconds first; "status" answers with that error instead, after
the command when there is one."""
import http.server, itertools, json, os, sys, time

out, count = sys.argv[1], itertools.count()


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.path.endswith("/chat/completions"):
            with open(os.path.join(out, "request-%04d.json" % next(count)), "wb") as f:
                f.write(body)
            try:
                with open(os.path.join(out, "reply.json")) as f:
                    return self.answer(json.load(f), json.loads(body))
            except FileNotFoundError:
                pass
        self.refuse()

    def answer(self, reply, asked):
        delta, reason = {"content": reply["text"]}, "stop"
        tools = [t["function"]["name"] for t in asked.get("tools") or []]
        if reply.get("command") and "run_shell" in tools and asked["messages"][-1]["role"] != "tool":
            arguments = json.dumps({"command": reply["command"], "background": True})
            delta = {"tool_calls": [{"index": 0, "id": "call-1", "type": "function",
                                     "function": {"name": "run_shell", "arguments": arguments}}]}
            reason = "tool_calls"
        elif reply.get("status"):
            return self.refuse(int(reply["status"]))
        time.sleep(float(reply.get("delay") or 0))
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for part in ({"delta": delta, "finish_reason": None}, {"delta": {}, "finish_reason": reason}):
            chunk = {"id": "sample", "object": "chat.completion.chunk", "model": "sample-model",
                     "choices": [dict(part, index=0)]}
            self.wfile.write(b"data: " + json.dumps(chunk).encode() + b"\n\n")
        self.wfile.write(b"data: [DONE]\n\n")

    def refuse(self, status=400):
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"error":{"message":"sample refusal"}}')

    def do_GET(self):
        self.refuse()

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_address[1], flush=True)
server.serve_forever()
