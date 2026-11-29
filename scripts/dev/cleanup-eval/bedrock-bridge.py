# /// script
# requires-python = ">=3.12"
# dependencies = ["boto3==1.44.13"]
# ///
"""An OpenAI-compatible chat-completions endpoint on localhost for one Amazon Bedrock model (the cleanup eval's `chat`
arm against open-weight teachers). It turns each request into one Bedrock Converse call with the default AWS
credentials (profile and keys never pass through here or get printed) and returns Bedrock's own token counts as
`usage` (prompt tokens include those read from or written to Bedrock's prompt cache; `cached_tokens` are the reads). With --usage-log, every call's model, tokens and latency are appended as one JSON line (no text).

    uv run scripts/dev/cleanup-eval/bedrock-bridge.py --model qwen.qwen3-235b-a22b-2507-v1:0 --region eu-central-1 \
        --port 8090 --usage-log results/bedrock-usage.jsonl
    .build/release/cleanup-eval run --engines chat --chat-url http://127.0.0.1:8090/v1/chat/completions --chat-model x ...

--extra is passed as Converse `additionalModelRequestFields`, e.g. '{"reasoning_effort":"none"}' (Kimi K3.1 thinks
by default). --no-temperature drops the request's temperature for models that reject it (Kimi K3.1).
"""

import argparse
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import boto3
from botocore.config import Config


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", required=True, help="Bedrock model or inference-profile ID")
    parser.add_argument("--region", default="eu-central-1")
    parser.add_argument("--port", type=int, default=8090)
    parser.add_argument("--extra", default=None, help="JSON for additionalModelRequestFields")
    parser.add_argument("--no-temperature", action="store_true")
    parser.add_argument("--usage-log", default=None)
    args = parser.parse_args()
    extra = json.loads(args.extra) if args.extra else None
    log_lock = threading.Lock()
    client = boto3.client("bedrock-runtime", region_name=args.region,
                          config=Config(retries={"mode": "adaptive", "max_attempts": 6}, read_timeout=180))

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):  # no request lines (and no text) on the console
            pass

        def reply(self, status: int, body: dict) -> None:
            data = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self) -> None:
            self.reply(200, {"model": args.model, "region": args.region})

        def do_POST(self) -> None:
            if not self.path.endswith("/chat/completions"):
                return self.reply(404, {"error": "only /v1/chat/completions"})
            request = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
            system = [{"text": m["content"]} for m in request["messages"] if m["role"] == "system"]
            messages = [{"role": m["role"], "content": [{"text": m["content"]}]}
                        for m in request["messages"] if m["role"] in ("user", "assistant")]
            config = {"maxTokens": int(request.get("max_tokens", 1024))}
            if "temperature" in request and not args.no_temperature:
                config["temperature"] = float(request["temperature"])
            kwargs = {"modelId": args.model, "messages": messages, "inferenceConfig": config}
            if system:
                kwargs["system"] = system
            if extra:
                kwargs["additionalModelRequestFields"] = extra
            started = time.monotonic()
            try:
                response = client.converse(**kwargs)
            except Exception as error:  # the eval records the status; the message names no credentials
                return self.reply(502, {"error": type(error).__name__})
            content = response["output"]["message"]["content"]
            text = "".join(block.get("text", "") for block in content)
            reasoning = any("reasoningContent" in block for block in content)
            usage = response.get("usage", {})
            if args.usage_log:
                with log_lock, open(args.usage_log, "a") as log:
                    log.write(json.dumps({"model": args.model, "region": args.region,
                                          "inputTokens": usage.get("inputTokens"), "outputTokens": usage.get("outputTokens"),
                                          "cacheReadInputTokens": usage.get("cacheReadInputTokens"),
                                          "cacheWriteInputTokens": usage.get("cacheWriteInputTokens"),
                                          "reasoning": reasoning, "stopReason": response.get("stopReason"),
                                          "ms": round((time.monotonic() - started) * 1000)}) + "\n")
            finish = "length" if response.get("stopReason") == "max_tokens" else "stop"
            # Bedrock counts prompt tokens it read from its own cache apart from `inputTokens` (Kimi K3.1 caches
            # automatically); the OpenAI shape counts them inside `prompt_tokens`.
            cached = usage.get("cacheReadInputTokens") or 0
            written = usage.get("cacheWriteInputTokens") or 0
            self.reply(200, {
                "object": "chat.completion", "model": args.model,
                "choices": [{"index": 0, "message": {"role": "assistant", "content": text}, "finish_reason": finish}],
                "usage": {"prompt_tokens": (usage.get("inputTokens") or 0) + cached + written,
                          "completion_tokens": usage.get("outputTokens"), "total_tokens": usage.get("totalTokens"),
                          "prompt_tokens_details": {"cached_tokens": cached}},
            })

    # One thread per request, so `cleanup-eval run --parallel N` keeps N Bedrock calls in flight (boto3 clients are
    # thread-safe; the usage log is appended under a lock).
    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
