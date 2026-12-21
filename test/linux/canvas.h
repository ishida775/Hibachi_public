/* ゲーム用の 320x240 の画面. 毎フレーム cv に全部描き, cv_flush() が前回から変わった所だけを
 * 縦横2倍にして /dev/fb0 へ書く (KV260 ではフレームバッファへの書き込みが遅いため). 浮動小数点は使わない. */
#define CW 320
#define CH 240

typedef unsigned short px_t;
static px_t cv[CW * CH] __attribute__((aligned(8)));      /* 描いている画面 */
static px_t cv_old[CW * CH] __attribute__((aligned(8)));  /* /dev/fb0 に出ている画面 */
static int cv_all = 1;                                    /* 1 なら次の cv_flush() で全部書く */

#define RGB(r, g, b) ((px_t)((((r) >> 3) << 11) | (((g) >> 2) << 5) | ((b) >> 3)))
#define C_BLACK RGB(0, 0, 0)
#define C_WHITE RGB(255, 255, 255)
#define C_INK RGB(16, 20, 36)
#define C_GRAY RGB(120, 128, 144)
#define C_MINT RGB(112, 222, 184)
#define C_RED RGB(232, 72, 72)
#define C_YEL RGB(250, 208, 72)

typedef unsigned long __attribute__((may_alias)) u64a;

static void c_fill(int x, int y, int w, int h, px_t c) {
    if (x < 0) { w += x; x = 0; }
    if (y < 0) { h += y; y = 0; }
    if (x + w > CW) w = CW - x;
    if (y + h > CH) h = CH - y;
    if (w <= 0) return;
    unsigned long c4 = c * 0x0001000100010001UL;
    for (; h > 0; h--, y++) {
        px_t *p = &cv[y * CW + x], *e = p + w;
        while (p < e && ((unsigned long)p & 7)) *p++ = c;
        for (; e - p >= 4; p += 4) *(u64a *)p = c4;
        while (p < e) *p++ = c;
    }
}
static void c_frame(int x, int y, int w, int h, px_t c) {
    c_fill(x, y, w, 1, c);
    c_fill(x, y + h - 1, w, 1, c);
    c_fill(x, y, 1, h, c);
    c_fill(x + w - 1, y, 1, h, c);
}
static void c_text(int x, int y, const char *s, px_t c) {
    for (; *s; s++, x += 8) {
        const unsigned char *g = &font_8x16[(unsigned char)*s * 16];
        if (x < 0 || x > CW - 8) continue;
        for (int j = 0; j < 16; j++) {
            if (y + j < 0 || y + j >= CH) continue;
            for (int i = 0, b = g[j]; b; i++, b = (b << 1) & 0xff)
                if (b & 0x80) cv[(y + j) * CW + x + i] = c;
        }
    }
}
static void c_center(int y, const char *s, px_t c) { c_text((CW - 8 * (int)strlen(s)) / 2, y, s, c); }
static char *num(int v) {
    static char b[14];
    char *p = b + 13;
    unsigned u = v < 0 ? -(unsigned)v : (unsigned)v;
    *p = 0;
    do { *--p = '0' + u % 10; u /= 10; } while (u);
    if (v < 0) *--p = '-';
    return p;
}
static void c_disc(int x, int y, int r, px_t c) {
    for (int j = -r, w = 0; j <= r; j++) {
        while ((w + 1) * (w + 1) + j * j <= r * r + r) w++;
        while (w > 0 && w * w + j * j > r * r + r) w--;
        c_fill(x - w, y + j, 2 * w + 1, 1, c);
    }
}
/* 太さ t の線 */
static void c_line(int x0, int y0, int x1, int y1, int t, px_t c) {
    int dx = x1 - x0, dy = y1 - y0;
    int n = (dx < 0 ? -dx : dx) > (dy < 0 ? -dy : dy) ? (dx < 0 ? -dx : dx) : (dy < 0 ? -dy : dy);
    if (n == 0) n = 1;
    for (int i = 0; i <= n; i++) c_fill(x0 + dx * i / n - t / 2, y0 + dy * i / n - t / 2, t, t, c);
}
/* 文字を読みやすくする帯つきの文 */
static void c_banner(int y, const char *s, px_t c) {
    int w = 8 * (int)strlen(s) + 16;
    c_fill((CW - w) / 2, y - 4, w, 24, C_INK);
    c_center(y, s, c);
}

static unsigned rng = 0x1234567;
static unsigned rnd(unsigned n) {
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng % n;
}
static int clampi(int v, int lo, int hi) { return v < lo ? lo : v > hi ? hi : v; }
static int absi(int v) { return v < 0 ? -v : v; }

/* キーの状態. key_down は押している間 1, key_hit は押した瞬間 (リピートは含まない) だけ 1. */
static unsigned char key_down[256], key_hit[256];
/* マウス. 位置はゲームの画面 (320x240) の中. ボタンは bit0 左, bit1 右. */
static int mouse_x, mouse_y, mouse_moved, mouse_down, mouse_hit;
#define DOWN(k) (key_down[k])
#define HIT(k) (key_hit[k])

/* ゲームは 1/30 秒ごとに tick() を呼ばれる. draw() は画面全体を cv に描く. */
#define TICK_HZ 30
struct game {
    const char *name;    /* メニューの名前 */
    const char *cmd;     /* コンソールとシェル (play) で使う名前 */
    const char *help;    /* 操作 */
    void (*start)(void);
    void (*tick)(void);
    void (*draw)(void);
};
