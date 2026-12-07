// a2fpga_jtag.cpp
// USB JTAG bridge implementation for FPGA programming
#include "a2fpga_jtag.h"
#include "esp_rom_gpio.h"
#include "soc/usb_serial_jtag_reg.h"

// TRST is deliberately not routed: the FPGA has no TRST input and a GPIO-matrix
// output that no pad selects simply goes nowhere, so the bridge needs no dummy
// pin for it (earlier revs burned a spare GPIO on USB_JTAG_TRST_IDX).
void route_usb_jtag_to_gpio()
{
    pinMode(PIN_TCK, OUTPUT);
    pinMode(PIN_TMS, OUTPUT);
    pinMode(PIN_TDI, OUTPUT);
    pinMode(PIN_TDO, INPUT);
    WRITE_PERI_REG(USB_SERIAL_JTAG_CONF0_REG,
        READ_PERI_REG(USB_SERIAL_JTAG_CONF0_REG)
        | USB_SERIAL_JTAG_USB_JTAG_BRIDGE_EN);
    esp_rom_gpio_connect_out_signal(PIN_TCK,  USB_JTAG_TCK_IDX,  false, false);
    esp_rom_gpio_connect_out_signal(PIN_TMS,  USB_JTAG_TMS_IDX,  false, false);
    esp_rom_gpio_connect_out_signal(PIN_TDI,  USB_JTAG_TDI_IDX,  false, false);
    esp_rom_gpio_connect_in_signal(PIN_TDO,   USB_JTAG_TDO_BRIDGE_IDX, false);
}

void unroute_usb_jtag_to_gpio()
{
    WRITE_PERI_REG(USB_SERIAL_JTAG_CONF0_REG,
        READ_PERI_REG(USB_SERIAL_JTAG_CONF0_REG)
        & ~USB_SERIAL_JTAG_USB_JTAG_BRIDGE_EN);
    pinMode(PIN_TCK,  INPUT);
    pinMode(PIN_TMS,  INPUT);
    pinMode(PIN_TDI,  INPUT);
    pinMode(PIN_TDO,  INPUT);
}

// C-linkage shims for the bit-bang JTAG layer (fpga_jtag.c): while the USB
// bridge is matrix-routed, the TCK/TMS/TDI pads belong to the USB-JTAG
// peripheral and gpio_config() does NOT steal them back — bit-banging then
// wiggles nothing (live-hit: fpgaerase idcode garbage, board #1
// 2026-08-11). init_pins releases the bridge; release_pins restores it.
extern "C" void fpga_usb_jtag_bridge_release(void)
{
    unroute_usb_jtag_to_gpio();
}

extern "C" void fpga_usb_jtag_bridge_restore(void)
{
    route_usb_jtag_to_gpio();
}
