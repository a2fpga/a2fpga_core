// SPDX-License-Identifier: MIT
#include "fusb302.h"

#include <string.h>

enum {
    REG_DEVICE_ID  = 0x01,
    REG_SWITCHES0  = 0x02,
    REG_SWITCHES1  = 0x03,
    REG_MEASURE    = 0x04,
    REG_CONTROL0   = 0x06,
    REG_CONTROL1   = 0x07,
    REG_CONTROL2   = 0x08,
    REG_CONTROL3   = 0x09,
    REG_MASK       = 0x0a,
    REG_POWER      = 0x0b,
    REG_RESET      = 0x0c,
    REG_MASKA      = 0x0e,
    REG_MASKB      = 0x0f,
    REG_STATUS1A   = 0x3d,
    REG_INTERRUPTA = 0x3e,
    REG_INTERRUPTB = 0x3f,
    REG_STATUS0    = 0x40,
    REG_STATUS1    = 0x41,
    REG_INTERRUPT  = 0x42,
    REG_FIFOS      = 0x43,
};

enum {
    SW0_CC1_PD     = 1u << 0,
    SW0_CC2_PD     = 1u << 1,
    SW0_MEASURE_CC1 = 1u << 2,
    SW0_MEASURE_CC2 = 1u << 3,
    SW0_VCONN_CC1  = 1u << 4,
    SW0_VCONN_CC2  = 1u << 5,
    SW0_CC1_PU     = 1u << 6,
    SW0_CC2_PU     = 1u << 7,

    SW1_TX_CC1     = 1u << 0,
    SW1_TX_CC2     = 1u << 1,
    SW1_AUTO_CRC   = 1u << 2,
    SW1_DATA_DFP   = 1u << 4,
    SW1_PD_REV20   = 1u << 5,
    SW1_POWER_SRC  = 1u << 7,

    CONTROL0_TX_FLUSH  = 1u << 6,
    CONTROL0_INT_MASK  = 1u << 5,
    CONTROL0_RP_DEF    = 1u << 2,
    CONTROL0_RP_1A5    = 2u << 2,

    CONTROL1_RX_FLUSH = 1u << 2,

    CONTROL2_MODE_DRP = 1u << 1,
    CONTROL2_TOGGLE   = 1u << 0,

    CONTROL3_SEND_HARD_RESET = 1u << 6,
    CONTROL3_AUTO_RETRY      = 1u << 0,
    CONTROL3_RETRY_COUNT_3   = 3u << 1,

    RESET_SOFTWARE = 1u << 0,
    RESET_PD       = 1u << 1,   /* PD_RESET: restart the BMC/PD engine only */
    POWER_ALL      = 0x0f,

    STATUS0_VBUS_OK = 1u << 7,
    STATUS0_COMP    = 1u << 5,
    STATUS0_CRC_OK  = 1u << 4,
    STATUS1_RX_EMPTY = 1u << 5,

    INTERRUPT_VBUS_OK = 1u << 7,
    INTERRUPT_COMP    = 1u << 5,
    INTERRUPT_CRC     = 1u << 4,

    INTERRUPTA_TOGGLE_DONE = 1u << 6,
    INTERRUPTA_RETRY_FAIL  = 1u << 4,
    INTERRUPTA_TX_SUCCESS  = 1u << 2,
    INTERRUPTA_SOFT_RESET  = 1u << 1,
    INTERRUPTA_HARD_RESET  = 1u << 0,
    INTERRUPTA_FAULT       = 1u << 7,

    INTERRUPTB_GOOD_CRC_SENT = 1u << 0,
};

enum {
    TOKEN_TX_ON   = 0xa1,
    TOKEN_SYNC1   = 0x12,
    TOKEN_SYNC2   = 0x13,
    TOKEN_PACKSYM = 0x80,
    TOKEN_JAM_CRC = 0xff,
    TOKEN_EOP     = 0x14,
    TOKEN_TX_OFF  = 0xfe,
};

static int read_bytes(fusb302_t *device, uint8_t reg, uint8_t *data, size_t length)
{
    if (device == NULL || device->io.read == NULL || data == NULL || length == 0u)
        return -1;
    return device->io.read(device->io.context, device->i2c_address,
                           reg, data, length);
}

