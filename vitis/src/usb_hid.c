// KV260 USB0 (DWC3 host / xHCI), USB5744 の USB2 側、直結の Boot HID。
// A53 standalone、恒等マップ、D-cache 無効。割り込みを使わず event ring をポーリングする。
#include "usb_hid.h"
#include "hid_report.h"
#include "sleep.h"
#include "xiicps.h"
#include "xil_io.h"
#include "xil_printf.h"
#include "xparameters.h"

#define BASE 0xfe200000UL
#define REG(a) (*(volatile uint32_t *)(uintptr_t)(a))
#define DMA(p) ((uintptr_t)(p))
#define BIT(n) (1u << (n))
#define TYPE(n) ((n) << 10)
#define ALIGNED __attribute__((aligned(64)))
#define SLOTS 8
#define ENDPOINTS 10
#define N 64
#define REQUEST_PIN (78 + 19)
#define ACK BIT(12)

typedef struct {
    uint32_t lo, hi, len, ctl;
} Trb;
typedef struct {
    // 1 KiB のセグメントが xHCI の 64 KiB 境界をまたがないようにする。
    Trb entries[N] __attribute__((aligned(1024)));
    unsigned pos, cycle;
} Ring;
typedef struct {
    Ring ring;
    uint8_t data[64] ALIGNED, prev[8];
    unsigned slot, dci, protocol, mps;
} Input;

static XGpioPs *io;
static uintptr_t op, db, ir;
static unsigned stride, slots, root, hub, ports, evpos, cycle, failed;
static unsigned child[16];
static Ring commands, control[SLOTS + 1];
static Input inputs[ENDPOINTS];
static volatile Trb events[N] __attribute__((aligned(1024)));
static Trb erst ALIGNED;
static uint64_t dcbaa[SLOTS + 1] ALIGNED, scratch[16] ALIGNED;
static uint8_t pages[16][4096] __attribute__((aligned(4096)));
static uint32_t output[SLOTS + 1][32 * 16] ALIGNED, input[33 * 16] ALIGNED;
static uint8_t buf[1024] __attribute__((aligned(1024)));
static uint64_t next_scan;
static unsigned scan_port;
static inline void fence(void) { __asm__ volatile("dsb sy" ::: "memory"); }
static uint64_t now(void) {
    uint64_t v;
    __asm__ volatile("mrs %0, cntpct_el0" : "=r"(v));
    return v;
}
static uint64_t hz(void) {
    uint64_t v;
    __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(v));
    return v;
}

// PL が FIFO に入れたことを確認してから次のワードを送る。
static unsigned token;
static uint32_t queue[256];
static unsigned head, tail;
static void send_pending(void) {
    if (head == tail || !!(XGpioPs_Read(io, 3) & ACK) != token)
        return;
    XGpioPs_Write(io, 4, queue[head++ & 255]);
    fence();
    token ^= 1;
    XGpioPs_WritePin(io, REQUEST_PIN, token);
}
static void emit(uint32_t word) {
    send_pending();
    if (tail - head < 256)
        queue[tail++ & 255] = word;
}

