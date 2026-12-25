/*
 * usbhost — ESP32-S3 USB host on the module's own USB-C port (USB1 on the
 * a2p25 / a2mega 1.0a3): the port the BL616 uses on the Tang Nano 20K,
 * wired the same way (D+/D- on the OTG pins, VBUS tied to the board's
 * +5 V through a PTC, Rd on CC). Gamepads, HID keyboards/remotes and
 * (later) mass storage plug in there with the usual C-to-A adapters.
 *
 * Role policy: USB1 is also the Mac CDC/JTAG port. The firmware boots in
 * device mode (hardware USB-Serial-JTAG); usbhost_start() waits a short
 * while for a host to enumerate us and, if none does, re-routes the PHY
 * to the OTG controller in host mode. From then on the CDC console is
 * gone (telnet remains) until the next reset with a Mac attached.
 *
 * Output: a button word in the menu's A2PAD_* layout (a2fpga_regs.h),
 * merged by menu_tick() with the FPGA pad readback.
 */
#ifndef USBHOST_H
#define USBHOST_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Start the role-decision task (production builds only). Safe to call once. */
void     usbhost_start(void);
/* true once the PHY has been switched to OTG host mode */
bool     usbhost_active(void);
/* true while the host has brought a device up, or had one at address 0,
 * within the last 2 s: a stick may still be about to mount. False when the
 * port is not in host mode. Any task. */
bool     usbhost_settling(void);
/* a gamepad (XInput) is attached and initialised */
bool     usbhost_pad_present(void);
/* any HID keyboard / consumer-control device is attached */
bool     usbhost_hid_present(void);
/* current buttons, A2PAD_* layout: gamepad | keyboard/remote mapping */
uint16_t usbhost_buttons(void);
/* one-line status for the OSD/telnet status screens */
const char *usbhost_status_str(void);

/* Everything the host has enumerated right now (hubs and unclaimed devices
 * included), for the USB DEVICES menu screen and the `usb` console command.
 * Walks the usb_host address list and reads descriptors; call from any
 * task. Returns the number of entries filled. */
typedef struct {
    uint8_t  addr;
    uint8_t  speed;          /* usb_speed_t: 0 low, 1 full, 2 high */
    uint16_t vid, pid;
    char     product[32];    /* product string, upper-cased ASCII, "" if none */
    char     kind[14];       /* HUB / STORAGE / KEYBOARD / HID / XINPUT PAD / ETHERNET ... */
    bool     served;         /* claimed by this firmware (stick, pad, remote) */
} usbhost_devinfo_t;
int      usbhost_list(usbhost_devinfo_t *out, int max);
/* console: status line + one line per device; out() gets lines without newline */
void     usbhost_console(void (*out)(void *ctx, const char *line), void *ctx);
/* USB HUB PORT RETRY setting: true = a hub with ganged power switching is
 * cycled too (every device on it re-enumerates), false = refused. Saves the
 * settings blob; returns the save result. */
bool     usbhost_set_hub_retry(bool all_ports);
/* USB HOST PORT setting (settings.h usb_host_port): 0 auto, 1 USB1, 2 video
 * port. usbhost_has_video_port(): this board has the external PHY, so 2 is
 * meaningful. set saves the blob (false = bad mode or save failed); the new
 * choice applies at the next boot. label = the stored choice. */
bool     usbhost_has_video_port(void);
bool     usbhost_set_port(uint8_t mode);
const char *usbhost_port_label(void);

/* USB mass storage (first MSC device, LUN 0, 512-byte blocks). The
 * read/write helpers block and may be called from any task except the
 * host client task; usbstorage.cpp wraps them for FatFS. */
bool     usbhost_msc_present(void);
bool     usbhost_msc_capacity(uint32_t *blocks, uint32_t *bsize);
bool     usbhost_msc_read(uint32_t lba, uint32_t count, uint8_t *buf);
bool     usbhost_msc_write(uint32_t lba, uint32_t count, const uint8_t *buf);
/* `usb probe <lba> [read]`: one-sector read, and (unless read-only, and only
 * when the sector is all zeros) a same-zeros WRITE(10) + read-back, each step
 * reported with its time and, on failure, the SCSI stage / CSW / sense. */
void     usbhost_msc_probe(uint32_t lba, bool allow_write, void (*out)(void *ctx, const char *line), void *ctx);

#ifdef __cplusplus
}
#endif
#endif