static int write_bytes(fusb302_t *device, uint8_t reg,
                       const uint8_t *data, size_t length)
{
    if (device == NULL || device->io.write == NULL || data == NULL || length == 0u)
        return -1;
    return device->io.write(device->io.context, device->i2c_address,
                            reg, data, length);
}

static int read_reg(fusb302_t *device, uint8_t reg, uint8_t *value)
{
    return read_bytes(device, reg, value, 1u);
}

static int write_reg(fusb302_t *device, uint8_t reg, uint8_t value)
{
    return write_bytes(device, reg, &value, 1u);
}

static int update_reg(fusb302_t *device, uint8_t reg,
                      uint8_t clear_mask, uint8_t set_mask)
{
    uint8_t value;
    int rc = read_reg(device, reg, &value);
    if (rc != 0)
        return rc;
    value = (uint8_t)((value & (uint8_t)~clear_mask) | set_mask);
    return write_reg(device, reg, value);
}

static uint8_t active_measure(fusb302_polarity_t polarity)
{
    return polarity == FUSB302_POLARITY_CC2 ? SW0_MEASURE_CC2 : SW0_MEASURE_CC1;
}

static uint8_t active_tx(fusb302_polarity_t polarity)
{
    return polarity == FUSB302_POLARITY_CC2 ? SW1_TX_CC2 : SW1_TX_CC1;
}

int fusb302_init(fusb302_t *device,
                 const fusb302_io_t *io,
                 uint8_t i2c_address)
{
    uint8_t device_id;
    uint8_t control0;
    int rc;

    if (device == NULL || io == NULL || io->read == NULL ||
        io->write == NULL || io->delay_us == NULL)
        return -1;

    memset(device, 0, sizeof(*device));
    device->io = *io;
    device->i2c_address = i2c_address;

    rc = write_reg(device, REG_RESET, RESET_SOFTWARE);
    if (rc != 0)
        return rc;
    device->io.delay_us(device->io.context, 1000u);

    rc = read_reg(device, REG_DEVICE_ID, &device_id);
    if (rc != 0 || (device_id & 0xf0u) == 0u)
        return -1;

    if ((rc = write_reg(device, REG_POWER, POWER_ALL)) != 0)
        return rc;
    if ((rc = write_reg(device, REG_CONTROL3,
                        CONTROL3_RETRY_COUNT_3 | CONTROL3_AUTO_RETRY)) != 0)
        return rc;
    if ((rc = write_reg(device, REG_MASK,
                        (uint8_t)~(INTERRUPT_VBUS_OK | INTERRUPT_COMP |
                                   INTERRUPT_CRC))) != 0)
        return rc;
    if ((rc = write_reg(device, REG_MASKA,
                        (uint8_t)~(INTERRUPTA_TOGGLE_DONE |
                                   INTERRUPTA_RETRY_FAIL |
                                   INTERRUPTA_TX_SUCCESS |
                                   INTERRUPTA_SOFT_RESET |
                                   INTERRUPTA_HARD_RESET |
                                   INTERRUPTA_FAULT))) != 0)
        return rc;
    if ((rc = write_reg(device, REG_MASKB,
                        (uint8_t)~INTERRUPTB_GOOD_CRC_SENT)) != 0)
        return rc;

    rc = read_reg(device, REG_CONTROL0, &control0);
    if (rc != 0)
        return rc;
    control0 &= (uint8_t)~(CONTROL0_INT_MASK | (3u << 2));
    control0 |= device->rp_milliamps >= 1500u ? CONTROL0_RP_1A5
                                              : CONTROL0_RP_DEF;
    return write_reg(device, REG_CONTROL0, control0);
}

int fusb302_set_source_current(fusb302_t *device, uint16_t milliamps)
{
    uint8_t control0;
    int rc;

    if (device == NULL || milliamps == 0u)
        return -1;
    device->rp_milliamps = milliamps;
    rc = read_reg(device, REG_CONTROL0, &control0);
    if (rc != 0)
        return rc;
    control0 &= (uint8_t)~(3u << 2);
    control0 |= milliamps >= 1500u ? CONTROL0_RP_1A5 : CONTROL0_RP_DEF;
    return write_reg(device, REG_CONTROL0, control0);
}

