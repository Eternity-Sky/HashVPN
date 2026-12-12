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

# GROUP_AND_C2C_MESSAGE — group chat + C2C message events.
INTENTS = 1 << 25


def get_token():
    req = urllib.request.Request(
        "https://bots.qq.com/app/getAppAccessToken",
        data=json.dumps({"appId": APP_ID, "clientSecret": APP_SECRET}).encode(),
        headers={"content-type": "application/json"},
    )
    return json.load(urllib.request.urlopen(req))["access_token"]


def identify(ws, token):
    ws.send(json.dumps({
        "op": 2,
        "d": {"token": f"QQBot {token}", "intents": INTENTS},
    }))


def run():
    token = get_token()
    ws = websocket.create_connection(
        "wss://api.sgroup.qq.com/websocket", timeout=90)
    hello = json.loads(ws.recv())
    heartbeat_ms = hello["d"]["heartbeat_interval"]
    identify(ws, token)

    session_id = None
    last_hb = 0.0
    print("connected, listening for group events (Ctrl+C to quit)...")
    while True:
        if time.time() - last_hb > heartbeat_ms / 1000:
            try:
                ws.send(json.dumps({"op": 1, "d": session_id}))
            except Exception:
                return
            last_hb = time.time()
        raw = ws.recv()
        if not raw:
            print("connection closed by server")
            return
        msg = json.loads(raw)
        op = msg.get("op")
        if op == 10:
            last_hb = 0.0
            continue
        if op == 0:
            t = msg.get("t", "")
            d = msg.get("d") or {}
            if t == "READY" and isinstance(d, dict):
                session_id = d.get("session_id", session_id)
                print("ready, session:", session_id)
                continue
            gid = d.get("group_openid") or ""
            print(f"event={t} group_openid={gid} "
                  f"raw={json.dumps(d, ensure_ascii=False)[:400]}")
            if gid:
                print(f"\n>>> group_openid = {gid}\n")
        elif op == 7:
            print("server asked reconnect")
            return
        elif op == 9:
            print("invalid session — full reconnect")
            return
        elif op == 11:
            pass  # heartbeat ack


def main():
    while True:
        try:
            run()
        except Exception as e:
            print("disconnected:", e)
        print("reconnecting in 3s...")
        time.sleep(3)


if __name__ == "__main__":
    main()
