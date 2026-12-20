/* Linux fbdev desktop. Commands arrive on the SBI console, one per line.
 * [2026-12-19] キーボード/マウス (/dev/input/event*, ドライバは hibachi-hid.c) でも操作できる. */
#include "font_8x16.h"
#include <linux/input-event-codes.h>

#define W 640
#define H 480
#define KDSETMODE 0x4B3A
#define KD_GRAPHICS 1
#define KDSKBMODE 0x4B45
#define K_OFF 0x04

static unsigned short fb[W * H];

static unsigned short rgb(int r, int g, int b) {
    return (unsigned short)(((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3));
}

static void fill(int x, int y, int w, int h, unsigned short c) {
    for (int j = y; j < y + h; j++) {
        if (j < 0 || j >= H) continue;
        for (int i = x; i < x + w; i++) {
            if (i < 0 || i >= W) continue;
            fb[j * W + i] = c;
        }
    }
}

/* 縦方向のグラデーション */
static void vgrad(int x, int y, int w, int h, int r0, int g0, int b0, int r1, int g1, int b1) {
    for (int j = 0; j < h; j++) {
        unsigned short c = rgb(r0 + (r1 - r0) * j / h, g0 + (g1 - g0) * j / h, b0 + (b1 - b0) * j / h);
        fill(x, y + j, w, 1, c);
    }
}

/* 半分の明るさにする (影) */
static void shade(int x, int y, int w, int h) {
    for (int j = y; j < y + h; j++) {
        if (j < 0 || j >= H) continue;
        for (int i = x; i < x + w; i++) {
            if (i < 0 || i >= W) continue;
            fb[j * W + i] = (fb[j * W + i] >> 1) & 0x7BEF;
        }
    }
}

static void draw_char(int x, int y, unsigned char ch, unsigned short c, int scale) {
    const unsigned char *g = &font_8x16[ch * 16];
    for (int j = 0; j < 16; j++)
        for (int i = 0; i < 8; i++)
            if (g[j] & (0x80 >> i)) fill(x + i * scale, y + j * scale, scale, scale, c);
}

static int draw_text(int x, int y, const char *s, unsigned short c, int scale) {
    for (; *s; s++, x += 8 * scale) draw_char(x, y, (unsigned char)*s, c, scale);
    return x;
}

static void put_str(int fd, const char *s) { write(fd, s, strlen(s)); }

static void put_hex32(char *p, unsigned int v) {
    for (int i = 0; i < 8; i++) p[i] = "0123456789abcdef"[(v >> (28 - 4 * i)) & 15];
}

/* /proc のファイルから, keyで始まる行の ':' の後ろを取り出す */
static int proc_field(const char *path, const char *key, char *out, int outsz) {
    static char buf[4096];
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    int n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) return -1;
    buf[n] = 0;
    int klen = strlen(key);
    for (char *p = buf; *p;) {
        if (strncmp(p, key, klen) == 0) {
            char *q = strchr(p, ':');
            if (!q) return -1;
            q++;
            while (*q == ' ' || *q == '\t') q++;
            int i = 0;
            while (q[i] && q[i] != '\n' && i < outsz - 1) {
                out[i] = q[i];
                i++;
            }
            out[i] = 0;
            return 0;
        }
        char *nl = strchr(p, '\n');
        if (!nl) break;
        p = nl + 1;
    }
    return -1;
}

enum { DESK, MENU, SYSTEM, NOTES };
static int app = SYSTEM;
static char notes[6][40] = {"Welcome to Hibachi!", "Type a line and press Enter."};
static int rows = 2;
static const char *apps[] = {"Desktop", "Apps", "System", "Notes"};
#define INK 0x18e6
#define PAPER 0xffbe
#define MINT 0x76f7

static void panel(int x, int y, int w, int h, unsigned short color) {
    fill(x+4, y, w-8, h, color);
    fill(x+1, y+2, w-2, h-4, color);
    fill(x, y+4, w, h-8, color);
}

// Piecewise linear ridges, with the last point at x=640.
static void ridge(const int *heights, unsigned short color) {
    // Draw each segment in scanline order so stores share cache lines.
    for (int i=0; i<W/64; i++) {
        int left=heights[i], right=heights[i+1];
        int low=left<right ? left : right;
        int high=left>right ? left : right;
        for (int y=low; y<high; y++) {
            for (int dx=0; dx<64; dx++)
                if (left+(right-left)*dx/64<=y)
                    fb[y*W+i*64+dx]=color;
        }
        fill(i*64,high,64,H-high,color);
    }
}

