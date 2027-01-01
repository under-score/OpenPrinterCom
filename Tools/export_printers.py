#!/usr/bin/env python3
"""Convert the printer table of epson_print_conf into printers.json for OpenPrinterCom.

USAGE
    python3 export_printers.py REPO OUTPUT_DIR
    python3 export_printers.py REPO OUTPUT_DIR PICKLE

    REPO        checkout of https://github.com/Ircama/epson_print_conf
    OUTPUT_DIR  receives printers.json and, if epson_escp2 is installed,
                color_pattern.bin (the color test page)
    PICKLE      optional printer database written by parse_devices.py or by the
                original GUI; it is merged into the built-in table. Load only
                pickle files that you created yourself: unpickling runs code.

    Entries of extra_printers.json next to this script are added if the
    original table lacks the model.

EXAMPLES
    python3 export_printers.py ~/epson_print_conf ../Resources
    python3 export_printers.py ~/epson_print_conf /tmp/out epson_devices.pickle

DEPENDENCIES
    pip install -r REPO/requirements.txt    (pysnmp and others)

LICENSE
    EUPL-1.2, derived from epson_print_conf by Ircama.
"""
import json
import pickle
import sys
from pathlib import Path

WASTE = ["main_waste", "borderless_waste", "first_waste", "second_waste", "third_waste"]


def convert(p):
    out = {"readKey": list(p["read_key"])}
    if p.get("write_key"):
        out["writeKey"] = list(p["write_key"])
    if p.get("serial_number"):
        s = p["serial_number"]
        nested = isinstance(s, (list, tuple)) and not isinstance(s[0], int)
        out["serialNumber"] = [list(r) for r in s] if nested else [list(s)]
    for source, target in [
        ("wifi_mac_address", "wifiMAC"), ("brand_name", "brandName"), ("model_name", "modelName"),
        ("printer_head_id_h", "headIDHigh"), ("printer_head_id_f", "headIDLow"),
        ("last_printer_fatal_errors", "fatalErrors"),
    ]:
        if p.get(source):
            out[target] = list(p[source])
    waste = [{"name": w, "oids": list(p[w]["oids"]), "divider": p[w]["divider"]} for w in WASTE if w in p]
    if waste:
        out["waste"] = waste
    if p.get("raw_waste_reset"):
        out["rawWasteReset"] = [[k, v] for k, v in p["raw_waste_reset"].items()]
    if p.get("waste_reset_commit"):
        out["wasteCommit"] = [[k, v] for k, v in p["waste_reset_commit"].items()]
    if p.get("stats"):
        out["stats"] = [{"name": k, "oids": list(v)} for k, v in p["stats"].items()]
    if p.get("ink_replacement_counters"):
        out["inkCounters"] = [
            {"color": c, "counter": n, "oid": o}
            for c, d in p["ink_replacement_counters"].items() for n, o in d.items()
        ]
    return out


def main():
    if len(sys.argv) not in (3, 4):
        sys.exit(__doc__)
    repo, target = Path(sys.argv[1]).expanduser(), Path(sys.argv[2]).expanduser()
    sys.path.insert(0, str(repo))
    from epson_print_conf import EpsonPrinter

    extra = {}
    if len(sys.argv) == 4:
        with open(sys.argv[3], "rb") as f:
            extra = pickle.load(f)
        extra.pop("internal_data", None)
    table = EpsonPrinter(conf_dict=extra).PRINTER_CONFIG
    models = {}
    for name, p in sorted(table.items()):
        if "read_key" not in p:
            continue
        if p.get("waste_reset_commit_error"):
            print(f"{name}: waste reset skipped, {p['waste_reset_commit_error']}")
            p = {k: v for k, v in p.items() if k != "raw_waste_reset" and k not in WASTE}
        models[name] = convert(p)
    own = Path(__file__).with_name("extra_printers.json")
    if own.exists():
        for name, p in json.loads(own.read_text())["models"].items():
            models.setdefault(name, p)
    target.mkdir(parents=True, exist_ok=True)
    (target / "printers.json").write_text(json.dumps({"models": models}, indent=1))
    print(f"{len(models)} models written")
    try:
        from epson_escp2.epson_encode import EpsonEscp2
        (target / "color_pattern.bin").write_bytes(EpsonEscp2().test_color_pattern())
        print("color_pattern.bin written")
    except ImportError:
        print("epson_escp2 is not installed, color_pattern.bin skipped")


if __name__ == "__main__":
    main()
