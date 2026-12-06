// SPDX-License-Identifier: Apache-2.0
//
// Volume taper shared by the driver and the harness: gain = scalar², i.e. dB = 40·log10(scalar),
// floored at kSCV_VolumeMinDB, where scalar 0 and the floor map onto each other.

#ifndef SC_VOLUME_H
#define SC_VOLUME_H

#include <math.h>
#include "SyncCastVirtualOutput.h"

static inline float sc_scalar_to_db(float s) {
    if (!(s > 0.0f)) return kSCV_VolumeMinDB;          // also NaN
    if (s >= 1.0f) return kSCV_VolumeMaxDB;
    float db = 40.0f * log10f(s);
    return db < kSCV_VolumeMinDB ? kSCV_VolumeMinDB : db;
}

static inline float sc_db_to_scalar(float db) {
    if (!(db > kSCV_VolumeMinDB)) return 0.0f;          // also NaN
    if (db >= kSCV_VolumeMaxDB) return 1.0f;
    return powf(10.0f, db / 40.0f);
}

#endif
