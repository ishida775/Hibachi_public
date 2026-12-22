/* Linux fbdev desktop. Commands arrive on the SBI console, one per line.
 * アプリはそれぞれウィンドウで動く: アプリ一覧,システム情報,メモ帳, Terminal (term.h, シェルは sh.c),
 * Games とゲーム (game_*.h), エクスプローラーとファイルの表示 (files.h).
 * [2026-12-19] キーボード/マウス (/dev/input/event*, ドライバは hibachi-hid.c) でも操作できる.
 *
 * 描画の流れ: 各ウィンドウは枠も含めた自分の絵 (win.pix) を持つ. 変わった範囲を damage() で登録すると,
 * compose() が壁紙,ウィンドウ (奥から順),上の帯,タスクバーを fb に重ね, put_area() が /dev/fb0 に書く. */
#include "font_8x16.h"
#include <linux/input-event-codes.h>
#include "canvas.h"
#include "game_tetris.h"
#include "game_2048.h"
#include "game_mines.h"
#include "game_pinball.h"
#include "game_race.h"
#include "game_hockey.h"

#define W 640
#define H 480
#define KDSETMODE 0x4B3A
#define KD_GRAPHICS 1
#define KDSKBMODE 0x4B45
#define K_OFF 0x04

static unsigned short fb[W * H] __attribute__((aligned(8)));   /* 画面 (カーソルは含まない) */
static unsigned short wall[W * H] __attribute__((aligned(8))); /* 壁紙 */

/* 描く先. ウィンドウの絵か fb. */
static unsigned short *tg = fb;
static int tw = W, th = H;

