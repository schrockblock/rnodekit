# Pinned sources

Behaviour in RNodeKit is checked against these two upstream repos at these commits. Nothing is copied from them.

| Name | URL | SHA |
|---|---|---|
| Reticulum (RNS), `PY` | https://github.com/markqvist/Reticulum | c5d205ffea16ef4519150745edf644dd03e48e5f |
| RNode_Firmware, `FW` | https://github.com/markqvist/RNode_Firmware | 56775c51b60a6190242e324c210997dcc7637e53 |

- `RNS/Interfaces/RNodeInterface.py` sha256: `8790aa33892ebfab033ebde77bc3541558ecce544feaf98935c9587a4811a20b`
- Firmware version (`Config.h:22-23`): `MAJ_VERS 0x01`, `MIN_VERS 0x56` (1.86)
- Pinned on: 2026-11-08
- Local clones: `/tmp/ReTiCaMsgr/rnode-pins/` (read only)

## Line map (spec section 2 citations checked against the clones)

The pinned files are byte-identical to the research copies in `/tmp/ReTiCaMsgr/rnode-src/` that the spec's
citations were taken from, so no citation moved. Spot-checked in the clones: `PY:491-499` (detect, leave),
`PY:599-618, 644-647` (single-byte setters write raw), `PY:712` (`process_outgoing`), `PY:771` (`len < HW_MTU`),
`PY:195` (`HW_MTU = 508`), `FW/Bluetooth.h:139` (`"RNode %02X%02X"`), `FW/BLESerial.cpp:153-160` (RX
`PROPERTY_WRITE`, TX `PROPERTY_NOTIFY`), `FW/Config.h:22-23` (version).

One addition: the NUS UUIDs are defined at `FW/BLESerial.h:128-130` (`6e400001/2/3-b5a3-f393-e0a9-e50e24dcca9e`).
