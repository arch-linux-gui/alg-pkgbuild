#!/bin/bash
# Build ALG packages from this repo and add them to the binary repos
# (alg-repo, alg-settings). Successor of arch-linux-gui/alg-build-tools.
#
#   ./build-packages.sh alg-app-store
#   ./build-packages.sh --bump alg-plasma-settings alg-gnome-settings alg-xfce-settings
#   ./build-packages.sh --dry-run calamares-3.4.2
#
# What it does, per run:
#   1. finds each package directory (apps/, settings/, cala-configs/, utils/,
#      calamares/; testing/ only when given as a path)
#   2. --bump: date-versioned packages get this month's YY.MM (pkgrel 1, or
#      pkgrel+1 within the same month); others get pkgrel+1. The PKGBUILD is
#      edited in place, so commit it here afterwards.
#   3. installs missing makedepends/checkdepends (asdeps), warns about runtime
#      deps no configured repo provides, then builds every package in a scratch
#      copy (no src/, pkg/ or .zst left in this repo) with
#      makepkg --nodeps --cleanbuild
#   4. only if every build succeeded: checks each new version is newer than
#      the one in the repo db, copies the files into <repo>/x86_64 and runs
#      repo-add -R (which also deletes the replaced file)
#   5. --commit: commits the binary repo. It never pushes: pushing publishes
#      to every ALG user on their next pacman -Syu, so that stays a manual step.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PKGBUILD_DIR=$SCRIPT_DIR
REPO_DIR=$(dirname -- "$SCRIPT_DIR")   # PKGBUILDs/, next to alg-repo and alg-settings
KNOWN_REPOS=(alg-repo alg-settings)
SEARCH_DIRS=(apps settings cala-configs utils calamares)

REPO_OVERRIDE=""
BUMP=0
DRY_RUN=0
COMMIT=0
ASSUME_YES=0
FORCE=0
MAKEPKG_EXTRA=()

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m==> WARNING:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m==> ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: ${0##*/} [options] <package>...

<package> is a directory name in this repo (e.g. alg-app-store,
alg-plasma-settings, calamares-3.4.2) or a path to one.

Options:
  --repo NAME       target repo: alg-repo or alg-settings
                    (default: settings/* -> alg-settings, everything else -> alg-repo)
  --repo-dir DIR    directory holding the alg-repo and alg-settings clones
                    (default: $REPO_DIR)
  --bump            bump pkgver/pkgrel before building (see the header of this script)
  --nocheck         skip check() (makepkg --nocheck)
  --dry-run         build, then only show what would change in the binary repos
  --force           allow a version that is not newer than the one in the repo
  --commit          commit the binary repo afterwards (never pushes)
  -y, --yes         don't ask before changing the binary repos
  -h, --help        show this help
EOF
}

# --------------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------------

# Resolve a package argument to a directory relative to PKGBUILD_DIR.
find_package_dir() {
    local arg=$1 matches=() dir
    if [[ $arg == */* ]]; then
        dir=${arg%/}
        dir=${dir#./}
        [[ -f "$PKGBUILD_DIR/$dir/PKGBUILD" ]] || die "$arg: no PKGBUILD there"
        printf '%s\n' "$dir"
        return
    fi
    for dir in "${SEARCH_DIRS[@]}"; do
        [[ -f "$PKGBUILD_DIR/$dir/$arg/PKGBUILD" ]] && matches+=("$dir/$arg")
    done
    case ${#matches[@]} in
        0) die "$arg: no such package in ${SEARCH_DIRS[*]} (give a path for testing/ packages)" ;;
        1) printf '%s\n' "${matches[0]}" ;;
        *) die "$arg is ambiguous: ${matches[*]}; give the path" ;;
    esac
}

default_repo_for() {
    case $1 in
        settings/*) echo alg-settings ;;
        *)          echo alg-repo ;;
    esac
}

# Read a top-level scalar assignment (pkgver=, pkgrel=) from a PKGBUILD.
pkgbuild_var() {
    sed -n "s/^$2=['\"]\{0,1\}\([^'\"]*\)['\"]\{0,1\}[[:space:]]*\$/\1/p" "$1" | head -n1
}

set_pkgbuild_var() {
    sed -i "s/^$2=.*/$2=$3/" "$1"
}

