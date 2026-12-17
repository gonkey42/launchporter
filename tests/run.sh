#!/bin/sh
# Tests for launchporter. Run as a normal user: /bin/sh tests/run.sh
# Needs no root and no Full Disk Access, and installs nothing. It works in a
# temporary folder on the internal drive. Most tests use a special build that
# trusts your user where the real one trusts only root. The real build is
# tested too: it must refuse to run outside a root-owned folder.
set -u
cd "$(dirname "$0")/.." || exit 1
[ "$(id -u)" != 0 ] || { echo "Run the tests as a normal user, not as root."; exit 1; }
me=$(id -u)
umask 022
T=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)launchporter-test.XXXXXX") || exit 1
T=$(cd "$T" && pwd -P)
mnt=
cleanup() {
    [ -z "$mnt" ] || /usr/bin/hdiutil detach -quiet "$mnt"
    /bin/chmod -R -N "$T" 2>/dev/null
    rm -rf "${T:?}"
}
trap cleanup EXIT
pass=0; fail=0; skip=0
ok()   { pass=$((pass+1)); echo "PASS $1"; }
bad()  { fail=$((fail+1)); echo "FAIL $1 :: $2"; }
skip() { skip=$((skip+1)); echo "SKIP $1 :: $2"; }
# expect NAME EXITCODE PATTERN command...
expect() {
    name=$1; code=$2; pat=$3; shift 3
    out=$("$@" 2>&1 </dev/null); rc=$?
    if [ "$rc" = "$code" ] && printf '%s\n' "$out" | grep -q -e "$pat"; then ok "$name"
    else bad "$name" "rc=$rc $(printf '%s' "$out" | head -3 | tr '\n' '|')"; fi
}
same() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got: $(printf '%s' "$2" | head -3 | tr '\n' '|')"; fi; }

E=$T/etc/launchporter; L=$T/libexec/launchporter
mkdir -p "$E" "$T/libexec" "$T/prog" || exit 1
chmod 755 "$T"
/usr/bin/cc -std=gnu11 -O2 -Wall -Wextra -Werror -DTEST_TRUSTED_UID="$me" \
    -DENTRY_DIR="\"$E\"" -o "$L" src/launchporter.c || exit 1
/usr/bin/codesign -f -s - -i launchporter-test -o runtime "$L" 2>/dev/null || exit 1
# entry NAME: standard input becomes the entry file. "c" prepends !caller.
entry() { cat > "$E/$1.args"; }
centry() { { echo "!caller $me"; cat; } > "$E/$1.args"; }

# --- what the child gets
printf '/bin/sh\n-c\nexit 3\n' | centry exit3
expect exit-code 3 'child exited with status 3' "$L" exit3
printf '/bin/sh\n-c\nkill -9 $$\n' | centry killed
expect death-by-signal 137 'killed by signal 9' "$L" killed
printf '# note\n\n/bin/echo\n-n\na b $HOME x;y `id`\n!not a directive\n' | centry args
same arguments-literal "$("$L" args 2>&1)" 'a b $HOME x;y `id` !not a directive'
printf '!env FOO=bar baz\n!env EMPTY=\n/usr/bin/env\n' | centry env
same environment-only-from-entry "$(LEAK=1 FOO=leak "$L" env 2>&1)" 'FOO=bar baz
EMPTY='
printf '/bin/pwd\n' | centry pwd
same folder-default-root "$(cd "$T" && "$L" pwd 2>&1)" /
printf '!cwd /usr/lib\n/bin/pwd\n' | centry cwd
same folder-from-entry "$("$L" cwd 2>&1)" /usr/lib
printf '/bin/cat\n' | centry stdin
same input-is-empty "$(echo secret | "$L" stdin 2>&1)" ''
printf '/bin/ls\n/dev/fd\n' | centry fds
same no-extra-open-files "$("$L" fds 2>/dev/null 5</etc/hosts 7</etc/hosts | grep -E '^(1|5|7)$')" 1
ln -s /bin/echo "$T/prog/link"
printf '!owner %s\n%s/prog/../prog/link\nok\n' "$me" "$T" | centry symlink
expect symlink-and-dotdot 0 '^ok$' "$L" symlink

# --- what the caller may do
expect no-argument 78 'exactly one argument' "$L"
expect two-arguments 78 'exactly one argument' "$L" exit3 /etc/passwd
expect upper-case-name 78 'must match' "$L" EXIT3
expect path-as-name 78 'must match' "$L" ../exit3
expect long-name 78 'must match' "$L" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
expect unknown-entry 78 'cannot open' "$L" missing
printf '/bin/echo\nhi\n' | entry rootonly
expect default-caller-is-root 78 "uid $me may not start" "$L" rootonly
printf '!caller %s\n/bin/echo\nhi\n' "$((me+1))" | entry othercaller
expect other-caller 78 "uid $me may not start" "$L" othercaller
printf '!caller any\n/bin/echo\nhi\n' | entry anycaller
expect any-caller 0 '^hi$' "$L" anycaller

