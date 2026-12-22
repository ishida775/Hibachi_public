/* ピンボール. 位置と速度は 1/256 画素. 1 tick を PB_SUB 回に分けて動かし,線分と円に当てる. */
#define PB_SUB 10
#define PB_R (4 * 256) /* 球の半径 */
#define PB_VMAX (3 * 256)
struct seg { short x0, y0, x1, y1; };
static const struct seg pwall[] = {
    {80, 40, 80, 178}, {80, 178, 112, 206}, /* 左の壁とアウトレーン */
    {212, 178, 180, 206}, {212, 56, 212, 232}, /* 右の壁 (発射レーンとの仕切り) */
    {228, 40, 228, 232}, {212, 228, 228, 228}, /* 発射レーン */
    {80, 40, 104, 14}, {104, 14, 202, 14}, {202, 14, 228, 40}, /* 上のアーチ */
    {98, 140, 98, 164}, {98, 164, 108, 172}, {98, 140, 110, 168}, /* 左のスリングショット */
    {194, 140, 194, 164}, {194, 164, 184, 172}, {194, 140, 182, 168}, /* 右のスリングショット */
};
#define PB_WALLS ((int)(sizeof(pwall) / sizeof(pwall[0])))
static const struct { short x, y, r, pts; } pbump[] = {{120, 72, 11, 100}, {172, 72, 11, 100}, {146, 108, 11, 200}, {146, 44, 7, 500}};
static const short ptarget[4][2] = {{84, 88}, {84, 108}, {206, 88}, {206, 108}}; /* 左右の的 (4x14) */
static struct {
    long x, y, vx, vy;
    int balls, score, best, over, power, lane, bonus;
    int lit[4], bump[4], ang[2]; /* ang: フリッパーの角度 -24(下)..24(上) */
    int still;
} P;

