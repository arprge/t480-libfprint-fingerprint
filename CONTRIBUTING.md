# Contributing & Upstream Maintenance

## Keeping Patches in Sync with Upstream

1. **Test against Fedora's latest `libfprint` SRPM or AerynOS/upstream:**
   ```bash
   ./scripts/update-patches.sh --check --target fedora
   ./scripts/update-patches.sh --check --target aerynos
   ```
2. **Pull updated upstream patches** (when MR !626 or `handyman0/t480-fingerprint` updates):
   ```bash
   ./scripts/update-patches.sh --fetch
   ./scripts/update-patches.sh --check --target upstream
   ```
3. **Test full package builds:**
   ```bash
   # Fedora
   ./scripts/build-rpm.sh --install-deps

   # AerynOS
   ./scripts/build-stone.sh --install-deps
   ```

## Guidelines

* **Never commit proprietary blobs** (`*.xpfwext`, `*.bin`, `*.stone`, `backup-validity/`, `validity-data/`, `stonebuild/`).
* Keep `patches/` split cleanly between upstream MR !626 (`0001-...`) and T480-specific deltas (`0002-...`) so each can be dropped as soon as it lands upstream.
* Avoid hardcoding distro release numbers or usernames in scripts.
