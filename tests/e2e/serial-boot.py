#!/usr/bin/env python3
"""serial-boot.py socket log passphrase — answer the passphrase questions of a cold start.

Reads what the serial console has written to its log, from the beginning: GRUB asks
sooner than anybody can connect to the socket. Ends when runit starts the services:
the root is mounted by then. Prints who asked, in order: "grub"
(Enter passphrase for hd0,...) and "initramfs" (Password (/dev/...)).
"""
import re
import socket
import sys
import time

ASKS = re.compile(rb"(Enter passphrase for |Password \(/dev/)[^\r\n]*?\)?: ?")


def main():
    path, log, passphrase = sys.argv[1:]
    s = socket.socket(socket.AF_UNIX)
    s.connect(path)
    s.setblocking(False)
    out = open(log, "rb")
    buf, asked, end = b"", [], time.time() + 300
    while time.time() < end:
        time.sleep(0.5)
        try:                      # not read, it would fill up and stop the console
            while s.recv(65536):
                pass
        except BlockingIOError:
            pass
        buf = re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", buf + out.read())
        m = ASKS.search(buf)
        if m:
            asked.append("grub" if m.group(1).startswith(b"Enter") else "initramfs")
            buf = buf[m.end():]
            time.sleep(1)
            for c in passphrase + "\r":
                s.sendall(c.encode())
                time.sleep(0.05)
        elif b"enter stage: /etc/runit/2" in buf:
            break
    print(" ".join(asked) or "nobody")
    sys.exit(0 if time.time() < end else 1)


main()
