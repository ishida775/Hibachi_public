/* エアホッケー. マレットはマウス (矢印 / WASD でも動く) で動かす. 7点先取.
 * 位置と速度は 1/256 画素. 1 tick を HK_SUB 回に分けて動かす. */
#define HK_SUB 8
#define HK_L (8 * 256)
#define HK_R (312 * 256)
#define HK_T (28 * 256)
#define HK_B (232 * 256)
#define HK_MID (160 * 256)
#define HK_CY (130 * 256)
#define HK_GOAL (36 * 256) /* ゴールの半分の幅 */
#define HK_PR (8 * 256)    /* パックの半径 */
#define HK_MR (14 * 256)   /* マレットの半径 */
#define HK_VMAX (11 * 256) /* 1 tick あたり */
static struct {
    int px, py, vx, vy;                      /* パック */
    struct { int x, y, vx, vy; } m[2];       /* マレット. 0 が自分 (左), 1 が CPU */
    int tx, ty;                              /* 自分のマレットの目標 */
    int score[2], wait, over, last, still, aim;
} K;

static int hk_sqrt(long v) {
    long r = 0, b = 1L << 40;
    while (b > v) b >>= 2;
    for (; b; b >>= 2) {
        if (v >= r + b) { v -= r + b; r = (r >> 1) + b; }
        else r >>= 1;
    }
    return r;
}
static void hk_serve(int side) { /* side 側の陣地にパックを置く */
    K.px = HK_MID + (side ? 40 : -40) * 256;
    K.py = HK_CY;
    K.vx = K.vy = 0;
    K.wait = 20;
    K.still = 0;
}
static void hk_start(void) {
    memset(&K, 0, sizeof(K));
    K.m[0].x = K.tx = 50 * 256;
    K.m[1].x = 270 * 256;
    K.m[0].y = K.m[1].y = K.ty = HK_CY;
    hk_serve(0);
}
/* マレット i を (x,y) に向けて1回分動かす. max は1回の最大. */
static void hk_move(int i, int x, int y, int max) {
    int lo = i ? HK_MID + 6 * 256 : HK_L + HK_MR, hi = i ? HK_R - HK_MR : HK_MID - 6 * 256;
    x = clampi(x, lo, hi);
    y = clampi(y, HK_T + HK_MR, HK_B - HK_MR);
    long dx = x - K.m[i].x, dy = y - K.m[i].y, d = hk_sqrt(dx * dx + dy * dy);
    if (d > max) { dx = dx * max / d; dy = dy * max / d; }
    K.m[i].vx = dx;
    K.m[i].vy = dy;
    K.m[i].x += dx;
    K.m[i].y += dy;
}
static void hk_cpu(void) {
    int x = 272 * 256, y = clampi(K.py, HK_CY - HK_GOAL, HK_CY + HK_GOAL), v = 5 * 256;
    if (K.px > HK_MID - 12 * 256 && K.vx > -600 && !K.wait) { /* 離れていくパックは追わずに戻る */
        if (K.px > K.m[1].x + 4 * 256) { /* 後ろに回られた: 自分のゴールへ打たないように回り込む */
            x = HK_R;
            y = K.py + (K.py > HK_CY ? -26 : 26) * 256;
            v = 7 * 256;
        } else if (K.vx < 5 * 256) { /* 遅いパックは打ちに行く. 狙いは打つたびに変える */
            x = K.px;
            y = K.py - K.aim * (K.m[1].x - K.px) / 512;
            v = 7 * 256;
        } else {
            y = K.py + K.vy * 4 + K.aim * 8; /* 少しずれるので,角度がつき,抜かれることもある */
            v = 5 * 256;
        }
    }
    hk_move(1, x, y, v / HK_SUB);
}
static void hk_hit(int i) {
    long dx = K.px - K.m[i].x, dy = K.py - K.m[i].y, r = HK_PR + HK_MR, d2 = dx * dx + dy * dy;
    if (d2 >= r * r) return;
    long d = hk_sqrt(d2);
    if (d == 0) { dx = i ? -1 : 1; d = 1; }
    K.px = K.m[i].x + dx * r / d;
    K.py = K.m[i].y + dy * r / d;
    /* マレットから見た速度を跳ね返す. マレットの速度は1回分なので tick あたりに直す. */
    long vn = ((K.vx - K.m[i].vx * HK_SUB) * dx + (K.vy - K.m[i].vy * HK_SUB) * dy) / d;
    if (vn < 0) {
        K.vx -= vn * 16 / 10 * dx / d;
        K.vy -= vn * 16 / 10 * dy / d;
        K.last = 4;
        K.aim = (int)rnd(440) - 220;
    }
}
static void hk_tick(void) {
    if (HIT(KEY_R) || (K.over && mouse_hit & 1)) { hk_start(); return; }
    if (K.last) K.last--;
    if (K.over) return;
    if (mouse_moved) { K.tx = mouse_x * 256; K.ty = mouse_y * 256; }
    int kx = (DOWN(KEY_RIGHT) || DOWN(KEY_D)) - (DOWN(KEY_LEFT) || DOWN(KEY_A));
    int ky = (DOWN(KEY_DOWN) || DOWN(KEY_S)) - (DOWN(KEY_UP) || DOWN(KEY_W));
    if (kx || ky) { K.tx = K.m[0].x + kx * 8 * 256; K.ty = K.m[0].y + ky * 8 * 256; }
    if (K.wait) K.wait--;
    for (int s = 0; s < HK_SUB; s++) {
        hk_move(0, K.tx, K.ty, 16 * 256 / HK_SUB);
        hk_cpu();
        if (K.wait) continue;
        K.px += K.vx / HK_SUB;
        K.py += K.vy / HK_SUB;
        hk_hit(0);
        hk_hit(1);
        K.vx = clampi(K.vx, -HK_VMAX, HK_VMAX);
        K.vy = clampi(K.vy, -HK_VMAX, HK_VMAX);
        if (K.py < HK_T + HK_PR) { K.py = HK_T + HK_PR; if (K.vy < 0) K.vy = -K.vy * 15 / 16; }
        if (K.py > HK_B - HK_PR) { K.py = HK_B - HK_PR; if (K.vy > 0) K.vy = -K.vy * 15 / 16; }
        if (absi(K.py - HK_CY) < HK_GOAL - HK_PR / 2) { /* ゴールの口 */
            int who = K.px > HK_R + HK_PR ? 0 : K.px < HK_L - HK_PR ? 1 : -1;
            if (who >= 0) {
                if (++K.score[who] >= 7) K.over = 1;
                hk_serve(!who); /* 取られた側から始める */
                return;
            }
        } else {
            if (K.px < HK_L + HK_PR) { K.px = HK_L + HK_PR; if (K.vx < 0) K.vx = -K.vx * 15 / 16; }
            if (K.px > HK_R - HK_PR) { K.px = HK_R - HK_PR; if (K.vx > 0) K.vx = -K.vx * 15 / 16; }
        }
    }
    K.vx -= K.vx / 96;
    K.vy -= K.vy / 96;
    /* 7秒動かなければ置き直す (隅で挟まったときなど) */
    K.still = absi(K.vx) + absi(K.vy) < 200 ? K.still + 1 : 0;
    if (K.still > 210) hk_serve(0);
}
static void hk_draw(void) {
    static const px_t col[2] = {RGB(232, 72, 72), RGB(56, 112, 224)};
    c_fill(0, 0, CW, CH, RGB(40, 48, 72));
    c_fill(4, 24, 312, 212, RGB(120, 132, 160));
    c_fill(8, 28, 304, 204, RGB(236, 244, 250));
    c_disc(160, 130, 30, RGB(224, 96, 96));
    c_disc(160, 130, 28, RGB(236, 244, 250));
    c_fill(159, 28, 2, 204, RGB(224, 96, 96));
    for (int i = 0; i < 2; i++) {
        c_fill(i ? 312 : 0, 94, 8, 72, C_INK);
        c_fill(i ? 310 : 8, 94, 2, 72, col[i]);
    }
    if (!K.over) {
        c_disc(K.px >> 8, K.py >> 8, 8, K.last ? RGB(255, 176, 32) : C_INK);
        c_disc(K.px >> 8, K.py >> 8, 5, RGB(64, 72, 96));
    }
    for (int i = 0; i < 2; i++) {
        int x = K.m[i].x >> 8, y = K.m[i].y >> 8;
        c_disc(x, y, 14, col[i]);
        c_disc(x, y, 10, col[i] >> 1 & 0x7bef);
        c_disc(x, y, 6, col[i]);
    }
    c_text(8, 4, "YOU", col[0] | RGB(0, 64, 64));
    c_text(128, 4, num(K.score[0]), C_WHITE);
    c_text(156, 4, "-", C_GRAY);
    c_text(184, 4, num(K.score[1]), C_WHITE);
    c_text(288, 4, "CPU", RGB(128, 176, 255));
    if (K.over) {
        c_banner(96, K.score[0] > K.score[1] ? "YOU WIN!" : "CPU WINS", C_YEL);
        c_banner(124, "Click or R: again", C_WHITE);
    }
}
