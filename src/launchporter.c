/*
 * launchporter: run one allowlisted program as a child and wait for it.
 *
 * Why: macOS privacy (TCC) usually checks the main program of a launchd job.
 * This launcher stays that program (it never calls exec), so one Full Disk
 * Access grant on this file covers the programs it starts.
 *
 * Usage, from a launchd plist:  launchporter <entry>
 *
 * <entry> names ENTRY_DIR/<entry>.args, written by root. README.md describes
 * the file format and the checks. Exit codes: the child's exit code, 128+N if
 * signal N killed the child, 78 if refused, 71 on an OS error.
 *
 * SPDX-License-Identifier: MIT
 */
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/acl.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

/* scripts/build.sh sets this from PREFIX. It is fixed in the binary on purpose. */
#ifndef ENTRY_DIR
#define ENTRY_DIR "/usr/local/etc/launchporter"
#endif
#define NAME "launchporter"
#define EX_REFUSE 78
#define EX_OSERR 71
#define MAX_FILE 65536
#define MAX_ARGS 256
#define MAX_ENV 64
#define MAX_LINKS 32
#define GID_WHEEL 0
#define GID_ADMIN 80

static const char *entry = "-";
static volatile pid_t child_pid = 0;

/*
 * Who may own the launcher and the entry files. Always root in a real build.
 * The test script builds a separate copy that also trusts the test user.
 */
static int trusted_uid(uid_t uid)
{
#ifdef TEST_TRUSTED_UID
    return uid == 0 || uid == TEST_TRUSTED_UID;
#else
    return uid == 0;
#endif
}

__attribute__((noreturn, format(printf, 2, 3)))
static void die(int code, const char *fmt, ...)
{
    va_list ap;
    fprintf(stderr, NAME ": %s: %s", entry,
            code == EX_REFUSE ? "refused: " : "error: ");
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    exit(code);
}
#define refuse(...) die(EX_REFUSE, __VA_ARGS__)

/*
 * Refuse volumes where owner and mode mean nothing: ownership ignored, network,
 * or mounted by a user. Any user can mount a disk image that says "owned by root".
 */
static void check_volume(const char *path)
{
    struct statfs sf;
    if (statfs(path, &sf) != 0)
        refuse("statfs %s: %s", path, strerror(errno));
    if (sf.f_flags & MNT_IGNORE_OWNERSHIP)
        refuse("%s is on a volume that ignores ownership", path);
    if (!(sf.f_flags & MNT_LOCAL))
        refuse("%s is on a network volume", path);
    if (sf.f_owner != 0)
        refuse("%s is on a volume mounted by uid %u, not root", path, (unsigned)sf.f_owner);
}

/*
 * The mode bits do not show access control lists. Refuse any ACL entry that
 * lets somebody change the file. Frees acl.
 */
static void check_acl(acl_t acl, const char *path)
{
    static const acl_perm_t change[] = {
        ACL_WRITE_DATA, ACL_APPEND_DATA, ACL_DELETE, ACL_DELETE_CHILD,
        ACL_WRITE_ATTRIBUTES, ACL_WRITE_EXTATTRIBUTES, ACL_WRITE_SECURITY, ACL_CHANGE_OWNER};
    acl_entry_t ent;
    int which = ACL_FIRST_ENTRY;
    size_t i;

    if (!acl) {
        if (errno == ENOENT || errno == ENOTSUP || errno == EOPNOTSUPP)
            return; /* no ACL */
        refuse("cannot read the ACL of %s: %s", path, strerror(errno));
    }
    while (acl_get_entry(acl, which, &ent) == 0) {
        acl_tag_t tag;
        acl_permset_t perms;
        which = ACL_NEXT_ENTRY;
        if (acl_get_tag_type(ent, &tag) != 0 || acl_get_permset(ent, &perms) != 0)
            refuse("cannot read the ACL of %s", path);
        if (tag != ACL_EXTENDED_ALLOW)
            continue;
        for (i = 0; i < sizeof change / sizeof change[0]; i++)
            if (acl_get_perm_np(perms, change[i]) != 0)
                refuse("%s has an ACL that allows changes", path);
    }
    acl_free(acl);
}

static void check_path_acl(const char *path)
{
    errno = 0;
    check_acl(acl_get_link_np(path, ACL_TYPE_EXTENDED), path);
}

/*
 * Strict check for the allowlist and the launcher itself: every component
 * from "/" down is a real directory (no symlinks), owned by root, not
 * writable by group or others. The last component may be a regular file.
 */
