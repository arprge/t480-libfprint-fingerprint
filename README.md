# fedora-libfprint-validity

Native `libfprint` + stock `fprintd` packaging for the Synaptics `06cb:009a` fingerprint reader (ThinkPad T480, T480s, X1C6, X280, T580, etc.) on Fedora.

I got tired of running `python-validity` + `open-fprintd` as a background Python daemon and dealing with suspend/resume quirks, so I packaged upstream [libfprint MR !626](https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626) + [handyman0/t480-fingerprint](https://github.com/handyman0/t480-fingerprint) into a Fedora RPM along with the udev/systemd wake fixes that actually make it survive S3 sleep reliably.

With this, `fprintd` only spins up on demand over D-Bus and exits after ~30s idle, the USB reader actually autosuspends, and existing sensor TLS pairing is preserved.

No proprietary Synaptics/Lenovo blobs are in this repo — there's a small script to generate the HMAC-checked `.bin` files locally from `python-validity`.

## Install

```bash
git clone https://github.com/arprge/fedora-libfprint-validity.git
cd fedora-libfprint-validity
./install.sh --install-deps
```

`install.sh` grabs Fedora's current `libfprint` SRPM, patches the spec on the fly (no hardcoded Fedora version), builds and installs the RPM alongside stock `fprintd` + `fprintd-pam`, drops in the suspend/resume fixes, enables `with-fingerprint` in `authselect`, and pins `libfprint` with `dnf versionlock`.

Next, generate `/usr/share/libfprint/validity/` locally:

```bash
git clone --depth 1 https://github.com/uunicorn/python-validity.git /tmp/python-validity
sudo python3 ./scripts/extract-validity-data.py --source /tmp/python-validity
rm -rf /tmp/python-validity
```

If your reader has never been initialized before (fresh hardware or wiped Windows install), you'll also need `6_07f_lenovo_mis_qm.xpfwext` from Lenovo's Windows driver placed in `/usr/share/libfprint/validity/`, and `LIBFPRINT_VALIDITY_ALLOW_FLASH_WRITES=1` set for the initial pairing.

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

Out of the box, S3 resume tends to break `06cb:009a` because xHCI does a warm reset that leaves the firmware half-wedged, or `fprintd` hands the lock screen a stale USB handle before the device finishes re-enumerating. Three small files fix that:

- `system/61-validity-no-persist.rules` sets `power/persist=0` so the kernel does a clean USB re-enumeration on wake (while keeping `power/control=auto` autosuspend).
- `system/fprintd-reset` stops any lingering `fprintd` on resume so D-Bus spawns a fresh one.
- `system/10-wait-usb.conf` adds a tiny bash `ExecStartPre` wait loop (20ms steps, up to 0.8s) so `fprintd` doesn't race the USB bus on wake and throw a lock-screen error popup. Adds 0ms on normal `sudo`/lock.

## Quirks

- The indicator LED doesn't light up while scanning on `06cb:009a` even though the command succeeds. Cosmetic only — scanning works fine.
- `fprintd-verify` only gives you one try and is picky about light/off-center taps; `sudo` and lock screens retry normally.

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
