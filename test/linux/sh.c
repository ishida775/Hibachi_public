/* Hibachi Linux の小さなシェル (/bin/sh). libc は使わず,カーネル付属の nolibc だけで作る.
 *   | > >> < ; && || & # '' "" \ $VAR $? $$   sh ファイル / sh -c "..."
 * 組み込みコマンドは help で一覧を出す. 状態を変えないものは子プロセスで動かすので,
 * パイプやリダイレクト, Ctrl+C が外部コマンドと同じように効く. */
#include <asm/termbits.h>
#include <asm/ioctls.h>

#define MAXARG 64
#define LINE_SZ 512

typedef unsigned long ul;

/* nolibc に無いので,使う分 (%s %d %ld) だけ作る. */
static void snprintf(char *o, int sz, const char *f, ...) {
    va_list ap;
    int n = 0;
    va_start(ap, f);
    for (; *f && n < sz - 1; f++) {
        if (*f != '%') { o[n++] = *f; continue; }
        const char *s = *++f == 's' ? va_arg(ap, const char *) : *f == 'd' ? itoa(va_arg(ap, int)) : (f++, itoa(va_arg(ap, long)));
        while (*s && n < sz - 1) o[n++] = *s++;
    }
    o[n] = 0;
    va_end(ap);
}

static int last_status;
static char *const builtin_help[] = {
    "cd pwd exit export unset set   shell state",
    "ls cat cp mv rm mkdir rmdir touch stat   files",
    "head tail wc grep hexdump tee seq   text (stdin or files)",
    "ps kill free uptime uname date dmesg sleep   system",
    "echo printenv true false test clear sh help",
    "play tetris|2048|mines|pinball|race|hockey   games",
    0};

static void out(const char *s) { fputs(s, stdout); }
static void err2(const char *a, const char *b) {
    write(2, a, strlen(a));
    write(2, ": ", 2);
    write(2, b, strlen(b));
    write(2, "\n", 1);
}
static const char *errname(void) {
    switch (errno) {
    case ENOENT: return "No such file or directory";
    case EEXIST: return "File exists";
    case ENOTDIR: return "Not a directory";
    case EISDIR: return "Is a directory";
    case EACCES: return "Permission denied";
    case ENOTEMPTY: return "Directory not empty";
    case ENOEXEC: return "Exec format error";
    case EINVAL: return "Invalid argument";
    case ENOSPC: return "No space left on device";
    case ESRCH: return "No such process";
    }
    return "error";
}
static int fail(const char *what) { err2(what, errname()); return 1; }

/* シグナル: 0 既定 / 1 無視 */
static void sigset_to(int sig, int ignore) {
    struct { ul handler, flags, mask; } sa = {ignore ? 1 : 0, 0, 0};
    my_syscall4(__NR_rt_sigaction, sig, &sa, 0, 8);
}

