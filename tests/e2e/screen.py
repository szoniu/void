#!/usr/bin/env python3
"""screen.py type 'text'      types it on the keyboard of the machine, \\n is Enter
screen.py key ctrl-alt-f2    one combination (QEMU key names)
screen.py shot name.png      picture of the screen, saved in $VM_DIR

The machine is the one started by vm.sh; nothing but its QMP socket is used, so it works
at the boot loader and at the login screen as well.
"""
import json
import os
import socket
import sys
import time

VM_DIR = os.environ.get("VM_DIR", os.path.expanduser("~/vm/void"))
SHIFTED = dict(zip('!@#$%^&*()_+{}|:"<>?~', "1234567890-=[]\\;',./`"))
NAMES = {" ": "spc", "-": "minus", "=": "equal", "[": "bracket_left", "]": "bracket_right", "\\": "backslash",
         ";": "semicolon", "'": "apostrophe", ",": "comma", ".": "dot", "/": "slash", "`": "grave_accent",
         "\n": "ret", "\t": "tab"}


class Machine:
    def __init__(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect(os.path.join(VM_DIR, "qmp.sock"))
        self.file = self.sock.makefile("rw")
        self.file.readline()  # greeting
        self.call("qmp_capabilities")

    def call(self, command, **arguments):
        self.file.write(json.dumps({"execute": command, "arguments": arguments}) + "\n")
        self.file.flush()
        while True:
            answer = json.loads(self.file.readline())
            if "error" in answer:
                sys.exit("screen.py: %s" % answer["error"]["desc"])
            if "return" in answer:
                return answer["return"]

    def press(self, *names):
        self.call("send-key", keys=[{"type": "qcode", "data": n} for n in names])
        time.sleep(0.08)


def keys_of(char):
    if char in SHIFTED or char.isupper():
        char = SHIFTED.get(char, char.lower())
        return ["shift", NAMES.get(char, char)]
    return [NAMES.get(char, char)]


def main():
    if len(sys.argv) != 3 or sys.argv[1] not in ("type", "key", "shot"):
        sys.exit(__doc__)
    what, value = sys.argv[1:]
    machine = Machine()
    if what == "type":
        for char in value.replace("\\n", "\n"):
            machine.press(*keys_of(char))
    elif what == "key":
        machine.press(*value.split("-"))
    else:
        machine.call("screendump", filename=os.path.join(VM_DIR, os.path.basename(value)), format="png")


main()
