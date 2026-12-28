#!/usr/bin/env python3
"""konsola.py gniazdo klucz.pub użytkownik hasło — wpuść klucz SSH na live ISO.

Live ISO ma SSH wyłączone albo tylko na hasło. Skrypt loguje się na konsoli
szeregowej maszyny, zapisuje klucz i włącza sshd (runit na Voidzie, systemd
gdzie indziej).
"""
import socket
import sys
import time


class Konsola:
    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.connect(path)
        self.sock.settimeout(1)
        self.buf = b""

    def czekaj(self, wzor, limit):
        koniec = time.time() + limit
        while time.time() < koniec:
            if wzor in self.buf:
                return
            try:
                self.buf += self.sock.recv(65536)
            except socket.timeout:
                pass
        sys.exit("konsola: nie pojawiło się %r; ostatnio:\n%s"
                 % (wzor, self.buf[-600:].decode(errors="replace")))

    def pisz(self, tekst):
        self.buf = b""
        self.sock.sendall(tekst.encode() + b"\n")


def main():
    if len(sys.argv) != 5:
        sys.exit(__doc__)
    path, klucz, user, haslo = sys.argv[1:]
    with open(klucz, encoding="ascii") as f:
        pub = f.read().strip()
    k = Konsola(path)
    # Enter wywołuje zaproszenie, gdy pojawiło się przed podłączeniem
    for _ in range(40):
        k.sock.sendall(b"\n")
        try:
            k.buf += k.sock.recv(65536)
        except socket.timeout:
            pass
        if b"login:" in k.buf:
            break
        time.sleep(1)
    k.czekaj(b"login:", 60)
    k.pisz(user)
    k.czekaj(b"assword:", 20)
    k.pisz(haslo)
    k.czekaj(b"# ", 20)
    # Znacznik rozcięty cudzysłowem: echo wpisywanego polecenia go nie zawiera
    k.pisz('mkdir -p /root/.ssh && chmod 700 /root/.ssh && echo "%s" > /root/.ssh/authorized_keys; '
           'if [ -d /etc/sv/sshd ]; then ln -sf /etc/sv/sshd /var/service/; '
           'else systemctl start sshd || systemctl start ssh; fi; echo KLUCZ_"GOTOWY"' % pub)
    k.czekaj(b"KLUCZ_GOTOWY", 30)


if __name__ == "__main__":
    main()
