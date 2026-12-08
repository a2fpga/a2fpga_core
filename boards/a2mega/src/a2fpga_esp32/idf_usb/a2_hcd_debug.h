/*
 * A2FPGA additions to the vendored ESP-IDF host controller driver
 * (idf_hcd_dwc.c): a snapshot of which pipe holds each hardware host
 * channel, and counters of the shared control channel scheme.
 */
#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    bool     used;
    uint8_t  dev_addr;
    uint8_t  ep_addr;      /* bEndpointAddress */
    uint8_t  type;         /* 0 control, 1 isochronous, 2 bulk, 3 interrupt */
    uint16_t interval;     /* periodic endpoints, in frames */
} a2_hcd_chan_info_t;

typedef struct {
    uint32_t binds;         /* control transfers that got a channel */
    uint32_t waits;         /* control transfers that found none free and queued */
    uint32_t kicks;         /* queued control transfers started on a release */
    uint32_t alloc_retries; /* non-control pipe opens that waited for a channel */
    uint8_t  ctrl_bound;    /* channels held by control pipes now */
    uint8_t  ctrl_unbound;  /* control pipes holding no channel now */
    uint8_t  allocated;     /* channels in use now */
    uint8_t  max_alloc;     /* most in use at once */
    uint8_t  pipes;         /* open pipes */
} a2_hcd_chan_stats_t;

/* Fills up to max entries, one per hardware channel; returns the channel
 * count (0 before the host port is up). stats may be NULL. */
int a2_hcd_chan_snapshot(a2_hcd_chan_info_t *chans, int max, a2_hcd_chan_stats_t *stats);

#ifdef __cplusplus
}
#endif