static void wallpaper(void) {
    vgrad(0,0,W,300,63,74,142,255,168,124);
    for (int y=-46; y<=46; y++)
        for (int x=-46; x<=46; x++)
            if (x*x+y*y<=46*46) fb[(164+y)*W+508+x]=rgb(255,229,166);
    ridge((int[]){200,165,227,186,219,251,201,233,192,154,213},rgb(132,91,139));
    ridge((int[]){206,252,204,252,282,249,277,245,263,212,190},rgb(78,67,117));
    ridge((int[]){250,276,306,288,330,313,289,307,276,255,267},rgb(43,52,91));
    ridge((int[]){287,324,342,370,346,332,364,349,318,315,291},rgb(24,35,64));
    for (int i=0; i<36; i++) {
        int x=(i*137)%W, y=38+(i*43)%78;
        fill(x,y,2,2,PAPER);
    }
}

static void field(int y, const char *label, const char *value) {
    draw_text(68,y,label,0x52ed,1);
    draw_text(172,y,value,INK,1);
}

/* 壁紙は描くのに時間がかかる (KV260では1回0.5秒ほど) ので,1回だけ描いて取っておく. 画素は毎回描くのと同じ. */
static unsigned short wall[W * H];
static int wall_ready;

/* キーボードで打っている途中の行 (Notes). キーボードを使ったら表示する. */
static char edit[40];
static int edit_len, kbd_used;

static void render(void) {
    if (!wall_ready) {
        wallpaper();
        memcpy(wall, fb, sizeof(fb));
        wall_ready = 1;
    } else {
        memcpy(fb, wall, sizeof(fb));
    }
    fill(0,0,W,28,INK);
    draw_text(16,6,"HIBACHI",MINT,1);
    draw_text(94,6,apps[app],PAPER,1);
    draw_text(484,6,"RISC-V  /  Linux",PAPER,1);
    if (app != DESK) {
        shade(52,95,340,224);
        panel(46,88,340,224,app==NOTES ? 0xff75 : PAPER);
        panel(46,88,340,36,INK);
        draw_text(64,98,apps[app],PAPER,1);
        draw_text(306,98,"[0] hide",MINT,1);
    }
    if (app==SYSTEM) {
        struct utsname u;
        char value[24];
        draw_text(68,143,"Hibachi Linux",INK,2);
        if (uname(&u)==0) {
            field(192,"Kernel",u.release);
            field(216,"Machine",u.machine);
        }
        if (!proc_field("/proc/meminfo","MemTotal",value,sizeof(value)))
            field(240,"Memory",value);
        field(264,"Display","640 x 480  RGB565");
    } else if (app==MENU) {
        draw_text(68,145,"Applications",INK,2);
        draw_text(68,196,"[2]  System information",INK,1);
        draw_text(68,226,"[3]  Notes",INK,1);
        draw_text(68,256,"[0]  Show wallpaper",INK,1);
    } else if (app==NOTES) {
        for (int i=0; i<rows; i++)
            draw_text(60,138+21*i,notes[i],INK,1);
        draw_text(60,280,"Enter to add  /  :clear to erase",INK,1);
        if (kbd_used) {
            int x=draw_text(60,261,"> ",0x52ed,1);
            x=draw_text(x,261,edit,INK,1);
            if (edit_len<39) draw_char(x,261,'_',0x52ed,1);
        }
    }
    panel(84,404,472,54,INK);
    for (int i=0; i<4; i++) {
        int x=92+114*i;
        panel(x,412,110,38,i==app ? MINT : 0x29aa);
        draw_char(x+10,423,'0'+i,i==app ? INK : MINT,1);
        draw_text(x+28,423,apps[i],i==app ? INK : PAPER,1);
    }
}

static void add_note(const char *s) {
    if (!strcmp(s,":clear")) { rows=0; return; }
    if (rows==6) {
        for (int i=1; i<6; i++) strcpy(notes[i-1],notes[i]);
        rows--;
    }
    strcpy(notes[rows++],s);
}

static void command(char *s) {
    if (!*s) return;
    if (s[0]>='0' && s[0]<='3' && !s[1]) app=s[0]-'0';
    else if (app==NOTES) add_note(s);
}

static int fbfd = -1;
static void draw_cursor(void);

static void present(void) {
    if (fbfd < 0) fbfd = open("/dev/fb0", O_RDWR);
    if (fbfd < 0) {
        put_str(1, "HIBACHI GUI FAILED open\n");
        for (;;) sleep(1000);
    }
    int fd = fbfd;
    lseek(fd, 0, SEEK_SET);
    const char *p = (const char *)fb;
    long left = sizeof(fb);
    while (left > 0) {
        long n = write(fd, p, left > 65536 ? 65536 : left);
        if (n <= 0) {
            put_str(1, "HIBACHI GUI FAILED write\n");
            for (;;) sleep(1000);
        }
        p += n;
        left -= n;
    }

    unsigned int hash = 2166136261u;
    for (int i = 0; i < W * H; i++) {
        hash ^= fb[i];
        hash *= 16777619u;
    }
    char msg[] = "HIBACHI GUI drawn hash=XXXXXXXX\n";
    put_hex32(msg + 23, hash);
    put_str(1, msg);
    /* カーソルは画面 (fb) には含めず,/dev/fb0 にだけ上から描く (ハッシュは fb の内容). */
    draw_cursor();
}

