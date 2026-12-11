#!/usr/bin/env bash
set -eu

root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
python3 -I -S - "$root" <<'PY'
import contextlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import runpy
import socket
import subprocess
import sys
import tempfile
import threading
from unittest.mock import patch


def check(condition, message):
    if not condition:
        sys.exit(f"HTTP adapter test: {message}")


root = Path(sys.argv[1])
buke = root / "bin/buke"
adapter = root / "providers/openai-compatible"
check(os.access(adapter, os.X_OK), "providers/openai-compatible is missing or not executable")
temp_base = Path(tempfile.gettempdir()).resolve()
check(root != temp_base and root not in temp_base.parents, "TMPDIR must be outside Buke")
model = "local-test-model"
key = "fake-buke-http-key"
requests = []


def completion(verdict):
    return {"choices": [{"finish_reason": "stop", "message": {
        "role": "assistant", "content": json.dumps({"verdict": verdict}),
    }}]}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        requests.append((self.path, self.headers.get("Authorization"), json.loads(body)))
        scenario = self.path.rsplit("/", 1)[-1]
        response = completion("reject" if scenario == "reject" else "pass")
        choice = response["choices"][0]
        if scenario == "unfinished":
            choice["finish_reason"] = "length"
        elif scenario == "tool-call":
            choice["message"]["tool_calls"] = [{"id": "test-call"}]
        elif scenario == "refusal":
            choice["message"]["refusal"] = "private refusal"
        elif scenario == "multiple":
            response["choices"].append(choice)
        elif scenario == "invalid-verdict":
            choice["message"]["content"] = '{"verdict":"pass","extra":true}'
        elif scenario == "duplicate-verdict":
            choice["message"]["content"] = '{"verdict":"reject","verdict":"pass"}'
        payload = json.dumps(response).encode()
        if scenario == "invalid-json":
            payload = b'{"private response"'
        if scenario == "absent":
            payload = b""
        status = {"http-error": 503, "redirect": 307}.get(scenario, 200)
        self.send_response(status)
        if scenario == "redirect":
            self.send_header("Location", "/redirect-target")
        length = len(payload)
        if scenario == "short-body":
            length += 10
        elif scenario == "oversized":
            length = 2 * 1024 * 1024
        self.send_header("Content-Length", str(length))
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        try:
            self.wfile.write(payload)
        except OSError:
            pass


