#!/bin/sh
# Remove the launcher. Run: sudo /bin/sh scripts/uninstall.sh [--entries] [PREFIX]
# Your entry files stay unless you pass --entries. DESTDIR works as in install.sh.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH
fail() { echo "uninstall: $*" >&2; exit 1; }

entries=no
if [ "${1:-}" = --entries ]; then entries=yes; shift; fi
PREFIX=${1:-/usr/local}
[ $# -le 1 ] || fail "too many arguments. --entries comes before PREFIX"
case $PREFIX in /*[!A-Za-z0-9/._-]*|*//*|*/.*|*/|[!/]*|'') fail "bad PREFIX" ;; esac
DESTDIR=${DESTDIR:-}
[ -n "$DESTDIR" ] || [ "$(id -u)" = 0 ] || fail "run it with sudo"
bin=$DESTDIR$PREFIX/libexec/launchporter
etc=$DESTDIR$PREFIX/etc/launchporter
[ -e "$bin" ] || [ -d "$etc" ] || fail "nothing is installed under $PREFIX. If you built with another PREFIX, add it as the last argument"
[ ! -L "$etc" ] || fail "$etc is a symbolic link"

# A job that still points here would fail at its next start.
if [ -z "$DESTDIR" ]; then
    used=$(grep -lF "$bin" /Library/LaunchDaemons/*.plist /Library/LaunchAgents/*.plist \
        /Users/*/Library/LaunchAgents/*.plist 2>/dev/null || true)
    [ -z "$used" ] || fail "these jobs still use it, change or remove them first:
$used"
fi

rm -f "${bin:?}"
echo "Removed $bin"
if [ "$entries" = yes ]; then
    rm -f "${etc:?}"/*.args
    rmdir "${etc:?}" 2>/dev/null || echo "Left $etc, it is missing or holds other files"
elif [ -d "$etc" ]; then
    echo "Kept your entries in $etc"
fi
echo "Now remove launchporter from System Settings > Privacy & Security, under"
echo "Full Disk Access and, if it is there, under Files & Folders."