/* ---------------- マウスカーソル ---------------- */
#define CUR_W 11
#define CUR_H 17
static const char *const arrow[CUR_H] = {
    "X",          "XX",         "X.X",        "X..X",       "X...X",      "X....X",
    "X.....X",    "X......X",   "X.......X",  "X........X", "X.....XXXXX","X..X..X",
    "X.X X..X",   "XX  X..X",   "X    X..X",  "     X..X",  "      XX",
};
static int cur_x = W / 2, cur_y = H / 2; /* マウスの位置 */
static int cur_shown, shown_x, shown_y;   /* 画面に描いてあるカーソルの位置 */
static int mouse_used;                     /* マウスのイベントが来るまではカーソルを描かない */

/* (x,y) から CUR_W x CUR_H の範囲を,カーソル付き (with) または無しで /dev/fb0 に書く. */
static void put_cursor_area(int x, int y, int with) {
    unsigned short row[CUR_W];
    for (int j = 0; j < CUR_H && y + j < H; j++) {
        int w = (x + CUR_W <= W) ? CUR_W : W - x;
        if (w <= 0) return;
        for (int i = 0; i < w; i++) {
            unsigned short c = fb[(y + j) * W + x + i];
            if (with && i < (int)strlen(arrow[j])) {
                if (arrow[j][i] == 'X') c = 0x0000;
                else if (arrow[j][i] == '.') c = 0xffff;
            }
            row[i] = c;
        }
        lseek(fbfd, ((long)(y + j) * W + x) * 2, SEEK_SET);
        write(fbfd, row, w * 2);
    }
}

static void draw_cursor(void) {
    if (fbfd < 0 || !mouse_used) return;
    if (cur_shown) put_cursor_area(shown_x, shown_y, 0);
    shown_x = cur_x;
    shown_y = cur_y;
    cur_shown = 1;
    put_cursor_area(shown_x, shown_y, 1);
}

/* ---------------- キーボード / マウス ---------------- */
/* struct input_event (64bit). <linux/input.h> は <sys/time.h> を要るので,同じ形を自前で持つ. */
struct ev {
    long sec, usec;
    unsigned short type, code;
    int value;
};

static int dirty;
static int shift_l, shift_r, ctrl_l, ctrl_r;

/* US配列. KEY_* の番号 (0..57) から文字へ. */
static const char keymap[2][59] = {
    "\0\0" "1234567890-=" "\0\0" "qwertyuiop[]" "\0\0" "asdfghjkl;'`" "\0" "\\zxcvbnm,./" "\0\0\0" " ",
    "\0\0" "!@#$%^&*()_+" "\0\0" "QWERTYUIOP{}" "\0\0" "ASDFGHJKL:\"~" "\0" "|ZXCVBNM<>?" "\0\0\0" " ",
};

static void set_app(int a) {
    if (app != a) { app = a; dirty = 1; }
}

static void on_key(int code, int value) {
    switch (code) {
    case KEY_LEFTSHIFT: shift_l = value != 0; return;
    case KEY_RIGHTSHIFT: shift_r = value != 0; return;
    case KEY_LEFTCTRL: ctrl_l = value != 0; return;
    case KEY_RIGHTCTRL: ctrl_r = value != 0; return;
    }
    if (value == 0) return; /* 離したときは何もしない */
    if (!kbd_used) { kbd_used = 1; if (app == NOTES) dirty = 1; }

    /* Ctrl+0..3 で画面を切り替える (desktop.tcl と同じ). Esc は壁紙. */
    int digit = code == KEY_0 ? 0 : (code >= KEY_1 && code <= KEY_3) ? code - KEY_1 + 1 : -1;
    if ((ctrl_l || ctrl_r) && digit >= 0) { set_app(digit); return; }
    if (code == KEY_ESC) { set_app(DESK); return; }

    if (app != NOTES) {
        /* Notes 以外では 0..3 だけで画面を切り替える. */
        if (digit >= 0) set_app(digit);
        return;
    }
    if (code == KEY_ENTER || code == KEY_KPENTER) {
        if (edit_len) add_note(edit);
        edit_len = 0;
        edit[0] = 0;
        dirty = 1;
    } else if (code == KEY_BACKSPACE) {
        if (edit_len) { edit[--edit_len] = 0; dirty = 1; }
    } else if (code < 58 && !(ctrl_l || ctrl_r)) {
        char c = keymap[(shift_l || shift_r) ? 1 : 0][code];
        if (c && edit_len < 39) { edit[edit_len++] = c; edit[edit_len] = 0; dirty = 1; }
    }
}