static long isqrtl(long v) {
    long r = 0, b = 1L << 40;
    while (b > v) b >>= 2;
    for (; b; b >>= 2) {
        if (v >= r + b) { v -= r + b; r = (r >> 1) + b; }
        else r >>= 1;
    }
    return r;
}
static void pb_ball(void) {
    P.x = 220 * 256;
    P.y = 222 * 256;
    P.vx = P.vy = 0;
    P.lane = 1;
    P.power = 0;
}
static void pb_start(void) {
    int best = P.best;
    memset(&P, 0, sizeof(P));
    P.best = best;
    P.balls = 3;
    P.ang[0] = P.ang[1] = -24;
    pb_ball();
}
static void pb_score(int n) {
    P.score += n;
    if (P.score > P.best) P.best = P.score;
}
/* 点 (cx,cy) から半径 rad の内側に球があれば押し出して跳ね返す. rest は反発 (/256), kick は足す速さ. */
static int pb_hit(long cx, long cy, long rad, int rest, int kick) {
    long dx = P.x - cx, dy = P.y - cy, d2 = dx * dx + dy * dy;
    if (d2 >= rad * rad) return 0;
    long d = isqrtl(d2);
    if (d == 0) { dy = -1; d = 1; }
    P.x = cx + dx * rad / d;
    P.y = cy + dy * rad / d;
    long vn = (P.vx * dx + P.vy * dy) / d;
    if (vn < 0 || kick) {
        long add = (vn < 0 ? -vn * (256 + rest) / 256 : 0) + kick;
        P.vx += dx * add / d;
        P.vy += dy * add / d;
    }
    return 1;
}
static int pb_seg(long x0, long y0, long x1, long y1, long rad, int rest, int kick) {
    long dx = x1 - x0, dy = y1 - y0, l2 = dx * dx + dy * dy;
    long t = (P.x - x0) * dx + (P.y - y0) * dy;
    if (t < 0) t = 0;
    if (t > l2) t = l2;
    t = t / (l2 / 1024 + 1);
    if (t > 1024) t = 1024;
    return pb_hit(x0 + dx * t / 1024, y0 + dy * t / 1024, rad, rest, kick);
}
/* フリッパーの先 (画素). 軸は (112,206) と (180,206). */
static void pb_tip(int i, int *x, int *y) {
    /* 角度 -24..24 に対する (cos,sin)*30 を2次で近似する */
    int a = P.ang[i], c = 30 - a * a * 5 / 576, s = a * 16 / 24;
    *x = i ? 180 - c : 112 + c;
    *y = 206 - s;
}
static void pb_sub(void) {
    P.vy += P.lane ? 3 : 1;
    P.vx = clampi(P.vx, -PB_VMAX, PB_VMAX);
    P.vy = clampi(P.vy, -PB_VMAX, PB_VMAX);
    P.x += P.vx;
    P.y += P.vy;
    /* 発射レーンから出たら,上の口をふさいで戻らないようにする. */
    if (P.lane && P.x < 208 * 256) P.lane = 0;
    if (!P.lane) pb_seg(212 * 256, 56 * 256, 228 * 256, 40 * 256, PB_R, 128, 0);
    for (int i = 0; i < PB_WALLS; i++) {
        const struct seg *s = &pwall[i];
        int sling = i == 11 || i == 14;
        if (pb_seg(s->x0 * 256, s->y0 * 256, s->x1 * 256, s->y1 * 256, PB_R, P.lane ? 60 : 110, sling ? 220 : 0) && sling) pb_score(10);
    }
    for (int i = 0; i < 4; i++)
        if (pb_hit(pbump[i].x * 256, pbump[i].y * 256, pbump[i].r * 256 + PB_R, 200, 260)) { pb_score(pbump[i].pts); P.bump[i] = 4; }
    for (int i = 0; i < 4; i++) {
        long tx = ptarget[i][0] * 256, ty = ptarget[i][1] * 256;
        if (pb_seg(tx, ty, tx, ty + 14 * 256, PB_R + 512, 160, 0) && !P.lit[i]) { P.lit[i] = 1; pb_score(250); }
    }
    if (P.lit[0] && P.lit[1] && P.lit[2] && P.lit[3]) { memset(P.lit, 0, sizeof(P.lit)); pb_score(3000); P.bonus = 45; }
}
static void pb_tick(void) {
    if (HIT(KEY_R) || (P.over && mouse_hit & 1)) { pb_start(); return; }
    if (P.over) return;
    int want[2] = {DOWN(KEY_LEFT) || DOWN(KEY_A) || DOWN(KEY_Z) || DOWN(KEY_LEFTSHIFT),
                   DOWN(KEY_RIGHT) || DOWN(KEY_D) || DOWN(KEY_SLASH) || DOWN(KEY_RIGHTSHIFT)};
    /* マウス: 左右のボタンがフリッパー. 発射前は左ボタンでためる. */
    if (!P.lane) { want[0] |= mouse_down & 1; want[1] |= mouse_down >> 1 & 1; }
    for (int i = 0; i < 4; i++) if (P.bump[i]) P.bump[i]--;
    if (P.bonus) P.bonus--;
    /* 発射: Space (か下) を押している間ためて,離すと打つ. */
    int ready = P.lane && P.y > 216 * 256 && absi(P.vy) < 128;
    if (ready && (DOWN(KEY_SPACE) || DOWN(KEY_DOWN) || mouse_down & 1)) { if (P.power < 30) P.power += 1; }
    else if (P.power) { if (ready) P.vy = -(520 + P.power * 8); P.power = 0; }
    /* 盤を揺らす */
    if (HIT(KEY_UP) || HIT(KEY_W)) { P.vx += rnd(2) ? 60 : -60; P.vy -= 60; }
    for (int s = 0; s < PB_SUB; s++) {
        pb_sub();
        for (int i = 0; i < 2; i++) {
            int old = P.ang[i], tx, ty;
            P.ang[i] = clampi(old + (want[i] ? 4 : -3), -24, 24);
            pb_tip(i, &tx, &ty);
            int up = P.ang[i] > old;
            long px = i ? 180 * 256 : 112 * 256;
            /* 振り上げているフリッパーは球を打つ. 軸から遠いほど強い. */
            int far = clampi(absi((int)(P.x - px)) / 256, 0, 30);
            pb_seg(px, 206 * 256, tx * 256, ty * 256, PB_R + 2 * 256, 60, up ? 40 + far * 11 : 0);
        }
    }
    /* どこかに乗って止まった球を動かす */
    P.still = !P.lane && absi(P.vx) + absi(P.vy) < 24 ? P.still + 1 : 0;
    if (P.still > 45 && !want[0] && !want[1]) { P.vx += rnd(2) ? 90 : -90; P.vy -= 60; P.still = 0; }
    if (P.y > 246 * 256 || P.y < -20 * 256 || P.x < 60 * 256 || P.x > 250 * 256) {
        if (P.y <= 246 * 256) { pb_ball(); return; } /* 念のため: 盤の外に出たら打ち直し */
        if (--P.balls <= 0) P.over = 1;
        else pb_ball();
    }
}
static void pb_draw(void) {
    c_fill(0, 0, CW, CH, RGB(20, 16, 40));
    c_fill(76, 10, 156, 230, RGB(24, 60, 72));
    for (int i = 0; i < 12; i++) c_fill(84 + (i * 53) % 122, 20 + (i * 71) % 190, 2, 2, RGB(56, 108, 120));
    for (int i = 0; i < PB_WALLS; i++)
        c_line(pwall[i].x0, pwall[i].y0, pwall[i].x1, pwall[i].y1, 3, i >= 9 ? RGB(240, 120, 160) : RGB(200, 212, 224));
    for (int i = 0; i < 4; i++) {
        c_fill(ptarget[i][0] - 2, ptarget[i][1], 4, 14, P.lit[i] ? C_YEL : RGB(88, 96, 112));
        c_disc(pbump[i].x, pbump[i].y, pbump[i].r, P.bump[i] ? C_WHITE : C_RED);
        c_disc(pbump[i].x, pbump[i].y, pbump[i].r - 4, P.bump[i] ? C_YEL : RGB(255, 200, 200));
    }
    for (int i = 0; i < 2; i++) {
        int tx, ty, px = i ? 180 : 112;
        pb_tip(i, &tx, &ty);
        c_line(px, 206, tx, ty, 5, C_MINT);
        c_disc(px, 206, 4, C_WHITE);
    }
    c_fill(217, 227 + P.power / 5, 7, 12, C_GRAY);
    if (!P.over) { c_disc(P.x >> 8, P.y >> 8, 4, RGB(224, 228, 236)); c_fill((P.x >> 8) - 2, (P.y >> 8) - 2, 2, 2, C_WHITE); }
    c_text(4, 12, "PINBALL", C_MINT);
    c_text(4, 44, "SCORE", C_GRAY);
    c_text(4, 60, num(P.score), C_WHITE);
    c_text(4, 88, "BEST", C_GRAY);
    c_text(4, 104, num(P.best), C_WHITE);
    c_text(4, 132, "BALL", C_GRAY);
    for (int i = 0; i < P.balls; i++) c_disc(10 + 14 * i, 156, 4, C_WHITE);
    c_text(240, 44, "SPACE", C_WHITE);
    c_text(240, 60, "launch", C_GRAY);
    c_text(240, 92, "<-  ->", C_WHITE);
    c_text(240, 108, "flippers", C_GRAY);
    if (P.bonus) c_banner(120, "TARGET BONUS 3000", C_YEL);
    if (P.over) { c_banner(96, "GAME OVER", C_RED); c_banner(120, "R: retry", C_WHITE); }
}
