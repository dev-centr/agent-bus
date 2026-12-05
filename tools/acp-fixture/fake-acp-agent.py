#!/usr/bin/env python3
"""A stand-in ACP agent for offline end-to-end checks of agent-bus.

It speaks just enough ACP over stdio: initialize, session/new, session/load
(replays one history chunk), session/list, session/prompt (one tool call, one permission
request, a text answer), and session/cancel. A prompt that contains the word
"quota" answers like a spent usage window. A prompt that contains "sleep"
never finishes until session/cancel arrives.
"""
import json
import sys

pending_prompt = None
next_agent_id = 1000


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def update(session_id, payload):
    send({"jsonrpc": "2.0", "method": "session/update",
          "params": {"sessionId": session_id, "update": payload}})


def chunk(session_id, text):
    update(session_id, {"sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": text}})


print("fake-acp-agent ready", file=sys.stderr, flush=True)
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    method = msg.get("method")
    params = msg.get("params") or {}
    if method is None:
        # The client's answer to our permission request.
        outcome = msg.get("result", {}).get("outcome", {})
        sid, rid = pending_prompt
        chunk(sid, "permission=" + outcome.get("optionId", outcome.get("outcome", "?")) + ". Done.")
        send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
        pending_prompt = None
        continue
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": msg["id"], "result": {
            "protocolVersion": 1,
            "agentCapabilities": {"loadSession": True},
            "agentInfo": {"name": "fake-acp-agent", "version": "1.0.0"},
            "authMethods": []}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": msg["id"], "result": {"sessionId": "fake-session-1"}})
    elif method == "session/load":
        chunk(params["sessionId"], "old history that must not be printed")
        send({"jsonrpc": "2.0", "id": msg["id"], "result": None})
    elif method == "session/prompt":
        sid = params["sessionId"]
        text = params["prompt"][0]["text"]
        if "quota" in text:
            chunk(sid, "You have reached your usage limit for this window.")
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {"stopReason": "end_turn"}})
            continue
        if "sleep" in text:
            pending_prompt = (sid, msg["id"])
            continue
        update(sid, {"sessionUpdate": "tool_call", "toolCallId": "t1", "title": "Run tests", "status": "pending"})
        chunk(sid, "Resumed " + sid + ". ")
        pending_prompt = (sid, msg["id"])
        next_agent_id += 1
        send({"jsonrpc": "2.0", "id": next_agent_id, "method": "session/request_permission",
              "params": {"sessionId": sid, "toolCall": {"toolCallId": "t1"},
                         "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"},
                                     {"optionId": "reject", "name": "Reject", "kind": "reject_once"}]}})
    elif method == "session/list":
        send({"jsonrpc": "2.0", "id": msg["id"], "result": {"sessions": [
            {"sessionId": "fake-session-1", "cwd": params.get("cwd", ""), "title": "Fixture session"}]}})
    elif method == "session/cancel":
        if pending_prompt:
            sid, rid = pending_prompt
            send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}})
            pending_prompt = None
    elif "id" in msg:
        send({"jsonrpc": "2.0", "id": msg["id"], "error": {"code": -32601, "message": "no " + method}})
