"""Inspect a pinned-layout x64 IGVM without loading or executing its contents.

SPDX-FileCopyrightText: 2026 SANSI GROUP
SPDX-License-Identifier: LicenseRef-Limiar-Private-Use-1.0

Layout sources: OpenVMM f60e3d6a, vm/loader/src/uefi/mod.rs (x64 image at
0x100000, size 0x600000), loader_defs/src/paravisor.rs (measured config at
GPA 0), and igvm_defs b7e717d (fixed, platform, and page-data headers).
This deliberately accepts only this build's v1, single-platform VBS layout.
"""

import argparse
import hashlib
import json
import struct
import sys
import zlib
from datetime import datetime, timezone
from pathlib import Path


PAGE_SIZE = 4096
FIRMWARE_BASE = 0x100000
FIRMWARE_SIZE = 0x600000


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def inspect_image(image, firmware, expected_firmware_sha256):
    require(len(firmware) == FIRMWARE_SIZE, "unexpected source firmware size")
    require(
        len(expected_firmware_sha256) == 64
        and all(c in "0123456789abcdef" for c in expected_firmware_sha256),
        "expected firmware hash must be lowercase SHA-256",
    )
    require(sha256(firmware) == expected_firmware_sha256, "source firmware hash changed")
    require(len(image) >= 24, "truncated IGVM fixed header")
    magic, version, offset, size, total, checksum = struct.unpack_from("<6I", image)
    require(magic == 0x4D564749 and version == 1, "expected a raw IGVM v1 image")
    require(total == len(image), "IGVM total size mismatch")
    require(offset == 24 and size > 0, "unexpected pinned x64 header layout")
    headers_end = offset + size
    require(headers_end < total, "IGVM variable headers exceed the file")
    computed_crc = zlib.crc32(image[:20] + b"\0" * 4)
    computed_crc = zlib.crc32(image[offset:headers_end], computed_crc)
    require(computed_crc == checksum, "IGVM header CRC32 mismatch")

    platforms = []
    candidates = []
    position = offset
    while position < headers_end:
        require(position + 8 <= headers_end, "truncated variable header")
        raw_kind, length = struct.unpack_from("<II", image, position)
        kind = raw_kind & 0x7FFFFFFF
        payload = position + 8
        payload_end = payload + length
        next_position = (payload_end + 7) & ~7
        require(next_position <= headers_end, "variable header exceeds its region")
        require(not any(image[payload_end:next_position]), "nonzero header padding")
        if kind == 0x1:
            require(length == 16, "unexpected platform header size")
            platforms.append(struct.unpack_from("<IBBHQ", image, payload))
        elif kind == 0x302:
            require(length == 24, "unexpected page-data header size")
            page = struct.unpack_from("<QIIIHH", image, payload)
            gpa, mask, file_offset, flags, data_type, reserved = page
            require(not flags & 1, "2 MiB page data is outside this verifier's scope")
            require(gpa % PAGE_SIZE == 0, "unaligned page-data GPA")
            if gpa == 0 or FIRMWARE_BASE <= gpa < FIRMWARE_BASE + FIRMWARE_SIZE:
                candidates.append(page)
        position = next_position
    require(position == headers_end, "variable header traversal mismatch")
    require(len(platforms) == 1, "expected one supported platform")
    mask, highest_vtl, platform_type, platform_version, shared_boundary = platforms[0]
    require(mask != 0 and mask & (mask - 1) == 0, "invalid platform mask")
    require(
        (highest_vtl, platform_type, platform_version, shared_boundary)
        == (2, 1, 1, 0),
        "expected VSM_ISOLATION version 1, highest VTL 2, no shared GPA boundary",
    )

    pages = {}
    file_offsets = {}
    for gpa, page_mask, file_offset, flags, data_type, reserved in candidates:
        if not page_mask & mask:
            continue
        require(gpa not in pages, f"duplicate page at GPA {gpa:#x}")
        require(
            (flags, data_type, reserved) == (0, 0, 0),
            f"expected normal measured private data at GPA {gpa:#x}",
        )
        if file_offset:
            require(
                headers_end <= file_offset <= total - PAGE_SIZE,
                f"page data outside file at GPA {gpa:#x}",
            )
            pages[gpa] = image[file_offset : file_offset + PAGE_SIZE]
        else:
            pages[gpa] = bytes(PAGE_SIZE)
        file_offsets[gpa] = file_offset

    require(0 in pages, "missing VTL0 measured configuration page")
    config_magic, supported, base_page, region_pages, context_page, context_pages = (
        struct.unpack_from("<6Q", pages[0])
    )
    require(config_magic == 0x4F48434C56544C30, "invalid VTL0 configuration magic")
    require(supported & 1, "VTL0 measured configuration does not enable UEFI")
    require(base_page * PAGE_SIZE == FIRMWARE_BASE, "UEFI descriptor base mismatch")
    require(region_pages * PAGE_SIZE >= FIRMWARE_SIZE, "UEFI descriptor too small")
    require((context_page, context_pages) == (1, 1), "unexpected UEFI VP context")

    firmware_gpas = range(FIRMWARE_BASE, FIRMWARE_BASE + FIRMWARE_SIZE, PAGE_SIZE)
    missing = [gpa for gpa in firmware_gpas if gpa not in pages]
    require(not missing, f"missing firmware pages: {missing[:8]}")
    extracted = b"".join(pages[gpa] for gpa in firmware_gpas)
    require(extracted == firmware, "embedded UEFI differs from the validated MSVM.fd")
    return {
        "schema_version": 1,
        "scope": "offline_artifact_inspection",
        "openhcl_source_revision": "f60e3d6a57ce5d0cfee48ead3bca5ce9908effba",
        "igvm_format_revision": "b7e717d40653f8c2382342eb7097dcd3ec0568de",
        "igvm_size": total,
        "igvm_sha256": sha256(image),
        "igvm_format_version": version,
        "header_crc32": f"{checksum:08x}",
        "header_crc32_verified": True,
        "platform": {
            "compatibility_mask": mask,
            "type": "VSM_ISOLATION",
            "version": platform_version,
            "highest_vtl": highest_vtl,
            "shared_gpa_boundary": shared_boundary,
        },
        "vtl0_measured_configuration": {
            "gpa": 0,
            "supported_vtl0_bits": supported,
            "uefi_base_page": base_page,
            "uefi_region_pages_including_misc": region_pages,
            "vp_context_base_page": context_page,
            "vp_context_page_count": context_pages,
        },
        "firmware_gpa_start": FIRMWARE_BASE,
        "firmware_gpa_end_exclusive": FIRMWARE_BASE + FIRMWARE_SIZE,
        "firmware_pages_compared": FIRMWARE_SIZE // PAGE_SIZE,
        "firmware_size": len(extracted),
        "firmware_sha256": sha256(extracted),
        "firmware_byte_equality_verified": True,
        "first_firmware_page_file_offset": file_offsets[FIRMWARE_BASE],
        "guest_boot_verified": False,
    }, extracted


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--igvm", type=Path, required=True)
    parser.add_argument("--firmware", type=Path, required=True)
    parser.add_argument("--firmware-sha256", required=True)
    parser.add_argument("--receipt", type=Path, required=True)
    parser.add_argument("--extracted", type=Path, required=True)
    args = parser.parse_args()
    require(not args.receipt.exists(), "refusing to overwrite an existing receipt")
    require(not args.extracted.exists(), "refusing to overwrite extracted firmware")
    result, extracted = inspect_image(
        args.igvm.read_bytes(), args.firmware.read_bytes(), args.firmware_sha256
    )
    result.update(
        checked_utc=datetime.now(timezone.utc).isoformat(),
        igvm_path=str(args.igvm.resolve()),
        firmware_path=str(args.firmware.resolve()),
        extracted_firmware_path=str(args.extracted.resolve()),
        verifier_sha256=sha256(Path(__file__).read_bytes()),
    )
    with args.extracted.open("xb") as output:
        output.write(extracted)
    with args.receipt.open("x", encoding="utf-8") as output:
        json.dump(result, output, indent=2)
        output.write("\n")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        print(f"Verification failed: {error}", file=sys.stderr)
        sys.exit(1)