# --- entry files
printf '/bin/echo\n' | centry groupw; chmod 664 "$E/groupw.args"
expect entry-group-writable 78 'owned by root, not group' "$L" groupw
printf '/bin/echo\n' | centry acl; chmod +a "everyone allow write" "$E/acl.args"
expect entry-acl 78 'ACL that allows changes' "$L" acl
printf '/bin/echo\nhi\n' | centry aclread; chmod +a "everyone allow read" "$E/aclread.args"
expect entry-acl-read-only-is-fine 0 '^hi$' "$L" aclread
ln -s "$E/exit3.args" "$E/link.args"
expect entry-symlink 78 'cannot open' "$L" link
printf '/bin/echo\r\n' | centry crlf
expect entry-crlf 78 'NUL or CR' "$L" crlf
printf '/bin/echo\0x\n' | centry nul
expect entry-nul 78 'NUL or CR' "$L" nul
n=0
for d in '!shell yes' '!env 1A=b' '!env NOVALUE' '!owner 0' '!owner -5' '!owner 5x' '!owner 99999999999' \
    '!caller' '!caller bob' '!cwd relative' '!caller any'; do
    n=$((n+1)); printf '%s\n/bin/echo\n' "$d" | centry "dir$n"
    expect "bad-directive ($d)" 78 'bad directive' "$L" "dir$n"
done
printf '# nothing\n' | centry noprog
expect no-program-line 78 'no program line' "$L" noprog
printf '!cwd /no/such/folder\n/bin/echo\n' | centry badcwd
expect missing-folder 78 'cannot enter' "$L" badcwd

# --- the program's path
printf 'bin/echo\n' | centry rel
expect relative-program 78 'not an absolute path' "$L" rel
cp /bin/echo "$T/prog/mine"
printf '%s/prog/mine\n' "$T" | centry notroot
expect program-needs-owner-line 78 "owned by uid $me, not root" "$L" notroot
mkdir "$T/open"; cp /bin/echo "$T/open/p"; chmod 777 "$T/open"
printf '!caller any\n!owner %s\n/bin/echo\nno\n' "$((me+1))" | entry otherowner
expect owner-is-another-user 78 "uid $me will not run a program that uid $((me+1)) can change" "$L" otherowner
printf '!owner %s\n%s/open/p\n' "$me" "$T" | centry open
expect world-writable-folder 78 'world writable' "$L" open
mkdir "$T/aclprog"; cp /bin/echo "$T/aclprog/p"; chmod +a "everyone allow add_file" "$T/aclprog"
printf '!owner %s\n%s/aclprog/p\n' "$me" "$T" | centry aclprog
expect program-folder-acl 78 'ACL that allows changes' "$L" aclprog
ln -s loop2 "$T/prog/loop1"; ln -s loop1 "$T/prog/loop2"
printf '!owner %s\n%s/prog/loop1\n' "$me" "$T" | centry loop
expect symlink-loop 78 'too many symlinks' "$L" loop
printf '/usr/bin\n' | centry isdir
expect folder-as-program 78 'does not name a regular file' "$L" isdir
printf '/etc/hosts\n' | centry noexec
expect not-executable 78 'not executable' "$L" noexec
if hdiutil create -quiet -size 2m -fs HFS+ -volname launchportertest "$T/d.dmg" && mkdir "$T/mnt" &&
    hdiutil attach -quiet -nobrowse -owners off -mountpoint "$T/mnt" "$T/d.dmg"; then
    mnt=$T/mnt; cp /bin/echo "$mnt/p"
    printf '!owner %s\n%s/p\n' "$me" "$mnt" | centry noowners
    expect volume-ignoring-ownership 78 'ignores ownership' "$L" noowners
    # Same image with ownership on. A user can put any owner into an image.
    /usr/bin/hdiutil detach -quiet "$mnt" && mnt=
    if hdiutil attach -quiet -nobrowse -owners on -mountpoint "$T/mnt" "$T/d.dmg"; then
        mnt=$T/mnt
        expect volume-mounted-by-user 78 "mounted by uid $me, not root" "$L" noowners
    else skip volume-mounted-by-user "could not mount the image again"; fi
else skip volume-ignoring-ownership "no test disk image"; skip volume-mounted-by-user "no test disk image"; fi

# --- the launcher's own place, and code injection
chmod 775 "$T/libexec"
expect launcher-folder-group-writable 78 'must be owned by root' "$L" exit3
chmod 755 "$T/libexec"; chmod 775 "$T/etc"
expect entry-folder-group-writable 78 'must be owned by root' "$L" exit3
chmod 755 "$T/etc"
printf '#include <unistd.h>\n__attribute__((constructor)) static void x(void){write(2,"INJECTED\\n",9);}\n' > "$T/inj.c"
/usr/bin/cc -dynamiclib -o "$T/inj.dylib" "$T/inj.c"
cp "$L" "$T/weak"; codesign -f -s - "$T/weak" 2>/dev/null
out=$(DYLD_INSERT_LIBRARIES=$T/inj.dylib "$T/weak" 2>&1)
case $out in *INJECTED*) ok injection-works-without-hardened-runtime ;; *) skip injection-control "no injection even without the hardened runtime" ;; esac
out=$(DYLD_INSERT_LIBRARIES=$T/inj.dylib "$L" 2>&1)
case $out in *INJECTED*) bad injection-blocked "$out" ;; *) ok injection-blocked ;; esac

