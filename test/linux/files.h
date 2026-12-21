/* Files: エクスプローラーと,ファイルの中身を見る View. gui.c から読み込む.
 * マウス: クリックで選び,ダブルクリックで開く. ホイールと右端のバーで送る.
 * キー  : 上下 選ぶ  Enter 開く  BackSpace 上の階層  Delete 消す  N 新しいフォルダ  R 名前の変更 */
#define FL_ROWS 10
#define FL_MAX 256
#define FL_Y (TB + 58) /* 一覧の上端 */
#define FL_BTN 64
static const char *const fl_btn[] = {"Up", "Open", "New dir", "Rename", "Delete"};
static struct { char name[64]; char dir; long size; } fl[FL_MAX], fl_tmp;
static char fl_path[256] = "/", fl_msg[80], fl_in[60];
static int fl_n, fl_sel, fl_top, fl_mode, fl_inn; /* fl_mode: 0 通常 'n' 新しいフォルダの名前 'r' 新しい名前 'd' 削除の確認 */
static long fl_click;                             /* 前のクリックの時刻 */

static void fl_say(const char *a, const char *b) {
    strlcpy(fl_msg, a, sizeof(fl_msg));
    strlcat(fl_msg, b, sizeof(fl_msg));
}
static const char *fl_err(long e) {
    e = -e;
    return e == ENOENT ? "not found" : e == EEXIST ? "already exists" : e == ENOTEMPTY ? "folder is not empty"
         : e == EACCES || e == EPERM ? "not permitted" : e == EBUSY ? "in use" : e == ENOSPC ? "disk full" : "failed";
}
/* 今のフォルダの中の name の絶対パス. 長すぎれば 0. */
static int fl_full(char *o, int sz, const char *name) {
    strlcpy(o, fl_path, sz);
    if (fl_path[1]) strlcat(o, "/", sz);
    return strlcat(o, name, sz) < (size_t)sz;
}
static void fl_show(void) { /* 選んだ行が見えるようにする */
    if (fl_sel >= fl_n) fl_sel = fl_n - 1;
    if (fl_sel < 0) fl_sel = 0;
    if (fl_top > fl_sel) fl_top = fl_sel;
    if (fl_top < fl_sel - FL_ROWS + 1) fl_top = fl_sel - FL_ROWS + 1;
}
/* 一覧を読み直す. keep の名前があれば選ぶ. */
static void fl_load(const char *keep) {
    static char buf[4096];
    char want[64], p[320];
    int fd, r;
    strlcpy(want, keep ? keep : "", sizeof(want));
    fl_n = 0;
    while ((fd = open(fl_path, O_RDONLY | O_DIRECTORY)) < 0 && fl_path[1]) { /* 消えていたら上へ */
        *strrchr(fl_path, '/') = 0;
        if (!fl_path[0]) strcpy(fl_path, "/");
    }
    if (fd < 0) return;
    while ((r = getdents64(fd, (void *)buf, sizeof(buf))) > 0)
        for (int o = 0; o < r;) {
            struct linux_dirent64 *e = (void *)(buf + o);
            struct statx s;
            o += e->d_reclen;
            if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..") || strlen(e->d_name) > 63 || fl_n == FL_MAX) continue;
            strcpy(fl[fl_n].name, e->d_name);
            fl[fl_n].dir = 0;
            fl[fl_n].size = -1; /* 普通のファイルでない */
            if (fl_full(p, sizeof(p), e->d_name) && statx(AT_FDCWD, p, 0, STATX_BASIC_STATS, &s) == 0) {
                fl[fl_n].dir = S_ISDIR(s.stx_mode);
                if (S_ISREG(s.stx_mode)) fl[fl_n].size = s.stx_size;
            }
            fl_n++;
        }
    close(fd);
    for (int i = 1; i < fl_n; i++) { /* フォルダが先,その中は名前順 */
        int j = i;
        fl_tmp = fl[i];
        for (; j > 0 && (fl[j - 1].dir != fl_tmp.dir ? fl_tmp.dir : strcmp(fl[j - 1].name, fl_tmp.name) > 0); j--) fl[j] = fl[j - 1];
        fl[j] = fl_tmp;
    }
    for (int i = 0; i < fl_n; i++) if (!strcmp(fl[i].name, want)) fl_sel = i;
    fl_show();
}
static void fl_reload(void) {
    char keep[64] = "";
    if (fl_sel < fl_n) strcpy(keep, fl[fl_sel].name);
    fl_load(keep);
}

