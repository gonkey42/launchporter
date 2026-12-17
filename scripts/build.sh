#!/bin/sh
# Build and sign launchporter. Run as a normal user, not with sudo.
#
#   PREFIX          where it will be installed (default /usr/local)
#   ARCHS           e.g. "arm64 x86_64" (default: this Mac's)
#   SIGN_IDENTITY   a code signing identity (default "-", ad-hoc)
#
# With ad-hoc signing every changed build needs a new Full Disk Access grant.
set -eu
cd "$(dirname "$0")/.."

PREFIX=${PREFIX:-/usr/local}
SIGN_IDENTITY=${SIGN_IDENTITY:--}
case $PREFIX in
    /*[!A-Za-z0-9/._-]*|*//*|*/.*|*/) echo "build: unsafe PREFIX: $PREFIX" >&2; exit 1 ;;
    /?*) ;;
    *) echo "build: PREFIX must be an absolute path" >&2; exit 1 ;;
esac

set --
for arch in ${ARCHS:-}; do set -- "$@" -arch "$arch"; done
mkdir -p build
/usr/bin/cc -std=gnu11 -O2 -Wall -Wextra -Werror -fstack-protector-strong "$@" \
    -DENTRY_DIR="\"$PREFIX/etc/launchporter\"" -o build/launchporter src/launchporter.c
# "-o runtime" is the hardened runtime. Never drop it: without it, any program
# of the same user can load its own library into the launcher and use the grant.
/usr/bin/codesign -f -s "$SIGN_IDENTITY" -i launchporter -o runtime build/launchporter 2>/dev/null ||
    { echo "build: codesign failed" >&2; exit 1; }
printf '%s\n' "$PREFIX" > build/prefix
/usr/bin/codesign -dv build/launchporter 2>&1 | grep -Eq 'flags=0x[0-9a-f]+\([a-z,-]*runtime' ||
    { echo "build: the hardened runtime flag is missing" >&2; exit 1; }
echo "Built build/launchporter for $PREFIX"
/usr/bin/shasum -a 256 build/launchporter
