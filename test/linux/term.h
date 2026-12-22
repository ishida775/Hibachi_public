/* Terminal: /bin/sh を疑似端末 (pty) で動かし,その出力を文字の画面として描く. */
#include <asm/ioctls.h>
#include <asm/termbits.h>

#define TM_W 64
#define TM_H 18

static char tm_cell[TM_H][TM_W], tm_shown[TM_H][TM_W];
static int tm_cx, tm_cy;                 /* カーソル. tm_shown では,カーソルのマスの bit7 を立てる */
static int tm_nl;                        /* 行を送ってから改行が出たか */
static int tm_fd = -1, tm_pid = -1;
static int tm_esc;                       /* 0:通常 1:ESC 2:CSI 3:OSC */
static char tm_arg[32];
static int tm_argn;
static char tm_play[16];                 /* シェルの play コマンドが指定したゲーム */
static int tm_mirror;                    /* 1 ならシェルの出力をシリアルにも出す */

static void tm_newline(void) {
    if (++tm_cy < TM_H) return;
    tm_cy = TM_H - 1;
    memmove(tm_cell[0], tm_cell[1], (TM_H - 1) * TM_W);
    memset(tm_cell[TM_H - 1], ' ', TM_W);
}
static void tm_csi(char c) {
    int a[2] = {0, 0}, n = 0;
    for (int i = 0; i < tm_argn; i++) {
        if (tm_arg[i] == ';') { if (n < 1) n++; }
        else if (tm_arg[i] >= '0' && tm_arg[i] <= '9' && a[n] < 1000) a[n] = a[n] * 10 + tm_arg[i] - '0';
    }
    int k = a[0] ? a[0] : 1;
    switch (c) {
    case 'H': tm_cy = clampi(k - 1, 0, TM_H - 1); tm_cx = clampi(a[1] - 1, 0, TM_W - 1); break;
    case 'A': tm_cy = clampi(tm_cy - k, 0, TM_H - 1); break;
    case 'B': tm_cy = clampi(tm_cy + k, 0, TM_H - 1); break;
    case 'C': tm_cx = clampi(tm_cx + k, 0, TM_W - 1); break;
    case 'D': tm_cx = clampi(tm_cx - k, 0, TM_W - 1); break;
    case 'J': if (a[0] == 2) memset(tm_cell, ' ', sizeof(tm_cell)); break;
    case 'K': if (tm_cx < TM_W) memset(&tm_cell[tm_cy][tm_cx], ' ', TM_W - tm_cx); break;
    }
}
static void tm_putc(char c) {
    if (tm_esc == 1) {
        tm_esc = c == '[' ? 2 : c == ']' ? 3 : 0;
        tm_argn = 0;
        return;
    }
    if (tm_esc == 2) {
        if (c >= 0x40 && c <= 0x7e) { tm_esc = 0; tm_csi(c); }
        else if (tm_argn < (int)sizeof(tm_arg) - 1) tm_arg[tm_argn++] = c;
        return;
    }
    if (tm_esc == 3) {
        if (c == 7) {
            tm_esc = 0;
            tm_arg[tm_argn] = 0;
            if (!strncmp(tm_arg, "play;", 5)) strlcpy(tm_play, tm_arg + 5, sizeof(tm_play));
        } else if (tm_argn < (int)sizeof(tm_arg) - 1) tm_arg[tm_argn++] = c;
        return;
    }
    switch (c) {
    case 27: tm_esc = 1; return;
    case '\n': tm_nl = 1; tm_newline(); return;
    case '\r': tm_cx = 0; return;
    case '\b': if (tm_cx) tm_cx--; return;
    case '\t': tm_cx = clampi((tm_cx + 8) & ~7, 0, TM_W - 1); return;
    }
    if ((unsigned char)c < 32) return;
    if (c & 0x80) c = '?';
    if (tm_cx >= TM_W) { tm_cx = 0; tm_newline(); }
    tm_cell[tm_cy][tm_cx++] = c;
}
static void tm_puts(const char *s) { while (*s) tm_putc(*s++); }

static void tm_start(void) {
    char name[24] = "/dev/pts/";
    int zero = 0, n = 0;
    struct { unsigned short row, col, x, y; } ws = {TM_H, TM_W, 0, 0};
    memset(tm_cell, ' ', sizeof(tm_cell));
    tm_cx = tm_cy = tm_esc = 0;
    mkdir("/dev/pts", 0755);
    mount("devpts", "/dev/pts", "devpts", 0, "ptmxmode=0666"); /* 2回目からは失敗するがよい */
    tm_fd = open("/dev/ptmx", O_RDWR | O_NONBLOCK | O_CLOEXEC | O_NOCTTY);
    if (tm_fd < 0 || ioctl(tm_fd, TIOCSPTLCK, &zero) < 0 || ioctl(tm_fd, TIOCGPTN, &n) < 0) {
        tm_puts("cannot open a pseudo terminal");
        if (tm_fd >= 0) close(tm_fd);
        tm_fd = -1;
        return;
    }
    ioctl(tm_fd, TIOCSWINSZ, &ws);
    strlcat(name, num(n), sizeof(name));
    tm_pid = fork();
    if (tm_pid == 0) {
        static char *const av[] = {"sh", 0};
        static char *const ev[] = {"HOME=/", "PATH=/bin", "TERM=vt100", 0};
        setsid();
        int s = open(name, O_RDWR);
        if (s < 0) exit(1);
        ioctl(s, TIOCSCTTY, 0);
        for (int i = 0; i < 3; i++) dup2(s, i);
        if (s > 2) close(s);
        execve("/bin/sh", av, ev);
        put_str(1, "cannot run /bin/sh\n");
        exit(127);
    }
}
/* シェルの出力を読む. 何か読めたら 1. 終わっていたら次に開いたときに起動し直す. */
static int tm_read(void) {
    static char b[512];
    long n = read(tm_fd, b, sizeof(b));
    if (n > 0) {
        for (long i = 0; i < n; i++) tm_putc(b[i]);
        if (tm_mirror) write(1, b, n);
        return 1;
    }
    if (n < 0 && errno == EAGAIN) return 0;
    close(tm_fd);
    tm_fd = -1;
    return 1;
}
static void tm_send(const char *s, int n) {
    if (tm_fd < 0) return;
    while (n > 0) {
        long r = write(tm_fd, s, n);
        if (r <= 0) return;
        s += r;
        n -= r;
    }
}

/* プロンプトが出ていて,次の行を待っているか. */
static int tm_ready(void) {
    const char *l = tm_cell[tm_cy];
    return tm_nl && !strncmp(l, "hibachi:", 8) && tm_cx >= 2 && tm_cx <= TM_W && l[tm_cx - 2] == '$' && l[tm_cx - 1] == ' ';
}
