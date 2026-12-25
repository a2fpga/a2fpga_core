#!/usr/bin/env python3
"""mcu_stream.py — install ESP32 firmware on an a2mega / a2p25 card over WiFi.

Streams the firmware image to the card's stream service (port 2323, the one
fpga_stream.py uses for bitstreams). The card writes it into its other OTA
slot, validates it, makes it the boot slot and restarts. No USB stick, no
menu, no cable. The running firmware stays in charge if anything fails.

Usage:  python3 tools/mcu_stream.py <board-ip> <path/to/a2fpga_esp32.ino.bin>

Needs firmware with the "MCU" stream header (2026-12-23 or later); older
firmware answers "ERR BAD HEADER". The image must be built for the card's
board revision (make BOARD_REV=...): the card cannot tell revisions apart.
"""
import pathlib
import socket
import sys
import time

PORT = 2323
CHUNK = 4096
TIMEOUT_S = 180


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    host, path = sys.argv[1], pathlib.Path(sys.argv[2])
    data = path.read_bytes()
    if len(data) < 24 or data[0] != 0xE9:
        print("error: not an ESP32 application image (first byte is not 0xE9)")
        return 2
    print(f"{path.name}: {len(data)} bytes -> {host}:{PORT}")

    t0 = time.time()
    with socket.create_connection((host, PORT), timeout=30) as s:
        s.settimeout(TIMEOUT_S)
        s.sendall(f"MCU {len(data)}\n".encode())
        try:
            for off in range(0, len(data), CHUNK):
                s.sendall(data[off:off + CHUNK])
        except (BrokenPipeError, ConnectionResetError):
            pass  # the card refused; its reason is in the status lines below
        buf = b""
        while True:
            try:
                r = s.recv(256)
            except socket.timeout:
                print("timeout waiting for the card's status")
                return 1
            except ConnectionResetError:
                r = b""
            if not r:
                print("connection closed without a final status")
                return 1
            buf += r
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                text = line.decode(errors="replace").strip()
                if text == "E":
                    print(f"  slot erased ({time.time()-t0:.0f}s)")
                elif text.startswith("P "):
                    done = int(text[2:])
                    print(f"  {done//1024:5d} KB  {100*done/len(data):5.1f}%", end="\r")
                elif text == "OK":
                    print(f"\nOK — validated, boot slot switched, card restarting "
                          f"({time.time()-t0:.0f}s total)")
                    return 0
                elif text.startswith("ERR"):
                    print(f"\ncard: {text}")
                    return 1


if __name__ == "__main__":
    sys.exit(main())
