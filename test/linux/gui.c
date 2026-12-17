/* Linux fbdev desktop. Commands arrive on the SBI console, one per line. */
#include "font_8x16.h"

#define W 640
#define H 480
#define KDSETMODE 0x4B3A
#define KD_GRAPHICS 1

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

static void render(void) {
    wallpaper();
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
    }
    panel(84,404,472,54,INK);
    for (int i=0; i<4; i++) {
        int x=92+114*i;
        panel(x,412,110,38,i==app ? MINT : 0x29aa);
        draw_char(x+10,423,'0'+i,i==app ? INK : MINT,1);
        draw_text(x+28,423,apps[i],i==app ? INK : PAPER,1);
    }
}

static void command(char *s) {
    if (!*s) return;
    if (s[0]>='0' && s[0]<='3' && !s[1]) app=s[0]-'0';
    else if (app==NOTES) {
        if (!strcmp(s,":clear")) { rows=0; return; }
        if (rows==6) {
            for (int i=1; i<6; i++) strcpy(notes[i-1],notes[i]);
            rows--;
        }
        strcpy(notes[rows++],s);
    }
}

static void present(void) {
    int fd = open("/dev/fb0", O_WRONLY);
    if (fd < 0) {
        put_str(1, "HIBACHI GUI FAILED open\n");
        for (;;) sleep(1000);
    }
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

    close(fd);
    unsigned int hash = 2166136261u;
    for (int i = 0; i < W * H; i++) {
        hash ^= fb[i];
        hash *= 16777619u;
    }
    char msg[] = "HIBACHI GUI drawn hash=XXXXXXXX\n";
    put_hex32(msg + 23, hash);
    put_str(1, msg);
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
    for (;;) {
        render();
        present();
        char line[40], c;
        int n=0;
        for (;;) {
            if (read(0,&c,1)!=1) { sleep(1); continue; }
            if (c=='\n' || c=='\r') break;
            if (c>=32 && c<=126 && n<39) line[n++]=c;
        }
        line[n]=0;
        command(line);
    }
}
