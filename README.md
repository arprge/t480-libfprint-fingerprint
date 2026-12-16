# t480-libfprint-fingerprint

Native `libfprint` + stock `fprintd` packaging for the Synaptics `06cb:009a` fingerprint reader on **Fedora** and **AerynOS** (tested on ThinkPad T480; should also work on T480s, X1C6, X280, T580, etc.).

I got tired of running `python-validity` + `open-fprintd` as a background Python daemon and dealing with suspend/resume issues, so I packaged upstream [libfprint MR !626](https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626) + [handyman0/t480-fingerprint](https://github.com/handyman0/t480-fingerprint) + a small fast-probe patch (`0003-validity-fast-probe.patch`, skips the redundant USB port reset in `dev_probe()` with automatic fallback) into native Fedora RPM and AerynOS `.stone` packages along with the udev/systemd wake fixes for S3.

With this, `fprintd` only spins up on demand over D-Bus and exits after ~30s idle, the USB reader actually autosuspends, and existing sensor TLS pairing is preserved.

No proprietary Synaptics/Lenovo blobs are in this repo — there's a small script to generate the HMAC-checked `.bin` files locally from `python-validity` and extract Lenovo's firmware extension (with a pure-Python fallback if `innoextract` isn't installed).

## Install

```bash
git clone https://github.com/arprge/t480-libfprint-fingerprint.git
cd t480-libfprint-fingerprint
./install.sh --install-deps
```

`install.sh` auto-detects Fedora vs. AerynOS from `/etc/os-release`:

- **Fedora**: grabs Fedora's current `libfprint` SRPM, patches the spec on the fly, builds and installs the RPM (with the S3 wake fixes bundled under `/usr/lib/`) alongside stock `fprintd` + `fprintd-pam`, enables `with-fingerprint` in `authselect`, pins `libfprint` with `dnf versionlock`, and fetches/verifies the runtime blobs + Lenovo firmware extension into `/usr/share/libfprint/validity/`.
- **AerynOS**: fetches AerynOS's current `l/libfprint/stone.yaml` (automatically resolving a compatible upstream tarball when AerynOS lags behind MR !626), builds patched `.stone` packages with `boulder` (bundling the S3 wake fixes under `/usr/lib/` and running `unit-tests`), packages the locally extracted runtime blobs into a stateless `libfprint-validity-data` `.stone` so `/usr/share/libfprint/validity/` survives `moss` atomic `/usr` swaps, registers a priority-100 local `moss` repo in `/var/lib/t480-libfprint/repo/` (or prints the `/etc/moss/system-model.kdl` snippet if declarative mode is active), installs `libfprint` + `fprintd` + `fprintd-pam`, and configures `/etc/pam.d/sudo` & `polkit-1` (`gdm-fingerprint` and `kde-fingerprint` already ship natively on AerynOS).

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

Out of the box, S3 resume tends to break `06cb:009a` because xHCI does a warm reset that leaves the firmware half-wedged, or `fprintd` hands the lock screen a stale USB handle before the device finishes re-enumerating. Three small files are bundled directly into the built `libfprint` package under `/usr/lib/` (so `dnf` / `moss` owns and cleans them up atomically; pass `--no-wake-fixes` to `install.sh`, `build-rpm.sh`, or `build-stone.sh` to omit them):

- `system/61-validity-no-persist.rules` → `/usr/lib/udev/rules.d/` — forces clean USB re-enumeration on wake (`power/persist=0` on all non-remove events) while keeping `power/control=auto` autosuspend.
- `system/fprintd-reset` → `/usr/lib/systemd/system-sleep/` — stops any lingering `fprintd` on resume (~15ms while `user.slice` is still frozen) so D-Bus spawns a fresh one.
- `system/10-wait-usb.conf` → `/usr/lib/systemd/system/fprintd.service.d/` — pure-bash `ExecStartPre` wait loop (20ms steps, up to 1s) so `fprintd` doesn't race the USB bus on wake (~2ms on normal `sudo`/lock).

## Updating / Rebasing

Instead of maintaining forked downstream specs or recipes, `scripts/patch-spec.py` (Fedora) and `scripts/patch-stone.py` (AerynOS) patch whatever upstream package definition each distro currently ships. When Fedora/AerynOS bumps `libfprint` or MR !626 updates:

```bash
./scripts/update-patches.sh --check                     # auto-detect Fedora SRPM or AerynOS recipe
./scripts/update-patches.sh --check --target aerynos    # check specifically against AerynOS/upstream
./scripts/update-patches.sh --fetch                     # pull latest upstream MR !626 + T480 patch
./scripts/build-rpm.sh --srpm-only                      # build a patched .src.rpm for COPR/mock
./scripts/build-stone.sh --install-deps                 # build patched AerynOS .stone packages
```

GitHub Actions runs weekly builds against both Fedora (`latest` and `rawhide`) and AerynOS (`unstable` and `volatile`), and only auto-merges upstream patch sync PRs when both distros build and pass tests cleanly.

I'll try to maintain it (solving merge conflicts if present) as long as I can, since I am using it myself. But if it stops working or updating, feel free to fork it. Tried to make repo low maintenance with its CI.

## Rollback

```bash
./uninstall.sh               # back to stock Fedora or AerynOS libfprint, keeps runtime blobs
./uninstall.sh --purge-data  # removes everything
```

## Credits

All the real driver work is from [libfprint MR !626](https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626), [handyman0/t480-fingerprint](https://github.com/handyman0/t480-fingerprint), and [uunicorn/python-validity](https://github.com/uunicorn/python-validity). Licensed under LGPL-2.1-or-later to match `libfprint`.