// xHCI ring: 最後の Link TRB で cycle を反転。制御語を最後に公開する。
static void init_ring(Ring *r) {
    memset(r, 0, sizeof(*r));
    r->cycle = 1;
}
static void write_trb(volatile Trb *t, uint64_t p, uint32_t len, uint32_t ctl) {
    t->lo = p;
    t->hi = p >> 32;
    t->len = len;
    fence();
    t->ctl = ctl;
}
static void put(Ring *r, uint64_t p, uint32_t len, uint32_t ctl) {
    write_trb(&r->entries[r->pos++], p, len, ctl | r->cycle);
    if (r->pos == N - 1) {
        write_trb(&r->entries[N - 1], DMA(r->entries), 0, TYPE(6) | BIT(1) | r->cycle);
        r->pos = 0;
        r->cycle ^= 1;
    }
}
static void doorbell(unsigned slot, unsigned endpoint) {
    fence();
    REG(db + slot * 4) = endpoint;
}
static void reg64(uintptr_t addr, uint64_t val) {
    REG(addr) = val;
    REG(addr + 4) = val >> 32;
}
static void arm(Input *e) {
    put(&e->ring, DMA(e->data), e->mps, TYPE(1) | BIT(5) | BIT(2));
    doorbell(e->slot, e->dci);
}
static unsigned event(Trb *t) {
    if ((events[evpos].ctl & 1) != cycle)
        return 0;
    fence();
    *t = events[evpos];
    if (++evpos == N) {
        evpos = 0;
        cycle ^= 1;
    }
    reg64(ir + 24, DMA(&events[evpos]) | 8);
    unsigned type = (t->ctl >> 10) & 63, slot = t->ctl >> 24, ep = (t->ctl >> 16) & 31;
    if (type == 32 && ep > 1 && slot) {
        for (unsigned i = 0; i < ENDPOINTS; i++) {
            Input *e = &inputs[i];
            if (e->slot != slot || e->dci != ep)
                continue;
            unsigned cc = t->len >> 24, left = t->len & 0xffffff;
            if ((cc == 1 || cc == 13) && left <= e->mps) {
                hid_report(e->protocol, e->prev, e->data, e->mps - left, emit);
                arm(e);
            } else {
                xil_printf("USB: interrupt transfer error slot=%u ep=%u cc=%u\r\n",slot,ep,cc);
            }
            break;
        }
    }
    return type;
}
// コマンドと EP0 は直列化。他の HID 転送の完了も待ち時間中に処理する。
static int wait_event(unsigned kind, unsigned slot) {
    uint64_t limit = now() + hz() / 2;
    do {
        Trb e;
        if (event(&e) != kind)
            continue;
        if (kind == 32 && ((e.ctl >> 24) != slot || ((e.ctl >> 16) & 31) != 1))
            continue;
        unsigned cc = e.len >> 24;
        if (kind == 32 && cc == 13)
            continue;
        if (cc != 1) {
            xil_printf("USB: completion=%u slot=%u\r\n", cc, e.ctl >> 24);
            return -1;
        }
        return e.ctl >> 24;
    } while (now() < limit);
    xil_printf("USB: timeout type=%u slot=%u\r\n", kind, slot);
    failed = 1; // DMA中かもしれないバッファを再利用しない
    return -1;
}
static int command(unsigned kind, unsigned slot, uint64_t arg) {
    if (failed)
        return -1;
    put(&commands, arg, 0, TYPE(kind) | (slot << 24));
    doorbell(0, 0);
    return wait_event(33, 0);
}
static int request(unsigned slot, unsigned bm, unsigned req, unsigned value, unsigned index,
                   unsigned len) {
    if (failed || len > sizeof(buf))
        return -1;
    Ring *r = &control[slot];
    uint64_t setup = bm | (req << 8) | (value << 16) | ((uint64_t)index << 32) | ((uint64_t)len << 48);
    memset(buf, 0, sizeof(buf));
    put(r, setup, 8, TYPE(2) | BIT(6) | (len ? 3u << 16 : 0));
    if (len)
        put(r, DMA(buf), len, TYPE(3) | BIT(16));
    put(r, 0, 0, TYPE(4) | BIT(5) | (len ? 0 : BIT(16)));
    doorbell(slot, 1);
    return wait_event(32, slot);
}
static unsigned le16(const uint8_t *p) { return p[0] | (p[1] << 8); }
static uint32_t *context(unsigned n) { return &input[n * stride]; }
static void endpoint(unsigned dci, Ring *ring, unsigned packet, unsigned interval) {
    uint32_t *ep = context(1 + dci);
    init_ring(ring);
    ep[0] = interval << 16;
    ep[1] = (packet << 16) | ((dci == 1 ? 4 : 7) << 3) | (3 << 1);
    ep[2] = (uint32_t)DMA(ring->entries) | 1;
    ep[3] = DMA(ring->entries) >> 32;
    ep[4] = dci == 1 ? 8 : (packet << 16) | packet;
}
static void reuse_slot(unsigned s) {
    memset(input, 0, sizeof(input));
    input[1] = 1;
    memcpy(context(1), output[s], 12);
}
static int address_device(unsigned s, unsigned port, unsigned speed) {
    memset(output[s], 0, sizeof(output[s]));
    dcbaa[s] = DMA(output[s]);
    memset(input, 0, sizeof(input));
    input[1] = 3;
    uint32_t *sc = context(1);
    sc[0] = BIT(27) | (speed << 20) | port;
    sc[1] = root << 16;
    if (port && speed != 3)
        sc[2] = hub | (port << 8);
    unsigned packet = speed == 3 ? 64 : 8;
    endpoint(1, &control[s], packet, 0);
    if (command(11, s, DMA(input)) < 0)
        return -1;
    usleep(3000);
    if (request(s, 128, 6, 0x100, 0, 8) < 0 || buf[1] != 1)
        return -1;
    if (buf[7] != packet) {
        unsigned m = buf[7];
        if (m != 8 && m != 16 && m != 32 && m != 64)
            return -1;
        memset(input, 0, sizeof(input));
        input[1] = 2;
        memcpy(context(2), output[s] + stride, stride * 4);
        context(2)[1] = (context(2)[1] & 65535) | (m << 16);
        if (command(13, s, DMA(input)) < 0)
            return -1;
    }
    return 0;
}
static int configuration(unsigned s) {
    if (request(s, 128, 6, 0x200, 0, 9) < 0 || buf[1] != 2)
        return -1;
    unsigned len = le16(buf + 2);
    if (len < 9 || request(s, 128, 6, 0x200, 0, len) < 0)
        return -1;
    return len;
}
static int start_hid(unsigned s, unsigned speed) {
    int len = configuration(s);
    if (len < 0)
        return -1;
    unsigned cfg = buf[5], proto = 0, iface = 0, count = 0, max = 1;
    uint8_t interfaces[ENDPOINTS];
    reuse_slot(s);
    for (int i = 0; i + 2 <= len && buf[i] >= 2 && i + buf[i] <= len; i += buf[i]) {
        uint8_t *d = buf + i;
        if (d[1] == 4 && d[0] >= 9) {
            iface = d[2];
            proto = (!d[3] && d[5] == 3 && d[6] == 1) ? d[7] : 0;
        } else if (d[1] == 5 && d[0] >= 7 && (proto == 1 || proto == 2) && (d[2] & 128) &&
                   (d[3] & 3) == 3 && (d[2] & 15)) {
            unsigned packet = le16(d + 4) & 2047, dci = 2 * (d[2] & 15) + 1;
            if (packet > 64 || packet < (proto == 1 ? 8 : 3) || (input[1] & BIT(dci)))
                continue;
            unsigned interval = 3;
            if (speed == 3)
                interval = d[6] && d[6] <= 16 ? d[6] - 1 : 6;
            else
                for (unsigned t = d[6]; t > 1; t >>= 1)
                    interval++;
            for (unsigned j = 0; j < ENDPOINTS; j++) {
                Input *e = inputs + j;
                if (e->slot)
                    continue;
                memset(e, 0, sizeof(*e));
                e->slot = s;
                e->protocol = proto;
                e->dci = dci;
                e->mps = packet;
                interfaces[j] = iface;
                input[1] |= BIT(dci);
                if (dci > max)
                    max = dci;
                endpoint(dci, &e->ring, packet, interval);
                count++;
                break;
            }
            proto = 0;
        }
    }
    if (!count)
        return -1;
    context(1)[0] = (context(1)[0] & 0x07ffffffu) | (max << 27);
    if (command(12, s, DMA(input)) < 0 || request(s, 0, 9, cfg, 0, 0) < 0)
        return -1;
    for (unsigned j = 0; j < ENDPOINTS; j++)
        if (inputs[j].slot == s && request(s, 0x21, 11, 0, interfaces[j], 0) < 0)
            return -1;
    for (unsigned j = 0; j < ENDPOINTS; j++)
        if (inputs[j].slot == s) {
            xil_printf("USB: %s slot=%u\r\n", inputs[j].protocol == 1 ? "keyboard" : "mouse", s);
            arm(&inputs[j]);
        }
    return 0;
}

