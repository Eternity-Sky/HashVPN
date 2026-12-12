#!/usr/bin/env python3
"""One-shot QQ bot gateway listener — prints group_openid values.

Usage: python tool/qq_listen.py <APP_ID> <APP_SECRET>

1. Get the bot added to the group (群主/管理员添加).
2. In the group, @ the bot or send any message the bot can see.
3. This script prints the group_openid from the event — paste it into
   the QQ_GROUP_OPENID repo secret.

Requires: pip install websocket-client
"""
import json
import sys
import time
import urllib.request

import websocket

APP_ID = sys.argv[1]
APP_SECRET = sys.argv[2]


def get_token():
    req = urllib.request.Request(
        "https://bots.qq.com/app/getAppAccessToken",
        data=json.dumps({"appId": APP_ID, "clientSecret": APP_SECRET}).encode(),
        headers={"content-type": "application/json"},
    )
    return json.load(urllib.request.urlopen(req))["access_token"]


def main():
    token = get_token()
    ws = websocket.create_connection(
        "wss://api.sgroup.qq.com/websocket", timeout=60)
    hello = json.loads(ws.recv())
    heartbeat_ms = hello["d"]["heartbeat_interval"]

    ws.send(json.dumps({
        "op": 2,
        "d": {
            "token": f"QQBot {token}",
            "intents": (1 << 12) | (1 << 15) | (1 << 25) | (1 << 26) | (1 << 27) | (1 << 30),
        },
    }))
    session_id = None
    last_hb = 0
    print("connected, listening for group events (Ctrl+C to quit)...")
    while True:
        if time.time() - last_hb > heartbeat_ms / 1000:
            ws.send(json.dumps({"op": 1, "d": session_id}))
            last_hb = time.time()
        msg = json.loads(ws.recv())
        op = msg.get("op")
        if op == 10:  # hello again -> heartbeat immediately
            last_hb = 0
            continue
        if op == 0:
            t = msg.get("t", "")
            d = msg.get("d", {})
            gid = d.get("group_openid") or d.get("id") or ""
            print(f"event={t} group_openid={gid} raw={json.dumps(d)[:400]}")
            if t in ("GROUP_ADD_ROBOT", "GROUP_MSG_RECEIVE",
                     "GROUP_AT_MESSAGE_CREATE") and gid:
                print(f"\n>>> group_openid = {gid}\n")
        elif op == 7:  # reconnect
            print("server asked reconnect")
            break
        elif op == 9:  # invalid session
            print("invalid session, re-identifying")
            ws.send(json.dumps({
                "op": 2,
                "d": {"token": f"QQBot {token}",
                      "intents": (1 << 12) | (1 << 15) | (1 << 25) | (1 << 26) | (1 << 27) | (1 << 30)},
            }))
        session_id = msg.get("d", {}).get("session_id", session_id) \
            if isinstance(msg.get("d"), dict) else session_id


if __name__ == "__main__":
    main()
