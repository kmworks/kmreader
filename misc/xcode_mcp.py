#!/usr/bin/env python3
"""Stdio MCP client for Xcode 27's official `xcrun mcpbridge`."""

import argparse
import json
import os
import subprocess
import sys
import threading
import time


class MCPBridge:
    def __init__(self, timeout: float = 120.0):
        self.timeout = timeout
        self.proc = subprocess.Popen(
            ["xcrun", "mcpbridge"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        self._id = 0
        self._lock = threading.Lock()
        self._responses = {}
        self._reader = threading.Thread(target=self._read_loop, daemon=True)
        self._reader.start()
        self.call(
            "initialize",
            {
                "protocolVersion": "2024-11-05",
                "capabilities": {},
                "clientInfo": {"name": "xcode-mcp-skill", "version": "1.0"},
            },
            timeout=30,
        )
        self.notify("notifications/initialized", {})

    def _read_loop(self) -> None:
        for line in self.proc.stdout:
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue
            if "id" in msg:
                with self._lock:
                    self._responses[msg["id"]] = msg

    def notify(self, method: str, params: dict) -> None:
        self._send({"jsonrpc": "2.0", "method": method, "params": params})

    def _send(self, payload: dict) -> None:
        if self.proc.poll() is not None:
            raise RuntimeError(f"xcrun mcpbridge exited with {self.proc.returncode}")
        self.proc.stdin.write(json.dumps(payload) + "\n")
        self.proc.stdin.flush()

    def call(self, method: str, params: dict, timeout: float | None = None):
        with self._lock:
            self._id += 1
            req_id = self._id
        self._send({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params})
        deadline = time.monotonic() + (timeout or self.timeout)
        while time.monotonic() < deadline:
            with self._lock:
                msg = self._responses.pop(req_id, None)
            if msg is not None:
                if "error" in msg:
                    raise RuntimeError(json.dumps(msg["error"]))
                return msg.get("result") or {}
            if self.proc.poll() is not None:
                raise RuntimeError("xcrun mcpbridge closed stdout")
            time.sleep(0.05)
        raise TimeoutError(f"MCP {method} timed out")

    def tool(self, name: str, arguments: dict | None = None, timeout: float | None = None) -> dict:
        return self.call("tools/call", {"name": name, "arguments": arguments or {}}, timeout=timeout)

    def tools(self) -> list[dict]:
        return self.call("tools/list", {}).get("tools", [])

    def open_workspace(self, path: str) -> dict:
        res = self.tool("XcodeOpenWorkspace", {"path": os.path.abspath(path)}, timeout=60)
        return self.unwrap(res)

    def start_device_session(self, device: str, session: str) -> str:
        res = self.tool(
            "DeviceInteractionStartSession",
            {"deviceIdentifier": device, "sessionIdentifier": session},
            timeout=90,
        )
        data = self.unwrap(res)
        key = data.get("interactionSessionKey")
        if not key:
            raise RuntimeError(f"No interactionSessionKey in response: {data}")
        return key

    def synthesize(self, key: str, command: str = "", bundle_id: str | None = None) -> dict:
        args = {"interactSessionKey": key, "interactionCommand": command}
        if bundle_id:
            args["activationBundleId"] = bundle_id
        res = self.tool("DeviceInteractionSynthesize", args, timeout=90)
        return self.unwrap(res)

    def end_device_session(self, key: str) -> None:
        self.tool("DeviceInteractionEndSession", {"interactionSessionKey": key}, timeout=30)

    @staticmethod
    def unwrap(res: dict) -> dict:
        if res.get("isError"):
            texts = [c.get("text", "") for c in res.get("content", []) if c.get("type") == "text"]
            raise RuntimeError("\n".join(texts) or json.dumps(res))
        if isinstance(res.get("structuredContent"), dict):
            return res["structuredContent"]
        for c in res.get("content", []):
            if c.get("type") == "text":
                try:
                    return json.loads(c["text"])
                except (json.JSONDecodeError, TypeError):
                    return {"text": c.get("text", "")}
        return res

    def close(self) -> None:
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()

    def __enter__(self) -> "MCPBridge":
        return self

    def __exit__(self, *_args) -> None:
        self.close()


def print_hierarchy_summary(data: dict, keywords: list[str]) -> None:
    print(f"applicationState: {data.get('applicationState')}")
    if data.get("screenshotPath"):
        print(f"screenshotPath: {data['screenshotPath']}")
    hp = data.get("hierarchyPath")
    if not hp or not os.path.exists(hp):
        return
    print(f"hierarchyPath: {hp}")
    with open(hp, encoding="utf-8") as f:
        for line in f:
            if not keywords or any(k.lower() in line.lower() for k in keywords):
                print(" ", line.rstrip())


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_list = sub.add_parser("list", help="List Xcode MCP tools")
    p_list.add_argument("filter", nargs="?", default="")

    p_schema = sub.add_parser("schema", help="Print one tool's input schema")
    p_schema.add_argument("tool")

    p_call = sub.add_parser("call", help="Call any Xcode MCP tool with JSON arguments")
    p_call.add_argument("tool")
    p_call.add_argument("json_args", nargs="?", default="{}")

    p_ws = sub.add_parser("open-workspace", help="Open .xcodeproj/.xcworkspace (requests approval)")
    p_ws.add_argument("path")

    p_ds = sub.add_parser("device-start", help="Start a device interaction session")
    p_ds.add_argument("device", help="Simulator/device UDID or name")
    p_ds.add_argument("session", help="Unique Title Case session name")
    p_ds.add_argument("--workspace", help="Open this project first (required on first use)")

    p_syn = sub.add_parser("synth", help="Synthesize an interaction or capture hierarchy")
    p_syn.add_argument("key", help="interactionSessionKey")
    p_syn.add_argument("command", nargs="?", default="", help="e.g. 't 100 200', 'b h', or '' to capture")
    p_syn.add_argument("--activate", help="Bundle ID to activate before interacting")
    p_syn.add_argument("--grep", action="append", default=[], help="Only print hierarchy lines matching keyword")

    p_de = sub.add_parser("device-stop", help="End a device interaction session")
    p_de.add_argument("key")

    args = parser.parse_args()
    with MCPBridge() as mcp:
        if args.cmd == "list":
            for t in mcp.tools():
                if args.filter.lower() in t["name"].lower():
                    print(f"{t['name']}: {t.get('description', '').splitlines()[0] if t.get('description') else ''}")
        elif args.cmd == "schema":
            for t in mcp.tools():
                if t["name"] == args.tool:
                    print(json.dumps(t.get("inputSchema", {}), indent=2))
                    return 0
            print(f"Tool not found: {args.tool}", file=sys.stderr)
            return 1
        elif args.cmd == "call":
            print(json.dumps(mcp.unwrap(mcp.tool(args.tool, json.loads(args.json_args))), indent=2))
        elif args.cmd == "open-workspace":
            print(json.dumps(mcp.open_workspace(args.path), indent=2))
        elif args.cmd == "device-start":
            if args.workspace:
                mcp.open_workspace(args.workspace)
            key = mcp.start_device_session(args.device, args.session)
            print(key)
        elif args.cmd == "synth":
            data = mcp.synthesize(args.key, args.command, args.activate)
            print_hierarchy_summary(data, args.grep)
        elif args.cmd == "device-stop":
            mcp.end_device_session(args.key)
            print("Session stopped")
    return 0


if __name__ == "__main__":
    sys.exit(main())
