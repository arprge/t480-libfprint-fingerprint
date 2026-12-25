#!/usr/bin/env python3
"""Generate HMAC-SHA256-verified runtime data files for libfprint's validity driver.

Because upstream libfprint cannot redistribute proprietary Synaptics/Lenovo blobs,
this script extracts the required blobs locally from `python-validity` (either from
a local checkout via --source or fetched directly via --fetch), appends the 32-byte
HMAC-SHA256 integrity trailer expected by MR !626, and optionally downloads and
extracts Lenovo's 6_07f_lenovo_mis_qm.xpfwext firmware extension via --fetch-firmware
(using `innoextract` when installed, or a built-in pure-Python Inno Setup extractor).

No proprietary blobs are stored in this repository.
"""

from __future__ import annotations

import argparse
import hashlib
import hmac
import lzma
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import zlib
from binascii import unhexlify
from pathlib import Path

# Non-secret integrity key defined in libfprint MR !626 (validity_data.c)
HMAC_KEY = b"libfprint-validity-data-integrit"

PYTHON_VALIDITY_RAW = (
    "https://raw.githubusercontent.com/uunicorn/python-validity/master/validitysensor"
)

LENOVO_DRIVER_URL = "https://download.lenovo.com/pccbbs/mobiles/nz3gf07w.exe"
LENOVO_DRIVER_SHA512 = (
    "a4a4e6058b1ea8ab721953d2cfd775a1e7bc589863d160e5ebbb90344858f147"
    "d695103677a8df0b2de0c95345df108bda97196245b067f45630038fb7c807cd"
)
FWEXT_NAME = "6_07f_lenovo_mis_qm.xpfwext"
FWEXT_SHA256 = "ed2b1b5818c4072dd5c1a66e5d556888e81e3806ab0fc653164bea823ccfa2b1"

# Expected SHA-256 of every generated runtime file (payload + 32 B HMAC for .bin)
EXPECTED_OUTPUT_SHA256 = {
    "06cb_009a/db_write_enable.bin": "943569128f8190481ba32c06276e2f9912324a60f882b4a0102c0224f259a680",
    "06cb_009a/init.bin": "a2d545c2d69c3657f06d3583e95c17caea25ba62fdab8ea7bb194d2b7c92f4c4",
    "06cb_009a/init_clean_slate.bin": "af4e9f35aa6c432a6556d743a5e4da8539f3d8c105f6243820e8bab3b32d9704",
    "06cb_009a/reset.bin": "a928b9e4f014c671c3c8bc0d787424ee13f6f45ae1e67e85b418f5479ea38d76",
    "6_07f_lenovo_mis_qm.xpfwext": FWEXT_SHA256,
    "ca_pubkey.bin": "edc24214c954d40cce650b3896c7d4c8c6e73b479ddac830213ca05e731c93ab",
    "fw_pubkey_x.bin": "bee4814c74c5f1effe5dc26772c7531dbb1a14c70647cb8a14c8233a1cd0a72a",
    "fw_pubkey_y.bin": "38a4e723c82fee10ae48564294f16a3542294b1f0415ffaaf99b7a1ffa7af3d2",
    "gwk_sign.bin": "2d5206dd6fbdb62a8d04fa46f13219bfafe2dd8e2e09b21606f6c0fc87c8429c",
    "partition_sig_0090.bin": "1a7b19fda262fd6b9779c0f94491f3a059489e529e6ad6d15853b501cbe7c822",
    "partition_sig_standard.bin": "42e7cb9afc2ead80b4c1e2edfc12db4f79a4c652f32327e899a46f849eb2c0da",
    "tls_password.bin": "9bccbf4b561a4c3dda02a4dfd93c8fc5d12bcc46899b3b9ddd2d71a446941965",
}


def write_signed(root: Path, rel_path: str, payload: bytes) -> None:
    path = root / rel_path
    path.parent.mkdir(parents=True, exist_ok=True)
    digest = hmac.new(HMAC_KEY, payload, hashlib.sha256).digest()
    blob = payload + digest
    actual_sha256 = hashlib.sha256(blob).hexdigest()
    expected_sha256 = EXPECTED_OUTPUT_SHA256.get(rel_path)
    if expected_sha256 and actual_sha256 != expected_sha256:
        raise RuntimeError(
            f"Checksum mismatch for generated file '{rel_path}' "
            "(upstream python-validity source may have changed).\n"
            f"  expected SHA-256: {expected_sha256}\n"
            f"  actual   SHA-256: {actual_sha256}"
        )
    path.write_bytes(blob)
    print(f"  wrote {path} ({len(payload)} B + 32 B HMAC, SHA-256 OK)")


