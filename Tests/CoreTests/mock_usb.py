#!/usr/bin/env python3
"""USB mock of an Epson Stylus Photo R3000, served over TCP for the Swift tests.

USAGE
    python3 mock_usb.py PRINTERS_JSON PORT

    PRINTERS_JSON  Resources/printers.json of OpenPrinterCom
    PORT           TCP port on 127.0.0.1, for example 11700

    Then run: MOCK_USB=11700 swift test

    The device is the fake printer of the epson-usb package. Commands, each with
    a 4 byte length: W write, R read, F fresh device, L log of written bytes,
    V set the D4 revision, S set silence, P bytes written by the Python client.

DEPENDENCIES
    pip install "epson-usb>=0.1.2"
"""
import json
import socket
import struct
import sys
import threading

from epson_usb.backends.mock import MockConfig, MockPrinter, MockTransport
from epson_usb.d4 import EpsonCtrlSession, Timeouts

conf = json.load(open(sys.argv[1]))["models"]["R3000"]
# The key travels with every byte increased by one.
WIRE_KEY = bytes(b + 1 if b else 0 for b in conf["writeKey"])
cells = {a: 0 for a in range(512)}
for a, c in zip(conf["serialNumber"][0], b"X4QK012345"):
    cells[a] = c
for tank, percent in zip(conf["waste"], (90.5, 30.0, 10.0)):
    level = round(percent * tank["divider"])
    cells[tank["oids"][0]], cells[tank["oids"][1]] = level & 255, level >> 8
for a, v in zip(next(s for s in conf["stats"] if s["name"] == "Total print page counter")["oids"], (1234).to_bytes(4, "big")):
    cells[a] = v
state = {"revision": 0x10, "silent": False, "cells": cells}


def config():
    return MockConfig(serial="X4QK012345", revision=state["revision"], silent=state["silent"],
                      read_key=tuple(conf["readKey"]), write_key=WIRE_KEY, eeprom=dict(state["cells"]))


device = MockPrinter(config())


def python_client():
    t = MockTransport(config=config())
    s = EpsonCtrlSession(t, read_key=conf["readKey"], write_key=WIRE_KEY, timeouts=Timeouts.scaled(0.01))
    s.connect()
    assert s.command(b"st", b"\x01")
    assert s.read_eeprom(89) is not None
    assert s.write_eeprom(300, 7)
    return bytes(t.printer.wire_log)


def exact(c, n):
    b = b""
    while len(b) < n:
        part = c.recv(n - len(b))
        if not part:
            raise ConnectionError
        b += part
    return b


def client(c):
    global device
    try:
        while True:
            op = exact(c, 1)
            data = exact(c, struct.unpack(">I", exact(c, 4))[0])
            out = b""
            if op == b"W":
                if device.in_d4 and data.startswith(b"\0\0\0\x1b\x01@EJL"):
                    device.in_d4 = False  # a real printer starts over here
                    device._inbuf = b""
                device.feed(data)
            elif op == b"R":
                out = device.read(struct.unpack(">I", data)[0])
            elif op == b"F":
                device = MockPrinter(config())
            elif op == b"L":
                out = bytes(device.wire_log)
            elif op == b"V":
                state["revision"] = data[0]
                device = MockPrinter(config())
            elif op == b"S":
                state["silent"] = bool(data[0])
                device = MockPrinter(config())
            elif op == b"P":
                out = python_client()
            c.sendall(struct.pack(">I", len(out)) + out)
    except (ConnectionError, OSError):
        pass


server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", int(sys.argv[2])))
server.listen()
print("ready", flush=True)
while True:
    conn, _ = server.accept()
    threading.Thread(target=client, args=(conn,), daemon=True).start()
