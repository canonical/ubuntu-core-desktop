#!/usr/bin/env python3
"""Log in on a QEMU serial console and dump guest-side diagnostics.

Used by the arm64 boot gate: when SSH never comes up, the serial
console is the only channel left, and the guest state (addresses,
listening sockets, failed units, journal) is what distinguishes "no
DHCP lease" from "sshd not listening" from "the guest is starved".

The QEMU serial device must be a unix socket chardev, e.g.

    -chardev socket,id=ser0,path=serial.sock,server=on,wait=off,logfile=serial.log
    -serial chardev:ser0

so that this client can attach while QEMU still logs everything to
serial.log.

Usage: serial-diag.py SOCKET PASSWORD [USER] [TIMEOUT]

Exit status is 0 when the login and every command completed, 1 when a
step timed out (the partial output is still printed).
"""

import re
import socket
import sys
import time

sock_path = sys.argv[1]
password = sys.argv[2]
user = sys.argv[3] if len(sys.argv) > 3 else "root"
timeout = float(sys.argv[4]) if len(sys.argv) > 4 else 180.0

s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect(sock_path)

buf = b""


def drain(seconds):
    """Read whatever arrives for `seconds`, appending to buf."""
    global buf
    end = time.time() + seconds
    while time.time() < end:
        try:
            chunk = s.recv(65536)
        except socket.timeout:
            continue
        except OSError:
            return
        if not chunk:
            return
        buf += chunk
        end = time.time() + 2  # keep reading while data flows


def wait_for(pattern, limit=None, tail=None):
    """Read until `pattern` (bytes) appears in buf; return True/False.

    With `tail`, only the last `tail` bytes are searched: prompts must
    match the live end of the console, not journal text that scrolled
    past (the image forwards journal errors to the console, and lines
    such as "pam_unix(login:session)" contain "login:").
    """
    global buf
    deadline = time.time() + (limit if limit is not None else timeout)
    rx = re.compile(pattern)

    def found():
        haystack = buf[-tail:] if tail else buf
        return rx.search(haystack) is not None

    while time.time() < deadline:
        if found():
            return True
        drain(2)
    return found()


def send(text):
    s.sendall(text.encode())


def flush_buf():
    """Print what has accumulated and reset the buffer."""
    global buf
    text = buf.decode("utf-8", "replace")
    buf = b""
    sys.stdout.write(text)
    sys.stdout.flush()


def run(cmd):
    send('echo "__BEGIN__"\n')
    send(cmd + "\n")
    send('echo "__END__"\n')
    ok = wait_for(rb"__END__")
    flush_buf()
    return ok


# Wake the console and wait for a login prompt (or an existing shell,
# when a previous diagnostic run left the session logged in). A getty
# that is already waiting prints the prompt on the first newline.
state = None
for _ in range(6):
    send("\r")
    if wait_for(rb"login:", 20, tail=400):
        state = "login"
        break
    if wait_for(rb"[#$] ", 5, tail=400):
        state = "shell"
        break
if state is None:
    print("DIAG: no login prompt or shell on the serial console", flush=True)
    flush_buf()
    sys.exit(1)

if state == "login":
    send(user + "\r")
    if not wait_for(rb"[Pp]assword:", 30, tail=400):
        print("DIAG: no password prompt after sending the user name",
              flush=True)
        flush_buf()
        sys.exit(1)

    send(password + "\r")
    if not wait_for(rb"[#$] ", 120, tail=400):
        print("DIAG: login did not reach a shell prompt", flush=True)
        flush_buf()
        sys.exit(1)
flush_buf()

# systemctl and journalctl page their output when stdout is a tty; the
# 2026-12-10 run lost the whole journal because `systemctl --failed`
# opened less and the next command was typed into it.
send("export SYSTEMD_PAGER=cat PAGER=cat SYSTEMD_COLORS=0 LESS=FRX\n")
if not wait_for(rb"[#$] ", 30, tail=400):
    print("DIAG: could not disable pagers", flush=True)
flush_buf()

commands = [
    "id; uname -a; cat /proc/cmdline",
    "ip -br addr; echo; ip route",
    "ip -br link; ip -4 addr",
    "cat /etc/netplan/*.yaml 2>/dev/null",
    "ss -ltnp",
    "systemctl is-system-running; systemctl --failed --no-pager --no-legend",
    "systemctl status ssh.socket ssh.service --no-pager -l | head -60",
    "systemctl status snap.network-manager.networkmanager "
    "--no-pager -l | head -40",
    "journalctl -b --no-pager -u ssh.socket -u ssh.service "
    "-u NetworkManager -u snap.network-manager.networkmanager "
    "-u systemd-networkd | tail -150",
    'journalctl -b --no-pager | grep -iE "dhcp|enp0s|eth0|link is|carrier"'
    " | tail -80",
    "snap run network-manager.nmcli device status 2>&1 | head -20",
    "snap run network-manager.nmcli connection show 2>&1 | head -20",
    "journalctl -b --no-pager -u gdm | tail -80",
    'journalctl -b --no-pager | grep -iE "gnome-shell|initial-setup|SEGV|status=11|core-dump|SEGV" | tail -80',
    "journalctl -k --no-pager | grep -iE 'gnome-shell|segfault|unhandled' | tail -40",
    # First-session / provd evidence: on a failure this list is what
    # gets uploaded (the pass diag never runs), so it must carry the
    # same user-unit and socket-path commands. Without them the
    # "Session never registered" + stale desktop-provision path
    # failure could not be diagnosed from the artifacts.
    'timeout 120 journalctl -b --no-pager | grep -aE -B4 -A25 '
    '"Failed to start org.gnome.Shell@initial-setup|Failed to start '
    'dbus.service" | head -300',
    "journalctl -b --no-pager "
    "_SYSTEMD_USER_UNIT=org.gnome.Shell@initial-setup.service "
    "| tail -150",
    'journalctl -b --no-pager -p warning | grep -av "provd" | tail -200',
    "ls -la /run/gdm3/home/ 2>&1; "
    "ls -la /run/gdm3/home/gnome-initial-setup*/desktop-provision 2>&1",
    'pgrep -ax ubuntu_init; pgrep -af "[u]buntu_init"',
    "ls -la /var/lib/systemd/coredump 2>/dev/null | tail -10",
    "coredumpctl list --no-pager 2>&1 | tail -20",
    "coredumpctl info --no-pager 2>&1 | head -150",
    "journalctl -b --no-pager | tail -150",
]

rc = 0
for cmd in commands:
    print(f"\n===== {cmd}\n", flush=True)
    if not run(cmd):
        print("DIAG: command timed out", flush=True)
        rc = 1
        break

sys.exit(rc)