def verify_directory(root: Path) -> int:
    print(f"==> Verifying runtime blobs in {root}...")
    failed = 0
    for rel_path, expected_sha256 in sorted(EXPECTED_OUTPUT_SHA256.items()):
        path = root / rel_path
        if not path.is_file():
            print(f"  MISSING  {rel_path}")
            failed += 1
            continue
        data = path.read_bytes()
        actual_sha256 = hashlib.sha256(data).hexdigest()
        if actual_sha256 != expected_sha256:
            print(f"  BAD SHA  {rel_path} (got {actual_sha256})")
            failed += 1
            continue
        if rel_path.endswith(".bin"):
            payload, mac = data[:-32], data[-32:]
            expected_mac = hmac.new(HMAC_KEY, payload, hashlib.sha256).digest()
            if not hmac.compare_digest(mac, expected_mac):
                print(f"  BAD HMAC {rel_path}")
                failed += 1
                continue
        print(f"  OK       {rel_path}")
    if failed:
        print(f"==> Verification failed ({failed} issue(s)).", file=sys.stderr)
        return 1
    print("==> All 12 files verified (SHA-256 + HMAC-SHA256 OK).")
    return 0


def extract_unhex(source: str, var_name: str) -> bytes:
    pattern = rf"{re.escape(var_name)}\s*=\s*unhex\(\s*(['\"]{{3}})(.*?)\1\s*\)"
    match = re.search(pattern, source, re.DOTALL)
    if not match:
        raise ValueError(
            f"Could not find '{var_name} = unhex(...)' in validitysensor source "
            "(the upstream file format may have changed)."
        )
    cleaned = re.sub(r"\s+", "", match.group(2))
    try:
        return unhexlify(cleaned)
    except ValueError as exc:
        raise ValueError(f"Invalid hexadecimal data in '{var_name}': {exc}") from None


def extract_unhexlify(source: str, var_name: str) -> bytes:
    pattern = rf"{re.escape(var_name)}\s*=\s*unhexlify\(\s*['\"]([0-9a-fA-F]+)['\"]\s*\)"
    match = re.search(pattern, source)
    if not match:
        raise ValueError(
            f"Could not find '{var_name} = unhexlify(...)' in validitysensor source "
            "(the upstream file format may have changed)."
        )
    try:
        return unhexlify(match.group(1))
    except ValueError as exc:
        raise ValueError(f"Invalid hexadecimal data in '{var_name}': {exc}") from None


def extract_fw_pubkey(tls_source: str) -> tuple[bytes, bytes]:
    pattern = (
        r"fwpub\s*=\s*ec\.EllipticCurvePublicNumbers\(\s*"
        r"(0x[0-9a-fA-F]+)\s*,\s*"
        r"(0x[0-9a-fA-F]+)\s*,"
    )
    match = re.search(pattern, tls_source, re.DOTALL)
    if not match:
        raise ValueError(
            "Could not find 'fwpub = ec.EllipticCurvePublicNumbers(x, y, ...)' in tls.py "
            "(the upstream file format may have changed)."
        )
    x = int(match.group(1), 16).to_bytes(32, "little")
    y = int(match.group(2), 16).to_bytes(32, "little")
    return x, y


def fetch_url(url: str, referer: str | None = None, retries: int = 3) -> bytes:
    if not url.startswith("https://"):
        raise ValueError(f"Refusing to download from non-HTTPS URL: {url}")

    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0 (X11; U; Linux)"})
    if referer:
        req.add_header("Referer", referer)

    last_error = ""
    for attempt in range(1, retries + 1):
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                chunks: list[bytes] = []
                while chunk := resp.read(65536):
                    chunks.append(chunk)
                return b"".join(chunks)
        except urllib.error.HTTPError as exc:
            last_error = f"server returned HTTP {exc.code} ({exc.reason})"
            if 400 <= exc.code < 500 and exc.code not in (408, 429):
                break
        except (TimeoutError, urllib.error.URLError, OSError) as exc:
            reason = getattr(exc, "reason", exc)
            if isinstance(reason, TimeoutError):
                last_error = "connection timed out"
            else:
                last_error = f"network error: {reason}"

        if attempt < retries:
            wait_s = attempt * 2
            print(
                f"  warning: download failed ({last_error}); retrying in {wait_s}s "
                f"(attempt {attempt + 1}/{retries})...",
                file=sys.stderr,
            )
            time.sleep(wait_s)

    hint = ""
    if url == LENOVO_DRIVER_URL:
        hint = f"\nYou can retry later or pass a local copy with --fwext /path/to/{FWEXT_NAME}."
    raise RuntimeError(
        f"Failed to download {url} after {attempt} attempt(s): {last_error}.{hint}"
    )


