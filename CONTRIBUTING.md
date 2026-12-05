# Contributing & Upstream Maintenance

## Keeping Patches in Sync with Upstream

1. **Test against Fedora's latest `libfprint` SRPM:**
   ```bash
   ./scripts/update-patches.sh --check
   ```
2. **Pull updated upstream patches** (when MR !626 or `handyman0/t480-fingerprint` updates):
   ```bash
   ./scripts/update-patches.sh --fetch
   ./scripts/update-patches.sh --check
   ```
3. **Test a full RPM build:**
   ```bash
   ./scripts/build-rpm.sh --install-deps
   ```

## Guidelines

* **Never commit proprietary blobs** (`*.xpfwext`, `*.bin`, `backup-validity/`, `validity-data/`).
* Keep `patches/` split cleanly between upstream MR !626 (`0001-...`) and T480-specific deltas (`0002-...`) so each can be dropped as soon as it lands upstream.
* Avoid hardcoding Fedora release numbers or usernames in scripts.
