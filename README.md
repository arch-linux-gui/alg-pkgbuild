# alg-pkgbuild
PKGBUILDs for arch-linux-gui

## Building and publishing packages

Work on the `dev` branch: it carries the versions that are published.

`build-packages.sh` builds packages from this repo and adds them to the binary
repos. It expects `alg-repo` and `alg-settings` cloned next to this repo
(`setup.sh` in the ALG workspace does that) or `--repo-dir DIR`.

```sh
./build-packages.sh alg-app-store                     # build, check, add to alg-repo
./build-packages.sh --bump alg-plasma-settings \
    alg-gnome-settings alg-xfce-settings              # this month's YY.MM, into alg-settings
./build-packages.sh --dry-run calamares-3.4.2         # build only, no repo change
./build-packages.sh --commit alg-hooks                # also commit in alg-repo
```

- `settings/*` goes to `alg-settings`, everything else to `alg-repo`
  (`--repo` overrides).
- Builds run in a scratch directory with `makepkg --nodeps --cleanbuild`:
  missing makedepends/checkdepends are installed first (`--asdeps`), runtime
  dependencies are not (building `alg-xfce-settings` on a KDE machine doesn't
  pull in Xfce). A warning is printed for runtime dependencies no configured
  repo provides.
- Nothing is added unless every build succeeds and every version is newer
  than the one in the repo (`--force` overrides). `repo-add -R` replaces the
  old file.
- It never pushes. Pushing `alg-repo`/`alg-settings` publishes to every ALG
  user, so review the commit and push by hand. After `--bump`, commit the
  PKGBUILD change here too.

This replaces the interactive scripts in `arch-linux-gui/alg-build-tools`.