static void check_root_path(const char *path)
{
    char buf[PATH_MAX];
    struct stat st;
    size_t i, n = strlen(path);

    if (path[0] != '/' || n < 2 || n >= sizeof buf || path[n - 1] == '/' ||
        strstr(path, "/.") || strstr(path, "//"))
        refuse("not a clean absolute path: %s", path);
    if (lstat("/", &st) != 0 || st.st_uid != 0 || (st.st_mode & (S_IWGRP | S_IWOTH)))
        refuse("/ has unsafe owner or mode");
    for (i = 1; i <= n; i++) {
        if (i < n && path[i] != '/')
            continue;
        memcpy(buf, path, i); /* each prefix: "/usr", "/usr/local", ... */
        buf[i] = '\0';
        if (lstat(buf, &st) != 0)
            refuse("cannot stat %s: %s", buf, strerror(errno));
        if (!S_ISDIR(st.st_mode) && !(i == n && S_ISREG(st.st_mode)))
            refuse("%s is not a plain directory or file", buf);
        if (!trusted_uid(st.st_uid) || (st.st_mode & (S_IWGRP | S_IWOTH | S_ISUID | S_ISGID)))
            refuse("%s must be owned by root and not group/world writable", buf);
        check_path_acl(buf);
    }
    check_volume(path);
}

/* Program path: owner root, or the uid the entry declares with "!owner". */
static void check_node(const char *path, const struct stat *st, uid_t also)
{
    int gw_ok;
    check_volume(path); /* first: owner and mode are fake on such volumes */
    if (st->st_uid != 0 && !(also != 0 && st->st_uid == also))
        refuse("%s is owned by uid %u, not root%s", path, (unsigned)st->st_uid,
               also ? " or the entry's !owner" : "");
    if (st->st_mode & S_IWOTH)
        refuse("%s is world writable", path);
    /* group write: wheel always; admin only for entries that opted into a user owner */
    gw_ok = st->st_gid == GID_WHEEL || (also != 0 && st->st_gid == GID_ADMIN);
    if ((st->st_mode & S_IWGRP) && !gw_ok)
        refuse("%s is group writable (gid %u)", path, (unsigned)st->st_gid);
    check_path_acl(path);
}

/*
 * Resolve the program path one component at a time, following symlinks by
 * hand, and check every directory, link and file the kernel would walk.
 * On return, out holds the resolved path of a regular executable file.
 */
static void check_program(const char *path, uid_t also, char *out)
{
    char rest[2 * PATH_MAX], cur[PATH_MAX] = "", cand[PATH_MAX], tgt[PATH_MAX];
    char comp[NAME_MAX + 1];
    struct stat st;
    int links = 0, done = 0;

    if (path[0] != '/')
        refuse("program is not an absolute path: %s", path);
    if (strlen(path) >= PATH_MAX)
        refuse("program path too long");
    strcpy(rest, path);
    if (lstat("/", &st) != 0)
        refuse("cannot stat /");
    check_node("/", &st, also);

    for (;;) {
        char *p = rest, *slash;
        size_t len;
        while (*p == '/')
            p++;
        if (*p == '\0')
            break;
        if (done)
            refuse("%s: a file is used as a directory", path);
        slash = strchr(p, '/');
        len = slash ? (size_t)(slash - p) : strlen(p);
        if (len > NAME_MAX)
            refuse("path component too long");
        memcpy(comp, p, len);
        comp[len] = '\0';
        memmove(rest, p + len, strlen(p + len) + 1); /* rest is now "" or "/..." */

        if (strcmp(comp, ".") == 0)
            continue;
        if (strcmp(comp, "..") == 0) { /* cur is already resolved, so this is exact */
            char *s = strrchr(cur, '/');
            if (s)
                *s = '\0';
            continue;
        }
        if ((size_t)snprintf(cand, sizeof cand, "%s/%s", cur, comp) >= sizeof cand)
            refuse("path too long");
        if (lstat(cand, &st) != 0)
            refuse("cannot stat %s: %s", cand, strerror(errno));

        if (S_ISLNK(st.st_mode)) {
            ssize_t n;
            char next[sizeof rest];
            if (++links > MAX_LINKS)
                refuse("too many symlinks in %s", path);
            n = readlink(cand, tgt, sizeof tgt - 1);
            if (n <= 0)
                refuse("readlink %s failed", cand);
            tgt[n] = '\0';
            if ((size_t)snprintf(next, sizeof next, "%s%s", tgt, rest) >= sizeof next)
                refuse("path too long");
            strcpy(rest, next);
            if (tgt[0] == '/')
                cur[0] = '\0';
            continue; /* the link's directory (cur) was already checked */
        }
        check_node(cand, &st, also);
        if (S_ISDIR(st.st_mode)) {
            strcpy(cur, cand);
        } else if (S_ISREG(st.st_mode)) {
            if (!(st.st_mode & S_IXUSR))
                refuse("%s is not executable", cand);
            strcpy(cur, cand);
            done = 1;
        } else {
            refuse("%s is not a file or directory", cand);
        }
    }
    if (!done)
        refuse("%s does not name a regular file", path);
    strcpy(out, cur);
}

