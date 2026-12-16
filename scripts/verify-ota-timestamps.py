#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Verify the timestamp copies inside a final OTA zip.

Checked fields:
  * META-INF/com/android/metadata       post-timestamp
  * META-INF/com/android/metadata.pb    OtaMetadata.postcondition.timestamp
  * payload.bin manifest                DeltaArchiveManifest.max_timestamp

The payload manifest is decoded with a tiny protobuf reader instead of pulling
in a protobuf dependency.  Only the top-level max_timestamp field is needed.
"""

from __future__ import annotations

import argparse
import struct
import sys
import zipfile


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


def iter_message_fields(buf: bytes):
    offset = 0
    while offset < len(buf):
        tag, offset = read_varint(buf, offset)
        field = tag >> 3
        wire = tag & 0x7
        if wire == 0:
            value, offset = read_varint(buf, offset)
        elif wire == 1:
            if offset + 8 > len(buf):
                raise ValueError("truncated fixed64")
            value = buf[offset : offset + 8]
            offset += 8
        elif wire == 2:
            length, offset = read_varint(buf, offset)
            if offset + length > len(buf):
                raise ValueError("truncated length-delimited field")
            value = buf[offset : offset + length]
            offset += length
        elif wire == 5:
            if offset + 4 > len(buf):
                raise ValueError("truncated fixed32")
            value = buf[offset : offset + 4]
            offset += 4
        else:
            raise ValueError(f"unsupported protobuf wire type {wire}")
        yield field, value


def message_field(buf: bytes, wanted_field: int):
    for field, value in iter_message_fields(buf):
        if field == wanted_field:
            return value
    return None


def expected_value(value, name: str) -> int:
    if not isinstance(value, int):
        raise ValueError(f"{name} is not an integer varint")
    if value < 0:
        raise ValueError(f"{name} is negative: {value}")
    return value


def check_payload(payload_zip: zipfile.ZipFile) -> int:
    with payload_zip.open("payload.bin") as fh:
        header = fh.read(24)
        if len(header) != 24 or header[:4] != b"CrAU":
            raise ValueError("payload.bin is not a CrAU payload")
        _version, manifest_size, _metadata_sig_size = struct.unpack(">QQI", header[4:])
        manifest = fh.read(manifest_size)

    max_timestamp = message_field(manifest, 14)
    if max_timestamp is None:
        raise ValueError("payload manifest has no max_timestamp field")
    return expected_value(max_timestamp, "payload manifest max_timestamp")


def check_metadata_pb(blob: bytes) -> int:
    postcondition = message_field(blob, 6)
    if postcondition is None:
        raise ValueError("metadata.pb has no postcondition")
    timestamp = message_field(postcondition, 4)
    if timestamp is None:
        raise ValueError("metadata.pb postcondition has no timestamp")
    return expected_value(timestamp, "metadata.pb postcondition.timestamp")


def check_metadata_text(text: str) -> int | None:
    for raw in text.splitlines():
        line = raw.strip()
        if line.startswith("post-timestamp="):
            value = line.split("=", 1)[1].strip()
            if value:
                return int(value)
    return None


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ota", required=True, help="Final OTA zip")
    parser.add_argument("--timestamp", required=True, type=int)
    args = parser.parse_args()

    if args.timestamp <= 0:
        parser.error("--timestamp must be a positive integer")

    errors: list[str] = []
    with zipfile.ZipFile(args.ota) as zf:
        names = set(zf.namelist())
        payload_ts = None
        if "payload.bin" not in names:
            errors.append("OTA zip has no payload.bin")
        else:
            try:
                payload_ts = check_payload(zf)
            except Exception as exc:  # noqa: BLE001
                errors.append(f"payload.bin: {exc}")

        pb_ts = None
        if "META-INF/com/android/metadata.pb" in names:
            try:
                pb_ts = check_metadata_pb(
                    zf.read("META-INF/com/android/metadata.pb")
                )
            except Exception as exc:  # noqa: BLE001
                errors.append(f"metadata.pb: {exc}")

        text_ts = None
        if "META-INF/com/android/metadata" in names:
            try:
                text_ts = check_metadata_text(
                    zf.read("META-INF/com/android/metadata").decode(
                        "utf-8", "replace"
                    )
                )
            except Exception as exc:  # noqa: BLE001
                errors.append(f"metadata text: {exc}")
        elif pb_ts is None:
            errors.append("OTA has neither metadata text nor metadata.pb")

    if not errors:
        for name, got in (
            ("payload manifest max_timestamp", payload_ts),
            ("metadata.pb postcondition.timestamp", pb_ts),
            ("metadata text post-timestamp", text_ts),
        ):
            if got is not None and got != args.timestamp:
                errors.append(f"{name}={got}, expected {args.timestamp}")

    if errors:
        for error in errors:
            sys.stderr.write(f"ERROR: {error}\n")
        sys.exit(1)

    print(
        f"OK: payload max_timestamp={payload_ts}, "
        f"metadata.pb postcondition.timestamp={pb_ts}, "
        f"metadata text post-timestamp={text_ts}"
    )


if __name__ == "__main__":
    main()