int fusb302_start_drp_toggle(fusb302_t *device)
{
    int rc;
    device->rx_enabled = false;
    device->source_role = false;

    if ((rc = write_reg(device, REG_SWITCHES0, 0u)) != 0)
        return rc;
    if ((rc = write_reg(device, REG_SWITCHES1, SW1_PD_REV20)) != 0)
        return rc;
    if ((rc = write_reg(device, REG_POWER, POWER_ALL)) != 0)
        return rc;
    return write_reg(device, REG_CONTROL2,
                     CONTROL2_MODE_DRP | CONTROL2_TOGGLE);
}

int fusb302_disable(fusb302_t *device)
{
    int rc;

    device->rx_enabled = false;
    device->source_role = false;
    if ((rc = write_reg(device, REG_CONTROL2, CONTROL2_MODE_DRP)) != 0)
        return rc;
    if ((rc = write_reg(device, REG_SWITCHES0, 0u)) != 0)
        return rc;
    return write_reg(device, REG_SWITCHES1, SW1_PD_REV20);
}

int fusb302_set_pd_receiver(fusb302_t *device, bool enable)
{
    uint8_t switches1 = SW1_PD_REV20;
    int rc;

    /* Role bits feed auto-GoodCRC headers; power and data roles are
     * independent (sink attach + DR_Swap => sink power, DFP data). The
     * BMC TX driver (TXCC select) must be on in BOTH power roles once PD
     * is active — a sink transmits Request/DR_Swap/VDMs too (the original
     * source-only gating left a sink mute). */
    if (device->source_role)
        switches1 |= SW1_POWER_SRC;
    if (device->data_role_dfp)
        switches1 |= SW1_DATA_DFP;
    if (enable)
        switches1 |= SW1_AUTO_CRC | active_tx(device->polarity);

    if (enable) {
        if ((rc = update_reg(device, REG_CONTROL1, 0u,
                             CONTROL1_RX_FLUSH)) != 0)
            return rc;
    }
    rc = write_reg(device, REG_SWITCHES1, switches1);
    if (rc != 0)
        return rc;
    device->rx_enabled = enable;
    return 0;
}

/* Measure which CC pin carries a partner Rp (source present). Used when
 * VBUS appears while the DRP toggle stays silent (in-slot 2026-08-14: a
 * source-role monitor drove VBUS but TOGDONE never fired): sample BC_LVL
 * with our pull-downs on each CC in turn; the Rp side reads non-zero. */
int fusb302_detect_source_orientation(fusb302_t *device,
                                      fusb302_polarity_t *polarity,
                                      bool *found)
{
    int rc;
    uint8_t status0;
    uint8_t lvl_cc1, lvl_cc2;

    if ((rc = write_reg(device, REG_SWITCHES0,
                        SW0_CC1_PD | SW0_CC2_PD | SW0_MEASURE_CC1)) != 0)
        return rc;
    device->io.delay_us(device->io.context, 300u);
    if ((rc = read_reg(device, REG_STATUS0, &status0)) != 0)
        return rc;
    lvl_cc1 = status0 & 0x03u;

    if ((rc = write_reg(device, REG_SWITCHES0,
                        SW0_CC1_PD | SW0_CC2_PD | SW0_MEASURE_CC2)) != 0)
        return rc;
    device->io.delay_us(device->io.context, 300u);
    if ((rc = read_reg(device, REG_STATUS0, &status0)) != 0)
        return rc;
    lvl_cc2 = status0 & 0x03u;

    *found = (lvl_cc1 != 0u) != (lvl_cc2 != 0u);  /* exactly one Rp side */
    *polarity = lvl_cc2 > lvl_cc1 ? FUSB302_POLARITY_CC2
                                  : FUSB302_POLARITY_CC1;
    return 0;
}

