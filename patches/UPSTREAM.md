# Upstream Patch Provenance

Both patches in this directory come directly from upstream sources with no local modifications:

1. **`0001-libfprint-mr626-validity.patch`**
   - Source: https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626
   - Diff URL: https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626.diff

2. **`0002-libfprint-mr626-validity-t480.patch`**
   - Source: https://github.com/handyman0/t480-fingerprint (commit `ee7c4deed3525cbb674f0280b3b9fb5019ee5ab5`)
   - Raw URL: https://raw.githubusercontent.com/handyman0/t480-fingerprint/main/patches/libfprint-mr626-validity-t480.patch

To verify against upstream locally:

```bash
diff -u patches/0002-libfprint-mr626-validity-t480.patch \
  <(curl -fsSL https://raw.githubusercontent.com/handyman0/t480-fingerprint/ee7c4deed3525cbb674f0280b3b9fb5019ee5ab5/patches/libfprint-mr626-validity-t480.patch)
```