bump_pkgbuild() {
    local file=$1 ver rel month new
    ver=$(pkgbuild_var "$file" pkgver)
    rel=$(pkgbuild_var "$file" pkgrel)
    [[ $rel =~ ^[0-9]+$ ]] || die "$file: cannot bump pkgrel '$rel'"

    if [[ $ver =~ ^[0-9]{2}\.([0-9]{1,2})$ ]]; then
        # Date version. Keep the file's month style: 26.08 stays padded,
        # 26.8 (alg-set-once, alg-hooks) stays unpadded.
        month=${BASH_REMATCH[1]}
        if [[ ${#month} -eq 1 ]]; then
            new=$(date +%y.%-m)
        else
            new=$(date +%y.%m)
        fi
        if [[ $(vercmp "$new" "$ver") -gt 0 ]]; then
            set_pkgbuild_var "$file" pkgver "$new"
            set_pkgbuild_var "$file" pkgrel 1
            info "  pkgver $ver -> $new, pkgrel 1"
            return
        fi
    fi
    set_pkgbuild_var "$file" pkgrel $((rel + 1))
    info "  pkgrel $rel -> $((rel + 1)) (pkgver $ver)"
}

# Print "<name> <version>" for every package in a repo database.
repo_db_versions() {
    local db=$1
    [[ -f $db ]] || return 0
    bsdtar -xOf "$db" '*/desc' 2>/dev/null | awk '
        /^%NAME%$/    { getline; name = $0 }
        /^%VERSION%$/ { getline; print name, $0 }'
}

pkginfo_field() {
    bsdtar -xOf "$1" .PKGINFO | sed -n "s/^$2 = //p" | head -n1
}

# Print the values of the given .SRCINFO keys (plus their _x86_64 variants).
srcinfo_values() {
    local srcinfo=$1 key
    shift
    for key in "$@"; do
        sed -n -e "s/^[[:space:]]*$key = //p" -e "s/^[[:space:]]*${key}_x86_64 = //p" <<<"$srcinfo"
    done | sort -u
}

# Is a dependency installed, or installable from the configured repos?
dep_available() {
    pacman -T -- "$1" >/dev/null || pacman -Sp --print-format '%n' -- "$1" >/dev/null 2>&1
}

# Install missing makedepends/checkdepends (asdeps, with the user's sudo), and
# warn about runtime dependencies no configured repo provides: the ISO build
# would fail on those.
install_build_deps() {
    local build=$1 srcinfo keys=(makedepends checkdepends) missing=() dep
    srcinfo=$(cd "$build" && makepkg --printsrcinfo) || die "makepkg --printsrcinfo failed in $build"
    [[ " ${MAKEPKG_EXTRA[*]} " == *" --nocheck "* ]] && keys=(makedepends)

    while IFS= read -r dep; do
        [[ -n $dep ]] || continue
        pacman -T -- "$dep" >/dev/null || missing+=("$dep")
    done < <(srcinfo_values "$srcinfo" "${keys[@]}")
    if [[ ${#missing[@]} -gt 0 ]]; then
        info "  installing build dependencies: ${missing[*]}"
        sudo pacman -S --needed --asdeps -- "${missing[@]}" \
            || die "could not install build dependencies: ${missing[*]}"
    fi

    while IFS= read -r dep; do
        [[ -n $dep ]] || continue
        dep_available "$dep" || warn "  runtime dependency '$dep' is in no configured repo; installing this package will fail"
    done < <(srcinfo_values "$srcinfo" depends)
}

confirm() {
    [[ $ASSUME_YES -eq 1 ]] && return 0
    local reply
    read -r -p "$1 [y/N] " reply
    [[ $reply == [yY]* ]]
}

# --------------------------------------------------------------------------
# Arguments and pre-flight checks
# --------------------------------------------------------------------------

PACKAGES=()
while [[ $# -gt 0 ]]; do
    case $1 in
        --repo)      REPO_OVERRIDE=${2:?--repo needs a name}; shift ;;
        --repo-dir)  REPO_DIR=${2:?--repo-dir needs a directory}; shift ;;
        --bump)      BUMP=1 ;;
        --nocheck)   MAKEPKG_EXTRA+=(--nocheck) ;;
        --dry-run)   DRY_RUN=1 ;;
        --force)     FORCE=1 ;;
        --commit)    COMMIT=1 ;;
        -y|--yes)    ASSUME_YES=1 ;;
        -h|--help)   usage; exit 0 ;;
        -*)          usage >&2; die "unknown option: $1" ;;
        *)           PACKAGES+=("$1") ;;
    esac
    shift
