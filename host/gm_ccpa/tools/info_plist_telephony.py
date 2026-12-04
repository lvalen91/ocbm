#!/usr/bin/env python3
"""Advertise the CarPlay telephony HID device (uid 5: Answer/End/Flash/Mute + keypad) in /info.

WHY
---
The steering wheel's Voice tap answers a ringing CarPlay call (owner, 2026-12-03): the assistant
session sends Hook Switch on this device instead of a Siri tap while iOS reports an incoming call
ringing (0x4155 CallStateUpdate). iOS only accepts `hidSendReport` for a uuid that `/info` advertised.

`/info` here is a STATIC binary plist served verbatim by the Rust core (`CarPlayRx.kt` reads
`assets/info.bplist`), so this file is the only place the device can be added. The entry is built
exactly as the reference builder does it (`receiver/src/info.rs` `hid_device` with the
`CARPLAY_TELEPHONY` lever on): uuid "5", product id 5, Apple's byte-exact `HIDTelephony.c` descriptor
(57 bytes, verified 2026-08-10). A five-entry `hidDevices[]` has run on hardware (docs/carplay/05 §2.6),
so the 2026-07-06 reconnect incident no longer gates it. `native/carplay-jni` sets the matching
`levers::set_telephony(true)`; the two MUST agree.

    python3 tools/info_plist_telephony.py            # apply
    python3 tools/info_plist_telephony.py --check    # exit 1 if not applied
    python3 tools/info_plist_telephony.py --remove   # revert
"""

import plistlib
import sys
from pathlib import Path

PLIST = Path(__file__).resolve().parent.parent / "app/src/main/assets/info.bplist"

UID = "5"
NAME = "CarLink Telephony"
PRODUCT_ID = 5
# receiver/src/info.rs telephony_descriptor(): Apple HIDTelephonyCreateDescriptor, byte for byte.
DESCRIPTOR = bytes([
    0x05, 0x0B, 0x09, 0x07, 0xA1, 0x01,
    0x15, 0x00, 0x25, 0x11,
    0x05, 0x0B,
    0x09, 0x00, 0x09, 0x20, 0x09, 0x21, 0x09, 0x26, 0x09, 0x2F,
    0x09, 0xB0, 0x09, 0xB1, 0x09, 0xB2, 0x09, 0xB3, 0x09, 0xB4,
    0x09, 0xB5, 0x09, 0xB6, 0x09, 0xB7, 0x09, 0xB8, 0x09, 0xB9,
    0x09, 0xBA, 0x09, 0xBB,
    0x05, 0x07, 0x09, 0x2A,
    0x75, 0x08, 0x95, 0x01, 0x81, 0x00,
    0xC0,
])
assert len(DESCRIPTOR) == 57


def entry(d):
    for h in d.get("hidDevices", []):
        if h.get("uuid") == UID:
            return h
    return None


def main() -> int:
    if not PLIST.exists():
        print(f"FATAL: {PLIST} not found", file=sys.stderr)
        return 2
    d = plistlib.load(PLIST.open("rb"))
    hids = d.get("hidDevices")
    if not hids:
        print("FATAL: no hidDevices in /info", file=sys.stderr)
        return 2
    have = entry(d)

    if "--check" in sys.argv:
        ok = have is not None and have.get("hidDescriptor") == DESCRIPTOR
        print(f"  hidDevices uuids: {[h.get('uuid') for h in hids]}")
        print("OK" if ok else "MISSING")
        return 0 if ok else 1

    if "--remove" in sys.argv:
        d["hidDevices"] = [h for h in hids if h.get("uuid") != UID]
    else:
        # Same keys and values as the touchscreen/media entries already in the file (display, vendor).
        ref = hids[0]
        new = {
            "uuid": UID,
            "name": NAME,
            "displayUUID": ref["displayUUID"],
            "hidProductID": PRODUCT_ID,
            "hidVendorID": ref["hidVendorID"],
            "hidCountryCode": ref.get("hidCountryCode", 0),
            "hidDescriptor": DESCRIPTOR,
        }
        d["hidDevices"] = [h for h in hids if h.get("uuid") != UID] + [new]

    with PLIST.open("wb") as f:
        plistlib.dump(d, f, fmt=plistlib.FMT_BINARY, sort_keys=True)
    back = plistlib.load(PLIST.open("rb"))
    print(f"  hidDevices uuids: {[h.get('uuid') for h in back['hidDevices']]}")
    print(f"OK — {PLIST.name}: {PLIST.stat().st_size} bytes")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
