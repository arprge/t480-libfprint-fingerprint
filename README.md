# t480-libfprint-fingerprint

Native `libfprint` + stock `fprintd` packaging for the Synaptics `06cb:009a` fingerprint reader on Fedora (I'm on a ThinkPad T480 + Fedora; should also work on T480s, X1C6, X280, T580, etc.)

I got tired of running `python-validity` + `open-fprintd` as a background Python daemon and dealing with suspend/resume issues, so I packaged upstream [libfprint MR !626](https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626) + [handyman0/t480-fingerprint](https://github.com/handyman0/t480-fingerprint) into a Fedora RPM along with the udev/systemd wake fixes for S3

With this, `fprintd` only spins up on demand over D-Bus and exits after ~30s idle, the USB reader actually autosuspends, and existing sensor TLS pairing is preserved.

No proprietary Synaptics/Lenovo blobs are in this repo — there's a small script to generate the HMAC-checked `.bin` files locally from `python-validity`

## Install

```bash
git clone https://github.com/arprge/t480-libfprint-fingerprint.git
cd t480-libfprint-fingerprint
./install.sh --install-deps
```

`install.sh` grabs Fedora's current `libfprint` SRPM, patches the spec on the fly, builds and installs the RPM alongside stock `fprintd` + `fprintd-pam`, drops in the suspend/resume fixes, enables `with-fingerprint` in `authselect`, pins `libfprint` with `dnf versionlock`, and automatically fetches/verifies the runtime blobs + Lenovo firmware extension into `/usr/share/libfprint/validity/`.

If your reader has never been initialized before (fresh hardware or wiped Windows install), pass `--init-sensor` once so it temporarily enables `LIBFPRINT_VALIDITY_ALLOW_FLASH_WRITES=1` for the initial pairing and immediately re-locks it:

```bash
./install.sh --install-deps --init-sensor
```

Run `./install.sh --dry-run` first if you want to see every file and command it touches before confirming. Details and SHA-256 checksums for every runtime blob are in [`BLOBS.md`](BLOBS.md) (`python3 scripts/extract-validity-data.py --verify`).

Then enroll as usual:

```bash
fprintd-enroll
fprintd-verify
```

If you're coming from `python-validity` and have leftover prints stuck in the sensor DB that clash with `fprintd`, you can wipe just the DB slots without touching TLS pairing:

```bash
sudo ./tools/clear-db.sh "$USER"
```

## What's in the wake fixes

Out of the box, S3 resume tends to break `06cb:009a` because xHCI does a warm reset that leaves the firmware half-wedged, or `fprintd` hands the lock screen a stale USB handle before the device finishes re-enumerating. Upstream MR !626 already ships `ID_PERSIST=0` in `60-autosuspend-libfprint-2.hwdb`; three declarative udev/systemd files finish the job with zero shell scripts or polling loops (pass `--no-wake-fixes` to `install.sh` if you want to skip them):

- `system/61-validity-wake.rules` exposes `06cb:009a` as a stable systemd `.device` unit (`sys-subsystem-usb-devices-validity_fp.device`) and enforces `power/persist=0` on `add|change` (while keeping `power/control=auto` autosuspend).
- `system/10-validity-wake.conf` adds `Conflicts=sleep.target` + `Before=sleep.target` so systemd stops any running `fprintd` cleanly *before* suspend (0ms on wake, no `system-sleep` script), and `Wants=`/`After=` on the `.device` unit so `fprintd` wakes the exact millisecond USB re-enumeration finishes (0ms on normal `sudo`/lock).
- `system/10-validity-device-timeout.conf` caps the `.device` wait at `JobTimeoutSec=1s` (instead of systemd's 90s default) so `fprintd` still starts promptly if the reader is disabled in BIOS.

## Updating / Rebasing

Instead of maintaining a forked `libfprint.spec`, `scripts/patch-spec.py` patches whatever SRPM Fedora currently ships. When Fedora bumps `libfprint` or MR !626 updates:

```bash
./scripts/update-patches.sh --check   # dry-run patches against current Fedora SRPM
./scripts/update-patches.sh --fetch   # pull latest upstream MR !626 + T480 patch
./scripts/build-rpm.sh --srpm-only    # build a patched .src.rpm for COPR/mock
```

GitHub Actions also runs a weekly build against `fedora:latest` and `fedora:rawhide` to catch breakage early.

## Rollback

```bash
./uninstall.sh               # back to stock Fedora libfprint, keeps /usr/share/libfprint/validity
./uninstall.sh --purge-data  # removes everything
```

## Credits

All the real driver work is from [libfprint MR !626](https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626), [handyman0/t480-fingerprint](https://github.com/handyman0/t480-fingerprint), and [uunicorn/python-validity](https://github.com/uunicorn/python-validity). Licensed under LGPL-2.1-or-later to match `libfprint`.
