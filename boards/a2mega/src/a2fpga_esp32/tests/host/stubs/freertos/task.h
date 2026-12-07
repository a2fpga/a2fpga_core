/* Host-test stub: vTaskDelay is a no-op (the tests do not time the pacing). */
#pragma once
#include "freertos/FreeRTOS.h"
static inline void vTaskDelay(TickType_t ticks) { (void)ticks; }