int fusb302_configure_source(fusb302_t *device,
                             fusb302_polarity_t polarity,
                             bool enable_pd_receiver)
{
    int rc;
    device->polarity = polarity;
    device->source_role = true;
    device->data_role_dfp = true;

    if ((rc = write_reg(device, REG_CONTROL2, CONTROL2_MODE_DRP)) != 0)
        return rc;
    /* Source VCONN on the NON-CC pin (the Ra/cable side). Cable
     * adapters (USB-C->DP etc.) power their marker/redriver from
     * VCONN — without it they never come up as sinks at all (found
     * 2026-08-14: DP-cable adapter undetectable in the slot; the
     * driver never touched the VCONN switches). Type-C requires a
     * DFP to supply VCONN when sourcing. */
    if ((rc = write_reg(device, REG_SWITCHES0,
                        SW0_CC1_PU | SW0_CC2_PU |
                        (polarity == FUSB302_POLARITY_CC2 ? SW0_VCONN_CC1
                                                          : SW0_VCONN_CC2) |
                        active_measure(polarity))) != 0)
        return rc;
    /* 0x26 is the 1.6 V attach/detach threshold for Rp = 1.5 A. */
    if ((rc = write_reg(device, REG_MEASURE, 0x26u)) != 0)
        return rc;
    return fusb302_set_pd_receiver(device, enable_pd_receiver);
}

/* Source-side CC classification (2026-11-27). The DRP toggle settles to
 * "SRC on CCx" on ANY pull-down below vOpen — a cable's Ra (VCONN side)
 * included — and does not say whether that pin holds a sink's Rd. With Rp
 * on both pins, BC_LVL on the measured pin tells: 00 = Ra, 01/10 = Rd,
 * 11 = open (default-Rp thresholds: vRa <= 0.15 V, Rd ~0.41 V). The caller
 * owns SWITCHES0 afterwards (configure_source rewrites it). The toggle
 * engine must be OFF first: while CONTROL2.TOGGLE is set it owns the CC
 * switches and STATUS0 reads 0x00 whatever SWITCHES0 says (bench
 * 2026-11-27: both pins "Ra" with the toggle on; Ra/Rd with it off). */
int fusb302_measure_source_cc(fusb302_t *device, fusb302_polarity_t cc,
                              fusb302_cc_status_t *status, uint8_t *bc_lvl)
{
    int rc;
    uint8_t status0;

    if (device == NULL || status == NULL)
        return -1;
    if ((rc = write_reg(device, REG_CONTROL2, CONTROL2_MODE_DRP)) != 0)
        return rc;
    if ((rc = write_reg(device, REG_SWITCHES0,
                        SW0_CC1_PU | SW0_CC2_PU | active_measure(cc))) != 0)
        return rc;
    device->io.delay_us(device->io.context, 300u);
    if ((rc = read_reg(device, REG_STATUS0, &status0)) != 0)
        return rc;
    status0 &= 0x03u;
    if (bc_lvl != NULL)
        *bc_lvl = status0;
    *status = status0 == 0u ? FUSB302_CC_RA
            : status0 == 3u ? FUSB302_CC_OPEN
                            : FUSB302_CC_RD;
    return 0;
}

const char *fusb302_cc_status_name(fusb302_cc_status_t status)
{
    switch (status) {
    case FUSB302_CC_RA:   return "Ra";
    case FUSB302_CC_RD:   return "Rd";
    default:              return "open";
    }
}

int fusb302_configure_sink(fusb302_t *device,
                           fusb302_polarity_t polarity)
{
    int rc;
    device->polarity = polarity;
    device->source_role = false;
    device->data_role_dfp = false;
    device->rx_enabled = false;

    if ((rc = write_reg(device, REG_CONTROL2, CONTROL2_MODE_DRP)) != 0)
        return rc;
    if ((rc = write_reg(device, REG_SWITCHES0,
                        SW0_CC1_PD | SW0_CC2_PD | active_measure(polarity))) != 0)
        return rc;
    return write_reg(device, REG_SWITCHES1, SW1_PD_REV20);
}

int fusb302_set_data_role(fusb302_t *device, bool dfp)
{
    device->data_role_dfp = dfp;
    /* Rewrite SWITCHES1 with the new role bits, preserving RX state. */
    return fusb302_set_pd_receiver(device, device->rx_enabled);
}