static void check_self(void)
{
    char exe[PATH_MAX], real[PATH_MAX];
    uint32_t sz = sizeof exe;
    if (getuid() != geteuid() || getgid() != getegid())
        refuse("must not run setuid/setgid");
    if (_NSGetExecutablePath(exe, &sz) != 0 || !realpath(exe, real))
        refuse("cannot find own path");
    check_root_path(real);
}

static int valid_name(const char *s)
{
    size_t n = 0;
    for (; s[n]; n++)
        if (!((s[n] >= 'a' && s[n] <= 'z') || (s[n] >= '0' && s[n] <= '9') || s[n] == '-'))
            return 0;
    return n >= 1 && n <= 32;
}

static int valid_env(const char *s)
{
    const char *eq = strchr(s, '=');
    const char *p;
    if (!eq || eq == s || (*s >= '0' && *s <= '9'))
        return 0;
    for (p = s; p < eq; p++)
        if (!((*p >= 'A' && *p <= 'Z') || (*p >= 'a' && *p <= 'z') ||
              (*p >= '0' && *p <= '9') || *p == '_'))
            return 0;
    return 1;
}

/* A numeric user id, 1 to INT_MAX. */
static uid_t parse_uid(const char *line, const char *v)
{
    char *end;
    long u;
    if (*v < '0' || *v > '9')
        refuse("bad directive: %s", line);
    errno = 0;
    u = strtol(v, &end, 10);
    if (errno || *end || u <= 0 || u > INT_MAX)
        refuse("bad directive: %s", line);
    return (uid_t)u;
}

static void forward(int sig)
{
    int saved = errno;
    if (child_pid > 0)
        kill(child_pid, sig);
    errno = saved;
}

