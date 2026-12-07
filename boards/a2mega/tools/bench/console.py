# Line-mode driver for the card's telnet console: runs `:` commands in order and prints the
# replies.  usage: console.py <host> [-t secs] cmd [cmd ...]
#   console.py 192.168.232.198 "slotcap clear" "gs type CALL -151\r" "screen" slotcap
# Each argument is one console line (sent with a single \r); the wait after each line is -t
# seconds (default 1.5; `gs type` lines with a Return wait until the queue drains anyway).
# Also usable as a module: Console(host).cmd("screen") -> the reply text.
import socket, sys, time, re
class Console:
    def __init__(self, host, timeout=0.3):
        self.s = socket.create_connection((host, 23), timeout=10); self.s.settimeout(timeout)
        self.drain(1.0); self.s.sendall(b":"); self.drain(0.4)
    def drain(self, t):
        b = b""; end = time.time() + t
        while time.time() < end:
            try: b += self.s.recv(65536)
            except socket.timeout: pass
        return b
    def cmd(self, line, wait=1.5):
        self.s.sendall(line.encode() + b"\r")
        out = self.drain(wait)
        return re.sub(r'\x1b\[[0-9;?]*[A-Za-z]', '', out.decode(errors="replace"))
    def close(self):
        self.s.sendall(b"\x1b"); time.sleep(0.2); self.s.sendall(b"q"); self.s.close()
if __name__ == "__main__":
    a = sys.argv[1:]; host = a.pop(0); wait = 1.5
    if a and a[0] == "-t": a.pop(0); wait = float(a.pop(0))
    c = Console(host)
    for ln in a:
        ln = ln.encode().decode("unicode_escape")   # \r in a shell argument -> CR
        print(c.cmd(ln, wait), end="")
    c.close()
