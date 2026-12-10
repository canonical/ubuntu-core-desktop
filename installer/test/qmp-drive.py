#!/usr/bin/env python3
"""Drive a QEMU VM over QMP: screendump / send-key / type text.

Usage:
  qmp-drive.py <qmp.sock> shot <out.png>
  qmp-drive.py <qmp.sock> key <qcode> [<qcode> ...]   # e.g. key ret
  qmp-drive.py <qmp.sock> type <text>                 # types ascii text
  qmp-drive.py <qmp.sock> keyseq <qcode> <n> <qcode> <n> ...  # repeat keys

Common qcodes: ret, spc, esc, tab, down, up, left, right, a-z, 0-9, minus,
equal, kp_enter, f1-f12.
"""
import json
import os
import socket
import sys
import time


HOLD_MS = 30
PACE = HOLD_MS / 1000 + 0.05


def key(keys):
    return ("send-key", {"keys": keys, "hold-time": HOLD_MS})


def qmp(sock_path, *commands):
    s = socket.socket(socket.AF_UNIX)
    s.connect(sock_path)
    f = s.makefile("rw")

    def recv():
        while True:
            line = f.readline()
            if not line:
                raise RuntimeError("eof")
            msg = json.loads(line)
            if "event" in msg:
                continue
            return msg

    recv()  # greeting
    f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n")
    f.flush()
    recv()

    results = []
    for cmd, args in commands:
        f.write(json.dumps({"execute": cmd, "arguments": args}) + "\n")
        f.flush()
        results.append(recv())
        # pacing: send-key returns at once and releases the key HOLD_MS
        # later; the next press must come after that release, or a
        # repeated key (keyseq down 5) is merged and silently dropped
        time.sleep(PACE)
    s.close()
    return results


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    sock = sys.argv[1]
    op = sys.argv[2]
    cmds = []
    if op == "shot":
        # QEMU resolves the name against ITS working directory
        cmds.append(("screendump", {"filename": os.path.abspath(sys.argv[3]),
                                    "format": "png"}))
    elif op == "key":
        for k in sys.argv[3:]:
            cmds.append(key([{"type": "qcode", "data": k}]))
    elif op == "type":
        # ch -> (shift?, qcode); one send-key event per character so
        # modifier combos arrive intact (see qmp() pacing for drops)
        plain = {" ": ("", "spc"), "-": ("", "minus"), "=": ("", "equal"),
                 ".": ("", "dot"), "/": ("", "slash"), ",": ("", "comma"),
                 "*": ("", "asterisk"), ";": ("", "semicolon"),
                 "|": ("shift", "backslash"), "\\": ("", "backslash"),
                 "_": ("shift", "minus"), ">": ("shift", "dot"),
                 "<": ("shift", "comma"), "?": ("shift", "slash"),
                 "!": ("shift", "1"), "@": ("shift", "2"),
                 "#": ("shift", "3"), "$": ("shift", "4"),
                 "%": ("shift", "5"), "&": ("shift", "6"),
                 "(": ("shift", "9"), ")": ("shift", "0"),
                 ":": ("shift", "semicolon"), "+": ("shift", "equal"),
                 "'": ("", "apostrophe"), '"': ("shift", "apostrophe"),
                 "`": ("", "grave_accent"), "~": ("shift", "grave_accent"),
                 "[": ("", "bracket_left"), "]": ("", "bracket_right"),
                 "{": ("shift", "bracket_left"), "}": ("shift", "bracket_right"),
                 "^": ("shift", "6")}
        for ch in sys.argv[3]:
            if ch in plain:
                mod, q = plain[ch]
            elif ch.isalnum():
                mod, q = ("shift", ch.lower()) if ch.isupper() else ("", ch.lower())
            else:
                sys.exit(f"no qcode for {ch!r}")
            keys = []
            if mod:
                keys.append({"type": "qcode", "data": mod})
            keys.append({"type": "qcode", "data": q})
            cmds.append(key(keys))
    elif op == "keyseq":
        rest = sys.argv[3:]
        for i in range(0, len(rest), 2):
            q, n = rest[i], int(rest[i + 1])
            for _ in range(n):
                cmds.append(key([{"type": "qcode", "data": q}]))
    else:
        sys.exit(__doc__)

    for res in qmp(sock, *cmds):
        if "error" in res:
            print(json.dumps(res["error"]), file=sys.stderr)
            sys.exit(1)
    print("ok")


if __name__ == "__main__":
    main()
