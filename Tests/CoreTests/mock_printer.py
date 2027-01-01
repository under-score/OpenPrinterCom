#!/usr/bin/env python3
"""UDP mock of an Epson printer, used to compare OpenPrinterCom with epson_print_conf.

USAGE
    python3 mock_printer.py REPO PORT LPR_PORT MODEL REFERENCE.json

    REPO            checkout of epson_print_conf
    PORT            UDP port of the SNMP agent, for example 11610
    LPR_PORT        TCP port of the print server, for example 11515
    MODEL           printer model, for example XP-205
    REFERENCE.json  written once with the values that the original Python code
                    reads from this mock; then the mock keeps running

    Received print jobs are written to REFERENCE.json.job

DEPENDENCIES
    pip install -r REPO/requirements.txt
"""
import hashlib
import json
import random
import socket
import sys
import threading

repo, port, lpr_port, model, reference = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], sys.argv[5]
sys.path.insert(0, repo)
from pyasn1.codec.ber import decoder, encoder
from pysnmp.proto import api
import epson_print_conf as epc

V1 = api.PROTOCOL_MODULES[api.SNMP_VERSION_1]
P = epc.EpsonPrinter(model=model)
CONF = P.parm
rnd = random.Random(7)
MEM = [rnd.randrange(256) for _ in range(2048)]
ranges = CONF["serial_number"] if isinstance(CONF["serial_number"], list) else [CONF["serial_number"]]
for r in ranges:
    for i, c in zip(r, b"X4QK012345"):
        MEM[i] = c
PREFIX = tuple(int(x) for x in P.EPSON_CTRL_TO_OID.split("."))
STATUS = bytes.fromhex("0101040f0d030100450301490402380503310402101137050200000100") + b"\x40\x0aX4QK012345"
drop = {"n": 0, "on": False}


def block(text):
    return b"\0@BDC PS\r\n" + text.encode() + b"\x0c"


def control(b):
    cmd, data = bytes(b[:2]), bytes(b[4:])
    if cmd == b"st":
        return b"\0@BDC ST2\r\n" + len(STATUS).to_bytes(2, "little") + STATUS
    if cmd == b"vi":
        return block("vi:00:RF11I5;")
    if cmd == b"ia":
        return block("IA:00;T1811,T1812,T1813;")
    if cmd == b"ot":
        return block("ot:010501;")
    if cmd == b"ii":
        return block("II:03;IQT:45;PDY:18;PDM:05;IC1:0713;SID:ABC ;LOG:EPSON;") if data[1] <= 3 else b"ii:NA;\x0c"
    if cmd == b"rw":
        return block("rw:01:OK;" if data == b"\1\0" + hashlib.sha1(bytes(MEM[i] for i in ranges[0])).digest() else "rw:01:NA;")
    if cmd == b"||":
        if list(data[:2]) != list(CONF["read_key"]):
            return b"||:41:NA;\x0c"
        a = data[5] | data[6] << 8
        if data[2:5] == b"\x41\xbe\xa0":
            return block(f"EE:{a:04X}{MEM[a]:02X};")
        if data[2:5] == b"\x42\xbd\x21" and bytes(c - 1 for c in data[8:]) == CONF["write_key"]:
            MEM[a] = data[7]
            return b"||:42:OK;\x0c"
        return b"||:42:NA;\x0c"
    return None


def serve():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("127.0.0.1", port))
    mib = {tuple(int(x) for x in v.split(".")): k for k, v in P.MIB_INFO.items()}
    while True:
        packet, peer = s.recvfrom(65535)
        drop["n"] += 1
        if drop["on"] and drop["n"] % 41 == 0:
            continue  # lost packet: clients have to retry
        msg, _ = decoder.decode(packet, asn1Spec=V1.Message())
        pdu = V1.apiMessage.get_pdu(msg)
        rsp = V1.apiMessage.get_response(msg)
        rpdu = V1.apiMessage.get_pdu(rsp)
        binds, error = [], 0
        for i, (oid, _) in enumerate(V1.apiPDU.get_varbinds(pdu), 1):
            t = tuple(oid)
            value = None
            if t[:len(PREFIX)] == PREFIX:
                raw = control(t[len(PREFIX):])
                value = V1.OctetString(raw) if raw is not None else None
            elif mib.get(t) == "Model":
                value = V1.OctetString("EPSON XP-205 207 Series")
            elif mib.get(t) == "UpTime":
                value = V1.TimeTicks(4200000000)
            elif mib.get(t) == "MAC Address":
                value = V1.OctetString(hexValue="64eb8c010203")
            elif mib.get(t) == "Total printed pages":
                value = V1.Counter(3000000000)
            elif mib.get(t) == "IP Address":
                value = V1.OctetString("192.168.1.87")
            if value is None:
                error = error or i
                value = V1.Null("")
            binds.append((oid, value))
        if error:
            V1.apiPDU.set_error_status(rpdu, 2)
            V1.apiPDU.set_error_index(rpdu, error)
        V1.apiPDU.set_varbinds(rpdu, binds)
        s.sendto(encoder.encode(rsp), peer)


def printer():
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", lpr_port))
    s.listen()
    while True:
        c, _ = s.accept()
        f = c.makefile("rwb")
        try:
            assert f.readline() == b"\x02PASSTHRU\n"
            f.write(b"\0"); f.flush()
            parts = {}
            for _ in range(2):
                head = f.readline()
                size, name = head[1:].split()
                f.write(b"\0"); f.flush()
                body = f.read(int(size) + 1)
                assert body[-1] == 0
                parts[head[0]] = body[:-1]
                f.write(b"\0"); f.flush()
            with open(reference + ".job", "wb") as out:
                out.write(parts[3])
            with open(reference + ".control", "wb") as out:
                out.write(parts[2])
        except Exception as e:
            print("LPR", repr(e), flush=True)
        c.close()


threading.Thread(target=serve, daemon=True).start()
threading.Thread(target=printer, daemon=True).start()
live = epc.EpsonPrinter(model=model, hostname="127.0.0.1", port=port, timeout=2, retries=3)
ref = {
    "stats": live.get_stats(), "waste": live.get_waste_ink_levels(), "serial": live.get_serial_number(),
    "mac": live.get_wifi_mac_address(), "head": live.get_printer_head_id(), "fatal": live.get_last_printer_fatal_errors(),
    "firmware": live.get_firmware_version(), "cartridges": live.get_cartridges(), "snmp": live.get_snmp_info(),
    "inks": [[i[2], i[3], i[4]] for i in live.get_printer_status()["ink_level"]],
    "counters": sorted([a, b, c] for a, b, c in (live.get_ink_replacement_counters() or [])),
    "rw": live.temporary_reset_waste(), "info": live.get_cartridge_information(), "dump": MEM[:512],
}
with open(reference, "w") as out:
    json.dump(ref, out, default=str)
drop["on"] = True
print("ready", flush=True)
threading.Event().wait()
