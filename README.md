# t480-libfprint-fingerprint

Native `libfprint` + stock `fprintd` packaging for the Synaptics `06cb:009a` fingerprint reader on **Fedora**, **AerynOS**, and **Arch Linux** (tested on ThinkPad T480; should also work on T480s, X1C6, X280, T580, etc.).

didn't like that `python-validity` + `open-fprintd` runs as a background Python daemon, so I packaged upstream [libfprint MR !626](https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626) + [handyman0/t480-fingerprint](https://github.com/handyman0/t480-fingerprint) + a small fast-probe patch (`0003-validity-fast-probe.patch`, skips the redundant USB port reset in `dev_probe()` with automatic fallback) into native Fedora RPM, AerynOS `.stone`, and Arch Linux pacman packages along with the udev/systemd wake fixes for S3.

With this, the fingerprint reader sleeps and wakes with the laptop, `fprintd` runs only on demand over D-Bus, the sensor autosuspends when idle

No proprietary Synaptics/Lenovo blobs are in this repo — there's a small script to generate the HMAC-checked `.bin` files locally from `python-validity` and extract Lenovo's firmware extension (with a pure-Python fallback if `innoextract` isn't installed).

## Install

```bash
git clone https://github.com/arprge/t480-libfprint-fingerprint.git
cd t480-libfprint-fingerprint
./install.sh --install-deps
```

`install.sh` auto-detects Fedora, AerynOS, and Arch Linux (plus Arch derivatives like EndeavourOS, CachyOS, Manjaro, Garuda) from `/etc/os-release`:

- **Fedora**: grabs Fedora's current `libfprint` SRPM, patches the spec on the fly, builds and installs the RPM (with the S3 wake fixes bundled under `/usr/lib/`) alongside stock `fprintd` + `fprintd-pam`, enables `with-fingerprint` in `authselect`, pins `libfprint` with `dnf versionlock`, and fetches/verifies the runtime blobs + Lenovo firmware extension into `/usr/share/libfprint/validity/`.
- **AerynOS**: fetches AerynOS's current `l/libfprint/stone.yaml` (automatically resolving a compatible upstream tarball when AerynOS lags behind MR !626), builds patched `.stone` packages with `boulder` (bundling the S3 wake fixes under `/usr/lib/` and running `unit-tests`), packages the locally extracted runtime blobs into a stateless `libfprint-validity-data` `.stone` so `/usr/share/libfprint/validity/` survives `moss` atomic `/usr` swaps, registers a priority-100 local `moss` repo in `/var/lib/t480-libfprint/repo/` (or prints the `/etc/moss/system-model.kdl` snippet if declarative mode is active), installs `libfprint` + `fprintd` + `fprintd-pam`, and configures `/etc/pam.d/sudo` & `polkit-1` (`gdm-fingerprint` and `kde-fingerprint` already ship natively on AerynOS).
- **Arch Linux**: run as a normal user (not root — `makepkg` forbids root). Uses [`arch/libfprint-validity-t480/PKGBUILD`](arch/libfprint-validity-t480/PKGBUILD) (checking if Arch's latest `libfprint` version is compatible with the patches), builds `libfprint-validity-t480` (`provides=("libfprint=$pkgver" "libfprint-2.so")`, `conflicts=(libfprint)` — so `pacman -Syu` won't overwrite it, no `IgnorePkg` needed), packages the locally extracted runtime blobs into `libfprint-validity-t480-data` (so `pacman` owns `/usr/share/libfprint/validity/`), installs both alongside stock `fprintd`, and adds `pam_fprintd.so` to `/etc/pam.d/sudo` (& `/etc/pam.d/polkit-1`).

### Arch Linux: Standalone AUR-style PKGBUILDs

If you prefer a plain `makepkg` workflow (e.g. while the AUR is read-only, or for `aurutils`/local pacman repos), self-contained AUR-style PKGBUILDs live in [`arch/`](arch/):

```bash
# Directly from the cloned repo:
(cd arch/libfprint-validity-t480 && makepkg -si)
(cd arch/libfprint-validity-t480-data && makepkg -si)

# Or without cloning (single-file PKGBUILDs pull patches from GitHub main):
mkdir -p /tmp/t480-pkg && cd /tmp/t480-pkg
curl -fsSLO https://raw.githubusercontent.com/arprge/t480-libfprint-fingerprint/main/arch/libfprint-validity-t480/PKGBUILD
makepkg -si
```

Then install `fprintd` (`sudo pacman -S fprintd`) and add `auth sufficient pam_fprintd.so` before `auth include system-auth` in `/etc/pam.d/sudo` (and `/etc/pam.d/polkit-1` if desired). Both PKGBUILDs include `.SRCINFO` files ready for AUR publishing once writable.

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

Out of the box, S3 resume tends to break `06cb:009a` because xHCI does a warm reset that leaves the firmware half-wedged, or `fprintd` hands the lock screen a stale USB handle before the device finishes re-enumerating. Three small files are bundled directly into the built `libfprint` package under `/usr/lib/` (so `dnf` / `moss` / `pacman` owns and cleans them up atomically; pass `--no-wake-fixes` to `install.sh`, `build-rpm.sh`, `build-stone.sh`, or `build-pkg.sh` to omit them):

- `system/61-validity-no-persist.rules` → `/usr/lib/udev/rules.d/` — forces clean USB re-enumeration on wake (`power/persist=0` on all non-remove events) while keeping `power/control=auto` autosuspend.
- `system/fprintd-reset` → `/usr/lib/systemd/system-sleep/` — stops any lingering `fprintd` on resume (~15ms while `user.slice` is still frozen) so D-Bus spawns a fresh one.
- `system/10-wait-usb.conf` → `/usr/lib/systemd/system/fprintd.service.d/` — pure-bash `ExecStartPre` wait loop (20ms steps, up to 1s) so `fprintd` doesn't race the USB bus on wake (~2ms on normal `sudo`/lock).

## Updating / Rebasing

For Fedora and AerynOS, `scripts/patch-spec.py` and `scripts/patch-stone.py` patch whatever upstream package definition each distro currently ships; Arch uses the standalone PKGBUILDs in `arch/`. When Fedora/AerynOS/Arch bumps `libfprint` or MR !626 updates:

```bash
./scripts/update-patches.sh --check                     # auto-detect Fedora, Arch, or AerynOS
./scripts/update-patches.sh --check --target aerynos    # check specifically against AerynOS/upstream
./scripts/update-patches.sh --check --target arch       # check specifically against Arch/upstream
./scripts/update-patches.sh --fetch                     # pull latest upstream MR !626 + T480 patch
./scripts/build-rpm.sh --srpm-only                      # build a patched .src.rpm for COPR/mock
./scripts/build-stone.sh --install-deps                 # build patched AerynOS .stone packages
./scripts/build-pkg.sh --install-deps                   # build patched Arch .pkg.tar.zst package
```

GitHub Actions runs weekly builds against Fedora (`latest` and `rawhide`), AerynOS (`unstable` and `volatile`), and Arch Linux (`archlinux:base-devel`), and only auto-merges upstream patch sync PRs when all three distros build and pass tests cleanly.

I'll try to maintain it (solving merge conflicts if present) as long as I can, since I am using it myself. But if it stops working or updating, feel free to fork it. Tried to make repo low maintenance with its CI.

## Rollback

```bash
./uninstall.sh               # back to stock Fedora, AerynOS, or Arch libfprint, keeps runtime blobs
./uninstall.sh --purge-data  # removes everything
```

## Credits

All the real driver work is from [libfprint MR !626](https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626), [handyman0/t480-fingerprint](https://github.com/handyman0/t480-fingerprint), and [uunicorn/python-validity](https://github.com/uunicorn/python-validity). Licensed under LGPL-2.1-or-later to match `libfprint`.