/* ---------------- View ---------------- */
#define VW_ROWS 18
#define VW_COLS 64
static char vw_buf[65536], vw_name[80] = "View";
static int vw_n, vw_top, vw_hex, vw_total, vw_cut;

/* 1行を (row 行目に) 描く代わりに, draw が 0 なら行数だけ数える. */
static int vw_walk(int draw) {
    int row = 0, col = 0;
    if (vw_hex) {
        row = (vw_n + 11) / 12;
        for (int k = 0; draw && k < VW_ROWS && vw_top + k < row; k++) {
            char l[VW_COLS + 1], *p = l + 8;
            int o = (vw_top + k) * 12;
            put_hex32(l, o);
            for (int i = 0; i < 12; i++) {
                char h[8];
                int in = o + i < vw_n;
                put_hex32(h, in ? (unsigned char)vw_buf[o + i] : 0);
                *p++ = ' ';
                *p++ = in ? h[6] : ' ';
                *p++ = in ? h[7] : ' ';
            }
            *p++ = ' ';
            for (int i = 0; i < 12 && o + i < vw_n; i++) *p++ = vw_buf[o + i] >= 32 && vw_buf[o + i] < 127 ? vw_buf[o + i] : '.';
            *p = 0;
            draw_text(8, TB + 4 + 16 * k, l, INK, 1);
        }
        return row;
    }
    for (int i = 0; i < vw_n; i++) {
        unsigned char c = vw_buf[i];
        if (c == '\n') { row++; col = 0; continue; }
        if (c == '\r') continue;
        if (c == '\t') { col = (col + 8) & ~7; continue; }
        if (col >= VW_COLS) { row++; col = 0; }
        if (draw && row >= vw_top && row < vw_top + VW_ROWS) draw_char(8 + 8 * col, TB + 4 + 16 * (row - vw_top), c < 32 || c > 126 ? '?' : c, INK, 1);
        if (draw && row >= vw_top + VW_ROWS) return row;
        col++;
    }
    return row + (col > 0);
}
static void vw_scroll(int d) {
    vw_top = clampi(vw_top + d, 0, vw_total > VW_ROWS ? vw_total - VW_ROWS : 0);
    redraw(VIEW);
}
static void vw_open(const char *path, const char *name) {
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    long r = 0;
    if (fd < 0) { fl_say("Cannot open: ", fl_err(-errno)); return; }
    vw_n = vw_hex = vw_top = 0;
    while (vw_n < (int)sizeof(vw_buf) && (r = read(fd, vw_buf + vw_n, sizeof(vw_buf) - vw_n)) > 0) vw_n += r;
    close(fd);
    if (!vw_n && r < 0) { fl_say("Cannot read: ", name); return; }
    for (int i = 0; i < vw_n && i < 512; i++) if (!vw_buf[i]) vw_hex = 1;
    vw_cut = vw_n == sizeof(vw_buf);
    vw_total = vw_walk(0);
    strlcpy(vw_name, name, sizeof(vw_name) - 16);
    if (vw_cut) strlcat(vw_name, " (first 64 KB)", sizeof(vw_name));
    open_win(VIEW);
}
/* 右端のバー. 一覧と View で共通. */
static void scroll_bar(int x, int y, int h, int top, int rows, int total) {
    fill(x, y, 14, h, 0xce59);
    if (total <= rows) return;
    int len = h * rows / total;
    if (len < 16) len = 16;
    fill(x + 2, y + (h - len) * top / (total - rows), 10, len, BLUE);
}
/* バーを押したとき: つまみより上なら -1, 下なら 1 */
static int bar_side(int y, int h, int top, int rows, int total) {
    int len = total > rows ? h * rows / total : h;
    if (len < 16) len = 16;
    int at = total > rows ? (h - len) * top / (total - rows) : 0;
    return y < at ? -1 : y >= at + len;
}
static void vw_draw(void) {
    vw_walk(1);
    if (!vw_n) draw_text(8, TB + 4, "(empty)", DIM, 1);
    scroll_bar(tw - 18, TB + 4, VW_ROWS * 16, vw_top, VW_ROWS, vw_total);
}
static void vw_press(int x, int y) {
    if (x >= win[VIEW].w - 18 && y >= 4 && y < 4 + VW_ROWS * 16)
        vw_scroll(bar_side(y - 4, VW_ROWS * 16, vw_top, VW_ROWS, vw_total) * (VW_ROWS - 1));
}
static void vw_key(int code) {
    int d = code == KEY_UP ? -1 : code == KEY_DOWN ? 1 : code == KEY_PAGEUP ? 1 - VW_ROWS
          : code == KEY_PAGEDOWN || code == KEY_SPACE ? VW_ROWS - 1 : code == KEY_HOME ? -vw_total : code == KEY_END ? vw_total : 0;
    if (d) vw_scroll(d);
}

