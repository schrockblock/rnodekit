# Dev-time fixture generator for RNodeKit. Not part of the build; never run by the tests.
#
# It drives Reticulum's own RNodeInterface to record the bytes RNS writes to an RNode, so the
# Swift builders can be compared against the reference implementation.
#
#   Source:  https://github.com/markqvist/Reticulum
#   Commit:  c5d205ffea16ef4519150745edf644dd03e48e5f  (RNS/Interfaces/RNodeInterface.py)
#   Pin:     scripts/SOURCES.md holds the file's sha256; this script refuses to run on any other file.
#
# This script runs Reticulum-licensed code at dev time only. RNodeKit's repo holds none of that
# code: only this script, which calls it, and the JSON bytes it produced.
#
# Usage (conda env `rns`):
#   conda run -n rns python -I -B scripts/rns-fixtures.py <path/to/RNodeInterface.py> outbound <out.json>
#
# RNS's other modules (RNS.Interfaces.Interface etc.) come from the conda env; the version used is
# recorded in the output as "rns_version". The pinned RNodeInterface.py itself is loaded by path.

import hashlib
import importlib.util
import json
import os
import re
import sys


def fail(message):
    sys.stderr.write("rns-fixtures: " + message + "\n")
    sys.exit(1)


def pinned_sha():
    sources = os.path.join(os.path.dirname(os.path.abspath(__file__)), "SOURCES.md")
    with open(sources, "r", encoding="utf-8") as handle:
        text = handle.read()
    match = re.search(r"RNodeInterface\.py` sha256: `([0-9a-f]{64})`", text)
    if match is None:
        fail("no RNodeInterface.py sha256 in scripts/SOURCES.md")
    return match.group(1)


def load_rnode_module(path):
    with open(path, "rb") as handle:
        actual = hashlib.sha256(handle.read()).hexdigest()
    expected = pinned_sha()
    if actual != expected:
        fail("sha256 of %s is %s, SOURCES.md pins %s" % (path, actual, expected))
    spec = importlib.util.spec_from_file_location("pinned_rnode_interface", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module, actual


class RecordingSerial:
    """Stands in for the serial port: remembers every write."""

    def __init__(self):
        self.writes = []

    def write(self, data):
        self.writes.append(bytes(data))
        return len(data)

    def take(self):
        assert len(self.writes) == 1, "expected exactly one write, got %d" % len(self.writes)
        out = self.writes[0]
        self.writes = []
        return out


def make_interface(module):
    iface = module.RNodeInterface.__new__(module.RNodeInterface)
    iface.serial = RecordingSerial()
    # Attributes the methods under test read; set here, never by editing RNS.
    iface.online = True
    iface.interface_ready = True
    iface.flow_control = False
    iface.id_callsign = None
    iface.first_tx = None
    iface.txb = 0
    iface.name = "fixture"
    return iface


def packet_pattern(size):
    # Deterministic, and dense in C0 and DB so escaping is exercised at every size.
    out = bytearray()
    for index in range(size):
        if index % 5 == 0:
            out.append(0xC0)
        elif index % 7 == 0:
            out.append(0xDB)
        else:
            out.append((index * 13 + 5) % 256)
    return bytes(out)


def outbound(module, sha, rns_version):
    kiss = module.KISS
    iface = make_interface(module)
    serial = iface.serial

    escape_inputs = [
        b"",
        bytes([0xC0]),
        bytes([0xDB]),
        bytes([0xDB, 0xC0]),
        bytes([0xC0, 0xDB, 0xC0, 0xDB]),
        bytes(range(256)),
    ]
    escape_rows = [{"input": data.hex(), "output": kiss.escape(data).hex()} for data in escape_inputs]

    iface.detect()
    detect = serial.take().hex()
    iface.leave()
    leave = serial.take().hex()

    frequency_rows = []
    for hz in [137_000_000, 433_775_000, 868_100_000, 915_000_000, 3_000_000_000, 0xC0DB0001]:
        iface.frequency = hz
        iface.setFrequency()
        frequency_rows.append({"hz": hz, "frame": serial.take().hex()})

    bandwidth_rows = []
    for hz in [7_800, 62_500, 125_000, 1_625_000]:
        iface.bandwidth = hz
        iface.setBandwidth()
        bandwidth_rows.append({"hz": hz, "frame": serial.take().hex()})

    # 192 (C0) and 219 (DB) are escape-sensitive: RNS writes them raw, and the rows pin that.
    tx_power_rows = []
    for dbm in [0, 17, 22, 37, 192, 219]:
        iface.txpower = dbm
        iface.setTXPower()
        tx_power_rows.append({"value": dbm, "frame": serial.take().hex()})

    sf_rows = []
    for sf in range(5, 13):
        iface.sf = sf
        iface.setSpreadingFactor()
        sf_rows.append({"value": sf, "frame": serial.take().hex()})

    cr_rows = []
    for cr in range(5, 9):
        iface.cr = cr
        iface.setCodingRate()
        cr_rows.append({"value": cr, "frame": serial.take().hex()})

    state_rows = []
    for state in [1, 0]:
        iface.setRadioState(state)
        state_rows.append({"value": state, "frame": serial.take().hex()})

    data_rows = []
    for size in [1, 254, 255, 500, 508]:
        packet = packet_pattern(size)
        iface.process_outgoing(packet)
        data_rows.append({"size": size, "packet": packet.hex(), "frame": serial.take().hex()})

    return {
        "rns_version": rns_version,
        "source": "RNS/Interfaces/RNodeInterface.py",
        "sha256": sha,
        "escape": escape_rows,
        "detect": detect,
        "leave": leave,
        "setFrequency": frequency_rows,
        "setBandwidth": bandwidth_rows,
        "setTXPower": tx_power_rows,
        "setSpreadingFactor": sf_rows,
        "setCodingRate": cr_rows,
        "setRadioState": state_rows,
        "data": data_rows,
    }


def main():
    if len(sys.argv) != 4:
        fail("usage: rns-fixtures.py <RNodeInterface.py> outbound <out.json>")
    path, subcommand, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
    if subcommand != "outbound":
        fail("unknown subcommand " + subcommand)
    module, sha = load_rnode_module(path)
    import RNS

    result = outbound(module, sha, RNS.__version__)
    with open(out_path, "w", encoding="utf-8") as handle:
        json.dump(result, handle, indent=2, sort_keys=True)
        handle.write("\n")


main()
