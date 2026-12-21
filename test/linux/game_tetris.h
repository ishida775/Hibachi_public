/* テトリス. 盤は10x20, 7種1巡, ゴースト, ホールド, 簡単な壁蹴り. */
#define TB_W 10
#define TB_H 20
#define TB_C 11 /* マスの大きさ */
#define TB_X 105
#define TB_Y 10
/* 4x4 のビット (bit15 が左上). [種類][回転] */
static const unsigned short tshape[7][4] = {
    {0x0F00, 0x2222, 0x00F0, 0x4444}, /* I */
    {0x8E00, 0x6440, 0x0E20, 0x44C0}, /* J */
    {0x2E00, 0x4460, 0x0E80, 0xC440}, /* L */
    {0x6600, 0x6600, 0x6600, 0x6600}, /* O */
    {0x6C00, 0x4620, 0x06C0, 0x8C40}, /* S */
    {0x4E00, 0x4640, 0x0E40, 0x4C40}, /* T */
    {0xC600, 0x2640, 0x0C60, 0x4C80}, /* Z */
};
static const px_t tcolor[8] = {
    0, RGB(80, 216, 232), RGB(80, 112, 232), RGB(240, 152, 56), RGB(240, 216, 72),
    RGB(96, 208, 104), RGB(176, 96, 224), RGB(232, 80, 88),
};
static struct {
    unsigned char b[TB_H][TB_W];
    int kind, rot, x, y, next, hold, held;
    int bag[7], nbag;
    int score, lines, level, fall, lock, das, over;
    int want; /* マウスで選んだ列. -9 なら無し */
} T;

