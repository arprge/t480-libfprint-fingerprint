# t480-libfprint-fingerprint

Native `libfprint` + stock `fprintd` packaging for the Synaptics `06cb:009a` fingerprint reader on **Fedora**, **AerynOS**, and **Arch Linux** (tested on ThinkPad T480 using fedora and arch(btw); should work on T480s, X1C6, X280, T580, etc.).

Didn't like running `python-validity` + `open-fprintd` as a background Python daemon, so this packages [libfprint MR !626](https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626), [handyman0/t480-fingerprint](https://github.com/handyman0/t480-fingerprint), a few local reliability fixes (`patches/0003`–`0005` for fast probe, verify/enroll retries, and sensor cleanup), and S3 wake fixes into native RPM, `.stone`, and pacman packages. `fprintd` only runs on demand over D-Bus and the sensor sleeps and wakes with the laptop.

No proprietary blobs are stored in this repo — they're generated and verified locally (see [`BLOBS.md`](BLOBS.md)).

## Install

```bash
git clone https://github.com/arprge/t480-libfprint-fingerprint.git
cd t480-libfprint-fingerprint
./install.sh --install-deps
```

`install.sh` auto-detects your distro (`--dry-run` to preview first):

- **Fedora**: builds a patched `libfprint` RPM, installs it with `fprintd` + `fprintd-pam`, enables `with-fingerprint` via `authselect`, and pins it with `dnf versionlock`.
- **AerynOS**: builds patched `.stone` packages (plus a `libfprint-validity-data` `.stone` so blobs survive `moss` atomic swaps), registers a local priority-100 `moss` repo, and sets up PAM for `sudo`/`polkit-1`.
- **Arch Linux** (and derivatives; run as a normal user, not root): builds and installs `libfprint-validity-t480` (`provides`/`conflicts` `libfprint`) and `libfprint-validity-t480-data` from [`arch/`](arch/), installs `fprintd`, and adds `pam_fprintd.so` to `/etc/pam.d/sudo` & `polkit-1`.

If you prefer plain `makepkg` on Arch (no clone needed, or while the AUR is read-only):

```bash
(cd arch/libfprint-validity-t480 && makepkg -si)
(cd arch/libfprint-validity-t480-data && makepkg -si)
```

For a fresh/uninitialized sensor (never paired before), pass `--init-sensor` once:

```bash
./install.sh --install-deps --init-sensor
```

Then enroll:

```bash
fprintd-enroll
fprintd-verify
```

If you're coming from `python-validity`, reinstalling, or switching distros, old prints left on the sensor chip can make `fprintd-verify` fail with `verify-no-match` even when the reader recognizes your finger (the chip matches an old record that doesn't line up with `/var/lib/fprint/`). Wipe the DB slots without touching pairing and enroll fresh:

```bash
sudo ./tools/clear-db.sh "$USER"
fprintd-enroll
```

Enroll each finger once. Don't enroll the same physical finger under two different names (for example both `right-index-finger` and `right-middle-finger`): `fprintd` blocks duplicate prints, and two slots for the same finger confuse `fprintd-verify`. For better accuracy, shift and tilt your finger slightly between taps during a single `fprintd-enroll` run.

## Wake fixes

Three small files are bundled into the `libfprint` package under `/usr/lib/` (pass `--no-wake-fixes` to skip):

- `61-validity-no-persist.rules` → forces clean USB re-enumeration on wake (`power/persist=0`).
- `fprintd-reset` → stops stale `fprintd` on resume so D-Bus spawns a fresh one.
- `10-wait-usb.conf` → waits briefly (up to 1s) for `06cb:009a` to reappear after resume.

## Updating

CI builds weekly against Fedora, AerynOS, and Arch, and auto-merges upstream patch sync PRs when all three pass. Locally:

```bash
./scripts/update-patches.sh --check   # --target fedora|aerynos|arch|upstream
./scripts/update-patches.sh --fetch
```

## Rollback

```bash
./uninstall.sh               # back to stock libfprint, keeps runtime blobs
./uninstall.sh --purge-data  # removes everything
```

## Credits

All the real driver work is from [libfprint MR !626](https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626), [handyman0/t480-fingerprint](https://github.com/handyman0/t480-fingerprint), and [uunicorn/python-validity](https://github.com/uunicorn/python-validity). Licensed under LGPL-2.1-or-later.