def load_sources(explicit: Path | None, fetch: bool) -> tuple[str, str, str]:
    if fetch:
        print(f"==> Fetching validitysensor files from {PYTHON_VALIDITY_RAW}...")
        return (
            fetch_url(f"{PYTHON_VALIDITY_RAW}/blobs_9a.py").decode("utf-8"),
            fetch_url(f"{PYTHON_VALIDITY_RAW}/tls.py").decode("utf-8"),
            fetch_url(f"{PYTHON_VALIDITY_RAW}/init_flash.py").decode("utf-8"),
        )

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
        if (
            (cand / "blobs_9a.py").is_file()
            and (cand / "tls.py").is_file()
            and (cand / "init_flash.py").is_file()
        ):
            print(f"==> Reading validitysensor sources from {cand}...")
            return (
                (cand / "blobs_9a.py").read_text(encoding="utf-8"),
                (cand / "tls.py").read_text(encoding="utf-8"),
                (cand / "init_flash.py").read_text(encoding="utf-8"),
            )

    raise FileNotFoundError(
        "Could not locate local 'validitysensor' sources.\n"
        "Re-run with --fetch to download them automatically, or pass --source /path/to/python-validity."
    )


def _read_inno_block(buf: bytes, offset: int) -> tuple[bytes, int]:
    """Read and optionally LZMA1-decompress one Inno Setup 5.x header block."""
    if offset + 9 > len(buf):
        raise RuntimeError("Truncated Inno Setup header block")

    block_crc, block_size, compressed = struct.unpack_from("<IIB", buf, offset)
    actual_hdr_crc = zlib.crc32(buf[offset + 4 : offset + 9]) & 0xFFFFFFFF
    if actual_hdr_crc != block_crc:
        raise RuntimeError(
            f"Inno Setup block header CRC mismatch at {offset:#x}: "
            f"expected {block_crc:#x}, got {actual_hdr_crc:#x}"
        )

    pos = offset + 9
    end = pos + block_size
    if end > len(buf):
        raise RuntimeError("Truncated Inno Setup block payload")

    raw = bytearray()
    while pos < end:
        if pos + 4 > end:
            raise RuntimeError("Truncated Inno Setup chunk header")
        (chunk_crc,) = struct.unpack_from("<I", buf, pos)
        pos += 4
        take = min(4096, end - pos)
        chunk = buf[pos : pos + take]
        actual_chunk_crc = zlib.crc32(chunk) & 0xFFFFFFFF
        if actual_chunk_crc != chunk_crc:
            raise RuntimeError(
                f"Inno Setup block chunk CRC mismatch at {pos:#x}: "
                f"expected {chunk_crc:#x}, got {actual_chunk_crc:#x}"
            )
        raw.extend(chunk)
        pos += take

    if not compressed:
        return bytes(raw), pos

    if len(raw) < 5:
        raise RuntimeError("Truncated LZMA1 properties in Inno Setup header block")

    props = raw[:5]
    pb_lp_lc = props[0]
    lc = pb_lp_lc % 9
    rem = pb_lp_lc // 9
    lp = rem % 5
    pb = rem // 5
    (dict_size,) = struct.unpack_from("<I", props, 1)
    decompressor = lzma.LZMADecompressor(
        format=lzma.FORMAT_RAW,
        filters=[
            {
                "id": lzma.FILTER_LZMA1,
                "lc": lc,
                "lp": lp,
                "pb": pb,
                "dict_size": dict_size,
            }
        ],
    )
    return decompressor.decompress(bytes(raw[5:])), pos


