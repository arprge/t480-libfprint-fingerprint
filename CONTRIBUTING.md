No one will use this script besides me anyway
but if you somehow found it randomly, and want to PR:

- Don't commit any proprietary blobs or build output (`*.xpfwext`, `*.bin`, `*.stone`, `*.pkg.tar.*`, `rpmbuild/`, `stonebuild/`, `archbuild/`, `validity-data/`, `backup-validity/`).
- Keep `patches/` split between upstream MR !626 (`0001-...`) and the T480 fixes (`0002-...`) so it's easy to drop each when it lands upstream.
- Don't hardcode usernames or distro version numbers.
- If you bump `pkgver` in `arch/libfprint-validity-t480/PKGBUILD`, refresh `.SRCINFO` with `makepkg --printsrcinfo > .SRCINFO`.

Quick commands to test things before pushing:

```bash
./scripts/update-patches.sh --check --target fedora
./scripts/update-patches.sh --check --target aerynos
./scripts/update-patches.sh --check --target arch
./scripts/update-patches.sh --fetch
```

And full package builds if you want to test locally:

```bash
./scripts/build-rpm.sh --install-deps
./scripts/build-stone.sh --install-deps
./scripts/build-pkg.sh --install-deps
```

CI checks Fedora, AerynOS, and Arch automatically on PRs
