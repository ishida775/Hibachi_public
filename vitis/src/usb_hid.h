#ifndef HIBACHI_USB_HID_H
#define HIBACHI_USB_HID_H
#include "xgpiops.h"
void usb_hid_init(XGpioPs *gpio);
void usb_hid_poll(void);
#endif