# --- signals
printf '/bin/sh\n-c\ntrap "echo got-TERM; exit 7" TERM; trap "echo got-INT; exit 8" INT; trap "echo got-HUP; exit 9" HUP; echo ready; while :; do /bin/sleep 0.1; done\n' | centry trap
for sig in TERM:7 INT:8 HUP:9; do
    s=${sig%:*}; "$L" trap > "$T/out.$s" 2>&1 & lp=$!
    n=0; while ! grep -q ready "$T/out.$s" && [ $n -lt 50 ]; do sleep 0.1; n=$((n+1)); done
    kill -"$s" $lp; wait $lp; rc=$?
    if [ $rc = "${sig#*:}" ] && grep -q "got-$s" "$T/out.$s"; then ok "forwards-$s"; else bad "forwards-$s" "rc=$rc"; fi
done
# A known limit, not a wish: nobody can catch SIGKILL, so the child stays.
printf '/bin/sleep\n20\n' | centry sleep
"$L" sleep 2>/dev/null & lp=$!; sleep 0.5; kid=$(pgrep -P $lp)
kill -9 $lp; wait $lp 2>/dev/null
if [ -n "$kid" ] && kill -0 "$kid" 2>/dev/null; then ok known-limit-sigkill-leaves-child; kill "$kid"; else bad known-limit-sigkill-leaves-child "child gone"; fi

# --- the real build, install and uninstall into a staging folder
mkdir "$T/copy"; cp -R src scripts "$T/copy/"
if /bin/sh "$T/copy/scripts/build.sh" > "$T/build.log" 2>&1; then
    ok real-build
    expect real-build-refuses-user-folder 78 'must be owned by root' "$T/copy/build/launchporter" exit3
    expect real-build-has-hardened-runtime 0 'flags=.*runtime' codesign -dv "$T/copy/build/launchporter"
    out=$(DYLD_INSERT_LIBRARIES=$T/inj.dylib "$T/copy/build/launchporter" 2>&1)
    case $out in *INJECTED*) bad real-build-injection-blocked "$out" ;; *'exactly one argument'*) ok real-build-injection-blocked ;; *) bad real-build-injection-blocked "$out" ;; esac
    expect install-needs-root 1 'run it with sudo' /bin/sh "$T/copy/scripts/install.sh"
    expect uninstall-needs-root 1 'run it with sudo' /bin/sh "$T/copy/scripts/uninstall.sh"
    export DESTDIR="$T/stage"
    expect install-staged 0 'Installed' /bin/sh "$T/copy/scripts/install.sh"
    expect install-same-again 0 'Nothing changed' /bin/sh "$T/copy/scripts/install.sh"
    echo changed >> "$T/stage/usr/local/libexec/launchporter"
    expect install-will-not-overwrite 1 'voids its Full Disk Access' /bin/sh "$T/copy/scripts/install.sh"
    expect install-replace 0 'Installed' /bin/sh "$T/copy/scripts/install.sh" --replace
    : > "$T/stage/usr/local/etc/launchporter/a.args"
    expect uninstall-keeps-entries 0 'Kept your entries' /bin/sh "$T/copy/scripts/uninstall.sh"
    expect uninstall-entries 0 'Removed' /bin/sh "$T/copy/scripts/uninstall.sh" --entries
    if [ -e "$T/stage/usr/local/libexec/launchporter" ] || [ -e "$T/stage/usr/local/etc/launchporter" ]; then bad uninstall-complete "files left"; else ok uninstall-complete; fi
    expect uninstall-nothing-there 1 'nothing is installed' /bin/sh "$T/copy/scripts/uninstall.sh"
    expect uninstall-wrong-order 1 'too many arguments' /bin/sh "$T/copy/scripts/uninstall.sh" /usr/local --entries
    unset DESTDIR
    for p in relative /a/../b '/a b' '/a"b' /; do
        expect "bad-prefix ($p)" 1 'PREFIX' env PREFIX="$p" /bin/sh "$T/copy/scripts/build.sh"
    done
    expect other-prefix 0 'for /opt/launchporter' env PREFIX=/opt/launchporter /bin/sh "$T/copy/scripts/build.sh"
    if strings "$T/copy/build/launchporter" | grep -q '^/opt/launchporter/etc/launchporter$'; then ok prefix-in-binary; else bad prefix-in-binary ""; fi
else bad real-build "$(tail -3 "$T/build.log")"; fi
for f in examples/*.plist; do expect "plist $(basename "$f")" 0 'OK' plutil -lint "$f"; done

echo "passed=$pass failed=$fail skipped=$skip"
[ $fail = 0 ]