static int t_cell(int k, int r, int i, int j) { return (tshape[k][r] >> (15 - (j * 4 + i))) & 1; }
static int t_fits(int k, int r, int x, int y) {
    for (int j = 0; j < 4; j++)
        for (int i = 0; i < 4; i++) {
            if (!t_cell(k, r, i, j)) continue;
            int px = x + i, py = y + j;
            if (px < 0 || px >= TB_W || py >= TB_H) return 0;
            if (py >= 0 && T.b[py][px]) return 0;
        }
    return 1;
}
static int t_draw_bag(void) {
    if (!T.nbag) {
        for (int i = 0; i < 7; i++) T.bag[i] = i;
        for (int i = 6; i > 0; i--) {
            int j = rnd(i + 1), t = T.bag[i];
            T.bag[i] = T.bag[j];
            T.bag[j] = t;
        }
        T.nbag = 7;
    }
    return T.bag[--T.nbag];
}
static void t_spawn(int k) {
    T.kind = k;
    T.rot = 0;
    T.x = 3;
    T.y = -1;
    T.fall = T.lock = 0;
    if (!t_fits(k, 0, T.x, T.y)) T.over = 1;
}
static void t_take_next(void) {
    int k = T.next;
    T.next = t_draw_bag();
    t_spawn(k);
}
static void t_start(void) {
    memset(&T, 0, sizeof(T));
    T.hold = -1;
    T.want = -9;
    T.next = t_draw_bag();
    t_take_next();
}
static void t_lock(void) {
    static const int pts[5] = {0, 100, 300, 500, 800};
    for (int j = 0; j < 4; j++)
        for (int i = 0; i < 4; i++)
            if (t_cell(T.kind, T.rot, i, j)) {
                if (T.y + j < 0) T.over = 1;
                else T.b[T.y + j][T.x + i] = T.kind + 1;
            }
    int n = 0;
    for (int y = TB_H - 1; y >= 0; y--) {
        int full = 1;
        for (int x = 0; x < TB_W; x++) full &= T.b[y][x] != 0;
        if (!full) continue;
        for (int k = y; k > 0; k--) memcpy(T.b[k], T.b[k - 1], TB_W);
        memset(T.b[0], 0, TB_W);
        n++;
        y++; /* 同じ段をもう一度調べる */
    }
    T.score += pts[n] * (T.level + 1);
    T.lines += n;
    T.level = T.lines / 10;
    T.held = 0;
    if (!T.over) t_take_next();
}
static void t_rotate(int d) {
    static const int kick[][2] = {{0, 0}, {-1, 0}, {1, 0}, {0, -1}, {-2, 0}, {2, 0}};
    int r = (T.rot + d) & 3;
    for (int i = 0; i < 6; i++)
        if (t_fits(T.kind, r, T.x + kick[i][0], T.y + kick[i][1])) {
            T.rot = r;
            T.x += kick[i][0];
            T.y += kick[i][1];
            T.lock = 0;
            return;
        }
}
static void t_tick(void) {
    if (HIT(KEY_R) || (T.over && mouse_hit & 1)) { t_start(); return; }
    if (T.over) return;
    if (HIT(KEY_UP) || HIT(KEY_W) || HIT(KEY_X)) t_rotate(1);
    if (HIT(KEY_Z)) t_rotate(3);
    if (HIT(KEY_C) && !T.held) {
        int k = T.hold;
        T.hold = T.kind;
        if (k < 0) t_take_next(); else t_spawn(k);
        T.held = 1;
        return;
    }
    /* マウス: 動かした列へ寄せる. 左ボタンで回し,右ボタンで落とす. */
    if (mouse_moved) T.want = (mouse_x - TB_X) / TB_C - 1;
    else if (DOWN(KEY_LEFT) || DOWN(KEY_RIGHT) || DOWN(KEY_A) || DOWN(KEY_D)) T.want = -9;
    for (int i = 0; T.want > -9 && i < TB_W; i++) {
        int d = T.want > T.x ? 1 : -1;
        if (T.want == T.x || !t_fits(T.kind, T.rot, T.x + d, T.y)) break;
        T.x += d;
        T.lock = 0;
    }
    if (mouse_hit & 1) t_rotate(1);
    int dir = (DOWN(KEY_RIGHT) || DOWN(KEY_D)) - (DOWN(KEY_LEFT) || DOWN(KEY_A));
    int hit = HIT(KEY_RIGHT) || HIT(KEY_D) || HIT(KEY_LEFT) || HIT(KEY_A);
    T.das = dir && !hit ? T.das + 1 : 0;
    if (dir && (hit || T.das > 5) && t_fits(T.kind, T.rot, T.x + dir, T.y)) { T.x += dir; T.lock = 0; }
    if (HIT(KEY_SPACE) || mouse_hit & 2) {
        while (t_fits(T.kind, T.rot, T.x, T.y + 1)) { T.y++; T.score += 2; }
        t_lock();
        return;
    }
    int period = T.level > 11 ? 2 : 24 - 2 * T.level + (T.level > 9);
    if (DOWN(KEY_DOWN) || DOWN(KEY_S)) period = 1;
    if (t_fits(T.kind, T.rot, T.x, T.y + 1)) {
        if (++T.fall >= period) { T.y++; T.fall = 0; T.score += period == 1; }
    } else if (++T.lock > 14) {
        t_lock();
    }
}
static void t_block(int x, int y, px_t c, int ghost) {
    if (ghost) { c_frame(x, y, TB_C - 1, TB_C - 1, c); return; }
    c_fill(x, y, TB_C - 1, TB_C - 1, c);
    c_fill(x, y, TB_C - 1, 2, c | RGB(96, 96, 96));
}
static void t_piece(int k, int x, int y, int r, int ghost) {
    for (int j = 0; j < 4; j++)
        for (int i = 0; i < 4; i++)
            if (t_cell(k, r, i, j) && y + j * TB_C >= TB_Y) t_block(x + i * TB_C, y + j * TB_C, tcolor[k + 1], ghost);
}
static void t_draw(void) {
    c_fill(0, 0, CW, CH, RGB(24, 28, 52));
    c_fill(TB_X - 3, TB_Y - 3, TB_W * TB_C + 5, TB_H * TB_C + 5, C_GRAY);
    c_fill(TB_X - 1, TB_Y - 1, TB_W * TB_C + 1, TB_H * TB_C + 1, C_BLACK);
    for (int y = 0; y < TB_H; y++)
        for (int x = 0; x < TB_W; x++)
            if (T.b[y][x]) t_block(TB_X + x * TB_C, TB_Y + y * TB_C, tcolor[T.b[y][x]], 0);
            else c_fill(TB_X + x * TB_C + 5, TB_Y + y * TB_C + 5, 1, 1, RGB(56, 60, 80));
    if (!T.over) {
        int g = T.y;
        while (t_fits(T.kind, T.rot, T.x, g + 1)) g++;
        t_piece(T.kind, TB_X + T.x * TB_C, TB_Y + g * TB_C, T.rot, 1);
        t_piece(T.kind, TB_X + T.x * TB_C, TB_Y + T.y * TB_C, T.rot, 0);
    }
    c_text(12, 12, "TETRIS", C_MINT);
    c_text(12, 40, "SCORE", C_GRAY);
    c_text(12, 56, num(T.score), C_WHITE);
    c_text(12, 80, "LINES", C_GRAY);
    c_text(12, 96, num(T.lines), C_WHITE);
    c_text(12, 120, "LEVEL", C_GRAY);
    c_text(12, 136, num(T.level), C_WHITE);
    c_text(232, 12, "NEXT", C_GRAY);
    t_piece(T.next, 232, 34, 0, 0);
    c_text(232, 92, "HOLD [C]", C_GRAY);
    if (T.hold >= 0) t_piece(T.hold, 232, 114, 0, 0);
    if (T.over) { c_banner(96, "GAME OVER", C_RED); c_banner(120, "R: retry", C_WHITE); }
}
