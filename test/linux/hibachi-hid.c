// SPDX-License-Identifier: GPL-2.0
/*
 * [2026-12-19] Hibachi の UART 経由キーボード/マウス (FPGA_EMU/src/UartHidDevice.sv) の入力ドライバ.
 * test/linux/build.sh がカーネルの drivers/input/misc にコピーして組み込む.
 *
 * FIFOが空でない間はPLICの割り込みが立つので,割り込みのたびにFIFOを空になるまで読み,
 * キーボードとマウスの2つの input デバイス (/dev/input/event*) に流す.
 * レジスタの意味は UartHidDevice.sv の先頭のコメントを見ること.
 */
#include <linux/bits.h>
#include <linux/input.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/mod_devicetable.h>
#include <linux/module.h>
#include <linux/platform_device.h>

#define HID_STATUS 0x00
#define HID_IRQ_EN 0x04
#define HID_KBD 0x08
#define HID_MOUSE 0x0c
#define HID_ID 0x10

#define HID_ID_VALUE 0x48494431 /* "HID1" */
#define HID_STATUS_OVF (BIT(8) | BIT(9))
#define HID_EV_VALID BIT(31)
#define HID_MOUSE_ABS BIT(30)

#define HID_SCREEN_W 640
#define HID_SCREEN_H 480

struct hibachi_hid {
	void __iomem *base;
	struct input_dev *kbd;
	struct input_dev *mouse;
};

static void hibachi_hid_key(struct hibachi_hid *h, u32 v)
{
	unsigned int code = v & 0x3fff;
	int value = (v >> 16) & 3;

	if (code == 0 || code >= KEY_CNT || value > 2)
		return;
	input_event(h->kbd, EV_KEY, code, value);
	input_sync(h->kbd);
}

static void hibachi_hid_mouse(struct hibachi_hid *h, u32 v)
{
	u32 b = (v >> 24) & 7;

	input_report_key(h->mouse, BTN_LEFT, b & 1);
	input_report_key(h->mouse, BTN_RIGHT, b & 2);
	input_report_key(h->mouse, BTN_MIDDLE, b & 4);
	if (v & HID_MOUSE_ABS) {
		input_report_abs(h->mouse, ABS_X, min_t(u32, v & 0xfff, HID_SCREEN_W - 1));
		input_report_abs(h->mouse, ABS_Y, min_t(u32, (v >> 12) & 0xfff, HID_SCREEN_H - 1));
	} else {
		input_report_rel(h->mouse, REL_X, (s8)(v & 0xff));
		input_report_rel(h->mouse, REL_Y, (s8)((v >> 8) & 0xff));
		input_report_rel(h->mouse, REL_WHEEL, (s8)((v >> 16) & 0xff));
	}
	input_sync(h->mouse);
}

static irqreturn_t hibachi_hid_irq(int irq, void *dev_id)
{
	struct hibachi_hid *h = dev_id;
	irqreturn_t ret = IRQ_NONE;
	u32 v;

	/* 1回の割り込みで読む数に上限をつける (FIFOは各16個). */
	for (int i = 0; i < 64; i++) {
		bool any = false;

		v = readl(h->base + HID_KBD);
		if (v & HID_EV_VALID) {
			hibachi_hid_key(h, v);
			any = true;
		}
		v = readl(h->base + HID_MOUSE);
		if (v & HID_EV_VALID) {
			hibachi_hid_mouse(h, v);
			any = true;
		}
		if (!any)
			break;
		ret = IRQ_HANDLED;
	}

	v = readl(h->base + HID_STATUS);
	if (v & HID_STATUS_OVF) {
		writel(v & HID_STATUS_OVF, h->base + HID_STATUS);
		pr_warn_ratelimited("hibachi-hid: event FIFO overflow (status=%08x)\n", v);
	}
	return ret;
}

static int hibachi_hid_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct hibachi_hid *h;
	int irq, err;

	h = devm_kzalloc(dev, sizeof(*h), GFP_KERNEL);
	if (!h)
		return -ENOMEM;
	h->base = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(h->base))
		return PTR_ERR(h->base);
	/* QEMU や ASIC ではこの番地に別のものがある/何も無いので,IDを見て確かめる. */
	if (readl(h->base + HID_ID) != HID_ID_VALUE)
		return -ENODEV;
	irq = platform_get_irq(pdev, 0);
	if (irq < 0)
		return irq;

	h->kbd = devm_input_allocate_device(dev);
	h->mouse = devm_input_allocate_device(dev);
	if (!h->kbd || !h->mouse)
		return -ENOMEM;

	h->kbd->name = "Hibachi UART keyboard";
	h->kbd->phys = "hibachi-hid/input0";
	h->kbd->id.bustype = BUS_HOST;
	/* キーリピートは送信側が v=2 で送るので,入力サブシステムのソフトリピートは使わない. */
	__set_bit(EV_KEY, h->kbd->evbit);
	for (int i = KEY_ESC; i < KEY_CNT; i++)
		__set_bit(i, h->kbd->keybit);

	h->mouse->name = "Hibachi UART mouse";
	h->mouse->phys = "hibachi-hid/input1";
	h->mouse->id.bustype = BUS_HOST;
	input_set_capability(h->mouse, EV_KEY, BTN_LEFT);
	input_set_capability(h->mouse, EV_KEY, BTN_RIGHT);
	input_set_capability(h->mouse, EV_KEY, BTN_MIDDLE);
	input_set_capability(h->mouse, EV_REL, REL_X);
	input_set_capability(h->mouse, EV_REL, REL_Y);
	input_set_capability(h->mouse, EV_REL, REL_WHEEL);
	input_set_abs_params(h->mouse, ABS_X, 0, HID_SCREEN_W - 1, 0, 0);
	input_set_abs_params(h->mouse, ABS_Y, 0, HID_SCREEN_H - 1, 0, 0);

	/* 起動前にたまったイベントは捨てる. */
	writel(0, h->base + HID_IRQ_EN);
	while (readl(h->base + HID_KBD) & HID_EV_VALID)
		;
	while (readl(h->base + HID_MOUSE) & HID_EV_VALID)
		;
	writel(HID_STATUS_OVF, h->base + HID_STATUS);

	/* キーボードを先に登録するので,キーボードが event0, マウスが event1 になる. */
	err = input_register_device(h->kbd);
	if (err)
		return err;
	err = input_register_device(h->mouse);
	if (err)
		return err;

	err = devm_request_irq(dev, irq, hibachi_hid_irq, 0, "hibachi-hid", h);
	if (err)
		return err;
	writel(3, h->base + HID_IRQ_EN);
	dev_info(dev, "UART keyboard/mouse, irq %d\n", irq);
	return 0;
}

static const struct of_device_id hibachi_hid_of_match[] = {
	{ .compatible = "hibachi,uart-hid" },
	{ }
};
MODULE_DEVICE_TABLE(of, hibachi_hid_of_match);

static struct platform_driver hibachi_hid_driver = {
	.probe = hibachi_hid_probe,
	.driver = {
		.name = "hibachi-hid",
		.of_match_table = hibachi_hid_of_match,
	},
};
module_platform_driver(hibachi_hid_driver);

MODULE_DESCRIPTION("Hibachi UART keyboard/mouse");
MODULE_LICENSE("GPL");