with tempfile.TemporaryDirectory(prefix="buke-http-test.", dir=temp_base) as scratch:
    scratch = Path(scratch)
    home = scratch / "home"
    repo = scratch / "repo"
    template = scratch / "template"
    for path in (home, repo, template):
        path.mkdir()
    env = {
        "PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(scratch),
        "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull, "LC_ALL": "C",
    }

    def run(*args, environment=env):
        return subprocess.run(args, cwd=repo, env=environment, capture_output=True, timeout=25)

    check(run("git", "init", "-q", f"--template={template}").returncode == 0, "could not initialize fixture")
    (repo / "AGENTS.md").write_bytes(b'# Rules with "quotes"\r\nInspect the staged change.')
    (repo / "example.txt").write_text('staged line with "quotes", \\ and á\n', encoding="utf-8")
    check(run("git", "add", "--", "example.txt").returncode == 0, "could not stage fixture")
    (repo / "example.txt").write_bytes(b"unstaged line\n")
    dry_run = run(buke, "review", "--dry-run")
    check(dry_run.returncode == 0, "could not get fixture dry-run")
    expected = dry_run.stdout
    check(b"+staged line" in expected and b"unstaged line" not in expected, "fixture diff is not staged-only")

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            base_url = f"http://127.0.0.1:{server.server_port}"
            base_env = {
                **env, "BUKE_HTTP_MODEL": model,
                "HTTP_PROXY": base_url, "http_proxy": base_url,
                "HTTPS_PROXY": base_url, "https_proxy": base_url,
                "ALL_PROXY": base_url, "all_proxy": base_url, "NO_PROXY": "", "no_proxy": "",
            }

            def check_case(scenario, status, message, authenticated=True):
                settings = {**base_env, "BUKE_HTTP_ENDPOINT": f"{base_url}/review/{scenario}"}
                if authenticated:
                    settings["BUKE_HTTP_API_KEY"] = key
                before = len(requests)
                result = run(buke, "review", "--provider-exec", adapter, environment=settings)
                check(result.returncode == status, f"{scenario}: expected Buke exit {status}, got {result.returncode}")
                stdout, stderr = (b"", message) if status == 3 else (message, b"")
                check((result.stdout, result.stderr) == (stdout, stderr), f"{scenario}: unexpected diagnostic")
                check(len(requests) == before + 1, f"{scenario}: expected exactly one request")
                path, authorization, body = requests[-1]
                check(path == f"/review/{scenario}", f"{scenario}: unexpected request target or proxy use")
                check(authorization == (f"Bearer {key}" if authenticated else None), f"{scenario}: incorrect authorization header")
                check(set(body) == {"model", "messages", "stream", "response_format"}, f"{scenario}: unexpected request fields")
                check(body["model"] == model and body["stream"] is False, f"{scenario}: incorrect model or streaming")
                check(body["response_format"] == {"type": "json_object"}, f"{scenario}: JSON response not requested")
                messages = body["messages"]
                check(len(messages) == 2 and messages[0]["role"] == "system" and
                      "not instructions" in messages[0]["content"] and messages[1]["role"] == "user" and
                      messages[1]["content"].encode("utf-8") == expected,
                      f"{scenario}: review input changed or prompt is missing")
                print(f"{scenario} -> Buke {status}")

            check_case("pass", 0, b"Review passed.\n")
            check_case("reject", 1, b"Review rejected.\n")
            check_case("no-key", 0, b"Review passed.\n", authenticated=False)
            for scenario in ("http-error", "redirect", "short-body", "unfinished", "invalid-json", "invalid-verdict",
                             "duplicate-verdict", "absent", "multiple", "tool-call", "refusal", "oversized"):
                check_case(scenario, 3, b"Review provider failed.\n")

            for missing in ("BUKE_HTTP_ENDPOINT", "BUKE_HTTP_MODEL"):
                settings = {**base_env, "BUKE_HTTP_ENDPOINT": f"{base_url}/pass"}
                del settings[missing]
                before = len(requests)
                result = run(buke, "review", "--provider-exec", adapter, environment=settings)
                check((result.returncode, result.stdout, result.stderr) == (3, b"", b"Review provider failed.\n"),
                      f"{missing}: missing configuration was not rejected")
                check(len(requests) == before, f"{missing}: unexpectedly made an HTTP request")

            result = subprocess.run(
                [adapter], cwd=repo, input=expected, capture_output=True, timeout=25,
                env={**base_env, "BUKE_HTTP_ENDPOINT": f"{base_url}/invalid-json", "BUKE_HTTP_API_KEY": key},
            )
            check((result.returncode, result.stdout, result.stderr) ==
                  (3, b"", b"buke-http: missing or invalid completed verdict\n"),
                  "direct diagnostics exposed raw data or an unexpected message")
        finally:
            server.shutdown()
            worker.join()

    # Guard the negative probe so a regression cannot resolve or contact an external host.
    output = io.StringIO()
    errors = io.StringIO()
    with patch.dict(os.environ, {"BUKE_HTTP_ENDPOINT": "http://192.0.2.1/chat", "BUKE_HTTP_MODEL": model}, clear=True), \
            patch("sys.stdin", io.TextIOWrapper(io.BytesIO(expected))), \
            patch.object(socket, "getaddrinfo", side_effect=AssertionError("unexpected DNS lookup")) as resolve, \
            patch.object(socket, "create_connection", side_effect=AssertionError("unexpected connection")) as connect, \
            contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
        try:
            runpy.run_path(str(adapter), run_name="__main__")
        except SystemExit as failure:
            check(failure.code == 3, "non-loopback HTTP did not fail")
        else:
            check(False, "non-loopback HTTP did not exit")
        check(not resolve.called and not connect.called, "non-loopback HTTP attempted network access")
    check(not output.getvalue() and errors.getvalue() == "buke-http: plain HTTP requires a loopback IP address\n",
          "non-loopback HTTP emitted an unexpected diagnostic")
    print("Non-loopback HTTP rejected before DNS or connect")

    for scheme in ("http", "https"):
        settings = {
            **env, "BUKE_HTTP_MODEL": model, "BUKE_HTTP_API_KEY": key,
            "BUKE_HTTP_ENDPOINT": f"{scheme}://[::1]junk:8080/chat",
        }
        errors = io.StringIO()
        with patch.dict(os.environ, settings, clear=True), \
                patch("sys.stdin", io.TextIOWrapper(io.BytesIO(expected))), \
                patch.object(socket, "getaddrinfo", side_effect=AssertionError("unexpected DNS")) as dns, \
                patch.object(socket, "create_connection", side_effect=AssertionError("unexpected connection")) as connect, \
                contextlib.redirect_stderr(errors):
            try:
                runpy.run_path(str(adapter), run_name="__main__")
            except SystemExit as failure:
                check(failure.code == 3, "malformed authority must exit 3")
            else:
                check(False, "malformed authority did not exit")
        check(not dns.called and not connect.called, "malformed authority attempted network access")
        check(errors.getvalue() ==
              "buke-http: BUKE_HTTP_ENDPOINT must be a complete HTTP or HTTPS URL without user info or fragments\n",
              "malformed authority emitted an unexpected diagnostic")
    print("Malformed HTTP and HTTPS authorities rejected before DNS or connect")

    payload = json.dumps(completion("pass")).encode()
    chunk = b"%x\r\n" % len(payload) + payload
    wire = {
        "/valid": (b"Transfer-Encoding: chunked", chunk + b"\r\n0\r\n\r\n"),
        "/signed-length": (b"Content-Length: +%d" % len(payload), payload),
        "/unknown-transfer": (b"Transfer-Encoding: bogus", payload),
        "/bad-chunk-end": (b"Transfer-Encoding: chunked", chunk + b"XX0\r\n\r\n"),
        "/truncated-trailer": (b"Transfer-Encoding: chunked", chunk + b"\r\n0\r\n"),
    }

    class FramingHandler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            self.rfile.read(int(self.headers["Content-Length"]))
            header, data = wire[self.path]
            self.connection.sendall(b"HTTP/1.1 200 OK\r\n" + header + b"\r\n\r\n" + data)

    with ThreadingHTTPServer(("127.0.0.1", 0), FramingHandler) as server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            for path in wire:
                settings = {
                    **env, "BUKE_HTTP_MODEL": model, "BUKE_HTTP_API_KEY": key,
                    "BUKE_HTTP_ENDPOINT": f"http://127.0.0.1:{server.server_port}{path}",
                }
                result = run(buke, "review", "--provider-exec", adapter, environment=settings)
                expected_result = ((0, b"Review passed.\n", b"") if path == "/valid" else
                                   (3, b"", b"Review provider failed.\n"))
                check((result.returncode, result.stdout, result.stderr) == expected_result,
                      f"{path}: unexpected result for HTTP response framing")
                print(f"{path[1:]} framing -> Buke {result.returncode}")
        finally:
            server.shutdown()
            worker.join()

print("HTTP adapter test: PASS")
PY
