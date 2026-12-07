import socket, sys, time
# usage: tn.py <seconds> key [key ...]   ; a key starting with ':' is a line command
host=sys.argv.pop(1) if sys.argv[1].count(".")==3 else "192.168.232.5"; dur=float(sys.argv[1]); keys=sys.argv[2:]
s=socket.create_connection((host,23),timeout=5); s.settimeout(0.3)
def drain(t):
    out=b""; end=time.time()+t
    while time.time()<end:
        try: out+=s.recv(65536)
        except socket.timeout: pass
    return out
out=drain(1.0)
for k in keys:
    if k.startswith(':'):
        s.sendall(b":"); time.sleep(0.2); s.sendall(k[1:].encode()+b"\r"); time.sleep(0.6); s.sendall(b"\x1b")
    else:
        s.sendall(k.encode())
    out+=drain(dur)
s.sendall(b'q'); time.sleep(0.2); s.close()
import re
print(re.sub(r'\x1b\[[0-9;?]*[A-Za-z]','',out.decode(errors='replace')))
