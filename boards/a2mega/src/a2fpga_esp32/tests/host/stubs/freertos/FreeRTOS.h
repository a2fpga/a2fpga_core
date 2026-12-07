/* Host-test stub: the parts of FreeRTOS gs_socket.c uses (gs type pacing). */
#pragma once
#include <stdint.h>
typedef uint32_t TickType_t;
#define pdMS_TO_TICKS(ms) ((TickType_t)(ms))
