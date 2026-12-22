/* 2048. 矢印 / WASD で全部のタイルを寄せ,同じ数が当たると合わさる. */
static struct { int b[4][4], score, best, over, won, sx, sy, drag; } G2;

static void g2_add(void) {
    int n = 0;
    for (int i = 0; i < 16; i++) n += !G2.b[i / 4][i % 4];
    if (!n) return;
    n = rnd(n);
    for (int i = 0; i < 16; i++)
        if (!G2.b[i / 4][i % 4] && n-- == 0) { G2.b[i / 4][i % 4] = rnd(10) ? 1 : 2; return; }
}
static void g2_start(void) {
    int best = G2.best;
    memset(&G2, 0, sizeof(G2));
    G2.best = best;
    g2_add();
    g2_add();
}
/* 値は log2. dir: 0左 1右 2上 3下. 動いたら 1. */
static int g2_move(int dir) {
    int changed = 0;
    for (int l = 0; l < 4; l++) {
        int *c[4], v[4] = {0}, n = 0, last = 0;
        for (int i = 0; i < 4; i++) {
            int k = dir & 1 ? 3 - i : i;
            c[i] = dir < 2 ? &G2.b[l][k] : &G2.b[k][l];
        }
        for (int i = 0; i < 4; i++) {
            int t = *c[i];
            if (!t) continue;
            if (last && v[n - 1] == t) {
                v[n - 1]++;
                G2.score += 1 << v[n - 1];
                if (v[n - 1] == 11) G2.won = 1;
                last = 0; /* 1回の移動で2度は合わさらない */
            } else {
                v[n++] = t;
                last = 1;
            }
        }
        for (int i = 0; i < 4; i++) {
            if (*c[i] != v[i]) changed = 1;
            *c[i] = v[i];
        }
    }
    return changed;
}
static int g2_stuck(void) {
    for (int y = 0; y < 4; y++)
        for (int x = 0; x < 4; x++) {
            int t = G2.b[y][x];
            if (!t || (x < 3 && t == G2.b[y][x + 1]) || (y < 3 && t == G2.b[y + 1][x])) return 0;
        }
    return 1;
}
static void g2_tick(void) {
    if (HIT(KEY_R) || (G2.over && mouse_hit & 1)) { g2_start(); return; }
    if (G2.over) return;
    int d = HIT(KEY_LEFT) || HIT(KEY_A) ? 0 : HIT(KEY_RIGHT) || HIT(KEY_D) ? 1
          : HIT(KEY_UP) || HIT(KEY_W) ? 2 : HIT(KEY_DOWN) || HIT(KEY_S) ? 3 : -1;
    /* マウス: 左ボタンを押したまま,寄せたい向きへ引く */
    if (mouse_hit & 1) { G2.sx = mouse_x; G2.sy = mouse_y; G2.drag = 1; }
    if (!(mouse_down & 1)) G2.drag = 0;
    if (d < 0 && G2.drag) {
        int dx = mouse_x - G2.sx, dy = mouse_y - G2.sy;
        if (absi(dx) > 24 || absi(dy) > 24) {
            d = absi(dx) > absi(dy) ? dx > 0 : dy > 0 ? 3 : 2;
            G2.drag = 0;
        }
    }
    if (d < 0) return;
    if (g2_move(d)) g2_add();
    if (G2.score > G2.best) G2.best = G2.score;
    G2.over = g2_stuck();
}
static void g2_draw(void) {
    static const px_t col[12] = {
        RGB(204, 192, 180), RGB(238, 228, 218), RGB(237, 224, 200), RGB(242, 177, 121), RGB(245, 149, 99),
        RGB(246, 124, 95), RGB(246, 94, 59), RGB(237, 207, 114), RGB(237, 204, 97), RGB(237, 200, 80),
        RGB(237, 197, 63), RGB(237, 194, 46),
    };
    c_fill(0, 0, CW, CH, RGB(250, 248, 239));
    c_fill(92, 12, 216, 216, RGB(187, 173, 160));
    for (int y = 0; y < 4; y++)
        for (int x = 0; x < 4; x++) {
            int t = G2.b[y][x], px = 96 + 53 * x, py = 16 + 53 * y;
            c_fill(px, py, 49, 49, t < 12 ? col[t] : RGB(60, 58, 50));
            if (t) {
                char *s = num(1 << t);
                c_text(px + (49 - 8 * (int)strlen(s)) / 2, py + 17, s, t < 3 ? RGB(119, 110, 101) : C_WHITE);
            }
        }
    c_text(12, 16, "2048", RGB(119, 110, 101));
    c_text(12, 56, "SCORE", RGB(150, 140, 130));
    c_text(12, 72, num(G2.score), RGB(80, 74, 68));
    c_text(12, 104, "BEST", RGB(150, 140, 130));
    c_text(12, 120, num(G2.best), RGB(80, 74, 68));
    if (G2.won) c_text(12, 160, "2048!!", RGB(220, 140, 20));
    if (G2.over) { c_banner(96, "GAME OVER", C_RED); c_banner(120, "R: retry", C_WHITE); }
}
