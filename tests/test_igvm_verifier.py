"""Unit tests for the offline OpenHCL IGVM v1 verifier (scripts/openhcl/verify_igvm.py)."""

import hashlib
import importlib.util
import struct
import unittest
import zlib
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "verify_igvm", ROOT / "scripts/openhcl/verify_igvm.py"
)
verify_igvm = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(verify_igvm)


def build_synthetic_igvm(firmware: bytes) -> bytes:
    """Construct a minimal valid pinned-layout IGVM v1 image embedding firmware."""
    page_size = verify_igvm.PAGE_SIZE
    fw_base = verify_igvm.FIRMWARE_BASE
    fw_pages = len(firmware) // page_size

    # Platform header (kind 0x1, len 16): mask=1, highest_vtl=2, type=1, version=1, shared_boundary=0
    var_headers = bytearray()
    var_headers += struct.pack("<II", 0x1, 16)
    var_headers += struct.pack("<IBBHQ", 1, 2, 1, 1, 0)

    # Calculate header size: 1 platform header (24B) + (1 + fw_pages) page-data headers (32B each)
    page_header_count = 1 + fw_pages
    var_size = 24 + page_header_count * 32
    data_start = 24 + var_size

    # VTL0 measured config page at GPA 0
    vtl0_cfg = struct.pack(
        "<6Q",
        0x4F48434C56544C30,
        1,
        fw_base // page_size,
        fw_pages,
        1,
        1,
    ).ljust(page_size, b"\0")

    var_headers += struct.pack("<II", 0x302, 24)
    var_headers += struct.pack("<QIIIHH", 0, 1, data_start, 0, 0, 0)

    for idx in range(fw_pages):
        gpa = fw_base + idx * page_size
        file_offset = data_start + (idx + 1) * page_size
        var_headers += struct.pack("<II", 0x302, 24)
        var_headers += struct.pack("<QIIIHH", gpa, 1, file_offset, 0, 0, 0)

    assert len(var_headers) == var_size
    total_size = data_start + page_size + len(firmware)

    fixed_no_crc = struct.pack("<6I", 0x4D564749, 1, 24, var_size, total_size, 0)
    crc = zlib.crc32(fixed_no_crc)
    crc = zlib.crc32(bytes(var_headers), crc)
    fixed = struct.pack("<6I", 0x4D564749, 1, 24, var_size, total_size, crc)
    return fixed + bytes(var_headers) + vtl0_cfg + firmware


class IgvmVerifierTests(unittest.TestCase):
    def test_valid_synthetic_igvm_passes_byte_exact_verification(self):
        firmware = bytes(range(256)) * (verify_igvm.FIRMWARE_SIZE // 256)
        fw_hash = hashlib.sha256(firmware).hexdigest()
        image = build_synthetic_igvm(firmware)
        receipt, extracted = verify_igvm.inspect_image(image, firmware, fw_hash)
        self.assertTrue(receipt["header_crc32_verified"])
        self.assertTrue(receipt["firmware_byte_equality_verified"])
        self.assertEqual(receipt["firmware_sha256"], fw_hash)
        self.assertEqual(extracted, firmware)

    def test_corrupted_embedded_uefi_is_rejected(self):
        firmware = b"\x55" * verify_igvm.FIRMWARE_SIZE
        fw_hash = hashlib.sha256(firmware).hexdigest()
        image = bytearray(build_synthetic_igvm(firmware))
        image[-1] ^= 0xFF
        with self.assertRaises(ValueError):
            verify_igvm.inspect_image(bytes(image), firmware, fw_hash)

    def test_corrupted_header_crc_is_rejected(self):
        firmware = b"\xAA" * verify_igvm.FIRMWARE_SIZE
        fw_hash = hashlib.sha256(firmware).hexdigest()
        image = bytearray(build_synthetic_igvm(firmware))
        image[20] ^= 0x01
        with self.assertRaises(ValueError):
            verify_igvm.inspect_image(bytes(image), firmware, fw_hash)


if __name__ == "__main__":
    unittest.main()
