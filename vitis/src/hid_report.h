#ifndef HIBACHI_HID_REPORT_H
#define HIBACHI_HID_REPORT_H
#include <stdint.h>
#include <string.h>

// USB HID Boot Keyboard usage -> Linux input-event-codes.h
static const uint8_t keycode[256] = {
    [4] = 30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50, 49, 24, 25, 16, 19, 31, 20, 22, 47, 17, 45, 21, 44,
    [30] = 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 28, 1, 14, 15, 57, 12, 13, 26, 27, 43, 43, 39, 40, 41, 51, 52, 53, 58,
    [58] = 59, 60, 61, 62, 63, 64, 65, 66, 67, 68, 87, 88, 99, 70, 119, 110, 102, 104, 111, 107, 109, 106, 105, 108, 103,
    [83] = 69, 98, 55, 74, 78, 96, 79, 80, 81, 75, 76, 77, 71, 72, 73, 82, 83, 86, 127, 116, 117,
    [135] = 89, 93, 124, 92, 94, 95,
    [224] = 29, 42, 56, 125, 97, 54, 100, 126
};

// bit31 は EMIO 上でのみマウス選択。PL が FIFO 格納時に valid に置換する。
static inline void hid_report(unsigned protocol, uint8_t prev[8], const uint8_t *p, unsigned n,
                              void (*emit)(uint32_t)) {
    if (protocol == 2 && n >= 3) {
        uint8_t buttons = p[0] & 7;
        if (buttons != prev[0] || p[1] || p[2])
            emit(0x80000000u | ((uint32_t)buttons << 24) | ((uint32_t)p[2] << 8) | p[1]);
        prev[0] = buttons;
    } else if (protocol == 1 && n >= 8) {
        for (int i = 2; i < 8; i++)
            if (p[i] && p[i] < 4)
                return; // rollover中は直前の状態を維持
        for (int i = 0; i < 8; i++)
            if ((prev[0] ^ p[0]) & (1u << i))
                emit(keycode[224 + i] | (((p[0] >> i) & 1u) << 16));
        for (int down = 0; down < 2; down++) {
            const uint8_t *a = down ? p : prev, *b = down ? prev : p;
            for (int i = 2; i < 8; i++)
                if (keycode[a[i]] && !memchr(b + 2, a[i], 6) && !memchr(a + 2, a[i], i - 2))
                    emit(keycode[a[i]] | ((uint32_t)down << 16));
        }
        memcpy(prev, p, 8);
    }
}
#endif
