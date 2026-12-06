// SPDX-License-Identifier: Apache-2.0
//
// Zero-time-stamp arithmetic for a device clocked from the host clock. Pure integer math, shared
// by the driver (with mach_absolute_time()) and the harness (with simulated times), so the long
// simulated runs test exactly the code the driver executes. Real-time safe: no calls except the
// compiler's 128-bit division helper.

#ifndef SC_CLOCK_H
#define SC_CLOCK_H

#include <stdint.h>

#define SC_CLOCK_INLINE static inline __attribute__((always_inline))

// mach_timebase_info: nanoseconds = ticks * numer / denom.
typedef struct { uint32_t numer, denom; } sc_timebase;

// Host ticks from the anchor to the start of period n:  floor(n · P / R), where
// P = periodFrames · 1e9 · denom and R = rateHz · numer (ticks per period = P / R exactly).
SC_CLOCK_INLINE uint64_t sc_period_offset(uint64_t n, uint32_t periodFrames, uint32_t rateHz, sc_timebase tb) {
    __uint128_t p = (__uint128_t)periodFrames * 1000000000u * tb.denom;
    __uint128_t r = (__uint128_t)rateHz * tb.numer;
    return (uint64_t)(((__uint128_t)n * p) / r);
}

// The most recent period start at or before `now`: the largest n with sc_period_offset(n) <= now − anchor,
// which is n = floor(((E + 1) · R − 1) / P) for E = now − anchor. Exact for any uptime, no drift.
SC_CLOCK_INLINE void sc_zero_timestamp(uint64_t anchor, uint64_t now, uint32_t periodFrames, uint32_t rateHz,
                                     sc_timebase tb, double *outSampleTime, uint64_t *outHostTime) {
    if (now <= anchor || rateHz == 0 || periodFrames == 0 || tb.numer == 0 || tb.denom == 0) {
        *outSampleTime = 0;
        *outHostTime = anchor;
        return;
    }
    uint64_t elapsed = now - anchor;
    __uint128_t p = (__uint128_t)periodFrames * 1000000000u * tb.denom;
    __uint128_t r = (__uint128_t)rateHz * tb.numer;
    uint64_t n = (uint64_t)((((__uint128_t)elapsed + 1) * r - 1) / p);
    *outSampleTime = (double)n * (double)periodFrames;
    *outHostTime = anchor + sc_period_offset(n, periodFrames, rateHz, tb);
}

#endif