int fusb302_poll_events(fusb302_t *device, fusb302_events_t *events)
{
    uint8_t interrupt_main;
    uint8_t interrupt_a;
    uint8_t interrupt_b;
    uint8_t status1a;
    uint8_t status0;
    int rc;

    if (events == NULL)
        return -1;
    memset(events, 0, sizeof(*events));

    if ((rc = read_reg(device, REG_INTERRUPT, &interrupt_main)) != 0)
        return rc;
    if ((rc = read_reg(device, REG_INTERRUPTA, &interrupt_a)) != 0)
        return rc;
    if ((rc = read_reg(device, REG_INTERRUPTB, &interrupt_b)) != 0)
        return rc;

    if ((interrupt_a & INTERRUPTA_TOGGLE_DONE) != 0u) {
        events->bits |= FUSB302_EVENT_TOGGLE_DONE;
        if ((rc = read_reg(device, REG_STATUS1A, &status1a)) != 0)
            return rc;
        switch ((status1a >> 3) & 0x7u) {
        case 1: events->toggle_result = FUSB302_TOGGLE_ATTACHED_SOURCE_CC1; break;
        case 2: events->toggle_result = FUSB302_TOGGLE_ATTACHED_SOURCE_CC2; break;
        case 5: events->toggle_result = FUSB302_TOGGLE_ATTACHED_SINK_CC1; break;
        case 6: events->toggle_result = FUSB302_TOGGLE_ATTACHED_SINK_CC2; break;
        case 7: events->toggle_result = FUSB302_TOGGLE_AUDIO_ACCESSORY; break;
        default: events->toggle_result = FUSB302_TOGGLE_NONE; break;
        }
    }
    if ((interrupt_main & INTERRUPT_VBUS_OK) != 0u)
        events->bits |= FUSB302_EVENT_VBUS_CHANGED;
    if ((interrupt_main & INTERRUPT_COMP) != 0u)
        events->bits |= FUSB302_EVENT_CC_CHANGED;
    if ((interrupt_main & INTERRUPT_CRC) != 0u) {
        if ((rc = read_reg(device, REG_STATUS0, &status0)) != 0)
            return rc;
        /* ROOT CAUSE (2026-09-02, Cable Matters 8K HDMI / PD3.1-class
         * controller): the old code FLUSHED the RX FIFO whenever CRC_CHK
         * read 0 here. But CRC_CHK is a snapshot of the LAST packet's
         * check, and a fast partner sends its response within ~1 ms of
         * its GoodCRC — our poll read STATUS0 while that second frame was
         * still arriving, saw CRC_CHK=0 ("not yet valid"), and flushed the
         * FIFO: the valid GoodCRC (forensics: token E0, header 0x0841 with
         * our message IDs) AND the response behind it were discarded, 3/3
         * Discover SVIDs -> USB-only. Slow hub MCUs never hit it; the
         * BolAAzuL/VMM7100 hit it only on retries. The FUSB302 does not
         * deposit bad-CRC packets in the FIFO, and fusb302_receive()
         * rejects/flushes any frame whose SOP token is invalid, so: a
         * non-empty FIFO is simply a receive event. CRC_CHK=0 is now
         * trace-only (CRCF event with the frame head, for the record). */
        events->bits |= FUSB302_EVENT_RX_MESSAGE;
        if ((status0 & STATUS0_CRC_OK) == 0u) {
            events->bits |= FUSB302_EVENT_RX_CRC_FAIL;
            device->bad_frame[0] = 0u; device->bad_frame[1] = 0u; device->bad_frame[2] = 0u;
        }
    }
    if ((interrupt_b & INTERRUPTB_GOOD_CRC_SENT) != 0u)
        events->bits |= FUSB302_EVENT_RX_MESSAGE;
    if ((interrupt_a & INTERRUPTA_TX_SUCCESS) != 0u)
        events->bits |= FUSB302_EVENT_TX_SUCCESS;
    if ((interrupt_a & INTERRUPTA_RETRY_FAIL) != 0u)
        events->bits |= FUSB302_EVENT_TX_FAILED;
    if ((interrupt_a & INTERRUPTA_HARD_RESET) != 0u)
        events->bits |= FUSB302_EVENT_HARD_RESET;
    if ((interrupt_a & INTERRUPTA_FAULT) != 0u)
        events->bits |= FUSB302_EVENT_FAULT;

    return 0;
}

