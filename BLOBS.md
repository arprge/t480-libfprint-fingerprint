# Runtime Blobs & Verification (`/usr/share/libfprint/validity/`)

None of the files in `/usr/share/libfprint/validity/` are stored in this repo, and none of them contain user keys or fingerprint templates. They are the factory Synaptics protocol constants and Lenovo firmware extension required by `libfprint` MR !626's `validity` driver, generated locally on your machine.

On **AerynOS**, because `moss` atomically swaps `/usr` on every transaction, `install.sh` extracts and verifies the blobs in a temporary directory and packages them into a local `libfprint-validity-data` `.stone` package so `/usr/share/libfprint/validity/` stays managed by `moss` and survives system updates without leaving duplicate blob copies on disk.

On **Arch Linux**, `install.sh` (or `arch/libfprint-validity-t480-data/PKGBUILD`) similarly packages the locally extracted and verified blobs into `libfprint-validity-t480-data` so `/usr/share/libfprint/validity/` is owned and cleanly removed by `pacman`.

## Where they come from

1. **11 `.bin` files** — extracted as plain text (never imported or executed) from [`uunicorn/python-validity`](https://github.com/uunicorn/python-validity):
   - `tls_password.bin`, `gwk_sign.bin`, `ca_pubkey.bin`, `fw_pubkey_x.bin`, `fw_pubkey_y.bin`: Synaptics' hardcoded factory TLS handshake/certificate constants from `tls.py`.
   - `partition_sig_standard.bin`, `partition_sig_0090.bin`: Flash partition signatures from `init_flash.py`.
   - `06cb_009a/{init,init_clean_slate,reset,db_write_enable}.bin`: Sensor init/reset command sequences for `06cb:009a` from `blobs_9a.py`.
   - Each `.bin` file has a 32-byte `HMAC-SHA256` trailer (key `"libfprint-validity-data-integrit"`) required by MR !626 for corruption detection.

2. **`6_07f_lenovo_mis_qm.xpfwext`** — extracted from Lenovo's official Windows driver installer [`nz3gf07w.exe`](https://download.lenovo.com/pccbbs/mobiles/nz3gf07w.exe) (SHA-512 verified before extraction, SHA-256 verified after). Uses `innoextract` when installed, or the built-in pure-Python Inno Setup extractor fallback when `innoextract` is unavailable (e.g. on AerynOS).

### Verify installed blobs

Using the helper script (checks SHA-256 + HMAC-SHA256):

```bash
python3 scripts/extract-validity-data.py --verify
```

Or independently with `sha256sum` (no Python script involved):

```bash
(cd /usr/share/libfprint/validity && sha256sum -c) <<'EOF'
943569128f8190481ba32c06276e2f9912324a60f882b4a0102c0224f259a680  06cb_009a/db_write_enable.bin
a2d545c2d69c3657f06d3583e95c17caea25ba62fdab8ea7bb194d2b7c92f4c4  06cb_009a/init.bin
af4e9f35aa6c432a6556d743a5e4da8539f3d8c105f6243820e8bab3b32d9704  06cb_009a/init_clean_slate.bin
a928b9e4f014c671c3c8bc0d787424ee13f6f45ae1e67e85b418f5479ea38d76  06cb_009a/reset.bin
ed2b1b5818c4072dd5c1a66e5d556888e81e3806ab0fc653164bea823ccfa2b1  6_07f_lenovo_mis_qm.xpfwext
edc24214c954d40cce650b3896c7d4c8c6e73b479ddac830213ca05e731c93ab  ca_pubkey.bin
bee4814c74c5f1effe5dc26772c7531dbb1a14c70647cb8a14c8233a1cd0a72a  fw_pubkey_x.bin
38a4e723c82fee10ae48564294f16a3542294b1f0415ffaaf99b7a1ffa7af3d2  fw_pubkey_y.bin
2d5206dd6fbdb62a8d04fa46f13219bfafe2dd8e2e09b21606f6c0fc87c8429c  gwk_sign.bin
1a7b19fda262fd6b9779c0f94491f3a059489e529e6ad6d15853b501cbe7c822  partition_sig_0090.bin
42e7cb9afc2ead80b4c1e2edfc12db4f79a4c652f32327e899a46f849eb2c0da  partition_sig_standard.bin
9bccbf4b561a4c3dda02a4dfd93c8fc5d12bcc46899b3b9ddd2d71a446941965  tls_password.bin
EOF
```

## Or install blobs manually

### Extract manually from a local `python-validity` clone

```bash
git clone --depth 1 https://github.com/uunicorn/python-validity.git /tmp/python-validity
sudo python3 scripts/extract-validity-data.py --source /tmp/python-validity --fetch-firmware
rm -rf /tmp/python-validity
```

### Extract `6_07f_lenovo_mis_qm.xpfwext` manually from Lenovo

```bash
curl -fsSL -A "Mozilla/5.0 (X11; U; Linux)" \
  -o /tmp/nz3gf07w.exe https://download.lenovo.com/pccbbs/mobiles/nz3gf07w.exe
echo "a4a4e6058b1ea8ab721953d2cfd775a1e7bc589863d160e5ebbb90344858f147d695103677a8df0b2de0c95345df108bda97196245b067f45630038fb7c807cd  /tmp/nz3gf07w.exe" | sha512sum -c -
innoextract --output-dir /tmp/lenovo-fw --include 6_07f_lenovo_mis_qm.xpfwext /tmp/nz3gf07w.exe
sudo install -Dm0644 "$(find /tmp/lenovo-fw -name 6_07f_lenovo_mis_qm.xpfwext | head -n 1)" \
  /usr/share/libfprint/validity/6_07f_lenovo_mis_qm.xpfwext
rm -rf /tmp/nz3gf07w.exe /tmp/lenovo-fw
```
