# launchporter

A small launcher for macOS background jobs that need files on external drives or in protected folders. You give Full Disk Access to this one program, and it starts only the commands that root has written down for it.

It is 400-odd lines of C with no dependencies. No release has been made yet, so read the code before you trust it with your files.

## The problem

You have a launchd job, for example a nightly copy to an external drive. It works in Terminal. Under launchd it fails with `Operation not permitted`, even as root.

That is macOS privacy protection, known as TCC. Apple lists [Desktop, Documents, Downloads, network volumes and removable volumes](https://support.apple.com/guide/security/secddd1d86a6/web) as protected places. For a job of your own user, macOS can put a question on the screen. A root daemon has nobody to ask, so macOS refuses.

The usual answer is to give [Full Disk Access](https://support.apple.com/guide/mac-help/mchl211c911f/mac) to whatever runs the job, which is often `/bin/bash` or `python3`. Then every background job that starts a bash or Python script has access to all your files, including scripts you did not write. With Homebrew there is a second annoyance. Its Python sits in a folder named after the version, and it is signed ad-hoc, so the next upgrade loses the grant.

## How it works

macOS does not simply check the program that opens the file. It looks for the code it holds responsible, which Apple's engineers discuss in [this forum thread](https://developer.apple.com/forums/thread/731504). I know of no full public description of the rule. In my logs, for a job started by launchd, it was the job's main program.

1. The job's plist starts `launchporter nightly-copy`.
2. launchporter reads `/usr/local/etc/launchporter/nightly-copy.args`, which only root can write.
3. It checks the files involved, starts the program as a child and waits. It never replaces itself with `exec`, so it stays the job's main program and its grant counts.
4. It passes on signals and the exit code.

The caller can only choose an entry name. It cannot add arguments, variables, input or a working folder.

## Security model

Full Disk Access is a large permission. Whoever can make launchporter run their code can read nearly every file that their account's normal file permissions allow, including Mail, Messages and backups.

**What it protects.** A program running under your account can start launchporter, but it can run only entries that root wrote and that allow your user. The launcher refuses to run if any of these can be changed by somebody other than root: its own file, the entry file, the program, or a folder above them. `!owner`, described below, loosens this for the program. The launcher checks owner, mode bits and access control lists. On the program's path it accepts write access for the group `wheel`, which normally has only root in it. It refuses network volumes, volumes that ignore ownership, as external drives often do, and volumes that a user mounted, because any user can mount a disk image with files marked as owned by root.

The build turns on Apple's [hardened runtime](https://developer.apple.com/documentation/security/hardened-runtime). Without it, any program could load [its own library](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.cs.allow-dyld-environment-variables) into the launcher and use the grant, and the entry files would protect nothing. The build and install scripts stop if the flag is missing.

**What it does not protect.**

- Root can do everything: write entries, replace programs, start any entry. So can anyone who gets root through `sudo`.
- The launcher checks the program, not the files named in its arguments. If an entry runs `/bin/sh /Users/you/job.sh`, anyone who can edit `job.sh` has the disk access. Keep such scripts owned by root, in a folder owned by root.
- It also does not check what the program loads: the interpreter in a script's `#!` line, libraries, configuration files, the folder in `!cwd`, or anything an `!env` variable points to. If somebody else can change one of those, they have the disk access too.
- A child that runs as your user is not shielded from your other programs. They can change the files it reads.
- An entry with `!owner 501` trusts everything that runs as user 501, and accounts in the admin group where that group may write. It is convenient for Homebrew programs and it is a real hole.
- The child has the whole grant, not only the folders it needs. A bug in the child is a bug with Full Disk Access.
- Whoever may start an entry decides when it runs, how often, and where its output goes. The child also gets the file mode mask (umask) and resource limits of whoever started it. Do not write an entry that prints secrets.
- Between the check and the start there is a short gap. Somebody who already passes the owner check can use it. So can a user who swaps a drive in that moment, so keep programs on the internal drive.

## Tested on

| macOS | Mac | What was tested |
| --- | --- | --- |
| 26.6.2 | Apple silicon | An earlier version of this launcher, with a real grant, as a user agent |
| 27.2.1 | Apple silicon | The same binary kept its grant through the update from 26.6.2. It runs user agents and root daemons daily |
| 27.3 | Apple silicon | This version: the test script, and the grant test below with a real grant, as a root daemon |

This version has stricter checks than the one in daily use. It passed the grant test. After that I added one more check, on who may start an `!owner` entry. It has not run real jobs for long yet. The script can build for Intel Macs, but the result has never been run there. Nothing is known about other macOS versions.

## Chosen folders instead of the whole disk

[From macOS 27.3](https://support.apple.com/149699) System Settings offers chosen folders when you add a program to Full Disk Access. launchporter gets that choice too. I tried it on 17 December 2026 on one Mac with Apple silicon, macOS 27.3, with a renamed copy of this program:

| Chosen | User agent | Root daemon |
| --- | --- | --- |
| A folder inside Documents | works, but then all of Documents is open to the program | refused |
| A folder on an external drive | macOS lists the folder as chosen, but still asks about removable volumes. I clicked "Don't Allow" and the read was refused | refused |

So if your job runs as your own user and only needs Documents, choose the folder. For a root daemon, chosen folders did nothing in this test, and you need Full Disk Access. I did not try "Allow" for the external drive. I also do not know how other places behave, or whether the choice survives a macOS update.

## Build and install

You need Apple's Command Line Tools (`xcode-select --install`).

```sh
/bin/sh tests/run.sh        # optional, as a normal user
/bin/sh scripts/build.sh    # as a normal user
sudo /bin/sh scripts/install.sh
```

This installs `/usr/local/libexec/launchporter` and creates `/usr/local/etc/launchporter/`. All folders on the way must belong to root. On many Intel Macs folders in `/usr/local` belong to the Homebrew user, and the installer will say no. Build for another place then:

```sh
PREFIX=/opt/launchporter /bin/sh scripts/build.sh
```

The place is fixed inside the program. After a change of `PREFIX`, change the paths in your plists too.

## Grant

Only a person at the Mac can do this. On managed Macs an administrator can do it with a profile.

1. Open System Settings > Privacy & Security > Full Disk Access.
2. Click +, press Cmd-Shift-G and paste `/usr/local/libexec/launchporter`.
3. From macOS 27.3 a window offers to choose folders instead. For Full Disk Access click **Bypass System Protections** and confirm. See "Chosen folders instead of the whole disk" first.
4. Switch it on, if it is not on yet.

Apple's developer support says this list has [never worked very well for plain programs](https://developer.apple.com/forums/thread/806187) that are not app bundles. People report on that page that such a program is missing from the list on some macOS 26 versions although the grant works. Trust the test below more than the list.

## Test the grant

Use a file that only Full Disk Access opens. The example reads the Time Machine settings, so that file must exist on your Mac.

```sh
sudo install -o root -g wheel -m 644 examples/grant-test.args /usr/local/etc/launchporter/
sudo install -o root -g wheel -m 644 examples/org.example.launchporter-test.plist /Library/LaunchDaemons/
sudo launchctl bootstrap system /Library/LaunchDaemons/org.example.launchporter-test.plist
sudo launchctl kickstart system/org.example.launchporter-test
sleep 2
sudo launchctl print system/org.example.launchporter-test | grep 'last exit code'
cat /var/log/launchporter-test.log
```

`last exit code = 0` and an empty log mean it works. `Operation not permitted` means macOS does not see the grant. Running launchporter in Terminal proves nothing, because then macOS may check Terminal instead.

Remove the test:

```sh
sudo launchctl bootout system/org.example.launchporter-test
sudo rm /Library/LaunchDaemons/org.example.launchporter-test.plist
sudo rm /usr/local/etc/launchporter/grant-test.args
sudo rm -f /var/log/launchporter-test.log
```

## Write an entry

An entry is a text file `NAME.args`. The name uses `a-z`, `0-9` and `-`, up to 32 characters.

```
# Lines that start with # are comments. Empty lines are skipped.
!env PATH=/usr/bin:/bin
/usr/bin/rsync
-a
/Users/Shared/Example Folder/
/Volumes/ExampleDrive/Example Folder/
```

The first line that is neither a comment nor a `!` line is the program, as a full path. Each line after it is one argument, taken as it is. There are no quotes and no shell. An argument cannot be empty or start with `#`.

| Line, before the program | Meaning | Without it |
| --- | --- | --- |
| `!env NAME=value` | A variable for the program. Repeat it for more. | No variables at all, not even `PATH` |
| `!cwd /folder` | The working folder | `/` |
| `!caller 501` | This user may start the entry, besides root. `any` allows everybody. | Only root |
| `!owner 501` | Files on the program's path may belong to this user. Only this user can start such an entry, not even root. | Only root |

Install it so that only root can change it:

```sh
sudo install -o root -g wheel -m 644 nightly-copy.args /usr/local/etc/launchporter/
```

A new entry needs no new build and no new grant. The folder `examples/` has a root job, a user job with Homebrew Python, and a LaunchDaemon plist with a schedule.

If a job is refused, launchporter writes one line to its error output and exits with 78. Exit 71 means macOS could not start the program. If the child dies from signal N, the exit code is 128 plus N.

## After a rebuild

macOS ties the grant to the signature. An ad-hoc signature, the default here, [identifies one exact version of the code](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements). After a changed build the old grant no longer counts, and it may still look switched on. Remove the old row, add the program again and repeat the test.

So build once, install it and leave it alone. The installer will not overwrite a different binary unless you pass `--replace`. If you have an Apple signing certificate, `SIGN_IDENTITY="Developer ID Application: ..." /bin/sh scripts/build.sh` should keep the grant across builds, going by the same Apple document. I have not tried it.

## Remove

Remove or change the jobs that use it first. The script refuses while a plist in the usual folders still names the program.

```sh
sudo /bin/sh scripts/uninstall.sh              # keeps your entries
sudo /bin/sh scripts/uninstall.sh --entries    # removes them too
```

Add your `PREFIX` as the last argument if you changed it. The script leaves the `libexec` and `etc` folders, because other programs may use them. Your plists and log files stay too. Then remove launchporter by hand in System Settings > Privacy & Security, under Full Disk Access and, if it is there, under Files & Folders.

## Known limits

- Nothing can catch SIGKILL. `launchctl kickstart -k` or `kill -9` can end the launcher and leave the child running. Use `launchctl kill SIGTERM` to stop a job.
- Signals go to the child only, not to programs that the child started.
- Log files in the plist must be on the internal drive. launchd opens them before the launcher runs, and the job may end with 78.
- The program itself cannot be on a drive that ignores ownership or that was mounted by a logged-in user. That covers most external drives. Its data can be there.
- A child can ask macOS to be treated on its own, as some apps do for their helpers. Then the launcher's grant does not cover it.
- Apple can change how macOS picks the responsible program. Run the grant test after every macOS update.

## Security

If you find a security hole, please report it privately through GitHub: on the Security tab of this repository, choose "Report a vulnerability". Do not open a public issue for it.

## License

MIT, see [LICENSE](LICENSE).