int fusb302_vbus_present(fusb302_t *device, bool *present)
{
    uint8_t status;
    int rc;
    if (present == NULL)
        return -1;
    rc = read_reg(device, REG_STATUS0, &status);
    if (rc == 0)
        *present = (status & STATUS0_VBUS_OK) != 0u;
    return rc;
}

int fusb302_source_detached(fusb302_t *device, bool *detached)
{
    uint8_t status;
    int rc;
    if (detached == NULL)
        return -1;
    rc = read_reg(device, REG_STATUS0, &status);
    if (rc == 0)
        *detached = (status & STATUS0_COMP) != 0u;
    return rc;
}

int fusb302_receive(fusb302_t *device, usb_pd_message_t *message)
{
    uint8_t status1;
    uint8_t first[3];
    uint8_t tail[USB_PD_MAX_DATA_OBJECTS * 4u + 4u];
    size_t payload_bytes;
    size_t tail_bytes;
    int rc;

    if (message == NULL)
        return -1;
    if ((rc = read_reg(device, REG_STATUS1, &status1)) != 0)
        return rc;
    if ((status1 & STATUS1_RX_EMPTY) != 0u)
        return 1;

    if ((rc = read_bytes(device, REG_FIFOS, first, sizeof(first))) != 0)
        return rc;
    if ((first[0] & 0xe0u) != 0xe0u) {
        (void)update_reg(device, REG_CONTROL1, 0u, CONTROL1_RX_FLUSH);
        return -1;
    }

    message->header = (uint16_t)first[1] | ((uint16_t)first[2] << 8);
    message->data_count = usb_pd_header_count(message->header);
    if (message->data_count > USB_PD_MAX_DATA_OBJECTS)
        return -1;
    payload_bytes = (size_t)message->data_count * 4u;
    tail_bytes = payload_bytes + 4u; /* FUSB302 appends the received CRC. */
    if ((rc = read_bytes(device, REG_FIFOS, tail, tail_bytes)) != 0)
        return rc;

    memset(message->data, 0, sizeof(message->data));
    for (size_t i = 0; i < message->data_count; ++i) {
        const size_t n = i * 4u;
        message->data[i] = (uint32_t)tail[n] |
                           ((uint32_t)tail[n + 1u] << 8) |
                           ((uint32_t)tail[n + 2u] << 16) |
                           ((uint32_t)tail[n + 3u] << 24);
    }
    return 0;
}

/* PD engine reset after a Hard Reset (sent or received): the FUSB302's
 * BMC/PD block otherwise wedges — observed 2026-09-02 (Cable Matters):
 * the next transmit after a partner Hard Reset produced neither TX_SUCCESS
 * nor RETRY_FAIL, ever, parking the stack with tx_busy set. PD_RESET
 * restarts the engine; both FIFOs are flushed. */
int fusb302_pd_reset(fusb302_t *device)
{
    int rc = write_reg(device, REG_RESET, RESET_PD);
    if (rc != 0)
        return rc;
    rc = update_reg(device, REG_CONTROL0, 0u, CONTROL0_TX_FLUSH);
    if (rc != 0)
        return rc;
    return update_reg(device, REG_CONTROL1, 0u, CONTROL1_RX_FLUSH);
}

