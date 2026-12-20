#include <assert.h>
#include "../vitis/src/hid_report.h"

static const uint32_t expected[] = {
    0x1002a, 0x1001e, 0x2a, 0x1e, 0x8100ff0a, 0x80000000
};
static unsigned index_out;
static void check(uint32_t word) {
    assert(index_out < sizeof(expected)/sizeof(expected[0]));
    assert(word == expected[index_out++]);
}
int main(void) {
    uint8_t prev[8] = {0}, shift_a[8] = {2,0,4}, rollover[8] = {0,0,1};
    uint8_t none[8] = {0}, mouse[3] = {1,10,255};
    hid_report(1, prev, shift_a, 8, check);
    hid_report(1, prev, rollover, 8, check);
    hid_report(1, prev, shift_a, 8, check);
    hid_report(1, prev, none, 8, check);
    hid_report(2, prev, mouse, 3, check);
    hid_report(2, prev, none, 3, check);
    assert(index_out == sizeof(expected)/sizeof(expected[0]));
}
