#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Write the build timestamp into OTA metadata and the payload manifest.

Two copies of the timestamp must be changed:

  * ota.toml:    metadata.postcondition.timestamp
  * payload.bin: DeltaArchiveManifest.max_timestamp (protobuf field 14)

The payload file is patched in place.  Its signature is invalid until
``avbroot payload repack`` is run, which re-signs the metadata and payload
without recompressing any partition image.
"""

from __future__ import annotations

import argparse
import re
import struct
import sys
from pathlib import Path

try:
    import tomllib
except ModuleNotFoundError:  # pragma: no cover - Python < 3.11
    sys.stderr.write("ERROR: Python 3.11+ (tomllib) is required\n")
    sys.exit(1)


_SECTION_RE = re.compile(r"^\s*\[\[?([^\]]+)\]\]?\s*(?:#.*)?$")
_PAYLOAD_HEADER_SIZE = 24


def set_value(text: str, section_path: str, key: str, value: int) -> str:
    """Replace (or insert) ``key = value`` in a TOML section."""
    target = section_path.split(".")
    lines = text.splitlines()
    out: list[str] = []
    current: list[str] = []
    in_target = False
    replaced = False
    found_section = False
    key_re = re.compile(r"^\s*" + re.escape(key) + r"\s*=")

    for line in lines:
        match = _SECTION_RE.match(line)
        if match:
            if in_target and not replaced:
                out.append(f"{key} = {value}")
                replaced = True
            current = match.group(1).strip().split(".")
            in_target = current == target
            if in_target:
                found_section = True
            out.append(line)
            continue

        if in_target and key_re.match(line):
            indent = line[: len(line) - len(line.lstrip())]
            out.append(f"{indent}{key} = {value}")
            replaced = True
            continue

        out.append(line)

    if in_target and not replaced:
        out.append(f"{key} = {value}")

    if not found_section:
        if out and out[-1].strip():
            out.append("")
        out.append(f"[{section_path}]")
        out.append(f"{key} = {value}")

    return "\n".join(out) + "\n"


def read_varint(buf: bytes, offset: int) -> tuple[int, int]:
    value = 0
    shift = 0
    while True:
        if offset >= len(buf):
            raise ValueError("truncated varint")
        byte = buf[offset]
        offset += 1
        value |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return value, offset
        shift += 7
        if shift > 63:
            raise ValueError("varint too long")


def encode_varint(value: int) -> bytes:
    if value < 0:
        raise ValueError("max_timestamp must not be negative")
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def find_field(buf: bytes, wanted_field: int) -> tuple[int, int, int]:
    """Return (value_offset, value_length, value) for a top-level varint field."""
    offset = 0
    while offset < len(buf):
        tag, offset = read_varint(buf, offset)
        field = tag >> 3
        wire = tag & 0x7
        if wire == 0:
            value_offset = offset
            value, offset = read_varint(buf, offset)
            if field == wanted_field:
                return value_offset, offset - value_offset, value
        elif wire == 1:
            offset += 8
        elif wire == 2:
            length, offset = read_varint(buf, offset)
            if field == wanted_field:
                raise ValueError(f"field {wanted_field} is not a varint")
            offset += length
        elif wire == 5:
            offset += 4
        else:
            raise ValueError(f"unsupported protobuf wire type {wire}")
        if offset > len(buf):
            raise ValueError("truncated protobuf message")
    raise ValueError(f"field {wanted_field} not found")


def patch_payload(payload_path: Path, timestamp: int) -> tuple[int, int]:
    with payload_path.open("r+b") as fh:
        header = fh.read(_PAYLOAD_HEADER_SIZE)
        if len(header) != _PAYLOAD_HEADER_SIZE or header[:4] != b"CrAU":
            raise ValueError("not a CrAU payload")
        _version, manifest_size, _sig_size = struct.unpack(">QQI", header[4:24])
        manifest = fh.read(manifest_size)
        value_offset, old_length, old_value = find_field(manifest, 14)
        new_bytes = encode_varint(timestamp)
        if len(new_bytes) != old_length:
            raise ValueError(
                f"new varint length {len(new_bytes)} != existing length {old_length}; "
                "cannot patch in place without moving payload offsets"
            )
        fh.seek(_PAYLOAD_HEADER_SIZE + value_offset)
        fh.write(new_bytes)

        # Re-read and verify before letting the caller re-sign.
        fh.seek(0)
        header = fh.read(_PAYLOAD_HEADER_SIZE)
        _version, manifest_size, _sig_size = struct.unpack(">QQI", header[4:24])
        manifest = fh.read(manifest_size)
        _, length, actual = find_field(manifest, 14)
        if length != old_length or actual != timestamp:
            raise ValueError(f"payload timestamp verification failed: got {actual}")

    return old_value, timestamp


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ota-info", required=True, help="ota.toml path")
    parser.add_argument("--payload-bin", required=True, help="payload.bin path")
    parser.add_argument("--timestamp", required=True, type=int)
    args = parser.parse_args()

    if args.timestamp <= 0:
        parser.error("--timestamp must be a positive integer")

    ota_path = Path(args.ota_info)
    ota_text = ota_path.read_text(encoding="utf-8")
    ota_text = set_value(
        ota_text, "metadata.postcondition", "timestamp", args.timestamp
    )

    ota = tomllib.loads(ota_text)
    got_ota = ota.get("metadata", {}).get("postcondition", {}).get("timestamp")
    if got_ota != args.timestamp:
        raise SystemExit(
            f"ERROR: ota.toml metadata.postcondition.timestamp={got_ota}, "
            f"expected {args.timestamp}"
        )

    old_ts, new_ts = patch_payload(Path(args.payload_bin), args.timestamp)
    ota_path.write_text(ota_text, encoding="utf-8")

    print(
        f"OK: OTA postcondition.timestamp={new_ts}, "
        f"payload max_timestamp={old_ts}->{new_ts}; "
        "run payload repack to re-sign"
    )


if __name__ == "__main__":
    main()