/* ---------------- 変数 ---------------- */
static char *vars[64];
static int nvars;
static int var_find(const char *name, int n) {
    for (int i = 0; i < nvars; i++)
        if (!strncmp(vars[i], name, n) && vars[i][n] == '=') return i;
    return -1;
}
static void var_set(const char *nv) {
    int n = strchr(nv, '=') - nv, i = var_find(nv, n);
    char *s = strdup(nv);
    if (!s) return;
    if (i >= 0) { free(vars[i]); vars[i] = s; }
    else if (nvars < 63) { vars[nvars++] = s; vars[nvars] = 0; }
}
static const char *var_get(const char *name, int n) {
    int i = var_find(name, n);
    return i < 0 ? "" : vars[i] + n + 1;
}
static int is_name(char c) { return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'); }

/* ---------------- 組み込みコマンド (ファイル) ---------------- */
struct dent { char name[64]; int type; };
static const char *base(const char *p) { const char *s = strrchr(p, '/'); return s && s[1] ? s + 1 : p; }
static int join(char *o, int sz, const char *d, const char *f) {
    int n = strlen(d);
    strlcpy(o, d, sz);
    if (n && d[n - 1] != '/') strlcat(o, "/", sz);
    return strlcat(o, f, sz) >= (size_t)sz;
}
static int sx(const char *p, struct statx *s) { return statx(AT_FDCWD, p, AT_SYMLINK_NOFOLLOW, STATX_BASIC_STATS, s); }
static int is_dir(const char *p) {
    struct statx s;
    return statx(AT_FDCWD, p, 0, STATX_BASIC_STATS, &s) == 0 && S_ISDIR(s.stx_mode);
}
static int ls_one(const char *path, int all, int lng, int title) {
    static struct dent d[256];
    static char buf[4096];
    char full[256];
    int n = 0, fd, r;
    if (is_dir(path)) {
        if ((fd = open(path, O_RDONLY | O_DIRECTORY)) < 0) return fail(path);
        while ((r = getdents64(fd, (void *)buf, sizeof(buf))) > 0)
            for (int o = 0; o < r;) {
                struct linux_dirent64 *e = (void *)(buf + o);
                if ((all || e->d_name[0] != '.') && n < 256) { strlcpy(d[n].name, e->d_name, 64); d[n++].type = e->d_type; }
                o += e->d_reclen;
            }
        close(fd);
        for (int i = 1; i < n; i++) { /* 名前順 */
            struct dent t = d[i];
            int j = i;
            for (; j > 0 && strcmp(d[j - 1].name, t.name) > 0; j--) d[j] = d[j - 1];
            d[j] = t;
        }
        if (title) printf("%s:\n", path);
    } else {
        struct statx s;
        if (sx(path, &s) < 0) return fail(path);
        strlcpy(d[0].name, path, 64);
        d[0].type = 0;
        n = 1;
    }
    unsigned short ws[4] = {0, 0, 0, 0}; /* 行, 桁 */
    int col = 0, wide = ioctl(1, TIOCGWINSZ, ws) == 0 && ws[1] ? ws[1] - 1 : 72;
    for (int i = 0; i < n; i++) {
        if (lng) {
            struct statx s;
            if (is_dir(path)) join(full, sizeof(full), path, d[i].name); else strlcpy(full, path, sizeof(full));
            if (sx(full, &s) < 0) continue;
            char m[] = "?rwxrwxrwx";
            int f = s.stx_mode;
            m[0] = S_ISDIR(f) ? 'd' : S_ISCHR(f) ? 'c' : S_ISLNK(f) ? 'l' : S_ISBLK(f) ? 'b' : S_ISFIFO(f) ? 'p' : '-';
            for (int k = 0; k < 9; k++) if (!(f >> (8 - k) & 1)) m[k + 1] = '-';
            char z[16];
            if (S_ISCHR(f) || S_ISBLK(f)) snprintf(z, sizeof(z), "%d,%d", (int)s.stx_rdev_major, (int)s.stx_rdev_minor);
            else snprintf(z, sizeof(z), "%ld", (long)s.stx_size);
            printf("%s ", m);
            for (int k = strlen(z); k < 9; k++) out(" ");
            printf("%s %s\n", z, d[i].name);
        } else {
            int len = strlen(d[i].name) + (d[i].type == DT_DIR);
            if (col && col + len > wide) { out("\n"); col = 0; }
            printf("%s%s", d[i].name, d[i].type == DT_DIR ? "/" : "");
            int pad = 16 - len % 16;
            col += len + pad;
            if (i < n - 1) while (pad--) out(" ");
        }
    }
    if (!lng && n) out("\n");
    return 0;
}
static int b_ls(int c, char **v) {
    int all = 0, lng = 0, i = 1, r = 0;
    for (; i < c && v[i][0] == '-' && v[i][1]; i++) { if (strchr(v[i], 'a')) all = 1; if (strchr(v[i], 'l')) lng = 1; }
    if (i == c) return ls_one(".", all, lng, 0);
    for (int m = c - i > 1; i < c; i++) r |= ls_one(v[i], all, lng, m);
    return r;
}
static int copy_fd(int in, int o) {
    static char b[4096];
    long n;
    while ((n = read(in, b, sizeof(b))) > 0)
        for (long k = 0; k < n;) {
            long w = write(o, b + k, n - k);
            if (w <= 0) return -1;
            k += w;
        }
    return n < 0 ? -1 : 0;
}
static int b_cat(int c, char **v) {
    int r = 0;
    if (c == 1) return copy_fd(0, 1) < 0;
    for (int i = 1; i < c; i++) {
        int fd = open(v[i], O_RDONLY);
        if (fd < 0 || copy_fd(fd, 1) < 0) r = fail(v[i]);
        if (fd >= 0) close(fd);
    }
    return r;
}
static int dest(char *o, int sz, const char *src, const char *dst) {
    if (!is_dir(dst)) { strlcpy(o, dst, sz); return 0; }
    return join(o, sz, dst, base(src));
}
static int b_cp(int c, char **v) {
    char to[256];
    struct statx a, b;
    if (c != 3) { err2("usage", "cp FILE DEST"); return 2; }
    if (is_dir(v[1])) { errno = EISDIR; return fail(v[1]); }
    if (dest(to, sizeof(to), v[1], v[2])) { err2("cp", "path too long"); return 1; }
    int in = open(v[1], O_RDONLY);
    if (in < 0) return fail(v[1]);
    /* 同じファイルなら,開いた時点で中身が消えてしまうのでやめる. */
    if (!sx(v[1], &a) && !sx(to, &b) && a.stx_ino == b.stx_ino && a.stx_dev_minor == b.stx_dev_minor && a.stx_dev_major == b.stx_dev_major) {
        close(in);
        err2("cp", "source and destination are the same file");
        return 1;
    }
    int o = open(to, O_WRONLY | O_CREAT | O_TRUNC, statx(AT_FDCWD, v[1], 0, STATX_BASIC_STATS, &a) ? 0644 : a.stx_mode & 0777);
    if (o < 0) { close(in); return fail(to); }
    int r = copy_fd(in, o);
    close(in);
    close(o);
    return r < 0 ? fail(to) : 0;
}
static int sysret(long r) { if (r < 0) { errno = -r; return -1; } return 0; }
static int b_mv(int c, char **v) {
    char to[256];
    if (c != 3) { err2("usage", "mv FILE DEST"); return 2; }
    if (dest(to, sizeof(to), v[1], v[2])) { err2("mv", "path too long"); return 1; }
    return sysret(my_syscall5(__NR_renameat2, AT_FDCWD, v[1], AT_FDCWD, to, 0)) ? fail(v[1]) : 0;
}
static int b_each(int c, char **v) { /* rm mkdir rmdir touch */
    int r = 0;
    if (c < 2) { err2(v[0], "missing operand"); return 2; }
    for (int i = 1; i < c; i++) {
        long e;
        if (!strcmp(v[0], "rm")) e = my_syscall3(__NR_unlinkat, AT_FDCWD, v[i], 0);
        else if (!strcmp(v[0], "rmdir")) e = my_syscall3(__NR_unlinkat, AT_FDCWD, v[i], AT_REMOVEDIR);
        else if (!strcmp(v[0], "mkdir")) e = my_syscall3(__NR_mkdirat, AT_FDCWD, v[i], 0755);
        else { e = my_syscall4(__NR_openat, AT_FDCWD, v[i], O_WRONLY | O_CREAT, 0644); if (e >= 0) close(e); }
        if (e < 0) { errno = -e; r = fail(v[i]); }
    }
    return r;
}
static int b_stat(int c, char **v) {
    int r = 0;
    for (int i = 1; i < c; i++) {
        struct statx s;
        if (sx(v[i], &s) < 0) { r = fail(v[i]); continue; }
        printf("%s: size %ld  inode %ld  mode 0%d%d%d  links %d\n", v[i], (long)s.stx_size, (long)s.stx_ino,
               s.stx_mode >> 6 & 7, s.stx_mode >> 3 & 7, s.stx_mode & 7, (int)s.stx_nlink);
    }
    return r;
}

/* ---------------- 組み込みコマンド (文字) ---------------- */
static char *slurp(int fd, long *len) { /* 全部読む (4MiBまで) */
    long cap = 4096, n = 0, r;
    char *b = malloc(cap + 1);
    while (b && (r = read(fd, b + n, cap - n)) > 0) {
        n += r;
        if (n == cap) {
            if (cap >= 4 << 20) break;
            char *nb = realloc(b, cap * 2 + 1);
            if (!nb) break;
            b = nb;
            cap *= 2;
        }
    }
    if (b) b[n] = 0;
    *len = n;
    return b;
}
static int text_one(const char *cmd, const char *name, int fd, long cnt, const char *pat, int inv, int many) {
    long n;
    char *b = slurp(fd, &n);
    int found = 1;
    if (!b) return fail(cmd);
    if (!strcmp(cmd, "wc")) {
        long l = 0, w = 0;
        for (long i = 0, in = 0; i < n; i++) {
            int sp = b[i] == ' ' || b[i] == '\n' || b[i] == '\t';
            l += b[i] == '\n';
            if (!sp && !in) w++;
            in = !sp;
        }
        printf("%ld %ld %ld %s\n", l, w, n, name);
    } else if (!strcmp(cmd, "head")) {
        long i = 0;
        while (i < n && cnt > 0) if (b[i++] == '\n') cnt--;
        write(1, b, i);
    } else if (!strcmp(cmd, "tail")) {
        long i = n;
        if (i && b[i - 1] == '\n') i--;
        while (i > 0) if (b[i - 1] == '\n' && --cnt <= 0) break; else i--;
        if (cnt >= 0) write(1, b + i, n - i);
    } else if (!strcmp(cmd, "hexdump")) {
        for (long i = 0; i < n; i += 16) {
            char l[80], *p = l;
            const char *x = "0123456789abcdef";
            for (int k = 28; k >= 0; k -= 4) *p++ = x[i >> k & 15];
            for (int k = 0; k < 16; k++) {
                *p++ = ' ';
                *p++ = i + k < n ? x[b[i + k] >> 4 & 15] : ' ';
                *p++ = i + k < n ? x[b[i + k] & 15] : ' ';
            }
            *p++ = ' '; *p++ = '|';
            for (int k = 0; k < 16 && i + k < n; k++) *p++ = b[i + k] >= 32 && b[i + k] < 127 ? b[i + k] : '.';
            *p++ = '|'; *p++ = '\n';
            write(1, l, p - l);
        }
    } else { /* grep: 部分文字列 */
        found = 0;
        for (char *p = b; p < b + n;) {
            char *e = p;
            while (e < b + n && *e != '\n') e++;
            char keep = *e;
            *e = 0;
            int hit = 0;
            for (char *q = p; q + strlen(pat) <= e; q++) if (!strncmp(q, pat, strlen(pat))) { hit = 1; break; }
            if (hit != inv) { found = 1; if (many) printf("%s:", name); printf("%s\n", p); }
            *e = keep;
            p = e + 1;
        }
    }
    free(b);
    return !found;
}
static int b_text(int c, char **v) { /* head tail wc grep hexdump */
    long cnt = 10;
    int i = 1, inv = 0, r = 0;
    const char *pat = "";
    int g = !strcmp(v[0], "grep");
    if (g) {
        if (i < c && !strcmp(v[i], "-v")) { inv = 1; i++; }
        if (i >= c) { err2("usage", "grep [-v] TEXT [FILE...]"); return 2; }
        pat = v[i++];
        r = 1;
    } else if (i < c && v[i][0] == '-') {
        if (!strcmp(v[i], "-n") && i + 1 < c) { cnt = atol(v[i + 1]); i += 2; }
        else cnt = atol(v[i++] + 1);
    }
    if (i == c) return text_one(v[0], "", 0, cnt, pat, inv, 0);
    for (int many = c - i > 1; i < c; i++) {
        int fd = open(v[i], O_RDONLY);
        if (fd < 0) { fail(v[i]); r = 2; continue; }
        int x = text_one(v[0], v[i], fd, cnt, pat, inv, many);
        if (!g) r |= x; else if (!x && r == 1) r = 0;
        close(fd);
    }
    return r;
}
static int b_tee(int c, char **v) {
    char b[1024];
    long n;
    int fd = c > 1 ? open(v[1], O_WRONLY | O_CREAT | O_TRUNC, 0644) : -1;
    if (c > 1 && fd < 0) return fail(v[1]);
    while ((n = read(0, b, sizeof(b))) > 0) { write(1, b, n); if (fd >= 0) write(fd, b, n); }
    return 0;
}
static int b_seq(int c, char **v) {
    long a = c > 2 ? atol(v[1]) : 1, b = c > 1 ? atol(v[c > 2 ? 2 : 1]) : 0;
    for (; a <= b; a++) printf("%ld\n", a);
    return 0;
}
static int b_echo(int c, char **v) {
    int i = 1, nl = 1;
    if (c > 1 && !strcmp(v[1], "-n")) { nl = 0; i++; }
    for (; i < c; i++) printf("%s%s", v[i], i < c - 1 ? " " : "");
    if (nl) out("\n");
    return 0;
}

/* ---------------- 組み込みコマンド (システム) ---------------- */
static char *read_file(const char *p) { /* 小さなファイル */
    static char b[4096];
    int fd = open(p, O_RDONLY);
    if (fd < 0) return 0;
    long n = read(fd, b, sizeof(b) - 1);
    close(fd);
    b[n > 0 ? n : 0] = 0;
    return b;
}
static int b_ps(int c, char **v) {
    char buf[1024], p[40];
    int fd = open("/proc", O_RDONLY | O_DIRECTORY), r;
    (void)c; (void)v;
    if (fd < 0) return fail("/proc");
    out("  PID  PPID S COMMAND\n");
    while ((r = getdents64(fd, (void *)buf, sizeof(buf))) > 0)
        for (int o = 0; o < r;) {
            struct linux_dirent64 *e = (void *)(buf + o);
            o += e->d_reclen;
            if (e->d_name[0] < '0' || e->d_name[0] > '9') continue;
            snprintf(p, sizeof(p), "/proc/%s/stat", e->d_name);
            char *s = read_file(p), *n, *q;
            if (!s || !(n = strchr(s, '(')) || !(q = strrchr(s, ')'))) continue;
            *q = 0;
            int pp = atoi(q + 4);
            for (int k = strlen(e->d_name); k < 5; k++) out(" ");
            printf("%s ", e->d_name);
            for (int k = strlen(itoa(pp)); k < 5; k++) out(" ");
            printf("%d %c %s\n", pp, q[2], n + 1);
        }
    close(fd);
    return 0;
}
static int b_kill(int c, char **v) {
    int sig = 15, i = 1, r = 0;
    if (c > 1 && v[1][0] == '-') { sig = atoi(v[1] + 1); i++; }
    if (i == c || sig <= 0) { err2("usage", "kill [-SIGNAL] PID..."); return 2; }
    for (; i < c; i++) {
        int pid = atoi(v[i]);
        if (pid <= 1) { err2(v[i], "invalid pid"); r = 1; } /* 0 と負は自分のグループや全員になる */
        else if (kill(pid, sig) < 0) r = fail(v[i]);
    }
    return r;
}
static int b_free(int c, char **v) {
    char *s = read_file("/proc/meminfo");
    (void)c; (void)v;
    if (!s) return fail("/proc/meminfo");
    for (int i = 0; i < 5 && *s; i++) {
        char *e = strchr(s, '\n');
        if (!e) break;
        write(1, s, e + 1 - s);
        s = e + 1;
    }
    return 0;
}
static int b_uptime(int c, char **v) {
    char *s = read_file("/proc/uptime");
    (void)c; (void)v;
    if (!s) return fail("/proc/uptime");
    long t = atol(s);
    printf("up %ld:%ld%ld:%ld%ld\n", t / 3600, t / 600 % 6, t / 60 % 10, t / 10 % 6, t % 10);
    return 0;
}
static int b_uname(int c, char **v) {
    struct utsname u;
    if (uname(&u) < 0) return fail("uname");
    if (c > 1 && !strcmp(v[1], "-a")) printf("%s %s %s %s %s\n", u.sysname, u.nodename, u.release, u.version, u.machine);
    else printf("%s\n", c > 1 && !strcmp(v[1], "-r") ? u.release : c > 1 && !strcmp(v[1], "-m") ? u.machine : u.sysname);
    return 0;
}
static int b_date(int c, char **v) { /* 時計が無いので起動が 1970-01-01 になる */
    struct timeval tv;
    (void)c; (void)v;
    gettimeofday(&tv, 0);
    long d = tv.tv_sec / 86400 + 719468, s = tv.tv_sec % 86400;
    long era = d / 146097, doe = d % 146097, yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    long doy = doe - (365 * yoe + yoe / 4 - yoe / 100), mp = (5 * doy + 2) / 153;
    long day = doy - (153 * mp + 2) / 5 + 1, mon = mp < 10 ? mp + 3 : mp - 9, y = yoe + era * 400 + (mon <= 2);
    printf("%ld-%ld%ld-%ld%ld %ld%ld:%ld%ld:%ld%ld UTC\n", y, mon / 10, mon % 10, day / 10, day % 10, s / 36000,
           s / 3600 % 10, s / 600 % 6, s / 60 % 10, s / 10 % 6, s % 10);
    return 0;
}
static int b_dmesg(int c, char **v) {
    static char b[65536];
    (void)c; (void)v;
    long n = my_syscall3(__NR_syslog, 3, b, sizeof(b));
    if (n < 0) { errno = -n; return fail("dmesg"); }
    for (long k = 0; k < n;) { long w = write(1, b + k, n - k); if (w <= 0) return 1; k += w; }
    return 0;
}
static int b_test(int c, char **v) { /* test -f/-d/-e/-z/-n X, A = B, A != B, A -eq/-ne/-lt/-gt B */
    if (c == 3) {
        struct statx s;
        if (!strcmp(v[1], "-z")) return v[2][0] != 0;
        if (!strcmp(v[1], "-n")) return v[2][0] == 0;
        if (statx(AT_FDCWD, v[2], 0, STATX_BASIC_STATS, &s) < 0) return 1;
        return !strcmp(v[1], "-e") ? 0 : !strcmp(v[1], "-d") ? !S_ISDIR(s.stx_mode) : !strcmp(v[1], "-f") ? !S_ISREG(s.stx_mode) : 2;
    }
    if (c == 4) {
        long a = atol(v[1]), b = atol(v[3]);
        if (!strcmp(v[2], "=")) return strcmp(v[1], v[3]) != 0;
        if (!strcmp(v[2], "!=")) return strcmp(v[1], v[3]) == 0;
        if (!strcmp(v[2], "-eq")) return a != b;
        if (!strcmp(v[2], "-ne")) return a == b;
        if (!strcmp(v[2], "-lt")) return a >= b;
        if (!strcmp(v[2], "-gt")) return a <= b;
    }
    if (c == 2) return v[1][0] == 0;
    err2("test", "unsupported expression");
    return 2;
}
static int b_misc(int c, char **v) {
    if (!strcmp(v[0], "true")) return 0;
    if (!strcmp(v[0], "false")) return 1;
    if (!strcmp(v[0], "clear")) { out("\033[2J\033[H"); return 0; }
    if (!strcmp(v[0], "help")) { for (int i = 0; builtin_help[i]; i++) printf("  %s\n", builtin_help[i]); return 0; }
    if (!strcmp(v[0], "sleep")) { sleep(c > 1 ? atoi(v[1]) : 1); return 0; }
    if (!strcmp(v[0], "printenv")) { for (int i = 0; i < nvars; i++) printf("%s\n", vars[i]); return 0; }
    /* play: Terminal (gui.c) に,ゲームを開くよう頼む. */
    static const char *const g[] = {"tetris", "2048", "mines", "pinball", "race", "hockey"};
    for (int i = 0; i < 6; i++)
        if (c == 2 && !strcmp(v[1], g[i])) { printf("\033]play;%s\007", g[i]); return 0; }
    err2("usage", "play tetris|2048|mines|pinball|race|hockey");
    return 2;
}
static const struct { const char *name; int (*fn)(int, char **); } tab[] = {
    {"ls", b_ls}, {"cat", b_cat}, {"cp", b_cp}, {"mv", b_mv}, {"rm", b_each}, {"mkdir", b_each}, {"rmdir", b_each},
    {"touch", b_each}, {"stat", b_stat}, {"head", b_text}, {"tail", b_text}, {"wc", b_text}, {"grep", b_text},
    {"hexdump", b_text}, {"tee", b_tee}, {"seq", b_seq}, {"echo", b_echo}, {"ps", b_ps}, {"kill", b_kill}, {"free", b_free},
    {"uptime", b_uptime}, {"uname", b_uname}, {"date", b_date}, {"dmesg", b_dmesg}, {"test", b_test}, {"true", b_misc},
    {"false", b_misc}, {"clear", b_misc}, {"help", b_misc}, {"sleep", b_misc}, {"printenv", b_misc}, {"play", b_misc},
};

/* ---------------- 字句と実行 ---------------- */
/* 語は wbuf に置く. 演算子は op に入れて語とは区別する ("|" と書いた文字列は演算子にならない). */
struct tok { char *s; char op; }; /* op: 0 語, | > <  P:>> */
static char wbuf[4096];
static struct tok tk[256];

static int lex(const char *p) { /* 語の数. 誤りは -1 */
    int n = 0;
    char *w = wbuf, *end = wbuf + sizeof(wbuf) - 1;
#define PUT(c) do { if (w >= end) goto toolong; *w++ = (c); } while (0)
    for (;;) {
        while (*p == ' ' || *p == '\t' || *p == '\r') p++;
        if (!*p || *p == '#') break;
        if (n >= 255) goto toolong;
        if (strchr("|&;<>", *p)) {
            char c = *p++;
            if (c == '>' && *p == '>') { p++; c = 'P'; }
            tk[n].s = 0;
            tk[n++].op = c;
            continue;
        }
        char q = 0, *start = w;
        int quoted = 0;
        for (; *p && (q || !strchr(" \t\r\n|&;<>", *p)); p++) {
            if (q == '\'' && *p != '\'') { PUT(*p); continue; }
            if (*p == '\'' && q != '"') { q = q ? 0 : '\''; quoted = 1; continue; }
            if (*p == '"') { q = q ? 0 : '"'; quoted = 1; continue; }
            if (*p == '\\' && p[1]) { PUT(*++p); continue; }
            if (*p == '$') {
                const char *v = 0;
                if (p[1] == '?') { v = itoa(last_status); p++; }
                else if (p[1] == '$') { v = itoa(getpid()); p++; }
                else if (is_name(p[1])) {
                    int k = 1;
                    while (is_name(p[k + 1])) k++;
                    v = var_get(p + 1, k);
                    p += k;
                }
                if (v) { while (*v) PUT(*v++); continue; }
            }
            PUT(*p);
        }
        if (q) { err2("sh", "unterminated quote"); return -1; }
        if (w == start && !quoted) continue; /* 空の変数だけの語は消す */
        PUT(0);
        tk[n].s = start;
        tk[n++].op = 0;
    }
    return n;
toolong:
    err2("sh", "line too long");
    return -1;
}

static int run_line(const char *s, int depth);

static int run_script(const char *path, int depth) {
    int fd = open(path, O_RDONLY);
    long n;
    if (fd < 0) return fail(path);
    char *b = slurp(fd, &n);
    close(fd);
    if (!b) return fail(path);
    for (char *p = b; *p;) {
        char *e = strchr(p, '\n');
        if (e) *e = 0;
        last_status = run_line(p, depth + 1);
        if (!e) break;
        p = e + 1;
    }
    free(b);
    return last_status;
}

/* 子プロセスの中でコマンドを1つ実行する. 戻らない. */
static void exec_cmd(int c, char **v) {
    char path[256];
    for (unsigned i = 0; i < sizeof(tab) / sizeof(tab[0]); i++)
        if (!strcmp(v[0], tab[i].name)) exit(tab[i].fn(c, v));
    if (strchr(v[0], '/')) strlcpy(path, v[0], sizeof(path));
    else join(path, sizeof(path), "/bin", v[0]);
    execve(path, v, vars);
    if (errno == ENOENT && !strchr(v[0], '/')) err2(v[0], "command not found (try help)");
    else fail(v[0]);
    exit(127);
}

/* スクリプトの引数を $1..$9 に入れる. */
static void set_args(int c, char **v) {
    for (int i = 2; i < c && i < 11; i++) {
        char b[LINE_SZ];
        snprintf(b, sizeof(b), "%d=%s", i - 1, v[i]);
        var_set(b);
    }
}

/* 状態を変える組み込み. パイプやバックグラウンドでなければシェル自身で実行する. */
static int own(int c, char **v, int *r, int depth) {
    if (!strcmp(v[0], "cd")) {
        const char *d = c > 1 ? v[1] : var_get("HOME", 4);
        *r = chdir(*d ? d : "/") < 0 ? fail(d) : 0;
    } else if (!strcmp(v[0], "pwd")) {
        char b[256];
        long n = my_syscall2(__NR_getcwd, b, sizeof(b));
        *r = n < 0;
        if (n > 0) printf("%s\n", b);
    } else if (!strcmp(v[0], "exit")) {
        exit(c > 1 ? atoi(v[1]) : last_status);
    } else if (!strcmp(v[0], "export")) {
        for (int i = 1; i < c; i++) if (strchr(v[i], '=')) var_set(v[i]);
        *r = 0;
    } else if (!strcmp(v[0], "set")) {
        for (int i = 0; i < nvars; i++) printf("%s\n", vars[i]);
        *r = 0;
    } else if (!strcmp(v[0], "unset")) {
        for (int i = 1; i < c; i++) {
            int k = var_find(v[i], strlen(v[i]));
            if (k >= 0) { free(vars[k]); vars[k] = vars[--nvars]; vars[nvars] = 0; }
        }
        *r = 0;
    } else if (!strcmp(v[0], "sh") && c > 1 && depth < 8) {
        /* 子で動かすので,スクリプトの cd や exit は呼び出し元に影響しない. */
        int st = 0, pid;
        fflush(stdout);
        pid = fork();
        if (pid == 0) {
            sigset_to(SIGINT, 0);
            set_args(c, v);
            exit(!strcmp(v[1], "-c") ? (c > 2 ? run_line(v[2], depth + 1) : 2) : run_script(v[1], depth));
        }
        if (pid < 0) { *r = fail("fork"); return 1; }
        waitpid(pid, &st, 0);
        *r = WIFEXITED(st) ? WEXITSTATUS(st) : 128 + (st & 127);
    } else if (c == 1 && strchr(v[0], '=') && is_name(v[0][0]) && v[0][0] > '9') {
        const char *p = v[0];
        while (is_name(*p)) p++;
        if (*p != '=') return 0;
        var_set(v[0]);
        *r = 0;
    } else return 0;
    return 1;
}

/* t[0..n) は | で区切られたコマンドの列 */
static int run_pipe(struct tok *t, int n, int bg, int depth) {
    int prev = -1, pids = 0, last = -1, st = 0, r = 0;
    for (int i = 0; i < n;) {
        char *av[MAXARG + 1], *in = 0, *o = 0;
        int ac = 0, app = 0, p[2] = {-1, -1}, j = i;
        for (; j < n && t[j].op != '|'; j++) {
            if (t[j].op) {
                if (j + 1 >= n || t[j + 1].op) goto syntax;
                if (t[j].op == '<') in = t[j + 1].s;
                else { o = t[j + 1].s; app = t[j].op == 'P'; }
                j++;
            } else if (ac < MAXARG) av[ac++] = t[j].s;
            else { err2("sh", "too many arguments"); r = 2; goto bad; }
        }
        int more = j < n;
        if (!ac || (more && j + 1 >= n)) goto syntax;
        av[ac] = 0;
        if (i == 0 && !more && !bg && !in && !o && own(ac, av, &r, depth)) return r;
        if (more && pipe(p) < 0) { r = fail("pipe"); goto bad; }
        fflush(stdout);
        int pid = fork();
        if (pid < 0) { r = fail("fork"); if (p[0] >= 0) { close(p[0]); close(p[1]); } goto bad; }
        if (pid == 0) {
            int fd;
            sigset_to(SIGINT, bg);
            sigset_to(SIGQUIT, bg);
            if (prev >= 0) { dup2(prev, 0); close(prev); }
            else if (bg && !in) { fd = open("/dev/null", O_RDONLY); if (fd >= 0) { dup2(fd, 0); close(fd); } }
            if (more) { dup2(p[1], 1); close(p[0]); close(p[1]); }
            if (in) { if ((fd = open(in, O_RDONLY)) < 0) exit(fail(in)); dup2(fd, 0); close(fd); }
            if (o) {
                if ((fd = open(o, O_WRONLY | O_CREAT | (app ? O_APPEND : O_TRUNC), 0644)) < 0) exit(fail(o));
                dup2(fd, 1);
                close(fd);
            }
            if (own(ac, av, &r, depth)) exit(r);
            exec_cmd(ac, av);
        }
        pids++;
        last = pid;
        if (prev >= 0) close(prev);
        if (more) close(p[1]);
        prev = p[0];
        i = j + 1;
    }
    if (bg) { printf("[%d]\n", last); return 0; }
    while (pids > 0) {
        int pid = waitpid(-1, &st, 0);
        if (pid < 0) break;
        if (pid == last) r = WIFEXITED(st) ? WEXITSTATUS(st) : 128 + (st & 127);
        pids--;
    }
    if (r == 130) out("\n");
    return r;
syntax:
    err2("sh", "syntax error");
    r = 2;
bad:
    if (prev >= 0) close(prev);
    while (pids-- > 0) waitpid(-1, 0, 0);
    return r;
}

/* 引用符の外の ; & && || か行末までの長さ. 注釈 (#) があれば行末まで. */
static int seg_len(const char *s) {
    char q = 0;
    int i = 0;
    for (; s[i]; i++) {
        if (q) { if (s[i] == q) q = 0; else if (s[i] == '\\' && q == '"' && s[i + 1]) i++; }
        else if (s[i] == '\\' && s[i + 1]) i++;
        else if (s[i] == '\'' || s[i] == '"') q = s[i];
        else if (s[i] == '#' && (i == 0 || strchr(" \t|<>", s[i - 1]))) return i + strlen(s + i);
        else if (strchr(";&\n", s[i]) || (s[i] == '|' && s[i + 1] == '|')) break;
    }
    return i;
}
/* ; & && || で区切って順に実行する. 変数は,それぞれを実行する直前に展開する. */
static int run_line(const char *s, int depth) {
    int r = last_status, skip = 0;
    if (depth > 8) { err2("sh", "nested too deeply"); return 2; }
    while (*s) {
        int k = seg_len(s), n = 0;
        char op = s[k] ? s[k] : ';';
        const char *next = s + k + (s[k] != 0);
        if (op != ';' && op != '\n' && s[k + 1] == op) { op = op == '&' ? 'A' : 'O'; next++; }
        if (!skip) {
            char *seg = malloc(k + 1);
            if (!seg) return fail("sh");
            memcpy(seg, s, k);
            seg[k] = 0;
            n = lex(seg);
            free(seg);
            if (n < 0) return 2;
            if (n == 0 && op != ';' && op != '\n') { err2("sh", "syntax error"); return 2; }
            /* tk と wbuf は,次の lex までそのまま使える (入れ子の実行は子プロセスで行う). */
            if (n) last_status = r = run_pipe(tk, n, op == '&', depth);
        }
        /* a || b && c のように, 飛ばした後も直前の結果で決める. */
        skip = op == 'A' ? r != 0 : op == 'O' ? r == 0 : 0;
        s = next;
    }
    return r;
}

int main(int argc, char **argv, char **envp) {
    char line[LINE_SZ], cwd[128];
    struct termios tio;
    for (int i = 0; envp && envp[i]; i++) if (strchr(envp[i], '=')) var_set(envp[i]);
    if (argc > 2 && !strcmp(argv[1], "-c")) return run_line(argv[2], 0);
    if (argc > 1) { set_args(argc, argv); return run_script(argv[1], 0); }
    int tty = ioctl(0, TCGETS, &tio) == 0;
    if (tty) {
        sigset_to(SIGINT, 1);
        sigset_to(SIGQUIT, 1);
        out("Hibachi shell.  help: commands  /  Ctrl+D: exit\n");
    }
    for (;;) {
        while (waitpid(-1, 0, WNOHANG) > 0) ; /* 終わったバックグラウンドを片付ける */
        if (tty) {
            if (my_syscall2(__NR_getcwd, cwd, sizeof(cwd)) < 0) strcpy(cwd, "?");
            printf("hibachi:%s$ ", cwd);
        }
        fflush(stdout);
        int n = 0, over = 0;
        char c;
        long r;
        while ((r = read(0, &c, 1)) == 1 && c != '\n') { if (n < LINE_SZ - 1) line[n++] = c; else over = 1; }
        if (r <= 0 && !n) break;
        line[n] = 0;
        if (over) { err2("sh", "line too long"); continue; }
        last_status = run_line(line, 0);
    }
    if (tty) out("exit\n");
    return last_status;
}
