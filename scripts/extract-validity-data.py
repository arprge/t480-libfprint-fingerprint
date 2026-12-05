#!/usr/bin/env python3
"""Generate HMAC-SHA256-verified runtime data files for libfprint's validity driver.

Because upstream libfprint cannot redistribute proprietary Synaptics/Lenovo blobs,
this script extracts the required blobs locally from an existing `python-validity`
(`validitysensor` Python package) installation or checkout, appends the 32-byte
HMAC-SHA256 integrity trailer expected by MR !626, and writes them to
/usr/share/libfprint/validity/ (or a custom --output directory).

No proprietary blobs are stored in this repository.
"""

from __future__ import annotations

import argparse
import hashlib
import hmac
import re
import shutil
import sys
from binascii import unhexlify
from pathlib import Path

# Non-secret integrity key defined in libfprint MR !626 (validity_data.c)
HMAC_KEY = b"libfprint-validity-data-integrit"


def write_signed(path: Path, payload: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    digest = hmac.new(HMAC_KEY, payload, hashlib.sha256).digest()
    path.write_bytes(payload + digest)
    print(f"  wrote {path} ({len(payload)} B + 32 B HMAC)")


def extract_unhex(source: str, var_name: str) -> bytes:
    pattern = rf"{re.escape(var_name)}\s*=\s*unhex\(\s*(['\"]{{3}})(.*?)\1\s*\)"
    match = re.search(pattern, source, re.DOTALL)
    if not match:
        raise ValueError(f"Could not find {var_name} = unhex(...) in source")
    cleaned = re.sub(r"\s+", "", match.group(2))
    return unhexlify(cleaned)


def extract_unhexlify(source: str, var_name: str) -> bytes:
    pattern = rf"{re.escape(var_name)}\s*=\s*unhexlify\(\s*['\"]([0-9a-fA-F]+)['\"]\s*\)"
    match = re.search(pattern, source)
    if not match:
        raise ValueError(f"Could not find {var_name} = unhexlify(...) in source")
    return unhexlify(match.group(1))


def extract_fw_pubkey(tls_source: str) -> tuple[bytes, bytes]:
    pattern = (
        r"fwpub\s*=\s*ec\.EllipticCurvePublicNumbers\(\s*"
        r"(0x[0-9a-fA-F]+)\s*,\s*"
        r"(0x[0-9a-fA-F]+)\s*,"
    )
    match = re.search(pattern, tls_source, re.DOTALL)
    if not match:
        raise ValueError("Could not find fwpub = ec.EllipticCurvePublicNumbers(x, y, ...) in tls.py")
    x = int(match.group(1), 16).to_bytes(32, "little")
    y = int(match.group(2), 16).to_bytes(32, "little")
    return x, y


def find_validitysensor_dir(explicit: Path | None) -> Path:
    candidates: list[Path] = []
    if explicit is not None:
        candidates.append(explicit)
        if (explicit / "validitysensor").is_dir():
            candidates.insert(0, explicit / "validitysensor")
    else:
        for base in [
            Path("/usr/lib/python3/dist-packages/validitysensor"),
            *Path("/usr/lib").glob("python3.*/site-packages/validitysensor"),
            *Path("/usr/local/lib").glob("python3.*/site-packages/validitysensor"),
        ]:
            candidates.append(base)

    for cand in candidates:
        if (cand / "blobs_9a.py").is_file() and (cand / "tls.py").is_file():
            return cand

    raise FileNotFoundError(
        "Could not locate the 'validitysensor' directory containing blobs_9a.py and tls.py.\n"
        "Pass --source /path/to/python-validity/validitysensor (e.g. a local clone of "
        "https://github.com/uunicorn/python-validity)."
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--source",
        type=Path,
        default=None,
        help="Path to validitysensor/ directory (or python-validity repo root)",
    )
    parser.add_argument(
        "--fwext",
        type=Path,
        default=None,
        help="Optional path to 6_07f_lenovo_mis_qm.xpfwext to copy into output dir",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=Path("/usr/share/libfprint/validity"),
        help="Destination directory (default: /usr/share/libfprint/validity)",
    )
    args = parser.parse_args()

    vs_dir = find_validitysensor_dir(args.source)
    print(f"==> Extracting blobs from {vs_dir} -> {args.output}")

    blobs_9a_src = (vs_dir / "blobs_9a.py").read_text(encoding="utf-8")
    tls_src = (vs_dir / "tls.py").read_text(encoding="utf-8")
    init_flash_src = (vs_dir / "init_flash.py").read_text(encoding="utf-8")

    # Shared TLS / pairing constants
    write_signed(args.output / "tls_password.bin", extract_unhexlify(tls_src, "password_hardcoded"))
    write_signed(args.output / "gwk_sign.bin", extract_unhexlify(tls_src, "gwk_sign_hardcoded"))
    write_signed(args.output / "ca_pubkey.bin", extract_unhex(tls_src, "crt_hardcoded"))
    write_signed(
        args.output / "partition_sig_standard.bin",
        extract_unhex(init_flash_src, "partition_signature"),
    )
    write_signed(
        args.output / "partition_sig_0090.bin",
        extract_unhex(init_flash_src, "partition_signature_0090"),
    )

    fw_x, fw_y = extract_fw_pubkey(tls_src)
    write_signed(args.output / "fw_pubkey_x.bin", fw_x)
    write_signed(args.output / "fw_pubkey_y.bin", fw_y)

    # Device-specific blobs for Synaptics 06cb:009a
    dev_dir = args.output / "06cb_009a"
    write_signed(dev_dir / "init.bin", extract_unhex(blobs_9a_src, "init_hardcoded"))
    write_signed(
        dev_dir / "init_clean_slate.bin",
        extract_unhex(blobs_9a_src, "init_hardcoded_clean_slate"),
    )
    write_signed(dev_dir / "reset.bin", extract_unhex(blobs_9a_src, "reset_blob"))
    write_signed(dev_dir / "db_write_enable.bin", extract_unhex(blobs_9a_src, "db_write_enable"))

    # Optional Lenovo firmware extension (.xpfwext)
    fwext_candidates = [
        args.fwext,
        Path("/usr/share/python-validity/6_07f_lenovo_mis_qm.xpfwext"),
        vs_dir.parent / "6_07f_lenovo_mis_qm.xpfwext",
    ]
    fwext_src = next((p for p in fwext_candidates if p and p.is_file()), None)
    if fwext_src:
        dst = args.output / fwext_src.name
        shutil.copy2(fwext_src, dst)
        print(f"  copied {dst} ({dst.stat().st_size} B)")
    else:
        print(
            "  note: 6_07f_lenovo_mis_qm.xpfwext not found automatically.\n"
            "        If your sensor is not already initialized, extract it from Lenovo's\n"
            "        Windows driver (or python-validity's validity-sensors-firmware) and\n"
            f"        place it in {args.output}/6_07f_lenovo_mis_qm.xpfwext"
        )

    print("==> Done!")
    return 0


if __name__ == "__main__":
    sys.exit(main())
