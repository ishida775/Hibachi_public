/* マインスイーパー. 最初に開けたマスとその周りには地雷を置かない.
 * マウス: 左 開ける (開いた数字の上なら,旗の数が合っていれば周りをまとめて開ける), 右 旗
 * キー  : 矢印 / WASD 移動, Space / Enter 開ける, X 旗, 1 2 3 難しさ, R やり直し */
#define MS_MAXW 24
#define MS_MAXH 16
#define MS_TOP 30 /* 上の帯の高さ */
static const struct { const char *name; int w, h, mines, cell; } ms_lv[3] = {
    {"Easy", 9, 9, 10, 23}, {"Mid", 16, 16, 40, 13}, {"Hard", 24, 16, 80, 13},
};
enum { MS_READY, MS_PLAY, MS_LOST, MS_WON };
static struct {
    unsigned char mine[MS_MAXH][MS_MAXW], open[MS_MAXH][MS_MAXW], flag[MS_MAXH][MS_MAXW], n[MS_MAXH][MS_MAXW];
    int st, left, flags, t;       /* left: 開けていない安全なマスの数. t: 経過 (tick) */
    int cx, cy, kb, held;         /* 選んでいるマス. kb: キーで操作中 (枠を出す) */
    int bx, by;                   /* 踏んだ地雷 */
    int lv, best[3];              /* ここからは やり直しても残す. best は秒 */
} MS;

#define MS_AROUND(x, y, i, j)                                                       \
    for (int j = (y) > 0 ? (y) - 1 : 0; j <= (y) + 1 && j < ms_lv[MS.lv].h; j++)    \
        for (int i = (x) > 0 ? (x) - 1 : 0; i <= (x) + 1 && i < ms_lv[MS.lv].w; i++)

static int ms_x0(void) { return (CW - ms_lv[MS.lv].w * ms_lv[MS.lv].cell) / 2; }
static int ms_y0(void) { return MS_TOP + (CH - MS_TOP - ms_lv[MS.lv].h * ms_lv[MS.lv].cell) / 2; }