def _extract_fwext_python(exe_data: bytes) -> bytes:
    """Pure-Python extractor for Lenovo's Inno Setup 5.5.7 unicode installer."""
    idx = exe_data.find(b"rDlPtS")
    if idx < 0 or idx + 40 > len(exe_data):
        raise RuntimeError("Could not locate Inno Setup SetupLdr offset table (rDlPtS)")

    vals = struct.unpack_from("<7I", exe_data, idx + 12)
    hdr_off, data_off = vals[5], vals[6]

    if exe_data[hdr_off : hdr_off + 22] != b"Inno Setup Setup Data ":
        raise RuntimeError("Unexpected Inno Setup header magic")
    if exe_data[data_off : data_off + 4] != b"zlb\x1a":
        raise RuntimeError("Unexpected Inno Setup data chunk magic")

    _block1, next_off = _read_inno_block(exe_data, hdr_off + 64)
    block2, _ = _read_inno_block(exe_data, next_off)
    if len(block2) == 0 or len(block2) % 74 != 0:
        raise RuntimeError(f"Unexpected Inno Setup data entry table size: {len(block2)}")

    prop = exe_data[data_off + 4]
    dict_size = (2 | (prop & 1)) << (prop // 2 + 11) if prop < 40 else (1 << 32) - 1
    chunk_sz = struct.unpack_from("<IIIQQQ", block2, 0)[5]

    stream_end = data_off + 4 + chunk_sz
    if stream_end > len(exe_data):
        raise RuntimeError("Truncated Inno Setup LZMA2 data stream")

    decompressor = lzma.LZMADecompressor(
        format=lzma.FORMAT_RAW,
        filters=[{"id": lzma.FILTER_LZMA2, "dict_size": dict_size}],
    )
    decompressed = decompressor.decompress(exe_data[data_off + 5 : stream_end])

    for off in range(0, len(block2), 74):
        _fs, _ls, _start_off, file_off, file_sz, _csz = struct.unpack_from("<IIIQQQ", block2, off)
        entry_sha1 = block2[off + 36 : off + 56]
        blob = decompressed[file_off : file_off + file_sz]
        if (
            hashlib.sha256(blob).hexdigest() == FWEXT_SHA256
            and hashlib.sha1(blob).digest() == entry_sha1
        ):
            return blob

    raise RuntimeError(f"Could not find {FWEXT_NAME} inside Lenovo driver archive")


def fetch_and_extract_firmware(output_dir: Path) -> None:
    print(f"==> Downloading Lenovo Windows driver ({LENOVO_DRIVER_URL})...")
    data = fetch_url(LENOVO_DRIVER_URL, referer=LENOVO_DRIVER_URL)

    actual_sha512 = hashlib.sha512(data).hexdigest()
    if actual_sha512 != LENOVO_DRIVER_SHA512:
        raise RuntimeError(
            "Downloaded Lenovo driver failed SHA-512 verification "
            "(the download may be corrupted or Lenovo updated the archive).\n"
            f"  expected SHA-512: {LENOVO_DRIVER_SHA512}\n"
            f"  actual   SHA-512: {actual_sha512}"
        )

    if shutil.which("innoextract"):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            exe_path = tmp_path / "nz3gf07w.exe"
            exe_path.write_bytes(data)

            try:
                subprocess.run(
                    [
                        "innoextract",
                        "--silent",
                        "--output-dir",
                        str(tmp_path),
                        "--include",
                        FWEXT_NAME,
                        "--collisions",
                        "overwrite",
                        str(exe_path),
                    ],
                    check=True,
                )
            except subprocess.CalledProcessError as exc:
                raise RuntimeError(
                    f"innoextract failed with exit code {exc.returncode} while extracting "
                    f"{FWEXT_NAME} from the Lenovo driver archive."
                ) from None

            matches = list(tmp_path.rglob(FWEXT_NAME))
            if not matches:
                raise RuntimeError(
                    f"Could not find '{FWEXT_NAME}' inside the Lenovo driver archive."
                )

            fw_bytes = matches[0].read_bytes()
    else:
        print("  innoextract not found; using built-in pure-Python Inno Setup extractor...")
        try:
            fw_bytes = _extract_fwext_python(data)
        except (lzma.LZMAError, struct.error) as exc:
            raise RuntimeError(
                f"Failed to decompress the Lenovo driver archive: {exc}."
            ) from None

    actual_sha256 = hashlib.sha256(fw_bytes).hexdigest()
    if actual_sha256 != FWEXT_SHA256:
        raise RuntimeError(
            f"Extracted firmware '{FWEXT_NAME}' failed SHA-256 verification.\n"
            f"  expected SHA-256: {FWEXT_SHA256}\n"
            f"  actual   SHA-256: {actual_sha256}"
        )

    dst = output_dir / FWEXT_NAME
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_bytes(fw_bytes)
    print(f"  extracted {dst} ({len(fw_bytes)} B, SHA-256 verified)")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--source",
        type=Path,
        default=None,
        help="Path to local validitysensor/ directory (or python-validity repo root)",
    )
    parser.add_argument(
        "--fetch",
        action="store_true",
        help="Fetch blobs_9a.py / tls.py / init_flash.py directly from uunicorn/python-validity",
    )
    parser.add_argument(
        "--fwext",
        type=Path,
        default=None,
        help=f"Path to a local {FWEXT_NAME} file to copy into output dir",
    )
    parser.add_argument(
        "--fetch-firmware",
        action="store_true",
        help=f"Download Lenovo's Windows driver and extract verified {FWEXT_NAME} (uses innoextract if available, else pure-Python fallback)",
    )
    parser.add_argument(
        "--verify",
        action="store_true",
        help="Verify SHA-256 and HMAC-SHA256 of existing files in --output and exit",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=Path("/usr/share/libfprint/validity"),
        help="Destination directory (default: /usr/share/libfprint/validity)",
    )
    args = parser.parse_args()

    if args.verify:
        return verify_directory(args.output)

    blobs_9a_src, tls_src, init_flash_src = load_sources(args.source, args.fetch)
    print(f"==> Writing HMAC-verified blobs to {args.output}")

    # Shared TLS / pairing constants
    write_signed(args.output, "tls_password.bin", extract_unhexlify(tls_src, "password_hardcoded"))
    write_signed(args.output, "gwk_sign.bin", extract_unhexlify(tls_src, "gwk_sign_hardcoded"))
    write_signed(args.output, "ca_pubkey.bin", extract_unhex(tls_src, "crt_hardcoded"))
    write_signed(
        args.output,
        "partition_sig_standard.bin",
        extract_unhex(init_flash_src, "partition_signature"),
    )
    write_signed(
        args.output,
        "partition_sig_0090.bin",
        extract_unhex(init_flash_src, "partition_signature_0090"),
    )

    fw_x, fw_y = extract_fw_pubkey(tls_src)
    write_signed(args.output, "fw_pubkey_x.bin", fw_x)
    write_signed(args.output, "fw_pubkey_y.bin", fw_y)

    # Device-specific blobs for Synaptics 06cb:009a
    write_signed(args.output, "06cb_009a/init.bin", extract_unhex(blobs_9a_src, "init_hardcoded"))
    write_signed(
        args.output,
        "06cb_009a/init_clean_slate.bin",
        extract_unhex(blobs_9a_src, "init_hardcoded_clean_slate"),
    )
    write_signed(args.output, "06cb_009a/reset.bin", extract_unhex(blobs_9a_src, "reset_blob"))
    write_signed(
        args.output,
        "06cb_009a/db_write_enable.bin",
        extract_unhex(blobs_9a_src, "db_write_enable"),
    )

    # Lenovo firmware extension (.xpfwext)
    if args.fetch_firmware:
        fetch_and_extract_firmware(args.output)
    else:
        fwext_candidates = [
            args.fwext,
            Path(f"/usr/share/python-validity/{FWEXT_NAME}"),
            args.source / FWEXT_NAME if args.source else None,
            args.source.parent / FWEXT_NAME if args.source else None,
        ]
        fwext_src = next((p for p in fwext_candidates if p and p.is_file()), None)
        if fwext_src:
            dst = args.output / FWEXT_NAME
            shutil.copy2(fwext_src, dst)
            print(f"  copied {dst} ({dst.stat().st_size} B)")
        elif not (args.output / FWEXT_NAME).is_file():
            print(
                f"  note: {FWEXT_NAME} not present yet. Re-run with --fetch-firmware to\n"
                "        download and extract it automatically from Lenovo."
            )

    print("==> Done!")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (FileNotFoundError, ValueError, RuntimeError, OSError, subprocess.SubprocessError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        sys.exit(1)