int fusb302_transmit(fusb302_t *device, const usb_pd_message_t *message)
{
    uint8_t bytes[40];
    size_t n = 0u;
    size_t packed_length;

    if (device == NULL || message == NULL ||
        message->data_count > USB_PD_MAX_DATA_OBJECTS)
        return -1;

    packed_length = 2u + (size_t)message->data_count * 4u;
    bytes[n++] = TOKEN_SYNC1;
    bytes[n++] = TOKEN_SYNC1;
    bytes[n++] = TOKEN_SYNC1;
    bytes[n++] = TOKEN_SYNC2;
    bytes[n++] = (uint8_t)(TOKEN_PACKSYM | packed_length);
    bytes[n++] = (uint8_t)(message->header & 0xffu);
    bytes[n++] = (uint8_t)(message->header >> 8);
    for (size_t i = 0; i < message->data_count; ++i) {
        const uint32_t value = message->data[i];
        bytes[n++] = (uint8_t)(value & 0xffu);
        bytes[n++] = (uint8_t)((value >> 8) & 0xffu);
        bytes[n++] = (uint8_t)((value >> 16) & 0xffu);
        bytes[n++] = (uint8_t)((value >> 24) & 0xffu);
    }
    bytes[n++] = TOKEN_JAM_CRC;
    bytes[n++] = TOKEN_EOP;
    bytes[n++] = TOKEN_TX_OFF;
    bytes[n++] = TOKEN_TX_ON;
    return write_bytes(device, REG_FIFOS, bytes, n);
}

int fusb302_requalify_cc(fusb302_t *device, bool *present, bool *moved)
{
    /* Trigger C of the stale-session guard: mid-session CC ground truth.
     * A surviving stack can be measuring the MAC session's CC line while
     * the hub attached on the other orientation — its PD traffic then
     * never arrives (the no-RX hole: Trigger B unreachable) — or the
     * partner can be GONE with phantom VBUS backfeed hiding the detach.
     * Measures both CC pins (same flips as attach-time orientation
     * detect) and then restores ONLY SWITCHES0 to the configured-sink
     * value: configure_sink() is NOT a safe restore mid-session — it
     * clears rx_enabled and the DR-swapped data role. Caller gates this
     * to an idle bus; the two 300 us measure flips can clip an inbound
     * message, which PD's retry machinery absorbs. Sink role only. */
    int rc;
    uint8_t status0;
    uint8_t lvl_cc1, lvl_cc2;
    fusb302_polarity_t detected;

    if (device == NULL || present == NULL || moved == NULL ||
        device->source_role)
        return -1;

    if ((rc = write_reg(device, REG_SWITCHES0,
                        SW0_CC1_PD | SW0_CC2_PD | SW0_MEASURE_CC1)) != 0)
        return rc;
    device->io.delay_us(device->io.context, 300u);
    if ((rc = read_reg(device, REG_STATUS0, &status0)) != 0)
        return rc;
    lvl_cc1 = status0 & 0x03u;

    if ((rc = write_reg(device, REG_SWITCHES0,
                        SW0_CC1_PD | SW0_CC2_PD | SW0_MEASURE_CC2)) != 0)
        return rc;
    device->io.delay_us(device->io.context, 300u);
    if ((rc = read_reg(device, REG_STATUS0, &status0)) != 0)
        return rc;
    lvl_cc2 = status0 & 0x03u;

    /* restore the configured sink measure path, nothing else */
    rc = write_reg(device, REG_SWITCHES0,
                   SW0_CC1_PD | SW0_CC2_PD | active_measure(device->polarity));
    if (rc != 0)
        return rc;

    *present = (lvl_cc1 != 0u) != (lvl_cc2 != 0u);
    detected = lvl_cc2 > lvl_cc1 ? FUSB302_POLARITY_CC2
                                 : FUSB302_POLARITY_CC1;
    *moved = *present && (detected != device->polarity);
    return 0;
}

int fusb302_verify_powered(fusb302_t *device, bool *intact)
{
    /* Stale-session guard signature: REG_POWER is written to POWER_ALL
     * (0x0F) at init/configure and never lowered while the port runs;
     * its POR default is 0x01. Reading anything else means the chip
     * reset (rail sag) underneath a live stack — the swap-gap
     * mixed-survival case (root-caused 08-26: the ESP32 rides through
     * a 1-3 s unpowered gap on bulk caps; a browned-out FUSB302 makes
     * the stack deaf while it believes it is attached). */
    uint8_t v;
    int rc;
    if (device == NULL || intact == NULL)
        return -1;
    rc = read_reg(device, REG_POWER, &v);
    if (rc != 0)
        return rc;
    *intact = (v == POWER_ALL);
    return 0;
}

int fusb302_send_hard_reset(fusb302_t *device)
{
    return update_reg(device, REG_CONTROL3, 0u, CONTROL3_SEND_HARD_RESET);
}