static void ms_start(void) {
    memset(&MS, 0, __builtin_offsetof(__typeof__(MS), lv));
    MS.left = ms_lv[MS.lv].w * ms_lv[MS.lv].h - ms_lv[MS.lv].mines;
    MS.cx = ms_lv[MS.lv].w / 2;
    MS.cy = ms_lv[MS.lv].h / 2;
}
static void ms_place(int x, int y) {
    int w = ms_lv[MS.lv].w, h = ms_lv[MS.lv].h;
    for (int k = ms_lv[MS.lv].mines; k > 0;) {
        int i = rnd(w), j = rnd(h);
        if (MS.mine[j][i] || (absi(i - x) <= 1 && absi(j - y) <= 1)) continue;
        MS.mine[j][i] = 1;
        k--;
        MS_AROUND(i, j, a, b) MS.n[b][a]++;
    }
}
/* 開ける. 周りに地雷が無いマスからは続けて広がる. */
static void ms_open(int x, int y) {
    static short stack[MS_MAXW * MS_MAXH];
    int sp = 0;
    if (MS.st > MS_PLAY || MS.open[y][x] || MS.flag[y][x]) return;
    if (MS.st == MS_READY) { ms_place(x, y); MS.st = MS_PLAY; }
    if (MS.mine[y][x]) { MS.st = MS_LOST; MS.bx = x; MS.by = y; return; }
    MS.open[y][x] = 1;
    MS.left--;
    stack[sp++] = y * MS_MAXW + x;
    while (sp) { /* 開けたときに1度だけ積むので,あふれない */
        int c = stack[--sp], px = c % MS_MAXW, py = c / MS_MAXW;
        if (MS.n[py][px]) continue;
        MS_AROUND(px, py, i, j) {
            if (MS.open[j][i] || MS.flag[j][i]) continue;
            MS.open[j][i] = 1;
            MS.left--;
            stack[sp++] = j * MS_MAXW + i;
        }
    }
    if (MS.left == 0) {
        int s = MS.t / TICK_HZ + 1;
        MS.st = MS_WON;
        if (!MS.best[MS.lv] || s < MS.best[MS.lv]) MS.best[MS.lv] = s;
    }
}
static void ms_dig(int x, int y) {
    if (!MS.open[y][x]) { ms_open(x, y); return; }
    int f = 0;
    MS_AROUND(x, y, i, j) f += MS.flag[j][i];
    if (MS.n[y][x] && f == MS.n[y][x]) MS_AROUND(x, y, i, j) ms_open(i, j);
}
static void ms_mark(int x, int y) {
    if (MS.open[y][x]) return;
    MS.flag[y][x] ^= 1;
    MS.flags += MS.flag[y][x] ? 1 : -1;
}
static void ms_tick(void) {
    int cell = ms_lv[MS.lv].cell, w = ms_lv[MS.lv].w, h = ms_lv[MS.lv].h, on = 0;
    int lv = HIT(KEY_1) ? 0 : HIT(KEY_2) ? 1 : HIT(KEY_3) ? 2 : -1, again = HIT(KEY_R);
    if (mouse_moved || mouse_hit) {
        int x = mouse_x - ms_x0(), y = mouse_y - ms_y0();
        MS.kb = 0;
        if (x >= 0 && y >= 0 && x < w * cell && y < h * cell) { MS.cx = x / cell; MS.cy = y / cell; on = 1; }
        else if (mouse_hit & 1 && mouse_y >= 4 && mouse_y < 26) {
            if (mouse_x >= 64 && mouse_x < 190 && (mouse_x - 64) % 42 < 40) lv = (mouse_x - 64) / 42;
            if (mouse_x >= 200 && mouse_x < 224) again = 1; /* 顔 */
        }
    }
    if (lv >= 0) MS.lv = lv;
    if (lv >= 0 || again) { ms_start(); return; }
    if (MS.st > MS_PLAY) return;
    if (MS.st == MS_PLAY && MS.t < 999 * TICK_HZ) MS.t++;

    int dx = (DOWN(KEY_RIGHT) || DOWN(KEY_D)) - (DOWN(KEY_LEFT) || DOWN(KEY_A));
    int dy = (DOWN(KEY_DOWN) || DOWN(KEY_S)) - (DOWN(KEY_UP) || DOWN(KEY_W));
    if (!dx && !dy) MS.held = 0;
    else if (MS.held++ == 0 || (MS.held > 9 && MS.held % 2 == 0)) { /* 押し続けると続けて動く */
        MS.cx = clampi(MS.cx + dx, 0, w - 1);
        MS.cy = clampi(MS.cy + dy, 0, h - 1);
        MS.kb = 1;
    }
    int dig = HIT(KEY_SPACE) || HIT(KEY_ENTER) || HIT(KEY_KPENTER), mark = HIT(KEY_X);
    if (dig || mark) MS.kb = 1;
    if (mark || (on && mouse_hit & 2)) ms_mark(MS.cx, MS.cy);
    else if (dig || (on && mouse_hit & 1)) ms_dig(MS.cx, MS.cy);
}
static void ms_flag(int x, int y) { /* (x,y) は中心 */
    c_fill(x, y - 4, 1, 8, C_INK);
    c_fill(x - 3, y + 4, 7, 1, C_INK);
    c_fill(x - 4, y - 4, 4, 4, C_RED);
}
static void ms_bomb(int x, int y) {
    c_fill(x - 5, y, 11, 1, C_INK);
    c_fill(x, y - 5, 1, 11, C_INK);
    c_disc(x, y, 3, C_INK);
    c_fill(x - 1, y - 2, 1, 1, C_WHITE);
}
static void ms_draw(void) {
    static const px_t col[9] = {
        0, RGB(32, 72, 224), RGB(16, 128, 48), RGB(216, 32, 32), RGB(24, 24, 128),
        RGB(136, 24, 24), RGB(0, 120, 128), RGB(24, 24, 24), RGB(96, 96, 96),
    };
    const px_t face = RGB(192, 198, 208), hi = RGB(240, 244, 248), lo = RGB(128, 136, 152), flat = RGB(220, 224, 230);
    int w = ms_lv[MS.lv].w, h = ms_lv[MS.lv].h, cell = ms_lv[MS.lv].cell, x0 = ms_x0(), y0 = ms_y0();
    c_fill(0, 0, CW, CH, RGB(72, 88, 112));
    c_fill(0, 0, CW, MS_TOP - 2, C_INK);

    c_fill(5, 7, 14, 14, face);
    ms_flag(12, 14);
    c_text(22, 6, num(ms_lv[MS.lv].mines - MS.flags), C_WHITE);
    for (int i = 0; i < 3; i++) {
        c_fill(64 + 42 * i, 4, 40, 20, i == MS.lv ? C_MINT : RGB(56, 68, 92));
        c_text(64 + 42 * i + (40 - 8 * (int)strlen(ms_lv[i].name)) / 2, 6, ms_lv[i].name, i == MS.lv ? C_INK : C_WHITE);
    }
    /* 顔 (押すとやり直し) */
    c_disc(212, 14, 10, C_YEL);
    for (int s = -1; s <= 1; s += 2) {
        if (MS.st == MS_LOST) {
            c_line(212 + 4 * s - 1, 9, 212 + 4 * s + 1, 11, 1, C_INK);
            c_line(212 + 4 * s + 1, 9, 212 + 4 * s - 1, 11, 1, C_INK);
        } else c_fill(212 + 4 * s - 1, 9, 2, 3, C_INK);
        c_fill(212 + (s < 0 ? -5 : 4), MS.st == MS_LOST ? 19 : 16, 2, 2, C_INK); /* 口の端 */
    }
    c_fill(209, MS.st == MS_LOST ? 17 : 18, 7, 2, C_INK);
    c_text(236, 6, "TIME", C_GRAY);
    c_text(276, 6, num(MS.t / TICK_HZ), C_WHITE);

    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            int px = x0 + x * cell, py = y0 + y * cell, mx = px + cell / 2, my = py + cell / 2;
            int bomb = MS.st == MS_LOST && MS.mine[y][x] && !MS.flag[y][x];
            if (MS.open[y][x] || bomb) {
                c_fill(px, py, cell, cell, lo);
                c_fill(px + 1, py + 1, cell - 1, cell - 1, bomb && x == MS.bx && y == MS.by ? C_RED : flat);
                if (bomb) ms_bomb(mx, my);
                /* 数字の字形は 16 行のうち 2..11 行目にある */
                else if (MS.n[y][x]) c_text(mx - 3, my - 6, num(MS.n[y][x]), col[MS.n[y][x]]);
            } else {
                c_fill(px, py, cell, cell, lo);
                c_fill(px, py, cell - 1, cell - 1, hi);
                c_fill(px + 1, py + 1, cell - 2, cell - 2, face);
                if (MS.flag[y][x] || MS.st == MS_WON) ms_flag(mx, my);
                if (MS.st == MS_LOST && MS.flag[y][x] && !MS.mine[y][x]) { /* 間違った旗 */
                    c_line(mx - 4, my - 4, mx + 4, my + 4, 2, C_RED);
                    c_line(mx + 4, my - 4, mx - 4, my + 4, 2, C_RED);
                }
            }
        }
    if (MS.kb && MS.st <= MS_PLAY) {
        c_frame(x0 + MS.cx * cell, y0 + MS.cy * cell, cell, cell, C_RED);
        c_frame(x0 + MS.cx * cell + 1, y0 + MS.cy * cell + 1, cell - 2, cell - 2, C_YEL);
    }
    if (MS.st == MS_WON) {
        char s[32] = "CLEAR!  BEST ", *n = num(MS.best[MS.lv]);
        memcpy(s + strlen(s), n, strlen(n) + 1);
        c_banner(120, s, C_YEL);
    }
}
