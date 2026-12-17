#!/bin/sh
# Install the built launcher. Run: sudo /bin/sh scripts/install.sh [--replace]
# --replace overwrites a different installed binary, which voids its grant.
# DESTDIR=/some/folder copies into a staging folder instead, without root.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH
cd "$(dirname "$0")/.."
fail() { echo "install: $*" >&2; exit 1; }

replace=no
case ${1:-} in '') ;; --replace) replace=yes ;; *) fail "unknown option $1" ;; esac
[ -f build/launchporter ] && [ -f build/prefix ] || fail "run scripts/build.sh first"
PREFIX=$(cat build/prefix)
case $PREFIX in /*[!A-Za-z0-9/._-]*|*//*|*/.*|*/|[!/]*|'') fail "bad build/prefix" ;; esac
DESTDIR=${DESTDIR:-}
own="-o root -g wheel"
if [ -n "$DESTDIR" ]; then
    own=
    mkdir -p "$DESTDIR$PREFIX"
elif [ "$(id -u)" != 0 ]; then
    fail "run it with sudo"
fi

bin=$DESTDIR$PREFIX/libexec/launchporter
etc=$DESTDIR$PREFIX/etc/launchporter

# The launcher refuses to run below a folder that somebody else can change.
check_dir() {
    [ -e "$1" ] || return 0
    [ ! -L "$1" ] && [ "$(stat -f %u "$1")" = 0 ] && [ -z "$(find "$1" -prune -perm +022)" ] ||
        fail "$1 must be a real folder, owned by root, not writable by group or others. Build with another PREFIX, for example /opt/launchporter"
}
if [ -z "$DESTDIR" ]; then
    check_dir "$PREFIX/libexec"
    check_dir "$PREFIX/etc"
    check_dir "$etc"
    p=$PREFIX
    while [ "$p" != / ]; do check_dir "$p"; p=$(dirname "$p"); done
fi

if [ -e "$bin" ]; then
    if cmp -s build/launchporter "$bin"; then
        echo "The same binary is already installed. Nothing changed."
        exit 0
    fi
    [ "$replace" = yes ] || fail "$bin exists and is different. Replacing it voids its Full Disk Access grant. Use --replace if you want that"
fi

for d in "$DESTDIR$PREFIX" "$DESTDIR$PREFIX/libexec" "$DESTDIR$PREFIX/etc" "$etc"; do
    # shellcheck disable=SC2086
    [ -d "$d" ] || install -d $own -m 0755 "$d"
done
tmp=$bin.new.$$
trap 'rm -f "$tmp"' EXIT
# shellcheck disable=SC2086
install $own -m 0755 build/launchporter "$tmp"
codesign --verify --strict "$tmp" || fail "bad signature"
codesign -dv "$tmp" 2>&1 | grep -Eq 'flags=0x[0-9a-f]+\([a-z,-]*runtime' || fail "no hardened runtime"
mv -f "$tmp" "$bin"
echo "Installed $bin"
echo "Entries go in $etc"
echo "Next: add $bin to Full Disk Access (README, \"Grant\")."
