# Native `libfprint` + `fprintd` Packaging for ThinkPad Synaptics `06cb:009a` on Fedora

Native C fingerprint support for the **Synaptics Metallica MIS Touch Fingerprint Reader (`06cb:009a`)** (ThinkPad T480, T480s, X1 Carbon Gen 6, X280, T580, etc.) on **Fedora**, using stock `fprintd` / `fprintd-pam` instead of the persistent `python-validity` + `open-fprintd` daemon stack.

This repository packages:
1. **Upstream [`libfprint` MR !626](https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626)** — native C `validity` driver for VCSFW sensors (`06cb:009a`).
2. **[`handyman0/t480-fingerprint`](https://github.com/handyman0/t480-fingerprint)** — cancel cleanup (prevents `0x0450` / `0x04fc` stalls after aborted scans) and fail-closed `LIBFPRINT_VALIDITY_ALLOW_FLASH_WRITES=1` safety gate.
3. **Dynamic Fedora SRPM builder** — patches the current Fedora release's `libfprint.spec` on the fly (no forked spec file to keep in sync across Fedora releases).
4. **S3 Suspend / Resume fixes** — eliminates post-wake USB warm-reset crashes and lock-screen race conditions.

> **Legal / Redistribution Notice:** No proprietary Synaptics or Lenovo firmware/blobs are included in this repository. A local extraction script (`scripts/extract-validity-data.py`) generates the HMAC-checked `.bin` files on your machine from your own `python-validity` checkout/install.

---

## Why Native `libfprint` + `fprintd`?

| Feature | `python-validity` + `open-fprintd` | Native `libfprint` (MR !626) + `fprintd` |
|---|---|---|
| Idle daemon overhead | Persistent Python daemon | **Zero** — D-Bus activated on demand, exits after ~30 s idle |
| USB autosuspend | Often kept awake | **True runtime suspend** (`power/control=auto`) |
| PAM / DE integration | Requires replacing Fedora `fprintd` | **Stock Fedora `fprintd` + `fprintd-pam`** (GNOME, KDE, `sudo`, niri/DMS, swaylock, etc.) |
| Existing TLS pairing | N/A | **Preserved** without re-pairing the sensor |

---

## Architecture

```text
PAM (pam_fprintd.so) / fprintd-{list,enroll,verify,delete}
        │
        │  D-Bus: net.reactivated.Fprint  (on-demand; exits after ~30 s idle)
        ▼
fprintd (stock Fedora)
        │  reads print index from /var/lib/fprint/<user>/
        ▼
libfprint (patched with MR !626 + T480 cancel/safety fixes)
        │  native C driver ("validity"): TLS 1.2 + AES-256-CBC + HMAC-SHA256
        │  reads HMAC-checked blobs from /usr/share/libfprint/validity/
        ▼
libgusb / libusb → Synaptics 06cb:009a
```

---

## Quick Start (Fedora)

### 1. Build & Install Patched `libfprint` + Wake Fixes

```bash
git clone https://github.com/arprge/fedora-libfprint-validity.git
cd fedora-libfprint-validity

# Downloads Fedora's current libfprint SRPM, applies patches, builds & installs RPM,
# installs S3 wake fixes, enables authselect with-fingerprint, and adds dnf versionlock:
./install.sh --install-deps
```

### 2. Generate Local Runtime Data (`/usr/share/libfprint/validity/`)

Extract the HMAC-SHA256-verified `.bin` files locally from a `python-validity` checkout (or existing installation):

```bash
git clone --depth 1 https://github.com/uunicorn/python-validity.git /tmp/python-validity
sudo python3 ./scripts/extract-validity-data.py --source /tmp/python-validity
rm -rf /tmp/python-validity
```

If your sensor has **never** been initialized/paired before (fresh hardware or wiped Windows partition), also place `6_07f_lenovo_mis_qm.xpfwext` (extracted from Lenovo's Windows driver) in `/usr/share/libfprint/validity/` and pass `LIBFPRINT_VALIDITY_ALLOW_FLASH_WRITES=1` during initial setup.

### 3. Enroll & Verify

```bash
fprintd-list "$USER"
fprintd-enroll                        # enroll right-index-finger
fprintd-enroll -f left-index-finger   # optional extra finger
fprintd-verify                        # single-shot check; press firmly & centered
```

If migrating from `python-validity` with legacy on-chip slots that conflict with `fprintd`, you can wipe only the DB partition while keeping TLS pairing intact:

```bash
sudo ./tools/clear-db.sh "$USER"
```

---

## Included S3 Suspend / Resume Fixes

1. **[`system/61-validity-no-persist.rules`](system/61-validity-no-persist.rules)** (`/etc/udev/rules.d/`)
   Sets `power/persist=0` on `06cb:009a` so S3 resume performs a clean USB re-enumeration instead of an xHCI warm reset (which leaves the sensor firmware in a half-reset state), while preserving `power/control=auto` runtime autosuspend.
2. **[`system/fprintd-reset`](system/fprintd-reset)** (`/usr/lib/systemd/system-sleep/`)
   Stops any lingering `fprintd` instance on `post` resume (~15 ms, no sleep) so D-Bus activates a fresh instance after the USB device re-enumerates.
3. **[`system/10-wait-usb.conf`](system/10-wait-usb.conf)** (`/etc/systemd/system/fprintd.service.d/`)
   Pure-bash `ExecStartPre` loop (20 ms steps, up to 0.8 s, zero forks) that waits for `06cb:009a` to finish re-enumerating before `fprintd` starts — eliminating lock-screen `"Fingerprint error"` popups on wake while adding **0 ms** on normal `sudo`/lock.

---

## Upstream Maintenance & Rebasing

This repository is structured to stay low-maintenance across Fedora releases until MR !626 is merged upstream:

* **No forked `libfprint.spec`:** [`scripts/patch-spec.py`](scripts/patch-spec.py) patches whatever `libfprint.spec` Fedora currently ships (F43, F44, F45, Rawhide).
* **Check patch compatibility with latest Fedora `libfprint`:**
  ```bash
  ./scripts/update-patches.sh --check
  ```
* **Pull latest upstream MR !626 & T480 patches:**
  ```bash
  ./scripts/update-patches.sh --fetch
  ./scripts/update-patches.sh --check
  ```
* **Build a patched SRPM for Fedora COPR / `mock`:**
  ```bash
  ./scripts/build-rpm.sh --srpm-only
  ```
* **Weekly CI:** [`.github/workflows/build-rpm.yml`](.github/workflows/build-rpm.yml) automatically tests building against `fedora:latest` and `fedora:rawhide` every week.

---

## Verification & Health Checks

```bash
rpm -qa | grep -Ei 'fprint' | sort
dnf5 versionlock list
authselect current | grep with-fingerprint
cat /sys/bus/usb/devices/*/idProduct 2>/dev/null | grep 009a
journalctl -b -u fprintd --no-pager
```

## Known Quirks

* **Indicator LED stays off during scan:** MR !626 sends the LED command (accepted by the sensor), but on `06cb:009a` the indicator LED remains unlit while waiting for a touch. Scanning and matching work normally.
* **`fprintd-verify` single-shot sensitivity:** `fprintd-verify` exits after one attempt (`verify-no-match` on light/off-center taps), whereas `sudo` and lock screens retry cleanly.

## Uninstall / Rollback

```bash
./uninstall.sh                 # restores stock Fedora libfprint and removes hooks
./uninstall.sh --purge-data    # also deletes /usr/share/libfprint/validity/
```

## Credits & License

* Native `validity` driver: [libfprint MR !626](https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626) contributors.
* T480 cancel cleanup & flash-write safety gate: [`handyman0/t480-fingerprint`](https://github.com/handyman0/t480-fingerprint).
* Protocol reverse-engineering & `validitysensor`: [`uunicorn/python-validity`](https://github.com/uunicorn/python-validity).
* Licensed under **LGPL-2.1-or-later** (matching upstream `libfprint`). See [`LICENSE`](LICENSE).
