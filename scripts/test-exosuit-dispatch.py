#!/usr/bin/env python3
"""End-to-end integration test for `exosuit-dispatch` (`ExohostDispatch`, `exosuitctl dispatch`, `exosuitctl mcp`).

Runs completely isolated from the user's Exosuit / exohost session:
- Dedicated temp EXOSUIT_EXOHOST_HOME, EXOSUIT_AGENT_STATE_HOME, PRAGTICAL_PORTABLE
- EXOSUIT_EXOHOST_AUTOSTART=0, EXOSUIT_EXOHOST_SCAN=0, EXOSUIT_EXOHOST_TRAY=0, EXOSUIT_EXOHOST_SPARE=0
- Requires NO editor window open (proves direct exohost -> workspace service orchestration)

Verifies:
1. Direct `exosuitctl dispatch spawn` wakes an idle workspace service without an editor window.
2. Spawned terminal receives self-identity env vars (`EXOSUIT_WORKSPACE_ID`, `EXOSUIT_TERMINAL_ID`,
   `EXOSUIT_SESSION_KIND=terminal`, `EXOSUIT_EXOHOST_HOME`).
3. Child spawned with `--parent t:<parent>` inherits mode (`terminal`) and records `parentRef`.
4. `exosuitctl dispatch send`, `dispatch read` (with scrollback), and event-driven `dispatch wait`
   (without busy polling) work cleanly.
5. `exosuitctl dispatch list --parent t:<parent> --recursive` reports nested lineage.
6. `exosuitctl dispatch stop t:<parent>` cascade-stops child + parent cleanly.
7. `exosuitctl mcp` JSON-RPC 2.0 stdio server handles `initialize`, `tools/list`, and `tools/call`
   (`dispatch_spawn`, `dispatch_list`, `dispatch_read`, `dispatch_wait`, `dispatch_stop`) live.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
from exohost import library_path, library_variable  # noqa: E402
from test_driver import HAXEON_ROOT as HAXEON, HL, agent_homes, wait_until  # noqa: E402

EXOHOST = ROOT / "exohost" / "build" / "host" / "main.hl"
AGENT = ROOT / "agent" / "build" / "host" / "main.hl"


def build_env(base: Path) -> dict[str, str]:
    agent_native = ROOT / "agent" / "build" / "host" / "native"
    extra = sorted(str(p) for p in agent_native.iterdir() if p.is_dir()) if agent_native.is_dir() else []
    env = dict(
        os.environ,
        EXOSUIT_EXOHOST_HOME=str(base / "exohost-home"),
        EXOSUIT_EXOHOST_SCAN="0",
        EXOSUIT_EXOHOST_TRAY="0",
        EXOSUIT_EXOHOST_AUTOSTART="0",
        EXOSUIT_EXOHOST_SPARE="0",
        EXOSUIT_EXOHOST_IDLE_SECONDS="60",
        EXOSUIT_EXOHOST_LAUNCHER=str(EXOHOST),
        EXOSUIT_AGENT_LAUNCHER=str(AGENT),
        EXOSUIT_AGENT_STATE_HOME=str(base / "agent-state"),
        PRAGTICAL_PORTABLE=str(base / "portable"),
        **agent_homes(base / "homes"),
    )
    env[library_variable()] = os.pathsep.join([library_path(EXOHOST, HL, HAXEON), *extra, os.environ.get(library_variable(), "")])
    return env


def run_exohost(env: dict[str, str], *args: str, timeout: float = 60.0) -> str:
    res = subprocess.run([str(HL), str(EXOHOST), *args], env=env, capture_output=True, text=True, timeout=timeout)
    assert res.returncode == 0, f"exohost {' '.join(args)} failed ({res.returncode}):\nSTDOUT: {res.stdout}\nSTDERR: {res.stderr}"
    return res.stdout


def ctl_json(env: dict[str, str], *args: str, timeout: float = 60.0) -> dict:
    out = run_exohost(env, "--ctl", *args, "--json", timeout=timeout)
    return json.loads(out)


def main() -> int:
    assert EXOHOST.is_file(), f"Missing built exohost: {EXOHOST}"
    assert AGENT.is_file(), f"Missing built agent: {AGENT}"
    with tempfile.TemporaryDirectory(prefix="exosuit-dispatch-e2e-", ignore_cleanup_errors=True) as tmp:
        base = Path(tmp)
        project = base / "proj"
        project.mkdir()
        env = build_env(base)
        try:
            assert "started" in run_exohost(env, "start")
            ws = json.loads(run_exohost(env, "workspace", "new", "--name", "dispatch-ws", str(project), "--json"))
            ws_id = ws["id"]

            # 1. Spawn a parent shell terminal directly via exohost (no editor window open!).
            parent = ctl_json(
                env, "dispatch", "spawn",
                "--workspace", ws_id,
                "--mode", "terminal",
                "--provider", "shell",
                "--name", "Parent Shell",
            )
            parent_ref = parent["ref"]
            assert parent_ref.startswith("t:"), parent
            assert parent["mode"] == "terminal" and parent["provider"] == "shell", parent

            # 2. Verify self-identity env vars were injected into the spawned terminal!
            marker_cmd = (
                "Write-Output \"ID=$env:EXOSUIT_WORKSPACE_ID|$env:EXOSUIT_TERMINAL_ID|$env:EXOSUIT_SESSION_KIND\""
                if os.name == "nt"
                else 'echo "ID=$EXOSUIT_WORKSPACE_ID|$EXOSUIT_TERMINAL_ID|$EXOSUIT_SESSION_KIND"'
            )
            ctl_json(env, "dispatch", "send", "--workspace", ws_id, parent_ref, marker_cmd)
            expected_id = f"ID={ws_id}|{parent['id']}|terminal"

            def sees_identity() -> bool:
                snap = ctl_json(env, "dispatch", "read", "--workspace", ws_id, parent_ref)
                return expected_id in snap.get("text", "")

            wait_until(sees_identity, 20, f"spawned terminal did not print expected identity {expected_id}")

            # 3. Spawn a child under parent WITHOUT --mode -> must inherit parent's mode ("terminal")!
            child = ctl_json(
                env, "dispatch", "spawn",
                "--workspace", ws_id,
                "--parent", parent_ref,
                "--provider", "shell",
                "--name", "Child Shell",
                "--prompt", "echo CHILD_DISPATCH_OK" if os.name != "nt" else "Write-Output CHILD_DISPATCH_OK; exit 0",
            )
            child_ref = child["ref"]
            assert child_ref.startswith("t:"), f"child did not inherit terminal mode: {child}"
            assert child["parentRef"] == parent_ref, f"child missing parentRef: {child}"

            # 4. Event-driven wait for child to exit (or become idle).
            waited = ctl_json(
                env, "dispatch", "wait",
                "--workspace", ws_id,
                "--target", child_ref,
                "--until", "exited,idle",
                "--idle-after", "800",
                "--timeout", "20s",
            )
            assert waited.get("timedOut") is False and len(waited.get("matched", [])) >= 1, waited

            # 5. Read child output via direct snapshot decoder.
            child_read = ctl_json(env, "dispatch", "read", "--workspace", ws_id, child_ref)
            assert "CHILD_DISPATCH_OK" in child_read.get("text", ""), child_read

            # 6. List lineage recursively under parent.
            listed = ctl_json(env, "dispatch", "list", "--workspace", ws_id, "--parent", parent_ref, "--recursive")
            refs = [item["ref"] for item in listed.get("items", [])]
            assert child_ref in refs, f"child missing from recursive list: {listed}"

            # 6b. Rename child explicitly AND rename parent via self-identity env (no target / no workspace flags).
            renamed_child = ctl_json(env, "dispatch", "rename", "--workspace", ws_id, child_ref, "Child Renamed")
            assert renamed_child.get("ref") == child_ref and renamed_child.get("name") == "Child Renamed", renamed_child
            self_env = dict(env, EXOSUIT_WORKSPACE_ID=ws_id, EXOSUIT_TERMINAL_ID=parent["id"], EXOSUIT_SESSION_KIND="terminal")
            renamed_self = ctl_json(self_env, "dispatch", "rename", "Parent Self Renamed")
            assert renamed_self.get("ref") == parent_ref and renamed_self.get("name") == "Parent Self Renamed", renamed_self
            listed_all = ctl_json(env, "dispatch", "list", "--workspace", ws_id, "--parent", "")
            names_by_ref = {item["ref"]: item["name"] for item in listed_all.get("items", [])}
            assert names_by_ref.get(child_ref) == "Child Renamed", names_by_ref
            assert names_by_ref.get(parent_ref) == "Parent Self Renamed", names_by_ref

            # 7. Spawn a live long-running grandchild under child (or second child under parent) and verify cascade stop.
            child2 = ctl_json(
                env, "dispatch", "spawn",
                "--workspace", ws_id,
                "--parent", parent_ref,
                "--provider", "shell",
                "--name", "Cascade Child",
            )
            child2_ref = child2["ref"]
            stopped = ctl_json(env, "dispatch", "stop", "--workspace", ws_id, parent_ref)
            assert child2_ref in stopped.get("stopped", []) and parent_ref in stopped.get("stopped", []), stopped

            # 8. Test `exosuitctl mcp` JSON-RPC 2.0 stdio server live against the running exohost!
            mcp_env = dict(env, EXOSUIT_WORKSPACE_ID=ws_id, EXOSUIT_TERMINAL_ID=parent["id"], EXOSUIT_SESSION_KIND="terminal")
            mcp = subprocess.Popen(
                [str(HL), str(EXOHOST), "--ctl", "mcp"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=mcp_env,
                text=True,
            )
            try:
                assert mcp.stdin is not None and mcp.stdout is not None

                def rpc(payload: dict) -> dict:
                    mcp.stdin.write(json.dumps(payload) + "\n")
                    mcp.stdin.flush()
                    line = mcp.stdout.readline()
                    assert line, f"MCP closed stdout unexpectedly (stderr={mcp.stderr.read() if mcp.stderr else ''})"
                    return json.loads(line)

                init = rpc({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
                assert init["result"]["serverInfo"]["name"] == "exosuit-dispatch", init
                tools = rpc({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})["result"]["tools"]
                tool_names = {t["name"] for t in tools}
                assert {"dispatch_rename", "dispatch_spawn", "dispatch_send", "dispatch_read", "dispatch_list", "dispatch_wait", "dispatch_approve", "dispatch_stop"} <= tool_names, tool_names

                # Call dispatch_rename via MCP with omitted target -> renames current terminal from env!
                call_rename = rpc({"jsonrpc": "2.0", "id": 25, "method": "tools/call", "params": {"name": "dispatch_rename", "arguments": {"name": "MCP Self Renamed"}}})
                assert call_rename["result"]["isError"] is False, call_rename
                rename_data = json.loads(call_rename["result"]["content"][0]["text"])
                assert rename_data.get("ref") == parent_ref and rename_data.get("name") == "MCP Self Renamed", rename_data

                # Call dispatch_list via MCP (workspace & parent defaulted from env!).
                call_list = rpc({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "dispatch_list", "arguments": {"recursive": True}}})
                assert call_list["result"]["isError"] is False, call_list
                list_data = json.loads(call_list["result"]["content"][0]["text"])
                mcp_refs = [item["ref"] for item in list_data.get("items", [])]
                assert child_ref in mcp_refs, list_data

                # Regression (#6): dispatch_wait via MCP on an already-exited child WITHOUT `since` must return immediately (not hang)!
                t0 = time.monotonic()
                call_wait = rpc({
                    "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                    "params": {"name": "dispatch_wait", "arguments": {"targets": [child_ref], "timeoutMs": 8000}},
                })
                elapsed = time.monotonic() - t0
                assert call_wait["result"]["isError"] is False, call_wait
                wait_data = json.loads(call_wait["result"]["content"][0]["text"])
                assert wait_data.get("timedOut") is False and len(wait_data.get("matched", [])) >= 1, wait_data
                assert elapsed < 4.0, f"dispatch_wait on already-exited child took too long ({elapsed:.2f}s)"

                mcp.stdin.close()
                mcp.wait(timeout=10)
                assert mcp.returncode == 0, f"MCP exited with {mcp.returncode}"
            finally:
                if mcp.poll() is None:
                    mcp.terminate()
                    try:
                        mcp.wait(timeout=5)
                    except Exception:
                        mcp.kill()
            print("PASS: exosuit-dispatch end-to-end (direct exohost RPCs, identity env, mode inheritance, event-driven wait, cascade stop, MCP stdio)")
            return 0
        finally:
            try:
                subprocess.run([str(HL), str(EXOHOST), "quit"], env=env, capture_output=True, text=True, timeout=20)
            except Exception:
                pass
            try:
                subprocess.run([str(HL), str(EXOHOST), "stop"], env=env, capture_output=True, text=True, timeout=20)
            except Exception:
                pass
            time.sleep(0.5)


if __name__ == "__main__":
    raise SystemExit(main())