/* ---------------- Files ---------------- */
static void fl_draw(void) {
    char *s;
    for (int i = 0; i < 5; i++) {
        fill(8 + (FL_BTN + 6) * i, TB + 6, FL_BTN, 22, i == 4 && fl_mode == 'd' ? 0xc186 : BLUE);
        draw_text(8 + (FL_BTN + 6) * i + (FL_BTN - 8 * (int)strlen(fl_btn[i])) / 2, TB + 9, fl_btn[i], PAPER, 1);
    }
    /* 長いパスは終わりの方を出す */
    s = fl_path + (strlen(fl_path) > 44 ? strlen(fl_path) - 44 : 0);
    draw_text(12, TB + 35, s, DIM, 1);
    fill(8, FL_Y - 2, tw - 16, FL_ROWS * 20 + 4, 0xffff);
    for (int k = 0; k < FL_ROWS && fl_top + k < fl_n; k++) {
        int i = fl_top + k, y = FL_Y + 20 * k;
        char n[36];
        if (i == fl_sel) fill(8, y, tw - 34, 20, MINT);
        if (fl[i].dir) { fill(14, y + 4, 7, 3, 0xfd20); fill(14, y + 6, 16, 10, 0xfe68); }
        else { fill(16, y + 3, 12, 14, DIM); fill(17, y + 4, 10, 12, 0xffff); fill(19, y + 7, 6, 1, DIM); fill(19, y + 10, 6, 1, DIM); }
        strlcpy(n, fl[i].name, sizeof(n) - 2);
        if (strlen(fl[i].name) > sizeof(n) - 3) strlcat(n, "~", sizeof(n));
        draw_text(38, y + 2, n, INK, 1);
        s = fl[i].dir ? "folder" : fl[i].size < 0 ? "device" : itoa(fl[i].size);
        draw_text(tw - 34 - 8 * (int)strlen(s), y + 2, s, DIM, 1);
    }
    if (!fl_n) draw_text(14, FL_Y + 2, "(empty folder)", DIM, 1);
    scroll_bar(tw - 22, FL_Y, FL_ROWS * 20, fl_top, FL_ROWS, fl_n);
    int y = th - 22;
    if (fl_mode == 'n' || fl_mode == 'r') {
        fill(8, y - 1, tw - 16, 20, 0xffff);
        int x = draw_text(12, y + 1, fl_mode == 'n' ? "Folder name: " : "New name: ", DIM, 1);
        x = draw_text(x, y + 1, fl_in + (fl_inn > 32 ? fl_inn - 32 : 0), INK, 1);
        draw_char(x, y + 1, '_', DIM, 1);
    } else if (fl_msg[0]) draw_text(12, y + 1, fl_msg, 0xc186, 1);
    else { s = itoa(fl_n); draw_text(draw_text(12, y + 1, s, DIM, 1), y + 1, " items", DIM, 1); }
}
static void fl_up(void) {
    char last[64];
    char *s = strrchr(fl_path, '/');
    if (!fl_path[1]) return;
    strlcpy(last, s + 1, sizeof(last));
    if (s == fl_path) s++;
    *s = 0;
    fl_sel = fl_top = 0;
    fl_load(last);
}
static void fl_open(void) {
    char p[320];
    if (fl_sel >= fl_n) return;
    if (!fl_full(p, sizeof(p), fl[fl_sel].name) || strlen(p) >= sizeof(fl_path)) { fl_say("Path is too long", ""); return; }
    if (fl[fl_sel].dir) {
        int fd = open(p, O_RDONLY | O_DIRECTORY);
        if (fd < 0) { fl_say("Cannot open: ", fl_err(-errno)); return; }
        close(fd);
        strcpy(fl_path, p);
        fl_sel = fl_top = 0;
        fl_load(0);
    } else if (fl[fl_sel].size < 0) fl_say("Not a regular file", ""); /* 端末などを読むと止まるので開かない */
    else vw_open(p, fl[fl_sel].name);
}
static void fl_delete(void) {
    char p[320];
    if (!fl_full(p, sizeof(p), fl[fl_sel].name)) return;
    long e = my_syscall3(__NR_unlinkat, AT_FDCWD, p, fl[fl_sel].dir ? AT_REMOVEDIR : 0);
    if (e < 0) fl_say("Cannot delete: ", fl_err(e)); else fl_say("Deleted ", fl[fl_sel].name);
    fl_reload();
}
static void fl_enter(void) { /* 入力した名前で実行する */
    char p[320], q[320], name[60];
    long e;
    int mode = fl_mode;
    fl_mode = 0;
    if (!fl_inn) return;
    strcpy(name, fl_in);
    if (strchr(name, '/') || !strcmp(name, ".") || !strcmp(name, "..")) { fl_say("Bad name", ""); return; }
    if (!fl_full(p, sizeof(p), name)) return;
    if (mode == 'n') e = my_syscall3(__NR_mkdirat, AT_FDCWD, p, 0755);
    else {
        if (!strcmp(name, fl[fl_sel].name) || !fl_full(q, sizeof(q), fl[fl_sel].name)) return;
        e = my_syscall5(__NR_renameat2, AT_FDCWD, q, AT_FDCWD, p, 1); /* RENAME_NOREPLACE: 同じ名前は上書きしない */
    }
    if (e < 0) fl_say(mode == 'n' ? "Cannot create: " : "Cannot rename: ", fl_err(e));
    fl_load(e < 0 && mode == 'r' ? fl[fl_sel].name : name);
}
static void fl_button(int i) { /* fl_btn の番号 */
    int sure = i == 4 && fl_mode == 'd';
    fl_msg[0] = fl_mode = 0;
    if (i == 0) fl_up();
    else if (i == 2) { fl_mode = 'n'; fl_inn = 0; fl_in[0] = 0; }
    else if (fl_sel >= fl_n) ;
    else if (i == 1) fl_open();
    else if (i == 3) { fl_mode = 'r'; strlcpy(fl_in, fl[fl_sel].name, sizeof(fl_in)); fl_inn = strlen(fl_in); }
    else if (sure) fl_delete();
    else { fl_mode = 'd'; fl_say("Press Delete again: ", fl[fl_sel].name); }
    redraw(FILES);
}
static void fl_scroll(int d) {
    fl_top = clampi(fl_top + d, 0, fl_n > FL_ROWS ? fl_n - FL_ROWS : 0);
    redraw(FILES);
}
static void fl_press(int x, int y) { /* 題名の帯の下からの位置 */
    int w = win[FILES].w, r = (y - (FL_Y - TB)) / 20;
    if (y >= 6 && y < 28 && x >= 8 && (x - 8) % (FL_BTN + 6) < FL_BTN && (x - 8) / (FL_BTN + 6) < 5) {
        fl_button((x - 8) / (FL_BTN + 6));
        return;
    }
    if (y < FL_Y - TB || r >= FL_ROWS) return;
    if (x >= w - 22 && x < w - 8) { fl_scroll(bar_side(y - (FL_Y - TB), FL_ROWS * 20, fl_top, FL_ROWS, fl_n) * (FL_ROWS - 1)); return; }
    if (x < 8 || x >= w - 22 || fl_top + r >= fl_n) return;
    long t = now_us();
    int again = fl_top + r == fl_sel && (!live || (fl_click && t - fl_click < 600000));
    fl_msg[0] = fl_mode = 0;
    fl_sel = fl_top + r;
    fl_click = again ? 0 : t;
    if (again) fl_open();
    redraw(FILES);
}
static void fl_key(int code, char c) {
    if (fl_mode == 'n' || fl_mode == 'r') {
        if (code == KEY_ENTER || code == KEY_KPENTER) fl_enter();
        else if (code == KEY_BACKSPACE) { if (fl_inn) fl_in[--fl_inn] = 0; }
        else if (c && fl_inn < (int)sizeof(fl_in) - 1) { fl_in[fl_inn++] = c; fl_in[fl_inn] = 0; }
    } else if (code == KEY_DELETE) { fl_button(4); return; }
    else {
        fl_msg[0] = fl_mode = 0;
        if (code == KEY_UP || code == KEY_DOWN) { fl_sel += code == KEY_UP ? -1 : 1; fl_show(); }
        else if (code == KEY_PAGEUP || code == KEY_PAGEDOWN) { fl_sel += code == KEY_PAGEUP ? -FL_ROWS : FL_ROWS; fl_show(); }
        else if (code == KEY_ENTER || code == KEY_KPENTER) fl_open();
        else if (code == KEY_BACKSPACE) fl_up();
        else if (code == KEY_N) { fl_button(2); return; }
        else if (code == KEY_R) { fl_button(3); return; }
    }
    redraw(FILES);
}