int main(int argc, char **argv)
{
    static char data[MAX_FILE + 1];
    static const int fwd[] = {SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGUSR1, SIGUSR2};
    char path[PATH_MAX], resolved[PATH_MAX];
    char *args[MAX_ARGS + 1], *envs[MAX_ENV + 1], *line, *save = NULL;
    int nargs = 0, nenv = 0, fd, status, owner_set = 0, caller_set = 0, any_caller = 0;
    uid_t also = 0, caller = 0;
    const char *cwd = NULL;
    siginfo_t info;
    struct stat st;
    ssize_t got;
    size_t total = 0, i;
    sigset_t block, empty, old;
    struct sigaction sa;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_t fa;
    pid_t pid;

    if (argc != 2)
        refuse("usage: " NAME " <entry> (exactly one argument)");
    if (!valid_name(argv[1]))
        refuse("entry name must match [a-z0-9-]{1,32}");
    entry = argv[1];

    check_self();
    check_root_path(ENTRY_DIR);
    snprintf(path, sizeof path, "%s/%s.args", ENTRY_DIR, entry);
    fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0)
        refuse("cannot open %s: %s", path, strerror(errno));
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || !trusted_uid(st.st_uid) ||
        (st.st_mode & (S_IWGRP | S_IWOTH)))
        refuse("%s must be a regular file owned by root, not group/world writable", path);
    errno = 0;
    check_acl(acl_get_fd_np(fd, ACL_TYPE_EXTENDED), path);
    if (st.st_size > MAX_FILE)
        refuse("%s is too large", path);
    while ((got = read(fd, data + total, MAX_FILE - total)) > 0)
        total += (size_t)got;
    if (got < 0)
        refuse("read %s: %s", path, strerror(errno));
    close(fd);
    data[total] = '\0';
    if (strlen(data) != total || strchr(data, '\r'))
        refuse("%s contains a NUL or CR byte", path);

    /* Parse: "!" directives before the program line, then one argument per line. */
    for (line = strtok_r(data, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        if (line[0] == '#')
            continue;
        if (nargs == 0 && line[0] == '!') {
            if (strncmp(line, "!owner ", 7) == 0 && !owner_set) {
                owner_set = 1;
                if (strcmp(line + 7, "root") != 0)
                    also = parse_uid(line, line + 7);
            } else if (strncmp(line, "!caller ", 8) == 0 && !caller_set) {
                caller_set = 1;
                if (strcmp(line + 8, "any") == 0)
                    any_caller = 1;
                else if (strcmp(line + 8, "root") != 0)
                    caller = parse_uid(line, line + 8);
            } else if (strncmp(line, "!cwd /", 6) == 0 && !cwd) {
                cwd = line + 5;
            } else if (strncmp(line, "!env ", 5) == 0 && valid_env(line + 5)) {
                if (nenv >= MAX_ENV)
                    refuse("too many !env lines");
                envs[nenv++] = line + 5;
            } else {
                refuse("bad directive: %s", line);
            }
            continue;
        }
        if (nargs >= MAX_ARGS)
            refuse("too many arguments");
        args[nargs++] = line;
    }
    if (nargs == 0)
        refuse("%s has no program line", path);
    args[nargs] = NULL;
    envs[nenv] = NULL;

    if (!any_caller && getuid() != 0 && getuid() != caller)
        refuse("uid %u may not start this entry (see !caller)", (unsigned)getuid());
    /* Otherwise the program's owner could run code as the user who starts it. */
    if (also != 0 && getuid() != also)
        refuse("uid %u will not run a program that uid %u can change (!owner)",
               (unsigned)getuid(), (unsigned)also);
    check_program(args[0], also, resolved);
    /* The caller must not choose the folder: some programs load code from it. */
    if (chdir(cwd ? cwd : "/") != 0)
        refuse("cannot enter %s: %s", cwd ? cwd : "/", strerror(errno));

    /* Block the forwarded signals until child_pid is set, so none are lost. */
    sigemptyset(&block);
    sigemptyset(&empty);
    for (i = 0; i < sizeof fwd / sizeof fwd[0]; i++)
        sigaddset(&block, fwd[i]);
    sigprocmask(SIG_BLOCK, &block, &old);
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = forward;
    sigemptyset(&sa.sa_mask);
    for (i = 0; i < sizeof fwd / sizeof fwd[0]; i++)
        sigaction(fwd[i], &sa, NULL);

    {
        sigset_t all;
        sigfillset(&all);
        sigdelset(&all, SIGKILL);
        sigdelset(&all, SIGSTOP);
        if (posix_spawnattr_init(&attr) || posix_spawn_file_actions_init(&fa))
            die(EX_OSERR, "spawn setup failed");
        posix_spawnattr_setsigmask(&attr, &empty);
        posix_spawnattr_setsigdefault(&attr, &all);
        posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF |
                                            POSIX_SPAWN_CLOEXEC_DEFAULT);
        /* No input from the caller. A shell or interpreter could take it as code. */
        if (posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0) ||
            posix_spawn_file_actions_addinherit_np(&fa, 1) ||
            posix_spawn_file_actions_addinherit_np(&fa, 2))
            die(EX_OSERR, "spawn setup failed");
    }
    /* Spawn the path as written (not the resolved one): venv Pythons need it. */
    status = posix_spawn(&pid, args[0], &fa, &attr, args, envs);
    if (status != 0)
        die(EX_OSERR, "cannot start %s: %s", args[0], strerror(status));
    child_pid = pid;
    sigprocmask(SIG_SETMASK, &old, NULL);
    sigprocmask(SIG_UNBLOCK, &block, NULL);

    /*
     * Wait without reaping first. While the child is unreaped, its pid cannot
     * be given to another process, so a late signal cannot hit a stranger.
     */
    while (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT) != 0)
        if (errno != EINTR)
            die(EX_OSERR, "waitid: %s", strerror(errno));
    sigprocmask(SIG_BLOCK, &block, NULL);
    child_pid = 0;
    while (waitpid(pid, &status, 0) != pid)
        if (errno != EINTR)
            die(EX_OSERR, "waitpid: %s", strerror(errno));
    if (WIFEXITED(status)) {
        if (WEXITSTATUS(status) != 0)
            fprintf(stderr, NAME ": %s: child exited with status %d\n", entry,
                    WEXITSTATUS(status));
        return WEXITSTATUS(status);
    }
    if (WIFSIGNALED(status)) {
        fprintf(stderr, NAME ": %s: child killed by signal %d\n", entry,
                WTERMSIG(status));
        return 128 + WTERMSIG(status);
    }
    die(EX_OSERR, "unexpected wait status %d", status);
    return EX_OSERR;
}
