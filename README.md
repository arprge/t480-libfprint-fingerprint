# t480-libfprint-fingerprint

Native libfprint + fprintd packages for the Synaptics 06cb:009a fingerprint reader on Fedora, AerynOS, and Arch Linux. Tested on a ThinkPad T480 (Fedora and Arch (btw)); should work on T480s, X1C6, X280, T580, and similar models.

Instead of running python-validity and open-fprintd as a background Python daemon, this builds native packages from [libfprint MR !626](https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626), [handyman0/t480-fingerprint](https://github.com/handyman0/t480-fingerprint), a few local reliability patches (`0003`–`0005`), and S3 wake fixes. Unlike validity fprintd only runs on demand over D-Bus and the sensor actually suspends with the laptop

No proprietary blobs are stored in the repo — they're downloaded and verified locally during install. See [BLOBS.md](BLOBS.md) 
## Install

```bash
git clone https://github.com/arprge/t480-libfprint-fingerprint.git
cd t480-libfprint-fingerprint
./install.sh --install-deps
```

The installer detects your distro (add `--dry-run` to preview what it'll do). On Fedora it builds a patched libfprint RPM, enables fingerprint auth via authselect, and pins it with dnf versionlock. On AerynOS it builds .stone packages (including a data package so blobs survive atomic updates) in a local moss repo. On Arch it builds libfprint-validity-t480 and libfprint-validity-t480-data from [arch/](arch/), installs fprintd, and enables pam_fprintd in sudo and polkit-1

Run it as a normal user on Arch, not root

If you'd rather just run makepkg yourself on Arch:

```bash
(cd arch/libfprint-validity-t480 && makepkg -si)
(cd arch/libfprint-validity-t480-data && makepkg -si)
```

If your sensor has never been paired before, pass `--init-sensor` once:

```bash
./install.sh --install-deps --init-sensor
```

## Enroll

```bash
fprintd-enroll
fprintd-verify
```

Tilt and shift your finger slightly between taps during a single enroll so it matches more reliably. Only enroll each physical finger once — if you register the same finger under two different names, fprintd rejects duplicates and `fprintd-verify` gets confused by competing slots

---

### Coming from python-validity or another distro?

Old prints left on the sensor chip won't line up with `/var/lib/fprint/`, so `fprintd-verify` will say `verify-no-match` even when the reader recognizes your finger. Clear the DB slots (this doesn't touch pairing) and enroll again:

```bash
sudo ./tools/clear-db.sh "$USER"
fprintd-enroll
```

---

## Wake fixes

Three small files get bundled into the libfprint package under `/usr/lib/` (pass `--no-wake-fixes` to skip them): a udev rule (`61-validity-no-persist.rules`) that sets `power/persist=0` so USB re-enumerates cleanly on wake, a sleep hook (`fprintd-reset`) that stops stale fprintd on resume, and a drop-in (`10-wait-usb.conf`) that waits up to 1s for the sensor to show back up

## Updating

CI builds and checks weekly against Fedora, AerynOS, and Arch, and merges upstream patch syncs when all three pass. Update locally:

```bash
./scripts/update-patches.sh --check   # --target fedora|aerynos|arch|upstream
./scripts/update-patches.sh --fetch
```

## Rollback

```bash
./uninstall.sh               # back to stock libfprint, keeps blobs
./uninstall.sh --purge-data  # remove everything
```

## Credits

All the real driver work is from [libfprint MR !626](https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626), [handyman0/t480-fingerprint](https://github.com/handyman0/t480-fingerprint), and [uunicorn/python-validity](https://github.com/uunicorn/python-validity) and couple of patches from me. LGPL-2.1-or-later