static unsigned short rgb(int r, int g, int b) {
    return (unsigned short)(((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3));
}

static void fill(int x, int y, int w, int h, unsigned short c) {
    if (x < 0) { w += x; x = 0; }
    if (y < 0) { h += y; y = 0; }
    if (x + w > tw) w = tw - x;
    if (y + h > th) h = th - y;
    for (; h > 0; h--, y++)
        for (int i = 0; i < w; i++) tg[y * tw + x + i] = c;
}

/* 縦方向のグラデーション */
static void vgrad(int x, int y, int w, int h, int r0, int g0, int b0, int r1, int g1, int b1) {
    for (int j = 0; j < h; j++) {
        unsigned short c = rgb(r0 + (r1 - r0) * j / h, g0 + (g1 - g0) * j / h, b0 + (b1 - b0) * j / h);
        fill(x, y + j, w, 1, c);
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
#include "term.h"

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

/* アプリの番号 = ウィンドウの番号. 0 は「どのウィンドウも選ばれていない」. G0 からはゲーム. */
enum { DESK, MENU, SYSTEM, NOTES, TERM, GAMES, FILES, VIEW, G0 };
#define NDOCK 7 /* 番号で開けるもの (タスクバーに並ぶ) */
static char notes[6][40] = {"Welcome to Hibachi!", "Type a line and press Enter."};
static int rows = 2;
static const char *apps[] = {"Desktop", "Apps", "System", "Notes", "Terminal", "Games", "Files"};
#define INK 0x18e6
#define PAPER 0xffbe
#define MINT 0x76f7
#define BLUE 0x29aa
#define DIM 0x52ed
#define TERM_BG 0x1083

static const struct game games[] = {
    {"Tetris", "tetris", "Arrows, Space drop, C hold / mouse", t_start, t_tick, t_draw},
    {"2048", "2048", "Arrows / drag with the mouse", g2_start, g2_tick, g2_draw},
    {"Minesweeper", "mines", "Click, right: flag / Arrows Space X", ms_start, ms_tick, ms_draw},
    {"Pinball", "pinball", "Space launch, Left/Right / buttons", pb_start, pb_tick, pb_draw},
    {"Racing", "race", "Arrows / hold the button and steer", rc_start, rc_tick, rc_draw},
    {"Hockey", "hockey", "Move your mallet with the mouse", hk_start, hk_tick, hk_draw},
};
#define NGAMES 6
#define NWIN (G0 + NGAMES)
static int gsel;   /* Games で選んでいる行 */
static int paused; /* 一番手前のゲームを止めている */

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

/* ---------------- ウィンドウ ---------------- */
#define TB 22 /* 題名の帯の高さ */
#define BAR 28
#define TASK 440 /* タスクバーの上端. ウィンドウは BAR..TASK の間に見える */
struct win {
    const char *title;
    short x, y, w, h; /* w は4の倍数 (絵を8byteずつ書くため) */
    unsigned short *pix;
    char open, hidden, stale; /* stale: 絵を描き直す */
};
static struct win win[NWIN] = {
    [MENU] = {"Apps", 40, 60, 252, 214, 0, 0, 0, 0},
    [SYSTEM] = {"System", 46, 88, 340, 190, 0, 1, 0, 1},
    [NOTES] = {"Notes", 250, 130, 348, 212, 0, 0, 0, 0},
    [TERM] = {"Terminal", 60, 62, TM_W * 8 + 8, TB + TM_H * 16 + 6, 0, 0, 0, 0},
    [GAMES] = {"Games", 24, 44, 316, 232, 0, 0, 0, 0},
    [FILES] = {"Files", 120, 70, 400, 308, 0, 0, 0, 0},
    [VIEW] = {"View", 80, 90, 64 * 8 + 32, TB + 18 * 16 + 8, 0, 0, 0, 0},
};
static int zord[NWIN], nz; /* 開いているウィンドウ. 後ろほど手前 */
static int full;           /* 一番手前のゲームを全画面 (縦横2倍) で動かす */

static int visible(int a) { return win[a].open && !win[a].hidden; }
/* 一番手前のウィンドウ. キーボードはここへ届く. */
static int focus(void) {
    for (int i = nz - 1; i >= 0; i--) if (visible(zord[i])) return zord[i];
    return DESK;
}

struct rect { int x, y, w, h; };
static struct rect dmg[12];
static int ndmg;
static void damage(int x, int y, int w, int h) {
    if (x < 0) { w += x; x = 0; }
    if (y < 0) { h += y; y = 0; }
    if (x + w > W) w = W - x;
    if (y + h > H) h = H - y;
    if (w <= 0 || h <= 0) return;
    int k = ndmg;
    for (int i = 0; i < ndmg; i++) { /* 重なるものは1つにまとめる */
        struct rect *r = &dmg[i];
        if (x <= r->x + r->w && r->x <= x + w && y <= r->y + r->h && r->y <= y + h) { k = i; break; }
    }
    if (k == ndmg && ndmg == 12) k = 0;
    if (k == ndmg) { dmg[ndmg++] = (struct rect){x, y, w, h}; return; }
    struct rect *r = &dmg[k];
    int x1 = x + w > r->x + r->w ? x + w : r->x + r->w, y1 = y + h > r->y + r->h ? y + h : r->y + r->h;
    if (x < r->x) r->x = x;
    if (y < r->y) r->y = y;
    r->w = x1 - r->x;
    r->h = y1 - r->y;
}
#define SHADOW 5
static void damage_win(int a) { damage(win[a].x, win[a].y, win[a].w + SHADOW, win[a].h + SHADOW); }
static void damage_bars(void) { damage(0, 0, W, BAR); damage(0, TASK, W, H - TASK); }
static void redraw(int a) { if (win[a].open) { win[a].stale = 1; if (!win[a].hidden) damage_win(a); } }

/* 手前のウィンドウが変わるときに呼ぶ */
static void clear_keys(void) {
    memset(key_down, 0, sizeof(key_down));
    memset(key_hit, 0, sizeof(key_hit));
    mouse_down = mouse_hit = mouse_moved = 0;
    paused = 0;
}
static void raise_win(int a) {
    int old = focus(), n = 0;
    for (int i = 0; i < nz; i++) if (zord[i] != a) zord[n++] = zord[i];
    zord[n++] = a;
    nz = n;
    win[a].hidden = 0;
    if (old != a) {
        clear_keys();
        redraw(old);
        redraw(a);
        damage_bars();
    }
}
static void unfull(void) { if (full) { full = 0; damage(0, 0, W, H); } }
static void hide_win(int a) {
    if (!visible(a)) return;
    unfull();
    damage_win(a);
    win[a].hidden = 1;
    clear_keys();
    redraw(focus());
    damage_bars();
}

static void add_note(const char *s) {
    if (!strcmp(s,":clear")) { rows=0; return; }
    if (rows==6) {
        for (int i=1; i<6; i++) strcpy(notes[i-1],notes[i]);
        rows--;
    }
    strcpy(notes[rows++],s);
}

static void open_win(int a);
static long now_us(void);
static int live;
#include "files.h"

/* キーボードで打っている途中の行 (Notes) */
static char edit[40];
static int edit_len;

static void field(int y, const char *label, const char *value) {
    draw_text(20,y,label,DIM,1);
    draw_text(124,y,value,INK,1);
}
/* Terminal のマス. bit7 はカーソル. */
static void term_cell(int r, int c, unsigned char v) {
    const unsigned char *g = &font_8x16[(v & 0x7f) * 16];
    unsigned short *p = &win[TERM].pix[(TB + 2 + 16 * r) * win[TERM].w + 4 + 8 * c], fg = PAPER, bg = TERM_BG;
    if (v & 0x80) { fg = TERM_BG; bg = MINT; }
    for (int j = 0; j < 16; j++, p += win[TERM].w)
        for (int i = 0; i < 8; i++) p[i] = g[j] & (0x80 >> i) ? fg : bg;
}
static unsigned char term_want(int r, int c) {
    int cx = tm_cx < TM_W ? tm_cx : TM_W - 1;
    return (unsigned char)tm_cell[r][c] | (r == tm_cy && c == cx ? 0x80 : 0);
}

/* 題名の帯の右端のボタン: 右から [x] 閉じる, [_] しまう (ゲームでは [□] 全画面) */
#define BTN_W 20
static void draw_win(int a) {
    struct win *v = &win[a];
    int on = a == focus();
    unsigned short bar = on ? INK : 0x5b2f, ink = on ? MINT : PAPER;
    tg = v->pix;
    tw = v->w;
    th = v->h;
    fill(0,0,tw,TB,bar);
    draw_text(8,3,v->title,ink,1);
    for (int i=1; i<=2; i++) {
        int x=tw-BTN_W*i;
        fill(x,3,BTN_W-4,16,i==1 ? (on ? 0xd124 : 0xa28a) : on ? BLUE : 0x73f2);
        if (i==1) for (int k=0; k<8; k++) { fill(x+3+k,7+k,2,1,0xffff); fill(x+11-k,7+k,2,1,0xffff); }
        else if (a<G0) fill(x+4,14,8,2,PAPER);
        else { fill(x+3,6,10,10,PAPER); fill(x+4,8,8,7,BLUE); }
    }
    if (a>=G0) { /* 絵は play_blit() が置く */
        fill(0,TB,4,th-TB,bar); fill(tw-4,TB,4,th-TB,bar); fill(0,th-4,tw,4,bar);
    } else {
        fill(0,TB,tw,th-TB,a==TERM ? TERM_BG : a==NOTES ? 0xff75 : PAPER);
    }
    if (a==SYSTEM) {
        struct utsname u;
        char value[24];
        draw_text(20,34,"Hibachi Linux",INK,2);
        if (uname(&u)==0) {
            field(82,"Kernel",u.release);
            field(106,"Machine",u.machine);
        }
        if (!proc_field("/proc/meminfo","MemTotal",value,sizeof(value)))
            field(130,"Memory",value);
        field(154,"Display","640 x 480  RGB565");
    } else if (a==MENU) {
        for (int i=0; i<NDOCK-2; i++) {
            fill(12,TB+10+36*i,tw-24,30,BLUE);
            draw_char(24,TB+17+36*i,'2'+i,MINT,1);
            draw_text(48,TB+17+36*i,i ? apps[2+i] : "System information",PAPER,1);
        }
    } else if (a==NOTES) {
        for (int i=0; i<rows; i++)
            draw_text(14,TB+8+21*i,notes[i],INK,1);
        fill(10,TB+136,tw-20,20,PAPER);
        int x=draw_text(14,TB+138,"> ",DIM,1);
        x=draw_text(x,TB+138,edit,INK,1);
        if (edit_len<39) draw_char(x<tw-18 ? x : tw-18,TB+138,'_',DIM,1);
        fill(10,TB+164,56,20,BLUE);
        draw_text(18,TB+166,"Clear",PAPER,1);
        draw_text(82,TB+166,"Enter to add a line",DIM,1);
    } else if (a==TERM) {
        for (int r=0; r<TM_H; r++)
            for (int c=0; c<TM_W; c++) term_cell(r,c,tm_shown[r][c]=term_want(r,c));
    } else if (a==GAMES) {
        for (int i=0; i<NGAMES; i++) {
            if (i==gsel) fill(8,TB+8+24*i,tw-16,22,MINT);
            draw_text(16,TB+11+24*i,games[i].name,INK,1);
        }
        draw_text(12,TB+162,games[gsel].help,DIM,1);
        draw_text(12,TB+184,"P pause  R retry  F full  Esc quit",INK,1);
    }
    if (a==FILES) fl_draw();
    if (a==VIEW) vw_draw();
    v->stale=0;
    tg=fb; tw=W; th=H;
}

static void draw_bars(void) {
    int f=focus();
    fill(0,0,W,BAR,INK);
    draw_text(16,6,"HIBACHI",MINT,1);
    draw_text(94,6,f ? win[f].title : apps[0],PAPER,1);
    draw_text(484,6,"RISC-V  /  Linux",PAPER,1);
    fill(0,TASK,W,H-TASK,INK);
    for (int i=0; i<NDOCK; i++) {
        int x=4+91*i, on=i==f || (i==GAMES && f>=G0) || (i==FILES && f==VIEW);
        fill(x,TASK+5,87,30,on ? MINT : BLUE);
        if (i && win[i].open) fill(x+4,TASK+32,79,2,on ? INK : MINT); /* 開いている印 */
        draw_char(x+4,TASK+11,'0'+i,on ? INK : MINT,1);
        draw_text(x+18,TASK+11,apps[i],on ? INK : PAPER,1);
    }
}

/* ---------------- /dev/fb0 ---------------- */
static int fbfd = -1;
static unsigned short *fbmap; /* mmap した /dev/fb0. できなければ 0 で, write() を使う */
static char drawn_msg[] = "HIBACHI GUI drawn hash=XXXXXXXX\n";

#define CUR_W 11
#define CUR_H 17
static const char *const arrow[CUR_H] = {
    "X",          "XX",         "X.X",        "X..X",       "X...X",      "X....X",
    "X.....X",    "X......X",   "X.......X",  "X........X", "X.....XXXXX","X..X..X",
    "X.X X..X",   "XX  X..X",   "X    X..X",  "     X..X",  "      XX",
};
static int cur_x = W / 2, cur_y = H / 2; /* マウスの位置 */
static int cur_on; /* マウスのイベントが来るまではカーソルを描かない */
static int shown_x, shown_y; /* 画面に出ているカーソルの位置 */

/* fb の一部を,カーソルを重ねながら /dev/fb0 に書く. (カーソルを後から描くとちらつくため) */
static void put_area(int x, int y, int w, int h) {
    static unsigned short row[W] __attribute__((aligned(8)));
    if (x < 0) { w += x; x = 0; }
    if (y < 0) { h += y; y = 0; }
    if (x + w > W) w = W - x;
    if (y + h > H) h = H - y;
    if (w <= 0) return;
    /* RGB565 の4画素を1回の64bitストアで送る。端の画素も fb から復元し、
     * カーソルを合成する。W は4の倍数なので右端を越えない。 */
    if (fbmap) {
        int right = (x + w + 3) & ~3;
        x &= ~3;
        w = right - x;
    }
    for (; h > 0; h--, y++) {
        unsigned short *p = fb + y * W + x;
        int j = y - cur_y;
        if (cur_on && !full && j >= 0 && j < CUR_H && x < cur_x + CUR_W && cur_x < x + w) {
            if (fbmap) {
                for (int i = 0; i < w; i += 4) *(u64a *)(row + i) = *(const u64a *)(p + i);
            } else memcpy(row, p, w * 2);
            p = row;
            for (int i = 0; arrow[j][i]; i++) {
                int k = cur_x + i - x;
                if (k >= 0 && k < w && arrow[j][i] != ' ') row[k] = arrow[j][i] == 'X' ? 0 : 0xffff;
            }
        }
        if (fbmap) {
            u64a *dst = (u64a *)(fbmap + y * W + x);
            for (int i = 0; i < w / 4; i++) dst[i] = ((const u64a *)p)[i];
            continue;
        }
        lseek(fbfd, ((long)y * W + x) * 2, SEEK_SET);
        write(fbfd, p, w * 2);
    }
}
static void move_cursor(void) {
    if (!cur_on || full || (shown_x == cur_x && shown_y == cur_y)) return;
    put_area(shown_x, shown_y, CUR_W, CUR_H);
    put_area(cur_x, cur_y, CUR_W, CUR_H);
    shown_x = cur_x;
    shown_y = cur_y;
}

/* 全画面のゲーム. 画面 cv を縦横2倍にする. to_fb なら fb に全部, そうでなければ /dev/fb0 に変わった所だけ書く. */
static void cv_flush(int to_fb) {
    static unsigned long row[W / 4];
    for (int y = 0; y < CH; y++) {
        const u64a *a = (const u64a *)&cv[y * CW];
        u64a *b = (u64a *)&cv_old[y * CW];
        unsigned short *out = to_fb ? fb : fbmap;
        u64a *o = out ? (u64a *)(out + 2 * y * W) : row;
        int changed = 0;
        for (int i = 0; i < CW / 4; i++) {
            unsigned long v = a[i];
            if (out && !to_fb && !cv_all && v == b[i]) continue;
            if (v != b[i]) changed = 1;
            b[i] = v;
            unsigned long l = ((v & 0xffff) | (v & 0xffff0000) << 16) * 0x10001;
            unsigned long h = ((v >> 32 & 0xffff) | (v >> 48) << 32) * 0x10001;
            o[2 * i] = l;
            o[2 * i + 1] = h;
            if (out) { o[2 * i + W / 4] = l; o[2 * i + 1 + W / 4] = h; }
        }
        if (!out && (changed || cv_all)) {
            lseek(fbfd, (long)y * 4 * W, SEEK_SET);
            write(fbfd, row, sizeof(row));
            write(fbfd, row, sizeof(row));
        }
    }
    cv_all = to_fb;
}

static void open_fb(void) {
    fbfd = open("/dev/fb0", O_RDWR);
    if (fbfd < 0) {
        put_str(1, "HIBACHI GUI FAILED open\n");
        for (;;) sleep(1000);
    }
    void *m = mmap(0, sizeof(fb), PROT_READ | PROT_WRITE, MAP_SHARED, fbfd, 0);
    if (m != MAP_FAILED) fbmap = m;
}

/* 半分の明るさにする (影) */
static void shade(int x, int y, int w, int h) {
    for (; h > 0; h--, y++)
        for (int i = x; i < x + w; i++) fb[y * W + i] = (fb[y * W + i] >> 1) & 0x7BEF;
}
/* r と (x,y,w,h) の重なり. 無ければ w<=0. */
static struct rect clip(const struct rect *r, int x, int y, int w, int h) {
    int x1 = x + w < r->x + r->w ? x + w : r->x + r->w, y1 = y + h < r->y + r->h ? y + h : r->y + r->h;
    if (x < r->x) x = r->x;
    if (y < r->y) y = r->y;
    return (struct rect){x, y, y1 > y ? x1 - x : 0, y1 - y};
}
static void compose(const struct rect *r) {
    int from = 0, bare = 1;
    /* r を全部隠すウィンドウがあれば,その奥は描かない. */
    for (int i = nz - 1; i >= 0 && bare; i--) {
        struct win *v = &win[zord[i]];
        if (!v->hidden && v->x <= r->x && v->y <= r->y && v->x + v->w >= r->x + r->w && v->y + v->h >= r->y + r->h) { from = i; bare = 0; }
    }
    if (bare)
        for (int y = r->y; y < r->y + r->h; y++) memcpy(fb + y * W + r->x, wall + y * W + r->x, r->w * 2);
    for (int i = from; i < nz; i++) {
        struct win *v = &win[zord[i]];
        if (v->hidden) continue;
        struct rect c = clip(r, v->x + v->w, v->y + SHADOW, SHADOW, v->h);
        if (c.w > 0) shade(c.x, c.y, c.w, c.h);
        c = clip(r, v->x + SHADOW, v->y + v->h, v->w - SHADOW, SHADOW);
        if (c.w > 0) shade(c.x, c.y, c.w, c.h);
        c = clip(r, v->x, v->y, v->w, v->h);
        for (int y = c.y; c.w > 0 && y < c.y + c.h; y++)
            memcpy(fb + y * W + c.x, v->pix + (y - v->y) * v->w + c.x - v->x, c.w * 2);
    }
    if (r->y < BAR || r->y + r->h > TASK) draw_bars();
}

/* 手前のゲームの絵を自分のウィンドウに置く. now なら画面にもすぐ書く (手前なので上の帯とタスクバー以外は隠れない). */
static void play_blit(int a, int now) {
    struct win *v = &win[a];
    for (int y = 0; y < CH; y++) {
        const u64a *s = (const u64a *)&cv[y * CW];
        unsigned short *line = &v->pix[(TB + y) * v->w + 4];
        u64a *d = (u64a *)line;
        int lo = 0, hi = CW / 4 - 1;
        while (lo <= hi && s[lo] == d[lo]) lo++;
        if (lo > hi) continue;
        while (s[hi] == d[hi]) hi--;
        for (int i = lo; i <= hi; i++) d[i] = s[i];
        if (!now) continue;
        int sy = v->y + TB + y, x0 = v->x + 4 + 4 * lo, x1 = v->x + 8 + 4 * hi;
        if (x0 < 0) x0 = 0;
        if (x1 > W) x1 = W;
        if (sy < BAR || sy >= TASK || x0 >= x1) continue;
        memcpy(fb + sy * W + x0, line + (x0 - v->x - 4), (x1 - x0) * 2);
        put_area(x0, sy, x1 - x0, 1);
    }
}

/* fb の内容のハッシュを出す. ビューア (desktop_qemu.py, sim_main.cpp) が画面と照合する. */
static void print_hash(void) {
    unsigned int hash = 2166136261u;
    for (int i = 0; i < W * H; i++) {
        hash ^= fb[i];
        hash *= 16777619u;
    }
    put_hex32(drawn_msg + 23, hash);
    put_str(1, drawn_msg);
}

/* ---------------- キーボード / マウス ---------------- */
/* struct input_event (64bit). <linux/input.h> は <sys/time.h> を要るので,同じ形を自前で持つ. */
struct ev {
    long sec, usec;
    unsigned short type, code;
    int value;
};

static int shift_l, shift_r, ctrl_l, ctrl_r;

/* US配列. KEY_* の番号 (0..57) から文字へ. */
static const char keymap[2][59] = {
    "\0\0" "1234567890-=" "\0\0" "qwertyuiop[]" "\0\0" "asdfghjkl;'`" "\0" "\\zxcvbnm,./" "\0\0\0" " ",
    "\0\0" "!@#$%^&*()_+" "\0\0" "QWERTYUIOP{}" "\0\0" "ASDFGHJKL:\"~" "\0" "|ZXCVBNM<>?" "\0\0\0" " ",
};

/* live: キーボードかマウスが使われた. ゲームは時計で進み,変わった所だけを描く. ハッシュは出さない.
 * それまで (シリアルの行コマンドだけのとき) は1行につき1回だけ描いてハッシュを出し,次の行まで画面を変えない
 * (desktop_qemu.py と sim_main.cpp は,ハッシュの後の画面を照合するため). */
#define TICK_US (1000000 / TICK_HZ)
static long next_tick;

static long now_us(void) {
    struct timeval tv;
    gettimeofday(&tv, 0);
    return tv.tv_sec * 1000000L + tv.tv_usec;
}

static void play_draw(void) {
    games[focus() - G0].draw();
    if (paused) c_banner(104, "PAUSE", C_YEL);
}
/* アプリのウィンドウを開いて手前に出す. */
static void open_win(int a) {
    static unsigned short pool[1350000] __attribute__((aligned(8)));
    static long used;
    struct win *v = &win[a];
    if (a == DESK) return;
    unfull();
    if (a >= G0 && !v->w) {
        v->title = games[a - G0].name;
        v->w = CW + 8;
        v->h = TB + CH + 4;
        v->x = 60 + 44 * (a - G0);
        v->y = 40 + 22 * (a - G0);
    }
    if (!v->pix) {
        if (used + (long)v->w * v->h > (long)(sizeof(pool) / 2)) return;
        v->pix = pool + used;
        used += (long)v->w * v->h;
    }
    int fresh = !v->open;
    v->open = 1;
    raise_win(a);
    redraw(a);
    damage_bars();
    if (a == TERM && tm_fd < 0) { tm_nl = 0; tm_start(); }
    if (a == FILES) fl_reload();
    if (a == VIEW) v->title = vw_name;
    if (a >= G0) {
        if (fresh) {
            rng ^= (unsigned)now_us() | 1;
            if (!rng) rng = 1;
            games[a - G0].start();
        }
        play_draw();
        play_blit(a, 0);
        next_tick = now_us();
    }
}
static void close_win(int a) {
    if (!win[a].open) return;
    hide_win(a);
    win[a].open = 0;
    int n = 0;
    for (int i = 0; i < nz; i++) if (zord[i] != a) zord[n++] = zord[i];
    nz = n;
    damage_bars();
    if (a == TERM && tm_fd >= 0) { close(tm_fd); tm_fd = -1; } /* シェルには SIGHUP が届く */
}
/* 番号で選んだとき. 0 は全部しまう. */
static void set_app(int a) {
    if (a) { open_win(a); return; }
    for (int i = nz - 1; i >= 0; i--) hide_win(zord[i]);
}
static void toggle_full(void) {
    if (full) { unfull(); redraw(focus()); play_blit(focus(), 0); }
    else if (focus() >= G0) { full = 1; cv_all = 1; }
    mouse_down = 0;
}
static int find_game(const char *s) {
    for (int i = 0; i < NGAMES; i++) if (!strcmp(s, games[i].cmd)) return i;
    return -1;
}

static void play_tick(void) {
    if (HIT(KEY_P)) paused ^= 1;
    if (HIT(KEY_R)) paused = 0;
    if (!paused) games[focus() - G0].tick();
    memset(key_hit, 0, sizeof(key_hit));
    mouse_hit = mouse_moved = 0;
}
/* 進めた後の絵を出す */
static void play_show(void) {
    if (focus() < G0) return;
    play_draw();
    if (!live) { play_blit(focus(), 0); damage_win(focus()); }
    else if (full) cv_flush(0);
    else play_blit(focus(), 1);
}

/* シリアルからの1行でゲームを進める. 1文字ごとにそのキーを 4 tick (約0.13秒) 押す.
 * 大文字は 30 tick (1秒) 押す. '.' は何も押さない. '_' は Space を1秒. */
static void play_line(const char *s) {
    for (; *s; s++) {
        int code = 0, n = 4;
        for (int i = 2; i < 58; i++) {
            if (*s == keymap[0][i]) code = i;
            if (*s == keymap[1][i]) { code = i; n = 30; }
        }
        if (*s == '_') code = KEY_SPACE;
        if (*s == ' ') n = 4;
        if (*s == '.') code = 0;
        key_down[code] = key_hit[code] = code != 0;
        while (n--) play_tick();
        key_down[code] = 0;
    }
}

/* ---------------- Terminal ---------------- */
static char tm_hist[8][120], tm_line[120];
static int tm_ln, tm_nh, tm_hi;

/* シェルの出力を読む. 何か読めたら 1. */
static int term_input(void) {
    int r = tm_read();
    if (tm_play[0]) {
        int g = find_game(tm_play);
        tm_play[0] = 0;
        if (g >= 0) open_win(G0 + g);
    }
    if (tm_fd < 0) { tm_ln = 0; close_win(TERM); } /* exit した */
    return r;
}
/* 変わったマスだけ描く */
static void term_update(void) {
    struct win *v = &win[TERM];
    if (!v->open || v->stale) return;
    for (int r = 0; r < TM_H; r++) {
        int lo = -1, hi = 0;
        for (int c = 0; c < TM_W; c++) {
            unsigned char k = term_want(r, c);
            if (k == (unsigned char)tm_shown[r][c]) continue;
            term_cell(r, c, tm_shown[r][c] = k);
            if (lo < 0) lo = c;
            hi = c;
        }
        if (lo >= 0 && !v->hidden) damage(v->x + 4 + 8 * lo, v->y + TB + 2 + 16 * r, 8 * (hi - lo + 1), 16);
    }
}
/* 行コマンドだけのとき: 次のプロンプトが出るまで (最長5秒) 待つ. */
static void term_settle(void) {
    long end = now_us() + 5000000;
    while (focus() == TERM && tm_fd >= 0 && !tm_ready()) {
        struct pollfd p = {tm_fd, POLLIN, 0};
        long left = end - now_us();
        if (left <= 0 || poll(&p, 1, left / 1000 + 1) <= 0) break;
        term_input();
    }
    term_update();
}
static void term_key(int code, int ctrl, int shift) {
    char c = code < 58 ? keymap[shift][code] : 0;
    tm_mirror = 0;
    if (code == KEY_ENTER || code == KEY_KPENTER) {
        tm_send("\n", 1);
        tm_line[tm_ln] = 0;
        if (tm_ln) strcpy(tm_hist[tm_nh++ & 7], tm_line);
        tm_hi = tm_nh;
        tm_ln = 0;
    } else if (code == KEY_BACKSPACE) {
        tm_send("\x7f", 1);
        if (tm_ln) tm_ln--;
    } else if (ctrl) {
        if (code == KEY_C) { tm_send("\x03", 1); tm_ln = 0; }
        else if (code == KEY_U) { tm_send("\x15", 1); tm_ln = 0; }
        else if (code == KEY_D && !tm_ln) tm_send("\x04", 1);
    } else if (code == KEY_UP || code == KEY_DOWN) { /* 前に打った行 */
        int k = tm_hi + (code == KEY_UP ? -1 : 1);
        if (k < 0 || k < tm_nh - 8 || k > tm_nh) return;
        tm_hi = k;
        strcpy(tm_line, k < tm_nh ? tm_hist[k & 7] : "");
        tm_ln = strlen(tm_line);
        tm_send("\x15", 1);
        tm_send(tm_line, tm_ln);
    } else if (c && tm_ln < (int)sizeof(tm_line) - 1) {
        tm_line[tm_ln++] = c;
        tm_send(&c, 1);
    }
}

static void on_key(int code, int value) {
    int f = focus();
    if (f >= G0) {
        key_down[code] = value != 0;
        if (value == 1) key_hit[code] = 1;
    }
    switch (code) {
    case KEY_LEFTSHIFT: shift_l = value != 0; return;
    case KEY_RIGHTSHIFT: shift_r = value != 0; return;
    case KEY_LEFTCTRL: ctrl_l = value != 0; return;
    case KEY_RIGHTCTRL: ctrl_r = value != 0; return;
    }
    if (value == 0) return; /* 離したときは何もしない */

    /* Ctrl+0..6 でアプリを開く (desktop.tcl と同じ). Esc は手前のウィンドウをしまう (ゲームは閉じる). */
    int ctrl = ctrl_l || ctrl_r, shift = shift_l || shift_r;
    int digit = code == KEY_0 ? 0 : (code >= KEY_1 && code < KEY_1 + NDOCK - 1) ? code - KEY_1 + 1 : -1;
    if (ctrl && digit >= 0) { set_app(digit); return; }
    if (code == KEY_ESC) {
        if (value != 1) return;
        if (f == FILES && fl_mode) { fl_mode = fl_msg[0] = 0; redraw(FILES); return; }
        if (full) toggle_full();
        else if (f >= G0) close_win(f);
        else hide_win(f);
        return;
    }
    if (f >= G0) { if (code == KEY_F && value == 1) toggle_full(); return; }
    if (f == TERM) { term_key(code, ctrl, shift); return; }
    if (f == VIEW && digit < 0) { vw_key(code); return; }
    if (f == FILES && (digit < 0 || fl_mode == 'n' || fl_mode == 'r')) { fl_key(code, code < 58 && !ctrl ? keymap[shift][code] : 0); return; }

    if (f != NOTES) {
        /* Notes 以外では 0..6 だけで開く. */
        if (digit >= 0) set_app(digit);
        else if (f == GAMES) {
            if (code == KEY_UP) gsel = (gsel + NGAMES - 1) % NGAMES;
            else if (code == KEY_DOWN) gsel = (gsel + 1) % NGAMES;
            else if (code == KEY_ENTER || code == KEY_KPENTER || code == KEY_SPACE) { open_win(G0 + gsel); return; }
            redraw(GAMES);
        }
        return;
    }
    if (code == KEY_ENTER || code == KEY_KPENTER) {
        if (edit_len) add_note(edit);
        edit_len = 0;
        edit[0] = 0;
    } else if (code == KEY_BACKSPACE) {
        if (edit_len) edit[--edit_len] = 0;
    } else if (code < 58 && !ctrl) {
        char c = keymap[shift][code];
        if (c && edit_len < 39) { edit[edit_len++] = c; edit[edit_len] = 0; }
    }
    redraw(NOTES);
}

/* ---------------- マウス ---------------- */
static int drag, drag_x, drag_y; /* 動かしているウィンドウと,その中のつかんだ位置 */

/* ゲームの画面の中の位置にする */
static void game_mouse(void) {
    struct win *v = &win[focus()];
    int x = full ? cur_x / 2 : cur_x - v->x - 4, y = full ? cur_y / 2 : cur_y - v->y - TB;
    x = clampi(x, 0, CW - 1);
    y = clampi(y, 0, CH - 1);
    if (x == mouse_x && y == mouse_y) return;
    mouse_x = x;
    mouse_y = y;
    mouse_moved = 1;
}
static void press(int b) { /* b: 1 左, 2 右 */
    int x = cur_x, y = cur_y;
    if (!full) {
        if (y >= TASK) {
            int i = (x - 4) / 91;
            if (b != 1 || x < 4 || (x - 4) % 91 >= 87 || i >= NDOCK) return;
            if (i && i == focus()) hide_win(i); /* 手前にあるものをもう一度押すとしまう */
            else set_app(i);
            return;
        }
        int a = DESK;
        for (int i = nz - 1; i >= 0 && !a; i--) {
            struct win *v = &win[zord[i]];
            if (!v->hidden && x >= v->x && x < v->x + v->w && y >= v->y && y < v->y + v->h) a = zord[i];
        }
        if (y < BAR || !a) return;
        int was = focus();
        raise_win(a);
        if (was != a && a == FILES) fl_reload(); /* 他で変わったかもしれない */
        x -= win[a].x;
        y -= win[a].y;
        if (y < TB) {
            if (b != 1) return;
            if (x >= win[a].w - BTN_W) close_win(a);
            else if (x >= win[a].w - 2 * BTN_W) { if (a >= G0) toggle_full(); else hide_win(a); }
            else { drag = a; drag_x = x; drag_y = y; }
            return;
        }
        y -= TB;
        if (a < G0) {
            if (b != 1) return;
            if (a == MENU && x >= 12 && x < win[a].w - 12 && y >= 10 && y < 10 + 36 * (NDOCK - 2) && (y - 10) % 36 < 30) open_win(SYSTEM + (y - 10) / 36);
            else if (a == GAMES && y >= 8 && y < 8 + 24 * NGAMES) { gsel = (y - 8) / 24; redraw(GAMES); open_win(G0 + gsel); }
            else if (a == FILES) fl_press(x, y);
            else if (a == VIEW) vw_press(x, y);
            else if (a == NOTES && x >= 10 && x < 66 && y >= 164 && y < 184) { rows = 0; redraw(NOTES); }
            return;
        }
        if (was != a) next_tick = now_us();
    }
    game_mouse();
    mouse_moved = 1;
    mouse_down |= b;
    mouse_hit |= b;
}
static void drag_to(void) {
    struct win *v = &win[drag];
    int x = clampi(cur_x - drag_x, 80 - v->w, W - 80), y = clampi(cur_y - drag_y, BAR, TASK - TB);
    if (x == v->x && y == v->y) return;
    damage_win(drag);
    v->x = x;
    v->y = y;
    damage_win(drag);
}

static int buttons, new_buttons, moved;

static void on_event(const struct ev *e) {
    if (!live && e->type != EV_SYN) { live = 1; cv_all = 1; next_tick = now_us(); }
    if (e->type == EV_KEY && (e->code == BTN_LEFT || e->code == BTN_RIGHT)) {
        int b = e->code == BTN_LEFT ? 1 : 2;
        new_buttons = e->value ? new_buttons | b : new_buttons & ~b;
        moved = 1;
    } else if (e->type == EV_KEY && e->code < 256) {
        on_key(e->code, e->value);
    } else if (e->type == EV_REL && (e->code == REL_X || e->code == REL_Y)) {
        if (e->code == REL_X) cur_x += e->value; else cur_y += e->value;
        moved = 1;
    } else if (e->type == EV_REL && e->code == REL_WHEEL) {
        if (focus() == VIEW) vw_scroll(-3 * e->value);
        else if (focus() == FILES) fl_scroll(-2 * e->value);
    } else if (e->type == EV_ABS && (e->code == ABS_X || e->code == ABS_Y)) {
        if (e->code == ABS_X) cur_x = e->value; else cur_y = e->value;
        moved = 1;
    } else if (e->type == EV_SYN && e->code == SYN_REPORT && moved) {
        /* 位置とボタンは同じ報告でまとめて届くので,そろってから処理する. */
        moved = 0;
        cur_on = 1;
        cur_x = clampi(cur_x, 0, W - 1);
        cur_y = clampi(cur_y, 0, H - 1);
        if (drag) drag_to();
        else if (focus() >= G0) game_mouse();
        int up = buttons & ~new_buttons, down = new_buttons & ~buttons;
        buttons = new_buttons;
        mouse_down &= ~up;
        if (up & 1) drag = 0;
        for (int b = 1; b <= 2; b <<= 1) if (down & b) press(b);
    }
}

/* ---------------- シリアル ---------------- */
/* 1行のコマンド.
 *   :N       アプリを開く (N=0..6, 0 は全部しまう. Notes では N だけでも, Terminal とゲーム以外では N だけでもよい)
 *   :x       手前のウィンドウを閉じる
 *   @x,y     (x,y) のクリック.  @x,y,x2,y2 は (x,y) から (x2,y2) へのドラッグ
 *   tetris 2048 mines pinball race hockey   ゲームを始める (Notes, Terminal, ゲームが手前のとき以外)
 * それ以外は, Notes ではメモ, Terminal ではシェルへの入力 (^C と ^D は Ctrl+C, Ctrl+D), ゲームではキー (play_line). */
static void command(char *s) {
    int g, f = focus();
    char *q = s + (s[0] == ':');
    if (q[0] >= '0' && q[0] < '0' + NDOCK && !q[1] && (q != s || (f != TERM && f < G0))) {
        set_app(q[0] - '0');
    } else if (!strcmp(s, ":x")) {
        if (f) close_win(f);
    } else if (s[0] == '@' && s[1] >= '0' && s[1] <= '9' && strchr(s, ',')) {
        int v[4] = {0}, n = 0;
        for (char *p = s; p && n < 4; p = strchr(p + 1, ',')) v[n++] = atoi(p + 1);
        cur_x = clampi(v[0], 0, W - 1);
        cur_y = clampi(v[1], 0, H - 1);
        press(1);
        if (n == 4) {
            cur_x = clampi(v[2], 0, W - 1);
            cur_y = clampi(v[3], 0, H - 1);
            if (drag) drag_to();
        }
        if (!live && focus() >= G0 && !drag) { /* ゲームの中: 押して少し待つ */
            game_mouse();
            for (int i = 0; i < 8; i++) play_tick();
            play_show();
        }
        drag = 0;
        mouse_down = 0;
    } else if (f == TERM) {
        tm_mirror = 1;
        tm_nl = 0;
        if (!strcmp(s, "^C")) tm_send("\x03", 1);
        else if (!strcmp(s, "^D")) tm_send("\x04", 1);
        else { tm_send(s, strlen(s)); tm_send("\n", 1); }
    } else if (f >= G0) {
        if (!live) { play_line(s); play_show(); }
    } else if (f == NOTES) {
        s[39] = 0;
        if (*s) { add_note(s); redraw(NOTES); }
    } else if ((g = find_game(s)) >= 0) {
        open_win(G0 + g);
    }
    if (!live) term_settle();
}

/* 登録された範囲を描く. live でなければ,変わっていなくても1行につき1回ハッシュを出す. */
static void refresh(int answer) {
    if (full) {
        for (int i = 1; i < NWIN; i++) if (win[i].stale) damage_win(i);
        if (!live) { play_draw(); cv_flush(1); put_area(0, 0, W, H); }
        ndmg = 0; /* 全画面をやめるときに全部描く */
    } else {
        for (int i = 1; i < NWIN; i++) if (visible(i) && win[i].stale) draw_win(i);
        int n = ndmg;
        for (int i = 0; i < n; i++) {
            compose(&dmg[i]);
            put_area(dmg[i].x, dmg[i].y, dmg[i].w, dmg[i].h);
        }
        ndmg = 0;
        move_cursor();
    }
    if (answer && !live) print_hash();
}

/* シリアルの1文字. KV260 では UartHidDevice が FF/FE/FD で始まるパケットを抜き取るが,
 * QEMU ではそのまま届くので,ここで同じ形式を読む (play_qemu.py が使う). */
static void serial_char(unsigned char c) {
    static char line[120];
    static unsigned char pk[5];
    static int n, kind, need, got;
    if (c >= 0xfd) {
        kind = c;
        need = c == 0xff ? 3 : c == 0xfe ? 4 : 5;
        got = 0;
        return;
    }
    if (kind) {
        pk[got++] = c;
        if (got < need) return;
        struct ev e[4] = {{0, 0, EV_KEY, BTN_LEFT, pk[0] & 1}, {0}, {0}, {0, 0, EV_KEY, BTN_RIGHT, pk[0] >> 1 & 1}}, syn = {0, 0, EV_SYN, SYN_REPORT, 0};
        if (kind == 0xff) {
            e[0].code = pk[0] << 7 | pk[1];
            e[0].value = pk[2];
            on_event(&e[0]);
        } else {
            int rel = kind == 0xfe;
            e[1] = (struct ev){0, 0, rel ? EV_REL : EV_ABS, 0, rel ? pk[1] - 64 : pk[1] << 7 | pk[2]};
            e[2] = (struct ev){0, 0, rel ? EV_REL : EV_ABS, 1, rel ? pk[2] - 64 : pk[3] << 7 | pk[4]};
            for (int i = 0; i < 4; i++) on_event(&e[i]);
            if (rel && pk[3] != 64) on_event(&(struct ev){0, 0, EV_REL, REL_WHEEL, pk[3] - 64});
            on_event(&syn);
        }
        kind = 0;
        return;
    }
    if (c == '\n' || c == '\r') {
        put_str(1, "\n");
        line[n] = 0;
        n = 0;
        command(line);
        refresh(1); /* 続けて何行か届いても,1行ごとに描く */
    } else if (c >= 32 && c <= 126 && n < (int)sizeof(line) - 1) {
        line[n++] = c;
        write(1, &c, 1);
    } else if ((c == 8 || c == 127) && n) {
        n--;
        put_str(1, "\b \b");
    }
}

int main(void) {
    put_str(1, "HIBACHI Linux userspace reached\n");

    mkdir("/proc", 0755);
    mount("proc", "/proc", "proc", 0, 0);

    int tty = open("/dev/tty0", O_RDWR | O_CLOEXEC);
    if (tty >= 0) put_str(tty, "\nHibachi: userspace is running. Starting GUI...\n");
    put_str(1, "HIBACHI GUI start\n");

    /* fbcon の描画を止める */
    if (tty >= 0 && ioctl(tty, KDSETMODE, (void *)KD_GRAPHICS) < 0) put_str(1, "HIBACHI GUI: KDSETMODE failed\n");
    /* キーボードの入力を VT (仮想端末) に渡さない (Alt+Fn での端末切り替えなどを防ぐ). */
    if (tty >= 0) ioctl(tty, KDSKBMODE, (void *)K_OFF);

    /* シリアルは1文字ずつ,制御文字も変えずに受け取る. 打った文字は serial_char() が返す. */
    struct termios tio;
    if (ioctl(0, TCGETS, &tio) == 0) {
        tio.c_iflag &= ~(ICRNL | INLCR | IGNCR | ISTRIP | IXON);
        tio.c_lflag &= ~(ICANON | ECHO | ISIG | IEXTEN);
        tio.c_cc[VMIN] = 1;
        tio.c_cc[VTIME] = 0;
        ioctl(0, TCSETS, &tio);
    }

    /* キーボード (event0) とマウス (event1). 無い環境 (QEMU, ASIC) ではシリアルだけで動く. 最後はシェルの出力. */
    struct pollfd pf[4] = {{0, POLLIN, 0}, {-1, POLLIN, 0}, {-1, POLLIN, 0}, {-1, POLLIN, 0}};
    pf[1].fd = open("/dev/input/event0", O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    pf[2].fd = open("/dev/input/event1", O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (pf[1].fd >= 0 || pf[2].fd >= 0) put_str(1, "HIBACHI GUI input devices opened\n");

    open_fb();
    wallpaper();
    memcpy(wall, fb, sizeof(fb));
    open_win(SYSTEM);
    damage(0, 0, W, H);
    refresh(1);
    for (;;) {
        int timeout = -1;
        if (live) refresh(0);
        if (live && focus() >= G0) {
            long t = now_us();
            if (t >= next_tick) {
                /* 描くのが間に合わないときは,画面を飛ばしてゲームの速さを保つ. */
                if (t - next_tick > 5 * TICK_US) next_tick = t;
                while (next_tick <= t) { play_tick(); next_tick += TICK_US; }
                play_show();
                t = now_us();
            }
            timeout = next_tick > t ? (next_tick - t + 999) / 1000 : 0;
        }
        pf[3].fd = live ? tm_fd : -1;
        if (poll(pf, 4, timeout) < 0) { sleep(1); continue; }
        while (tm_pid > 0 && waitpid(-1, 0, WNOHANG) > 0) ; /* init なので親のいないプロセスも片付ける */
        if (pf[0].revents & POLLIN) {
            unsigned char c[64];
            long r = read(0, c, sizeof(c));
            for (long i = 0; i < r; i++) serial_char(c[i]);
        }
        for (int k = 1; k < 3; k++) {
            if (pf[k].fd < 0 || !(pf[k].revents & POLLIN)) continue;
            /* 描画中に届いた移動をまとめて追う。ボタンと SYN_REPORT は順に処理する。 */
            static struct ev e[128];
            long r = read(pf[k].fd, e, sizeof(e));
            for (long i = 0; i + (long)sizeof(struct ev) <= r; i += sizeof(struct ev))
                on_event(&e[i / sizeof(struct ev)]);
        }
        if (pf[3].fd >= 0 && pf[3].revents && tm_fd >= 0) {
            /* 出力が多いときは,まとめて読んでから描く. */
            for (int i = 0; i < 16 && tm_fd >= 0 && term_input(); i++) ;
            term_update();
        }
    }
}
