#!/usr/bin/python3
"""Small MCP client of desktop-mcp for tests/vm-acceptance.sh. Runs in the VM.

mcp-client.py hold SOCKET                     run one agent session: desktop-mcp, with tool calls on SOCKET
mcp-client.py call SOCKET TOOL [ARGUMENTS]    one tool call, ARGUMENTS as JSON. Prints the result
"""

import base64
import json
import os
import socket
import subprocess
import sys
import time

SERVER = "/usr/libexec/fedora-agentic/desktop-mcp"


def hold(path: str) -> None:
    """Runs until it is stopped. That ends the session, as when an agent exits."""
    server = subprocess.Popen([sys.executable, SERVER], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

    def request(rid: int, method: str, params: dict) -> str:
        server.stdin.write(json.dumps({"jsonrpc": "2.0", "id": rid, "method": method, "params": params}) + "\n")
        server.stdin.flush()
        return server.stdout.readline()

    request(0, "initialize", {"protocolVersion": "2025-06-18", "capabilities": {}})
    if os.path.exists(path):
        os.remove(path)
    listener = socket.socket(socket.AF_UNIX)
    listener.bind(path)
    listener.listen()
    rid = 0
    while True:
        conn, _ = listener.accept()
        with conn, conn.makefile("rw") as stream:
            rid += 1
            stream.write(request(rid, "tools/call", json.loads(stream.readline())))


def call(path: str, tool: str, arguments: str = "{}") -> int:
    conn = socket.socket(socket.AF_UNIX)
    conn.settimeout(90)
    for attempt in range(100):  # the holder can still be starting
        try:
            conn.connect(path)
            break
        except OSError:
            if attempt == 99:
                raise
            time.sleep(0.1)
    with conn, conn.makefile("rw") as stream:
        stream.write(json.dumps({"name": tool, "arguments": json.loads(arguments)}) + "\n")
        stream.flush()
        result = json.loads(stream.readline())["result"]
    for item in result["content"]:
        if item["type"] == "text":
            print(item["text"])
        else:
            data = base64.b64decode(item["data"])
            kind = "png" if data.startswith(b"\x89PNG") else "not a png"
            print(f"image: {kind}, {len(data)} bytes")
    return 1 if result.get("isError") else 0


def main() -> int:
    args = sys.argv[1:]
    if len(args) == 2 and args[0] == "hold":
        hold(args[1])
        return 0
    if len(args) in (3, 4) and args[0] == "call":
        return call(*args[1:])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