/* クリックした場所 (desktop.tcl の click と同じ領域). 画面の番号か -1. */
static int click_target(int x, int y) {
    if (y >= 412 && y < 450 && x >= 92 && x < 548 && (x - 92) % 114 < 110) return (x - 92) / 114;
    if (app == MENU && x >= 68 && x < 305 && y >= 190 && y < 280) return (int[]){2, 3, 0}[(y - 190) / 30];
    if (app != DESK && x >= 306 && x < 380 && y >= 94 && y < 118) return 0;
    return -1;
}

static int moved, btn_left;

static void on_event(const struct ev *e) {
    if (e->type == EV_KEY && e->code == BTN_LEFT) {
        mouse_used = 1;
        moved = 1;
        if (e->value && !btn_left) {
            int t = click_target(cur_x, cur_y);
            if (t >= 0) set_app(t);
        }
        btn_left = e->value != 0;
    } else if (e->type == EV_KEY && e->code < 256) {
        on_key(e->code, e->value);
    } else if (e->type == EV_REL && (e->code == REL_X || e->code == REL_Y)) {
        if (e->code == REL_X) cur_x += e->value; else cur_y += e->value;
        mouse_used = moved = 1;
    } else if (e->type == EV_ABS && (e->code == ABS_X || e->code == ABS_Y)) {
        if (e->code == ABS_X) cur_x = e->value; else cur_y = e->value;
        mouse_used = moved = 1;
    } else if (e->type == EV_SYN && e->code == SYN_REPORT && moved) {
        if (cur_x < 0) cur_x = 0;
        if (cur_x > W - 1) cur_x = W - 1;
        if (cur_y < 0) cur_y = 0;
        if (cur_y > H - 1) cur_y = H - 1;
        moved = 0;
        /* 描き直すなら present() がカーソルも描くので,ここでは描かない. */
        if (!dirty) draw_cursor();
    }
}

int main(void) {
    put_str(1, "HIBACHI Linux userspace reached\n");

    mkdir("/proc", 0755);
    mount("proc", "/proc", "proc", 0, 0);

    int tty = open("/dev/tty0", O_RDWR);
    if (tty >= 0) put_str(tty, "\nHibachi: userspace is running. Starting GUI...\n");
    put_str(1, "HIBACHI GUI start\n");

    /* fbcon の描画を止める */
    if (tty >= 0 && ioctl(tty, KDSETMODE, (void *)KD_GRAPHICS) < 0) put_str(1, "HIBACHI GUI: KDSETMODE failed\n");
    /* キーボードの入力を VT (仮想端末) に渡さない (Alt+Fn での端末切り替えなどを防ぐ). */
    if (tty >= 0) ioctl(tty, KDSKBMODE, (void *)K_OFF);

    /* キーボード (event0) とマウス (event1). 無い環境 (QEMU, ASIC) ではシリアルだけで動く. */
    struct pollfd pf[3] = {{0, POLLIN, 0}, {-1, POLLIN, 0}, {-1, POLLIN, 0}};
    pf[1].fd = open("/dev/input/event0", O_RDONLY | O_NONBLOCK);
    pf[2].fd = open("/dev/input/event1", O_RDONLY | O_NONBLOCK);
    if (pf[1].fd >= 0 || pf[2].fd >= 0) put_str(1, "HIBACHI GUI input devices opened\n");

    char line[40];
    int n = 0;
    dirty = 1;
    for (;;) {
        if (dirty) {
            render();
            present();
            dirty = 0;
        }
        if (poll(pf, 3, -1) < 0) { sleep(1); continue; }
        if (pf[0].revents & POLLIN) {
            char c;
            if (read(0, &c, 1) == 1) {
                if (c == '\n' || c == '\r') {
                    line[n] = 0;
                    command(line);
                    n = 0;
                    dirty = 1;
                } else if (c >= 32 && c <= 126 && n < 39) {
                    line[n++] = c;
                }
            }
        }
        for (int k = 1; k < 3; k++) {
            if (pf[k].fd < 0 || !(pf[k].revents & POLLIN)) continue;
            struct ev e[16];
            long r = read(pf[k].fd, e, sizeof(e));
            for (long i = 0; i + (long)sizeof(struct ev) <= r; i += sizeof(struct ev))
                on_event(&e[i / sizeof(struct ev)]);
        }
    }
}
