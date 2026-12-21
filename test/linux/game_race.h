/* 疑似3Dのレース. 距離は 1/16 m 相当の整数, 画面の行ごとに道の中心と幅を求めて描く. */
#define RC_HZ 96            /* 地平線の行 */
#define RC_ROWS (CH - RC_HZ)
#define RC_K 9600           /* 行 y の奥行き z = RC_K / (y - RC_HZ + 1) */
#define RC_GOAL 120000
#define RC_CARS 7
static struct {
    int pos, spd, x;        /* x: 道の中での横位置 (中心 0, 端 +-1000) */
    int t, wait, over, crash, rank, best, bg, lean;
    struct { int pos, x, spd, col; } car[RC_CARS];
    short cx[RC_ROWS], hw[RC_ROWS];
} R;

/* 道の曲がり. 区間ごとに変わり,なめらかにつなぐ. */
static int rc_curve(int pos) {
    static const signed char c[16] = {0, 0, 20, 34, 0, -28, -40, -12, 0, 44, 20, -36, 0, 30, -44, 0};
    int s = (pos / 3000) & 15, f = pos % 3000;
    return (c[s] * (3000 - f) + c[(s + 1) & 15] * f) / 3000;
}
static void rc_start(void) {
    int best = R.best;
    memset(&R, 0, sizeof(R));
    R.best = best;
    R.wait = 90;
    for (int i = 0; i < RC_CARS; i++) {
        R.car[i].pos = 500 + i * 900;
        R.car[i].x = (i % 3 - 1) * 560;
        R.car[i].spd = 112 + i * 8;
        R.car[i].col = i;
    }
    R.rank = RC_CARS + 1;
}
static void rc_tick(void) {
    if (HIT(KEY_R) || (R.over && mouse_hit & 1)) { rc_start(); return; }
    if (R.wait) { R.wait--; return; }
    int gas = !R.over && (DOWN(KEY_UP) || DOWN(KEY_W) || DOWN(KEY_SPACE) || mouse_down & 1), brk = DOWN(KEY_DOWN) || DOWN(KEY_S) || mouse_down & 2;
    int st = R.over ? 0 : (DOWN(KEY_RIGHT) || DOWN(KEY_D)) - (DOWN(KEY_LEFT) || DOWN(KEY_A));
    /* マウス: 左ボタンでアクセル (右でブレーキ), 押している間は左右の位置でハンドルを切る */
    if (!R.over && !st && mouse_down) st = mouse_x > 190 ? 1 : mouse_x < 130 ? -1 : 0;
    R.lean = st;
    int off = absi(R.x) > 1000;
    if (R.crash) { R.crash--; gas = 0; }
    R.spd += gas ? (R.spd < 120 ? 3 : R.spd < 170 ? 2 : 1) : brk ? -7 : -2;
    if (off && R.spd > 70) R.spd -= 7;
    R.spd = clampi(R.spd, 0, 200);
    int cv_now = rc_curve(R.pos);
    R.x += st * (18 + R.spd / 5) * (R.spd > 0) - cv_now * R.spd * R.spd / 32000;
    R.x = clampi(R.x, -1700, 1700);
    R.bg += cv_now * R.spd;
    if (!R.over) R.t++;
    R.pos += R.spd / 3;
    int rank = 1;
    for (int i = 0; i < RC_CARS; i++) {
        int d = R.car[i].pos - R.pos;
        R.car[i].pos += R.car[i].spd / 3;
        if (d > -40 && d < 90 && absi(R.car[i].x - R.x) < 420 && R.spd > R.car[i].spd) {
            R.spd = R.car[i].spd / 2; /* 追突 */
            R.crash = 8;
            R.x += R.x > R.car[i].x ? 60 : -60;
        }
        if (rnd(60) == 0) R.car[i].x = clampi(R.car[i].x + (int)rnd(500) - 250, -700, 700);
        rank += R.car[i].pos > R.pos;
    }
    if (!R.over) {
        R.rank = rank;
        if (R.pos >= RC_GOAL) { R.over = 1; if (!R.best || R.t < R.best) R.best = R.t; }
    }
}
/* 後ろから見た車. w は幅. */
static void rc_car(int x, int y, int w, px_t c, int lean) {
    int h = w * 5 / 8, q = w / 5 + 1;
    if (w < 3) { c_fill(x - 1, y - 2, 3, 2, c); return; }
    c_fill(x - w / 2, y - h / 4, q, h / 4 + 1, C_BLACK);
    c_fill(x + w / 2 - q, y - h / 4, q, h / 4 + 1, C_BLACK);
    c_fill(x - w / 2, y - h * 5 / 8, w, h * 7 / 16, c);
    c_fill(x - w / 3 + lean, y - h, w * 2 / 3, h * 3 / 8 + 1, c);
    c_fill(x - w / 4 + lean, y - h * 7 / 8, w / 2, h / 4, RGB(40, 56, 80));
    c_fill(x - w / 2 + 1, y - h / 2, q, h / 8 + 1, C_YEL);
    c_fill(x + w / 2 - q - 1, y - h / 2, q, h / 8 + 1, C_YEL);
}
static void rc_time(char *b, int t) {
    int s = t / TICK_HZ, c = t % TICK_HZ * 10 / TICK_HZ;
    b[0] = '0' + s / 60 % 10; b[1] = ':'; b[2] = '0' + s % 60 / 10; b[3] = '0' + s % 10; b[4] = '.'; b[5] = '0' + c; b[6] = 0;
}
static void rc_draw(void) {
    static const px_t cc[4] = {RGB(72, 136, 240), RGB(248, 200, 64), RGB(112, 208, 112), RGB(208, 112, 224)};
    c_fill(0, 0, CW, 48, RGB(80, 160, 232));
    c_fill(0, 48, CW, 30, RGB(136, 196, 240));
    c_fill(0, 78, CW, RC_HZ - 78, RGB(196, 224, 244));
    int bg = R.bg / 4000;
    for (int i = -1; i < 7; i++) {
        int x = i * 64 - ((bg % 64) + 64) % 64, h = 14 + ((unsigned)(i + (bg >= 0 ? bg / 64 : (bg - 63) / 64)) * 7 & 15);
        for (int k = 0; k < h; k += 2) c_fill(x + k * 32 / h, RC_HZ - k - 2, 64 - k * 64 / h, 2, RGB(96, 136, 128));
    }
    /* 手前から奥へ中心をずらしていく */
    int cx = (160 << 8) - R.x * 24, dx = R.x * 24 / RC_ROWS;
    for (int r = RC_ROWS - 1; r >= 0; r--) {
        int z = RC_K / (r + 1), y = RC_HZ + r, hw = 4 + r * 150 / RC_ROWS, m = cx >> 8;
        int band = ((R.pos + z * 2) / 160) & 1, mark = ((R.pos + z * 2) / 80) & 1;
        R.cx[r] = m;
        R.hw[r] = hw;
        px_t grass = band ? RGB(72, 160, 72) : RGB(56, 144, 64), road = band ? RGB(104, 104, 112) : RGB(96, 96, 104);
        int goal = RC_GOAL - R.pos - z * 2;
        c_fill(0, y, CW, 1, grass);
        c_fill(m - hw - hw / 8 - 1, y, 2 * (hw + hw / 8 + 1), 1, band ? C_RED : C_WHITE);
        c_fill(m - hw, y, 2 * hw, 1, goal > -60 && goal < 60 ? C_WHITE : road);
        if (mark) {
            int w = hw / 32 + 1;
            c_fill(m - hw / 3 - w / 2, y, w, 1, C_WHITE);
            c_fill(m + hw / 3 - w / 2, y, w, 1, C_WHITE);
        }
        cx += dx;
        dx += rc_curve(R.pos + z * 2) * (z > 400 ? 400 : z) / 256;
    }
    /* 遠い車から描く */
    for (int far = 3200; far > 0; far -= 100)
        for (int i = 0; i < RC_CARS; i++) {
            int d = R.car[i].pos - R.pos + 134;
            if (d <= far - 100 || d > far || d < 134) continue;
            int r = clampi(RC_K * 2 / d - 1, 0, RC_ROWS - 1);
            rc_car(R.cx[r] + R.car[i].x * R.hw[r] / 1100, RC_HZ + r, R.hw[r] * 2 / 5, cc[R.car[i].col & 3], 0);
        }
    int lean = R.lean * 3;
    int shake = R.crash ? (R.crash & 1 ? 3 : -3) : absi(R.x) > 1000 && R.spd ? (R.pos & 1) * 2 : 0;
    rc_car(160 + shake, 232 - (R.spd > 20 && (R.pos & 2) ? 1 : 0), 60, RGB(232, 48, 48), lean);
    char b[8];
    c_fill(0, 0, CW, 20, C_INK);
    rc_time(b, R.t);
    c_text(8, 2, b, C_WHITE);
    c_text(80, 2, num(R.spd), C_YEL);
    c_text(108, 2, "km/h", C_GRAY);
    c_text(156, 2, "POS", C_GRAY);
    c_text(184, 2, num(R.rank), C_WHITE);
    c_text(192, 2, "/8", C_GRAY);
    c_fill(224, 8, 88, 4, C_GRAY);
    c_fill(224, 8, 88 * clampi(R.pos, 0, RC_GOAL) / RC_GOAL, 4, C_MINT);
    if (R.wait) c_banner(60, R.wait > 60 ? "3" : R.wait > 30 ? "2" : "1", C_YEL);
    else if (R.over) {
        char m[] = "GOAL!  POSITION 0";
        m[16] = '0' + R.rank;
        c_banner(52, m, C_YEL);
        rc_time(b, R.best);
        char n[] = "BEST ------  R: retry";
        memcpy(n + 5, b, 6);
        c_banner(78, n, C_WHITE);
    }
}