// KV260 U43 は SMBus モードのときだけ Attach が必要。自動起動済みなら NACK も正常。
static void attach_hub(void) {
    XIicPs bus;
    XIicPs_Config *cfg = XIicPs_LookupConfig(XPAR_XIICPS_0_BASEADDR);
    if (!cfg || XIicPs_CfgInitialize(&bus, cfg, cfg->BaseAddress) != XST_SUCCESS)
        return;
    if (XIicPs_SetSClk(&bus, 100000) != XST_SUCCESS || XIicPs_BusIsBusy(&bus))
        return;
    // SMBus Block Write はコマンドの直後にペイロード長 (7) を送る。
    uint8_t flags[] = {0, 7, 0, 5, 0, 1, 0x41, 0x1d, 8}, access[] = {0x99, 0x37, 0},
            attach[] = {0xaa, 0x56, 0};
    if (XIicPs_MasterSendPolled(&bus, flags, sizeof flags, 0x2d) != XST_SUCCESS)
        return;
    usleep(2000);
    if (XIicPs_MasterSendPolled(&bus, access, sizeof access, 0x2d) != XST_SUCCESS)
        return;
    usleep(2000);
    XIicPs_MasterSendPolled(&bus, attach, sizeof attach, 0x2d);
}
static int wait_reg(uintptr_t addr, uint32_t mask, uint32_t want) {
    for (unsigned i = 0; i < 10000; i++) {
        if ((REG(addr) & mask) == want)
            return 0;
        usleep(10);
    }
    return -1;
}
static int start_host(void) {
    // psu_init が ULPI と PHY reset を設定済み。旧 XSA では未クロックの USB に触れない。
    if (REG(0xff5e023cUL) & 0x540) {
        xil_printf("USB: USB0 in reset, hub power not requested\r\n");
        return -1;
    }
    REG(BASE + 0xc110) = (REG(BASE + 0xc110) & ~(3u << 12)) | BIT(12);
    REG(BASE + 0xc200) &= ~(BIT(6) | BIT(8));
    usleep(20000);
    unsigned cap = REG(BASE), hcs = REG(BASE + 4), hcs2 = REG(BASE + 8);
    if ((cap & 255) < 32 || !(hcs >> 24))
        return -1;
    op = BASE + (cap & 255);
    db = BASE + (REG(BASE + 20) & ~3u);
    ir = BASE + (REG(BASE + 24) & ~31u) + 32;
    stride = REG(BASE + 16) & 4 ? 16 : 8;
    slots = (hcs & 255) < SLOTS ? (hcs & 255) : SLOTS;
    REG(op) = 0;
    if (wait_reg(op + 4, 1, 1))
        return -1;
    REG(op) = 2;
    if (wait_reg(op, 2, 0) || wait_reg(op + 4, BIT(11), 0) || !(REG(op + 8) & 1))
        return -1;
    unsigned np = ((hcs2 >> 27) & 31) | (((hcs2 >> 21) & 31) << 5);
    if (np > 16 || slots < 3)
        return -1;
    for (unsigned i = 0; i < np; i++)
        scratch[i] = DMA(pages[i]);
    dcbaa[0] = np ? DMA(scratch) : 0;
    init_ring(&commands);
    cycle = 1;
    erst = (Trb){DMA(events), DMA(events) >> 32, N, 0};
    fence();
    REG(op + 56) = slots;
    reg64(op + 48, DMA(dcbaa));
    reg64(op + 24, DMA(commands.entries) | 1);
    REG(ir + 8) = 1;
    reg64(ir + 24, DMA(events));
    reg64(ir + 16, DMA(&erst));
    REG(op) = 1;
    if (wait_reg(op + 4, 1, 0))
        return -1;
    for (unsigned p = 0; p < (hcs >> 24); p++)
        REG(op + 0x400 + 16 * p) = BIT(9);
    attach_hub();
    for (unsigned retry = 0; retry < 150; retry++) {
        for (unsigned p = 0; p < (hcs >> 24); p++) {
            uintptr_t port = op + 0x400 + 16 * p;
            unsigned status = REG(port);
            if (!(status & 1) || ((status >> 10) & 15) >= 4)
                continue;
            usleep(100000);
            REG(port) = BIT(9) | BIT(4);
            if (wait_reg(port, BIT(4) | 2, 2))
                continue;
            usleep(20000);
            if (((REG(port) >> 10) & 15) != 3)
                continue;
            root = p + 1;
            return 0;
        }
        usleep(10000);
    }
    xil_printf("USB: no HS hub PORTSC=%08lx\r\n", (unsigned long)REG(op + 0x400));
    return -1;
}
static int new_slot(void) {
    int s = command(9, 0, 0);
    return s > 0 && (unsigned)s <= slots ? s : -1;
}
// USB2 ハブの wPortStatus。power はハブが報告する状態で、VBUS の実測値ではない。
static void report_port(unsigned p, unsigned status) {
    static unsigned previous[16];
    unsigned value = (status & 0x10b) | BIT(16);
    if (previous[p] == value)
        return;
    previous[p] = value;
    xil_printf("USB: port %u power=%u connected=%u enabled=%u overcurrent=%u\r\n",
               p, (status >> 8) & 1U, status & 1U, (status >> 1) & 1U, (status >> 3) & 1U);
}
static int start_hub(void) {
    int s = new_slot();
    if (s < 0 || address_device(s, 0, 3) < 0 || configuration(s) < 0)
        return -1;
    hub = s;
    unsigned cfg = buf[5];
    if (request(hub, 0, 9, cfg, 0, 0) < 0 || request(hub, 0xa0, 6, 0x2900, 0, 7) < 0)
        return -1;
    ports = buf[2];
    if (!ports || ports > 15)
        return -1;
    unsigned delay = buf[5];
    reuse_slot(hub);
    uint32_t *sc = context(1);
    sc[0] |= BIT(26);
    sc[1] |= ports << 24;
    sc[2] |= ((buf[3] >> 5) & 3) << 16;
    if (command(12, hub, DMA(input)) < 0)
        return -1;
    for (unsigned p = 1; p <= ports; p++)
        if (request(hub, 0x23, 3, 8, p, 0) < 0) {
            xil_printf("USB: PORT_POWER failed on port %u\r\n", p);
            return -1;
        }
    usleep(100000 + 2000 * delay);
    xil_printf("USB: KV260 hub ports=%u\r\n", ports);
    return 0;
}
static void remove_child(unsigned s) {
    if (command(10, s, 0) < 0) {
        failed = 1;
        return;
    }
    for (unsigned i = 0; i < ENDPOINTS; i++) {
        Input *e = &inputs[i];
        if (e->slot != s)
            continue;
        uint8_t zero[8] = {0};
        hid_report(e->protocol, e->prev, zero, 8, emit);
        e->slot = 0;
    }
    dcbaa[s] = 0;
}
static void scan(unsigned port) {
    if (request(hub, 0xa3, 0, 0, port, 4) < 0)
        return;
    unsigned status = le16(buf), change = le16(buf + 2);
    report_port(port, status);
    if (change & 1)
        request(hub, 0x23, 1, 16, port, 0);
    if (child[port] && (!(status & 1) || (change & 1))) {
        if (child[port] <= slots)
            remove_child(child[port]);
        child[port] = 0;
    }
    if ((status & 8) || !(status & 1) || child[port])
        return;
    usleep(100000);
    if (request(hub, 0x23, 3, 4, port, 0) < 0)
        return;
    for (int i = 0; i < 20; i++) {
        usleep(10000);
        if (request(hub, 0xa3, 0, 0, port, 4) < 0)
            return;
        status = le16(buf);
        if ((status & 0x13) == 3)
            break;
    }
    if ((status & 0x13) != 3)
        return;
    request(hub, 0x23, 1, 20, port, 0);
    unsigned speed = (status & BIT(9)) ? 2 : (status & BIT(10)) ? 3 : 1;
    int s = new_slot();
    if (s < 0)
        return;
    if (address_device(s, port, speed) < 0 || start_hid(s, speed) < 0) {
        xil_printf("USB: port %u unsupported or enumeration failed\r\n", port);
        remove_child(s);
        child[port] = SLOTS + 1;
    } else
        child[port] = s;
}
void usb_hid_init(XGpioPs *gpio) {
    io = gpio;
    XGpioPs_SetDirection(io, 4, 0xffffffffu);
    XGpioPs_SetOutputEnable(io, 4, 0xffffffffu);
    token = !!(XGpioPs_Read(io, 3) & ACK);
    XGpioPs_WritePin(io, REQUEST_PIN, token);
    XGpioPs_SetDirectionPin(io, REQUEST_PIN, 1);
    XGpioPs_SetOutputEnablePin(io, REQUEST_PIN, 1);
    xil_printf("USB: starting KV260 USB0 host\r\n");
    if (start_host() < 0) {
        failed = 1;
        xil_printf("USB: host unavailable, hub power not requested, UART remains active\r\n");
    } else if (start_hub() < 0) {
        failed = 1;
        xil_printf("USB: hub setup failed, UART remains active\r\n");
    }
}
void usb_hid_poll(void) {
    if (failed)
        return;
    send_pending();
    Trb e;
    for (int i = 0; i < 16 && tail - head < 224; i++)
        if (!event(&e))
            break;
    if (now() >= next_scan && tail - head < 128) {
        scan_port = scan_port % ports + 1;
        scan(scan_port);
        next_scan = now() + hz() / 10;
    }
}