done

[[ ${#PACKAGES[@]} -gt 0 ]] || { usage >&2; exit 1; }
[[ $EUID -ne 0 ]] || die "don't run as root: makepkg refuses to, and it asks for sudo itself when installing build dependencies"
for tool in makepkg repo-add vercmp bsdtar git; do
    command -v "$tool" >/dev/null || die "$tool not found (install pacman, libarchive and git)"
done
if [[ -n $REPO_OVERRIDE ]]; then
    [[ " ${KNOWN_REPOS[*]} " == *" $REPO_OVERRIDE "* ]] || die "--repo must be one of: ${KNOWN_REPOS[*]}"
fi
REPO_DIR=$(cd -- "$REPO_DIR" && pwd) || die "--repo-dir: no such directory"

branch=$(git -C "$PKGBUILD_DIR" branch --show-current 2>/dev/null || true)
[[ $branch == dev ]] || warn "alg-pkgbuild is on '${branch:-detached}', not 'dev' (dev carries the published versions)"

# Resolve packages and their target repos up front, so a typo fails before
# anything is built.
declare -A PKG_REPO=()
PKG_DIRS=()
for arg in "${PACKAGES[@]}"; do
    dir=$(find_package_dir "$arg")
    PKG_DIRS+=("$dir")
    PKG_REPO[$dir]=${REPO_OVERRIDE:-$(default_repo_for "$dir")}
done

USED_REPOS=()
for dir in "${PKG_DIRS[@]}"; do
    repo=${PKG_REPO[$dir]}
    [[ " ${USED_REPOS[*]} " == *" $repo "* ]] || USED_REPOS+=("$repo")
done
for repo in "${USED_REPOS[@]}"; do
    path=$REPO_DIR/$repo
    [[ -d $path/x86_64 ]] || die "$path/x86_64 not found (clone it with setup.sh, or pass --repo-dir)"
    [[ $DRY_RUN -eq 1 ]] && continue
    if [[ -n $(git -C "$path" status --porcelain) ]]; then
        die "$path has uncommitted changes; commit or clean them first"
    fi
    if git -C "$path" fetch --quiet 2>/dev/null; then
        behind=$(git -C "$path" rev-list --count 'HEAD..@{upstream}' 2>/dev/null || echo 0)
        [[ $behind -eq 0 ]] || die "$path is $behind commit(s) behind its upstream; pull first"
    else
        warn "could not fetch $path; make sure it is up to date before pushing"
    fi
done

WORK=$(mktemp -d "${TMPDIR:-/tmp}/alg-build.XXXXXX")
trap 'rm -rf -- "$WORK"' EXIT
OUT=$WORK/out
mkdir -p "$OUT"

# --------------------------------------------------------------------------
# Build
# --------------------------------------------------------------------------

declare -A BUILT_FOR=()   # built file -> package dir
for dir in "${PKG_DIRS[@]}"; do
    info "$dir -> ${PKG_REPO[$dir]}"
    [[ $BUMP -eq 1 ]] && bump_pkgbuild "$PKGBUILD_DIR/$dir/PKGBUILD"

    build=$WORK/build/$(basename -- "$dir")
    mkdir -p "$build"
    # Copy the recipe only: leftovers of manual builds (src/, pkg/, old
    # packages, cloned sources) must not end up in the package.
    (cd "$PKGBUILD_DIR/$dir" && find . -maxdepth 1 -mindepth 1 -type f \
        ! -name '*.pkg.tar.*' ! -name '*.log' -exec cp -t "$build" -- {} +)

    install_build_deps "$build"

    pkgout=$WORK/pkgout/$(basename -- "$dir")
    mkdir -p "$pkgout"
    # --nodeps: build dependencies were installed above. Runtime dependencies
    # are not needed to build these packages, and installing them would put
    # e.g. Xfce tools on the KDE machine that builds alg-xfce-settings.
    if ! (cd "$build" && PKGDEST=$pkgout makepkg --nodeps --cleanbuild --clean "${MAKEPKG_EXTRA[@]}"); then
        die "makepkg failed for $dir; nothing was added to any repo"
    fi

    found=0
    for file in "$pkgout"/*.pkg.tar.zst; do
        [[ -e $file ]] || continue
        # Debug packages come from the host's makepkg.conf (OPTIONS=debug);
        # the repos don't carry them.
        if [[ $(pkginfo_field "$file" pkgtype) == debug || $file == *-debug-*.pkg.tar.zst ]]; then
            continue
        fi
        mv -- "$file" "$OUT/"
        BUILT_FOR[$OUT/${file##*/}]=$dir
        found=1
    done
    [[ $found -eq 1 ]] || die "makepkg produced no package for $dir"
done

# --------------------------------------------------------------------------
# Check versions against the repos
# --------------------------------------------------------------------------

declare -A REPO_FILES=()   # repo -> newline-separated built files
plan=()
for file in "${!BUILT_FOR[@]}"; do
    dir=${BUILT_FOR[$file]}
    repo=${PKG_REPO[$dir]}
    name=$(pkginfo_field "$file" pkgname)
    version=$(pkginfo_field "$file" pkgver)
    arch=$(pkginfo_field "$file" arch)
    [[ $arch == x86_64 || $arch == any ]] || die "$name: arch '$arch' doesn't belong in an x86_64 repo"

    db=$REPO_DIR/$repo/x86_64/$repo.db.tar.gz
    old=$(repo_db_versions "$db" | awk -v n="$name" '$1 == n { print $2 }')
    if [[ -n $old && $(vercmp "$version" "$old") -le 0 ]]; then
        if [[ $FORCE -eq 1 ]]; then
            warn "$name $version is not newer than $old in $repo (--force)"
        else
            die "$name $version is not newer than $old in $repo; use --bump, or --force to replace it"
        fi
    fi
    plan+=("$repo: $name ${old:-(new)} -> $version  [${file##*/}]")
    REPO_FILES[$repo]+=$file$'\n'
done

info "Planned repo changes:"
printf '    %s\n' "${plan[@]}" | sort

if [[ $DRY_RUN -eq 1 ]]; then
    keep=${XDG_CACHE_HOME:-$HOME/.cache}/alg-build
    mkdir -p "$keep"
    cp -- "$OUT"/*.pkg.tar.zst "$keep/"
    info "Dry run: no repo changed. Built packages are in $keep/"
    exit 0
fi

confirm "Add these to the binary repo(s)?" || die "aborted; no repo changed"

# --------------------------------------------------------------------------
# Update the repos
# --------------------------------------------------------------------------

for repo in "${USED_REPOS[@]}"; do
    target=$REPO_DIR/$repo/x86_64
    mapfile -t files < <(printf '%s' "${REPO_FILES[$repo]}")
    [[ ${#files[@]} -gt 0 ]] || continue
    names=()
    for file in "${files[@]}"; do
        cp -- "$file" "$target/"
        names+=("${file##*/}")
    done
    info "repo-add $repo: ${names[*]}"
    # Run inside x86_64 so the .db/.files symlinks stay relative. -R deletes
    # the file of the version being replaced.
    (cd "$target" && repo-add --remove --quiet "$repo.db.tar.gz" "${names[@]}")
    # repo-add keeps the previous databases as *.old; git already does.
    rm -f -- "$target/$repo.db.tar.gz.old" "$target/$repo.files.tar.gz.old"

    for file in "${files[@]}"; do
        name=$(pkginfo_field "$file" pkgname)
        version=$(pkginfo_field "$file" pkgver)
        repo_db_versions "$target/$repo.db.tar.gz" | grep -qx "$name $version" \
            || die "$repo.db does not list $name $version after repo-add"
    done
    for link in "$repo.db" "$repo.files"; do
        [[ -L $target/$link ]] || warn "$target/$link is no longer a symlink"
    done

    if [[ $COMMIT -eq 1 ]]; then
        summary=$(for file in "${files[@]}"; do pkginfo_field "$file" pkgname; done | sort | paste -sd, - | sed 's/,/, /g')
        git -C "$REPO_DIR/$repo" add -A x86_64
        git -C "$REPO_DIR/$repo" commit --quiet -m "PKG-UPD: $summary"
        info "Committed in $repo: $(git -C "$REPO_DIR/$repo" log -1 --format='%h %s')"
    fi
done

info "Done. Review, then publish with:"
for repo in "${USED_REPOS[@]}"; do
    if [[ $COMMIT -eq 1 ]]; then
        printf '    git -C %q push\n' "$REPO_DIR/$repo"
    else
        printf '    git -C %q status   # then commit and push\n' "$REPO_DIR/$repo"
    fi
done
if [[ $BUMP -eq 1 ]]; then
    info "PKGBUILDs were bumped; commit them in $PKGBUILD_DIR too."
fi
