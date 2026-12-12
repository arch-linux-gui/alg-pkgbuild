# alg-pkgbuild
PKGBUILDs for arch-linux-gui

## Building and publishing packages

Work on the `dev` branch: it carries the versions that are published.

`build-packages.sh` builds packages from this repo in a clean chroot and adds
them to the binary repos. It expects `alg-repo` and `alg-settings` cloned next
to this repo (`setup.sh` in the ALG workspace does that) or `--repo-dir DIR`,
and needs `devtools` (also installed by `setup.sh`).

```sh
./build-packages.sh explorer                          # build, check, add to alg-repo
./build-packages.sh --bump alg-plasma-settings \
    alg-gnome-settings alg-xfce-settings              # this month's YY.MM, into alg-settings
./build-packages.sh --dry-run calamares               # newest calamares/*, build only, no repo change
./build-packages.sh --commit alg-hooks                # also commit in alg-repo
```

- `settings/*` goes to `alg-settings`, everything else to `alg-repo`
  (`--repo` overrides).
- `calamares` picks the newest `calamares/calamares-<version>` folder
  (versions compared with `sort -V`, so 3.10.0 beats 3.4.2); give the folder
  name, e.g. `calamares-3.4.0`, to build an older one. It goes to `alg-repo`.
- Packages are built with `makechrootpkg -c`, as described in
  <https://wiki.archlinux.org/title/DeveloperWiki:Building_in_a_clean_chroot>.
  The chroot lives in `~/.cache/alg-build/chroot` (`--chroot DIR` or
  `$ALG_CHROOT` to change it). If it doesn't exist, the script creates it with
  `mkarchroot` and a `pacman.conf` that adds `[alg-repo]` and `[alg-settings]`
  to Arch's `core` and `extra`, like the ISO profiles do; every run copies that
  `pacman.conf` in again and updates the chroot. The chroot tools ask for
  `sudo`; don't run the script itself as root.
- Every dependency is installed inside a throwaway copy of the chroot, never on
  the host, so a dependency that no repo provides fails the build here rather
  than the ISO build. A package built earlier in the same run is installed into
  the copy when a later one needs it.
- Nothing is added unless every build succeeds and every version is newer
  than the one in the repo (`--force` overrides). `repo-add -R` replaces the
  old file. A package that `replaces=` an old name (`explorer` replaces
  `alg-app-store`, `archer` replaces `alg-welcome`) also removes that name from
  the repo.
- If a build fails, its makepkg logs are copied to `~/.cache/alg-build/logs`.
- It never pushes. Pushing `alg-repo`/`alg-settings` publishes to every ALG
  user, so review the commit and push by hand. After `--bump`, commit the
  PKGBUILD change here too.

This replaces the interactive scripts in `arch-linux-gui/alg-build-tools`.
