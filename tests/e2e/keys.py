#!/usr/bin/env python3
"""keys.py [-t seconds] [-u regex [-d seconds] [-x command]] -k 'regex=keys'... -- command...

Answers dialogs.

Runs a command on a pseudo-terminal and types an answer whenever its text shows
up. In keys, \\r is Enter and \\e is Esc. Ends when the command does (its exit
code) or when the -u text appears (0); 124 when the time is up. Ending hangs up on the
command; -x runs a shell command just before that, and -d lets everything go on for a
while first. Prints the output without escape sequences.
"""
import argparse
import os
import pty
import re
import select
import signal
import struct
import subprocess
import sys
import time
import fcntl
import termios

# What a terminal is asked before a window is drawn, and what a real one answers: the
# colours, the place of the cursor, what it is. Without an answer gum waits 5 s for every
# box, and starts waiting again with every key: the last window of an installation, with
# Enter sent again and again, never came.
ANSWERS = {b"]10": b"\x1b]10;rgb:ffff/ffff/ffff\x1b\\", b"]11": b"\x1b]11;rgb:0000/0000/0000\x1b\\",
           b"[6n": b"\x1b[1;1R", b"[c": b"\x1b[?62c", b"[0c": b"\x1b[?62c"}
QUESTION = re.compile(rb"\x1b(?:(\]1[01]);\?(?:\x07|\x1b\\)|(\[6n|\[0?c))")
# The rest of it comes with the next read
CUT = re.compile(rb"\x1b(\[[0-9;?<>=]*[ -/]*|\][^\x07\x1b]{0,60}\x1b?)?\Z")
ESCAPES = re.compile(rb"\x1b(\[[0-9;?<>=]*[ -/]*[@-~]|\][^\x07\x1b]*(\x07|\x1b\\)|[@-_=>])|\r")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-t", type=int, default=120)
    ap.add_argument("-u")
    ap.add_argument("-d", type=float, default=0)
    ap.add_argument("-x")
    ap.add_argument("-k", action="append", default=[])
    ap.add_argument("command", nargs="+")
    a = ap.parse_args()
    keys = []
    for k in a.k:
        pattern, _, answer = k.rpartition("=")
        keys.append((re.compile(pattern.encode()), answer.replace("\\r", "\r").replace("\\e", "\x1b").encode()))
    until = re.compile(a.u.encode()) if a.u else None

    pid, fd = pty.fork()
    if pid == 0:
        os.execvp(a.command[0], a.command)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 45, 110, 0, 0))

    seen, end, code = b"", time.time() + a.t, 124
    entered = 0  # when Enter was sent and nothing has come back since
    # A text box redraws itself with every blink of its cursor: the same text over
    # and over is as good as silence
    recent, changed = [], time.time()
    found = 0
    tail = b""
    while time.time() < end:
        if found and time.time() - found >= a.d:
            if a.x:
                subprocess.run(a.x, shell=True, check=True)
            code = 0
            break
        if select.select([fd], [], [], 0.7)[0]:
            try:
                data = os.read(fd, 65536)
            except OSError:
                data = b""
            if not data:
                code = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
                break
            data = tail + data
            cut = CUT.search(data)
            data, tail = (data[:cut.start()], data[cut.start():]) if cut else (data, b"")
            for question in QUESTION.finditer(data):
                os.write(fd, ANSWERS[question.group(1) or question.group(2)])
            text = ESCAPES.sub(b"", data)
            sys.stdout.buffer.write(text)
            sys.stdout.flush()
            seen += text
            if text.strip():  # not just the echo of our own Enter
                if text.strip() not in recent:
                    recent, changed, entered = (recent + [text.strip()])[-4:], time.time(), 0
            if until and not found and until.search(seen):
                found = time.time()
            if found:
                continue
            if time.time() - changed < 1.5:
                continue
        # Quiet for a moment: the dialog is drawn and waits
        if entered and time.time() - entered > 3:
            # The installer drops keys pressed before a dialog is ready
            os.write(fd, b"\r")
            entered = time.time()
        for pattern, answer in keys:
            if pattern.search(seen):
                seen, recent, changed = b"", [], time.time()
                for c in answer:          # one by one, like a person
                    os.write(fd, bytes([c]))
                    time.sleep(0.03)
                entered = time.time() if answer == b"\r" else 0
                break
    if code in (0, 124):
        try:
            os.kill(pid, signal.SIGHUP)
        except ProcessLookupError:
            pass
    sys.exit(code)


main()
