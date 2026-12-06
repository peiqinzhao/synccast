// SPDX-License-Identifier: Apache-2.0
//
// SyncCast virtual output: an AudioServerPlugIn with one output-only stereo device that discards
// its audio and reports a run-time-settable latency. See SyncCastVirtualOutput.h for the interface
// and docs/virtual-output.md for the why.
//
// Threads:
//   * Host threads call the property and configuration functions; non-IO state lives under gLock.
//   * The host's real-time IO thread calls SC_IO_* only. Those take no locks, allocate nothing and
//     make no calls except mach_absolute_time(); the clock parameters they need are published
//     through a sequence lock (writers hold gLock and never run on the IO thread).
//   * gQueue (serial) runs the lease timer, configuration-change requests, deferred notifications
//     and storage writes.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <math.h>
#include <os/log.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <string.h>

#include "SyncCastVirtualOutput.h"
#include "sc_clock.h"
#include "sc_volume.h"

#define SC_EXPORT __attribute__((visibility("default")))
#define SC_ALWAYS_INLINE static inline __attribute__((always_inline))

enum {
    kObj_PlugIn = kAudioObjectPlugInObject,
    kObj_Device = 2,
    kObj_Stream = 3,
    kObj_Volume = 4,
    kObj_Mute   = 5,
};

enum { kChangeAction_Apply = 1 };

#define kChannels           2u
#define kBytesPerFrame      (kChannels * (UInt32)sizeof(Float32))
#define kDefaultSampleRate  48000.0
#define kRequestTimeout     5.0      /* seconds after which an unanswered change request is re-sent */

static const Float64 kSampleRates[] = { 44100.0, 48000.0 };
#define kNumSampleRates ((UInt32)(sizeof(kSampleRates) / sizeof(kSampleRates[0])))

// ---- Interface table -------------------------------------------------------------------------

static HRESULT  SC_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface);
static ULONG    SC_AddRef(void *inDriver);
static ULONG    SC_Release(void *inDriver);
static OSStatus SC_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus SC_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription,
                                const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID);
static OSStatus SC_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus SC_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                   const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus SC_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                      const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus SC_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                    UInt64 inChangeAction, void *inChangeInfo);
static OSStatus SC_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                  UInt64 inChangeAction, void *inChangeInfo);
static Boolean  SC_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                               const AudioObjectPropertyAddress *inAddress);
static OSStatus SC_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                      const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable);
static OSStatus SC_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                       const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize,
                                       const void *inQualifierData, UInt32 *outDataSize);
static OSStatus SC_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                   const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize,
                                   const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData);
static OSStatus SC_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                   const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize,
                                   const void *inQualifierData, UInt32 inDataSize, const void *inData);
static OSStatus SC_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus SC_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus SC_IO_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                       Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed);
static OSStatus SC_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                     UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace);
static OSStatus SC_IO_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                       UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                       const AudioServerPlugInIOCycleInfo *inIOCycleInfo);
static OSStatus SC_IO_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID,
                                    UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                    const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer, void *ioSecondaryBuffer);
static OSStatus SC_IO_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                     UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                     const AudioServerPlugInIOCycleInfo *inIOCycleInfo);

static AudioServerPlugInDriverInterface gInterface = {
    ._reserved                        = NULL,
    .QueryInterface                   = SC_QueryInterface,
    .AddRef                           = SC_AddRef,
    .Release                          = SC_Release,
    .Initialize                       = SC_Initialize,
    .CreateDevice                     = SC_CreateDevice,
    .DestroyDevice                    = SC_DestroyDevice,
    .AddDeviceClient                  = SC_AddDeviceClient,
    .RemoveDeviceClient               = SC_RemoveDeviceClient,
    .PerformDeviceConfigurationChange = SC_PerformDeviceConfigurationChange,
    .AbortDeviceConfigurationChange   = SC_AbortDeviceConfigurationChange,
    .HasProperty                      = SC_HasProperty,
    .IsPropertySettable               = SC_IsPropertySettable,
    .GetPropertyDataSize              = SC_GetPropertyDataSize,
    .GetPropertyData                  = SC_GetPropertyData,
    .SetPropertyData                  = SC_SetPropertyData,
    .StartIO                          = SC_StartIO,
    .StopIO                           = SC_StopIO,
    .GetZeroTimeStamp                 = SC_IO_GetZeroTimeStamp,
    .WillDoIOOperation                = SC_WillDoIOOperation,
    .BeginIOOperation                 = SC_IO_BeginIOOperation,
    .DoIOOperation                    = SC_IO_DoIOOperation,
    .EndIOOperation                   = SC_IO_EndIOOperation,
};
static AudioServerPlugInDriverInterface *gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef const gDriverRef = &gInterfacePtr;

// ---- State -----------------------------------------------------------------------------------

static _Atomic(ULONG) gRefCount = 0;
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static AudioServerPlugInHostRef gHost;      // set once in Initialize
static dispatch_queue_t gQueue;
static dispatch_source_t gLeaseTimer;
static sc_timebase gTimebase = { 1, 1 };
static os_log_t gLog;

// Everything here is guarded by gLock.
static struct {
    Float64 sampleRate;           // applied
    Float64 pendingSampleRate;    // requested, waiting for perform; 0 = none
    UInt32  latencyFrames;        // applied: what kAudioDevicePropertyLatency reports
    Float64 requestedLatency;     // seconds, from the live lease; 0 = none
    UInt64  leaseExpiry;          // host ticks; 0 = no lease
    pid_t   controllerPID;
    bool    changeOutstanding;    // a request was sent and neither performed nor aborted yet
    UInt64  changeRequestedAt;    // host ticks
    UInt64  lastLatencyChangeAt;  // host ticks of the last applied latency change; 0 = never
    bool    deferredCheckScheduled;
    UInt32  ioStartCount;
    UInt32  clientCount;
    UInt64  anchorHostTime;
    UInt64  seed;
    Float32 volume;
    bool    mute;
    bool    streamActive;
    UInt64  latencyChanges;
    UInt64  leaseExpiries;
} S = {
    .sampleRate = kDefaultSampleRate,
    .volume = 1.0f,
    .streamActive = true,
};

// Clock parameters for the IO thread (sequence lock; odd seq = write in progress).
static struct {
    _Atomic(uint32_t) seq;
    _Atomic(uint64_t) anchor;
    _Atomic(uint64_t) seed;
    _Atomic(uint32_t) rateHz;
    _Atomic(uint32_t) running;
} gClock;

// IO counters (relaxed atomics, lock-free on arm64 and x86_64).
static _Atomic(uint64_t) gIOCycles;
static _Atomic(uint64_t) gIOFrames;
static _Atomic(uint64_t) gLastAudioHostTime;

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "64-bit atomics must be lock-free for the IO path");
_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "32-bit atomics must be lock-free for the IO path");

// ---- Small helpers ---------------------------------------------------------------------------

static UInt64 SecondsToTicks(Float64 s) {
    if (!(s > 0)) return 0;
    return (UInt64)(s * 1e9 * (Float64)gTimebase.denom / (Float64)gTimebase.numer);
}

static Float64 TicksToSeconds(UInt64 t) {
    return (Float64)t * (Float64)gTimebase.numer / (Float64)gTimebase.denom / 1e9;
}

static bool IsSupportedRate(Float64 r) {
    for (UInt32 i = 0; i < kNumSampleRates; i++) if (r == kSampleRates[i]) return true;
    return false;
}

static UInt32 LatencyFrames(Float64 seconds, Float64 rate) {
    if (!(seconds > 0)) return 0;
    return (UInt32)llround(seconds * rate);
}

static void FillASBD(AudioStreamBasicDescription *d, Float64 rate) {
    memset(d, 0, sizeof(*d));
    d->mSampleRate = rate;
    d->mFormatID = kAudioFormatLinearPCM;
    d->mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    d->mBytesPerPacket = kBytesPerFrame;
    d->mFramesPerPacket = 1;
    d->mBytesPerFrame = kBytesPerFrame;
    d->mChannelsPerFrame = kChannels;
    d->mBitsPerChannel = 32;
}

static bool IsSupportedASBD(const AudioStreamBasicDescription *d) {
    AudioStreamBasicDescription ref;
    FillASBD(&ref, d->mSampleRate);
    return IsSupportedRate(d->mSampleRate)
        && d->mFormatID == ref.mFormatID
        && (d->mFormatFlags & ~(UInt32)kAudioFormatFlagIsNonMixable) == ref.mFormatFlags
        && d->mBytesPerPacket == ref.mBytesPerPacket
        && d->mFramesPerPacket == ref.mFramesPerPacket
        && d->mBytesPerFrame == ref.mBytesPerFrame
        && d->mChannelsPerFrame == ref.mChannelsPerFrame
        && d->mBitsPerChannel == ref.mBitsPerChannel;
}

static void Notify(AudioObjectID obj, UInt32 n, const AudioObjectPropertyAddress *addrs) {
    AudioServerPlugInHostRef h = gHost;
    if (h != NULL && h->PropertiesChanged != NULL) h->PropertiesChanged(h, obj, n, addrs);
}

static const AudioObjectPropertyAddress kAddrCustomLatency = { kSCV_PropertyLatency, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
static const AudioObjectPropertyAddress kAddrStatus        = { kSCV_PropertyStatus,  kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };

// ---- Clock publication -----------------------------------------------------------------------

// gLock held; never called on the IO thread.
static void PublishClockLocked(void) {
    uint32_t s = atomic_load_explicit(&gClock.seq, memory_order_relaxed);
    atomic_store_explicit(&gClock.seq, s + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&gClock.anchor, S.anchorHostTime, memory_order_relaxed);
    atomic_store_explicit(&gClock.seed, S.seed, memory_order_relaxed);
    atomic_store_explicit(&gClock.rateHz, (uint32_t)S.sampleRate, memory_order_relaxed);
    atomic_store_explicit(&gClock.running, S.ioStartCount > 0 ? 1u : 0u, memory_order_relaxed);
    atomic_store_explicit(&gClock.seq, s + 2, memory_order_release);
}

// IO thread. Writers only run while IO is stopped or (rarely) during a configuration change, and
// their critical section is a handful of stores, so this practically never retries; the bound
// keeps a pathological case from spinning forever.
SC_ALWAYS_INLINE bool ReadClock(uint64_t *anchor, uint64_t *seed, uint32_t *rate, uint32_t *running) {
    for (int i = 0; i < 4096; i++) {
        uint32_t s1 = atomic_load_explicit(&gClock.seq, memory_order_acquire);
        if (s1 & 1u) continue;
        uint64_t a = atomic_load_explicit(&gClock.anchor, memory_order_relaxed);
        uint64_t sd = atomic_load_explicit(&gClock.seed, memory_order_relaxed);
        uint32_t r = atomic_load_explicit(&gClock.rateHz, memory_order_relaxed);
        uint32_t run = atomic_load_explicit(&gClock.running, memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit(&gClock.seq, memory_order_relaxed) == s1) {
            *anchor = a; *seed = sd; *rate = r; *running = run;
            return true;
        }
    }
    return false;
}

// ---- Settings storage --------------------------------------------------------------------------

static CFStringRef const kStorageKey = CFSTR("settings");

static void AddNumber(CFMutableDictionaryRef d, const char *key, CFNumberType type, const void *value) {
    CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
    CFNumberRef n = CFNumberCreate(NULL, type, value);
    if (k != NULL && n != NULL) CFDictionarySetValue(d, k, n);
    if (n != NULL) CFRelease(n);
    if (k != NULL) CFRelease(k);
}

static void AddBool(CFMutableDictionaryRef d, const char *key, bool value) {
    CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
    if (k != NULL) {
        CFDictionarySetValue(d, k, value ? kCFBooleanTrue : kCFBooleanFalse);
        CFRelease(k);
    }
}

static bool GetDouble(CFDictionaryRef d, CFStringRef key, Float64 *out) {
    CFTypeRef v = CFDictionaryGetValue(d, key);
    if (v == NULL || CFGetTypeID(v) != CFNumberGetTypeID()) return false;
    return CFNumberGetValue((CFNumberRef)v, kCFNumberFloat64Type, out);
}

static void PersistSettings(void *ctx) {
    (void)ctx;
    pthread_mutex_lock(&gLock);
    Float64 volume = S.volume, rate = S.sampleRate;
    bool mute = S.mute;
    pthread_mutex_unlock(&gLock);

    CFMutableDictionaryRef d = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (d == NULL) return;
    AddNumber(d, "volume", kCFNumberFloat64Type, &volume);
    AddNumber(d, "sampleRate", kCFNumberFloat64Type, &rate);
    AddBool(d, "mute", mute);
    AudioServerPlugInHostRef h = gHost;
    if (h != NULL && h->WriteToStorage != NULL) h->WriteToStorage(h, kStorageKey, d);
    CFRelease(d);
}

static void SchedulePersist(void) {
    if (gQueue != NULL) dispatch_async_f(gQueue, NULL, PersistSettings);
}

static void LoadSettings(void) {
    if (gHost == NULL || gHost->CopyFromStorage == NULL) return;
    CFPropertyListRef p = NULL;
    if (gHost->CopyFromStorage(gHost, kStorageKey, &p) != noErr || p == NULL) return;
    if (CFGetTypeID(p) == CFDictionaryGetTypeID()) {
        CFDictionaryRef d = (CFDictionaryRef)p;
        Float64 v;
        if (GetDouble(d, CFSTR("volume"), &v) && v >= 0 && v <= 1) S.volume = (Float32)v;
        if (GetDouble(d, CFSTR("sampleRate"), &v) && IsSupportedRate(v)) S.sampleRate = v;
        CFTypeRef m = CFDictionaryGetValue(d, CFSTR("mute"));
        if (m != NULL && CFGetTypeID(m) == CFBooleanGetTypeID()) S.mute = CFBooleanGetValue((CFBooleanRef)m);
    }
    CFRelease(p);
}

// ---- Configuration changes ---------------------------------------------------------------------
//
// Latency and sample rate are IO state, so they change only inside PerformDeviceConfigurationChange,
// which the host calls after we ask with RequestDeviceConfigurationChange (sent from gQueue, never
// from inside a host call). One request is outstanding at a time; perform applies whatever is
// wanted at that moment, so bursts of changes collapse into one. Latency-only changes are spaced at
// least kSCV_MinChangeInterval apart because each one restarts IO for every client of the device.

typedef enum { kChange_None, kChange_RequestNow, kChange_Deferred } ChangeDecision;

static void RequestChange(void *ctx);
static void DeferredCheck(void *ctx);

static bool ChangeWantedLocked(void) {
    Float64 rate = S.pendingSampleRate != 0 ? S.pendingSampleRate : S.sampleRate;
    return rate != S.sampleRate || LatencyFrames(S.requestedLatency, rate) != S.latencyFrames;
}

// gLock held. Returns what the caller must do once it has dropped the lock (see Act).
static ChangeDecision EvaluateChangeLocked(UInt64 now, UInt64 *outDelayTicks) {
    if (!ChangeWantedLocked()) return kChange_None;
    if (S.changeOutstanding && now - S.changeRequestedAt < SecondsToTicks(kRequestTimeout)) return kChange_None;
    bool rateChange = S.pendingSampleRate != 0 && S.pendingSampleRate != S.sampleRate;
    if (!rateChange && S.lastLatencyChangeAt != 0) {
        UInt64 gap = SecondsToTicks(kSCV_MinChangeInterval);
        UInt64 since = now - S.lastLatencyChangeAt;
        if (since < gap) {
            if (S.deferredCheckScheduled) return kChange_None;
            S.deferredCheckScheduled = true;
            *outDelayTicks = gap - since;
            return kChange_Deferred;
        }
    }
    S.changeOutstanding = true;
    S.changeRequestedAt = now;
    return kChange_RequestNow;
}

static void Act(ChangeDecision d, UInt64 delayTicks) {
    if (gQueue == NULL) return;
    if (d == kChange_RequestNow) {
        dispatch_async_f(gQueue, NULL, RequestChange);
    } else if (d == kChange_Deferred) {
        int64_t ns = (int64_t)(TicksToSeconds(delayTicks) * 1e9) + 2000000;
        dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, ns), gQueue, NULL, DeferredCheck);
    }
}

static void RequestChange(void *ctx) {
    (void)ctx;
    pthread_mutex_lock(&gLock);
    if (!ChangeWantedLocked()) {           // superseded (e.g. value set back) before we got here
        S.changeOutstanding = false;
        pthread_mutex_unlock(&gLock);
        return;
    }
    AudioServerPlugInHostRef h = gHost;
    pthread_mutex_unlock(&gLock);
    OSStatus err = (h != NULL && h->RequestDeviceConfigurationChange != NULL)
        ? h->RequestDeviceConfigurationChange(h, kObj_Device, kChangeAction_Apply, NULL)
        : kAudioHardwareNotRunningError;
    if (err != noErr) {
        pthread_mutex_lock(&gLock);
        S.changeOutstanding = false;
        S.pendingSampleRate = 0;
        pthread_mutex_unlock(&gLock);
        if (gLog) os_log_error(gLog, "configuration change request failed: %d", (int)err);
    }
}

static void DeferredCheck(void *ctx) {
    (void)ctx;
    UInt64 delay = 0;
    pthread_mutex_lock(&gLock);
    S.deferredCheckScheduled = false;
    ChangeDecision d = EvaluateChangeLocked(mach_absolute_time(), &delay);
    pthread_mutex_unlock(&gLock);
    Act(d, delay);
}

static void NotifyLatencyApplied(void *ctx) {
    (void)ctx;
    const AudioObjectPropertyAddress addrs[] = {
        { kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain },
        { kAudioDevicePropertyLatency, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
        kAddrCustomLatency,
        kAddrStatus,
    };
    Notify(kObj_Device, 4, addrs);
}

static void NotifyCustom(void *ctx) {
    (void)ctx;
    const AudioObjectPropertyAddress addrs[] = { kAddrCustomLatency, kAddrStatus };
    Notify(kObj_Device, 2, addrs);
}

// ---- Lease -------------------------------------------------------------------------------------

// gLock held.
static void ArmLeaseTimerLocked(UInt64 now) {
    if (gLeaseTimer == NULL) return;
    if (S.leaseExpiry == 0) {
        dispatch_source_set_timer(gLeaseTimer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        return;
    }
    UInt64 remaining = S.leaseExpiry > now ? S.leaseExpiry - now : 0;
    int64_t ns = (int64_t)(TicksToSeconds(remaining) * 1e9) + 1000000;
    dispatch_source_set_timer(gLeaseTimer, dispatch_time(DISPATCH_TIME_NOW, ns), DISPATCH_TIME_FOREVER, 20 * NSEC_PER_MSEC);
}

static void LeaseTimerFired(void *ctx) {
    (void)ctx;
    UInt64 delay = 0;
    ChangeDecision d = kChange_None;
    bool expired = false;
    Float64 was = 0;
    pthread_mutex_lock(&gLock);
    UInt64 now = mach_absolute_time();
    if (S.leaseExpiry != 0 && now >= S.leaseExpiry) {
        was = S.requestedLatency;
        S.requestedLatency = 0;
        S.leaseExpiry = 0;
        S.controllerPID = 0;
        S.leaseExpiries++;
        expired = true;
        d = EvaluateChangeLocked(now, &delay);
    }
    ArmLeaseTimerLocked(now);
    pthread_mutex_unlock(&gLock);
    Act(d, delay);
    if (expired) {
        NotifyCustom(NULL);
        if (gLog) os_log(gLog, "latency lease expired (was %.3f s); falling back to 0", was);
    }
}

static OSStatus ParseLatencyValue(CFPropertyListRef v, Float64 *outLatency, Float64 *outLease) {
    Float64 latency = 0, lease = kSCV_DefaultLeaseSeconds;
    if (v == NULL) return kAudioHardwareIllegalOperationError;
    CFTypeID t = CFGetTypeID(v);
    if (t == CFNumberGetTypeID()) {
        if (!CFNumberGetValue((CFNumberRef)v, kCFNumberFloat64Type, &latency)) return kAudioHardwareIllegalOperationError;
    } else if (t == CFDictionaryGetTypeID()) {
        if (!GetDouble((CFDictionaryRef)v, CFSTR(kSCV_KeyLatency), &latency)) return kAudioHardwareIllegalOperationError;
        CFTypeRef l = CFDictionaryGetValue((CFDictionaryRef)v, CFSTR(kSCV_KeyLease));
        if (l != NULL && !GetDouble((CFDictionaryRef)v, CFSTR(kSCV_KeyLease), &lease)) return kAudioHardwareIllegalOperationError;
    } else {
        return kAudioHardwareIllegalOperationError;
    }
    if (!isfinite(latency) || latency < 0) return kAudioHardwareIllegalOperationError;
    if (!isfinite(lease) || lease <= 0) return kAudioHardwareIllegalOperationError;
    if (latency > kSCV_MaxLatencySeconds) latency = kSCV_MaxLatencySeconds;
    if (lease < kSCV_MinLeaseSeconds) lease = kSCV_MinLeaseSeconds;
    if (lease > kSCV_MaxLeaseSeconds) lease = kSCV_MaxLeaseSeconds;
    *outLatency = latency;
    *outLease = lease;
    return noErr;
}

static OSStatus SetControllerLatency(pid_t pid, CFPropertyListRef value) {
    Float64 latency, lease;
    OSStatus err = ParseLatencyValue(value, &latency, &lease);
    if (err != noErr) return err;
    UInt64 delay = 0;
    pthread_mutex_lock(&gLock);
    UInt64 now = mach_absolute_time();
    Float64 before = S.requestedLatency;
    if (latency > 0) {
        S.requestedLatency = latency;
        S.leaseExpiry = now + SecondsToTicks(lease);
        if (S.leaseExpiry == 0) S.leaseExpiry = 1;
        S.controllerPID = pid;
    } else {
        S.requestedLatency = 0;
        S.leaseExpiry = 0;
        S.controllerPID = 0;
    }
    ArmLeaseTimerLocked(now);
    ChangeDecision d = EvaluateChangeLocked(now, &delay);
    bool changed = before != S.requestedLatency;
    pthread_mutex_unlock(&gLock);
    Act(d, delay);
    if (changed) {
        NotifyCustom(NULL);
        if (gLog) os_log(gLog, "controller (pid %d) requested latency %.3f s (lease %.1f s)", (int)pid, latency, lease);
    }
    return noErr;
}

static OSStatus RequestSampleRate(Float64 rate) {
    if (!IsSupportedRate(rate)) return kAudioDeviceUnsupportedFormatError;
    UInt64 delay = 0;
    pthread_mutex_lock(&gLock);
    S.pendingSampleRate = rate == S.sampleRate ? 0 : rate;
    ChangeDecision d = EvaluateChangeLocked(mach_absolute_time(), &delay);
    pthread_mutex_unlock(&gLock);
    Act(d, delay);
    return noErr;
}

static CFDictionaryRef CopyStatus(void) {
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (d == NULL) return NULL;
    pthread_mutex_lock(&gLock);
    UInt64 now = mach_absolute_time();
    Float64 latency = S.requestedLatency, rate = S.sampleRate, volume = S.volume;
    Float64 leaseRemaining = S.leaseExpiry > now ? TicksToSeconds(S.leaseExpiry - now) : 0;
    SInt64 frames = S.latencyFrames, pid = S.controllerPID, running = S.ioStartCount, clients = S.clientCount;
    SInt64 changes = (SInt64)S.latencyChanges, expiries = (SInt64)S.leaseExpiries;
    bool pending = S.changeOutstanding || S.deferredCheckScheduled || ChangeWantedLocked();
    bool mute = S.mute;
    pthread_mutex_unlock(&gLock);
    SInt64 cycles = (SInt64)atomic_load_explicit(&gIOCycles, memory_order_relaxed);
    SInt64 ioFrames = (SInt64)atomic_load_explicit(&gIOFrames, memory_order_relaxed);
    UInt64 lastAudio = atomic_load_explicit(&gLastAudioHostTime, memory_order_relaxed);
    Float64 sinceAudio = lastAudio == 0 ? -1.0 : (lastAudio >= now ? 0.0 : TicksToSeconds(now - lastAudio));

    CFDictionarySetValue(d, CFSTR(kSCV_StatusVersion), CFSTR(kSCV_Version));
    AddNumber(d, kSCV_StatusLatencySeconds, kCFNumberFloat64Type, &latency);
    AddNumber(d, kSCV_StatusLatencyFrames, kCFNumberSInt64Type, &frames);
    AddBool(d, kSCV_StatusChangePending, pending);
    AddNumber(d, kSCV_StatusLeaseRemaining, kCFNumberFloat64Type, &leaseRemaining);
    AddNumber(d, kSCV_StatusControllerPID, kCFNumberSInt64Type, &pid);
    AddNumber(d, kSCV_StatusSampleRate, kCFNumberFloat64Type, &rate);
    AddNumber(d, kSCV_StatusIORunning, kCFNumberSInt64Type, &running);
    AddNumber(d, kSCV_StatusClients, kCFNumberSInt64Type, &clients);
    AddNumber(d, kSCV_StatusIOCycles, kCFNumberSInt64Type, &cycles);
    AddNumber(d, kSCV_StatusIOFrames, kCFNumberSInt64Type, &ioFrames);
    AddNumber(d, kSCV_StatusSinceAudio, kCFNumberFloat64Type, &sinceAudio);
    AddNumber(d, kSCV_StatusLatencyChanges, kCFNumberSInt64Type, &changes);
    AddNumber(d, kSCV_StatusLeaseExpiries, kCFNumberSInt64Type, &expiries);
    AddNumber(d, kSCV_StatusVolume, kCFNumberFloat64Type, &volume);
    AddBool(d, kSCV_StatusMute, mute);
    return d;
}

// ---- IUnknown ------------------------------------------------------------------------------------

static HRESULT SC_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    if (inDriver != (void *)gDriverRef) return kAudioHardwareBadObjectError;
    if (outInterface == NULL) return kAudioHardwareIllegalOperationError;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (requested == NULL) return kAudioHardwareIllegalOperationError;
    HRESULT result = E_NOINTERFACE;
    *outInterface = NULL;
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        atomic_fetch_add(&gRefCount, 1);
        *outInterface = (LPVOID)gDriverRef;
        result = S_OK;
    }
    CFRelease(requested);
    return result;
}

static ULONG SC_AddRef(void *inDriver) {
    if (inDriver != (void *)gDriverRef) return 0;
    return atomic_fetch_add(&gRefCount, 1) + 1;
}

static ULONG SC_Release(void *inDriver) {
    if (inDriver != (void *)gDriverRef) return 0;
    ULONG c = atomic_load(&gRefCount);
    while (c > 0 && !atomic_compare_exchange_weak(&gRefCount, &c, c - 1)) {}
    return c > 0 ? c - 1 : 0;   // the driver object is static; nothing to free
}

// ---- Basic operations ----------------------------------------------------------------------------

static OSStatus SC_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inHost == NULL) return kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&gLock);
    if (gHost != NULL) { pthread_mutex_unlock(&gLock); return noErr; }
    gHost = inHost;
    mach_timebase_info_data_t tb;
    if (mach_timebase_info(&tb) == KERN_SUCCESS && tb.numer != 0 && tb.denom != 0) {
        gTimebase.numer = tb.numer;
        gTimebase.denom = tb.denom;
    }
    gLog = os_log_create(kSCV_BundleID, "driver");
    gQueue = dispatch_queue_create(kSCV_BundleID, DISPATCH_QUEUE_SERIAL);
    gLeaseTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
    if (gLeaseTimer != NULL) {
        dispatch_source_set_event_handler_f(gLeaseTimer, LeaseTimerFired);
        dispatch_source_set_timer(gLeaseTimer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        dispatch_resume(gLeaseTimer);
    }
    LoadSettings();
    PublishClockLocked();
    Float64 rate = S.sampleRate, volume = S.volume;
    pthread_mutex_unlock(&gLock);
    os_log(gLog, "SyncCast virtual output %{public}s loaded (%.0f Hz, volume %.2f)", kSCV_Version, rate, volume);
    return noErr;
}

static OSStatus SC_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription,
                                const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID) {
    (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return inDriver == gDriverRef ? kAudioHardwareUnsupportedOperationError : kAudioHardwareBadObjectError;
}

static OSStatus SC_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDeviceObjectID;
    return inDriver == gDriverRef ? kAudioHardwareUnsupportedOperationError : kAudioHardwareBadObjectError;
}

static OSStatus SC_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                   const AudioServerPlugInClientInfo *inClientInfo) {
    if (inDriver != gDriverRef || inDeviceObjectID != kObj_Device) return kAudioHardwareBadObjectError;
    if (inClientInfo == NULL) return kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&gLock);
    if (S.clientCount < UINT32_MAX) S.clientCount++;
    pthread_mutex_unlock(&gLock);
    return noErr;
}

static OSStatus SC_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                      const AudioServerPlugInClientInfo *inClientInfo) {
    if (inDriver != gDriverRef || inDeviceObjectID != kObj_Device) return kAudioHardwareBadObjectError;
    if (inClientInfo == NULL) return kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&gLock);
    if (S.clientCount > 0) S.clientCount--;
    pthread_mutex_unlock(&gLock);
    return noErr;
}

static OSStatus SC_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                    UInt64 inChangeAction, void *inChangeInfo) {
    (void)inChangeAction; (void)inChangeInfo;
    if (inDriver != gDriverRef || inDeviceObjectID != kObj_Device) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gLock);
    UInt64 now = mach_absolute_time();
    bool rateChanged = false;
    if (S.pendingSampleRate != 0 && S.pendingSampleRate != S.sampleRate) {
        S.sampleRate = S.pendingSampleRate;
        rateChanged = true;
    }
    S.pendingSampleRate = 0;
    UInt32 frames = LatencyFrames(S.requestedLatency, S.sampleRate);
    bool latencyChanged = frames != S.latencyFrames;
    S.latencyFrames = frames;
    if (latencyChanged) {
        S.latencyChanges++;
        S.lastLatencyChangeAt = now;
    }
    S.changeOutstanding = false;
    if (rateChanged) {
        // A new nominal rate is a new time line; the host normally has IO stopped here, but if a
        // client is still running, re-anchor so the zero time stamps stay consistent.
        S.seed++;
        if (S.ioStartCount > 0) S.anchorHostTime = now;
        PublishClockLocked();
    }
    Float64 rate = S.sampleRate;
    pthread_mutex_unlock(&gLock);

    if (rateChanged) SchedulePersist();
    if (latencyChanged && gQueue != NULL) dispatch_async_f(gQueue, NULL, NotifyLatencyApplied);
    if (gLog && (rateChanged || latencyChanged))
        os_log(gLog, "configuration applied: %.0f Hz, latency %u frames", rate, (unsigned)frames);
    return noErr;
}

static OSStatus SC_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                  UInt64 inChangeAction, void *inChangeInfo) {
    (void)inChangeAction; (void)inChangeInfo;
    if (inDriver != gDriverRef || inDeviceObjectID != kObj_Device) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gLock);
    S.changeOutstanding = false;
    S.pendingSampleRate = 0;
    pthread_mutex_unlock(&gLock);
    if (gLog) os_log(gLog, "configuration change aborted by the host");
    return noErr;
}

// ---- Property helpers ----------------------------------------------------------------------------

#define NEED_SIZE(size) do { if (inDataSize < (UInt32)(size)) return kAudioHardwareBadPropertySizeError; } while (0)
#define RETURN_VALUE(type, expr) do { \
        NEED_SIZE(sizeof(type)); \
        type value_ = (expr); \
        memcpy(outData, &value_, sizeof(type)); \
        *outDataSize = (UInt32)sizeof(type); \
        return noErr; \
    } while (0)
#define RETURN_CFSTRING(literal) RETURN_VALUE(CFStringRef, (CFStringRef)CFRetain(CFSTR(literal)))

typedef struct { AudioObjectID objectID; AudioClassID classID, baseClassID; } ObjectInfo;

static const ObjectInfo kDeviceChildren[] = {
    { kObj_Stream, kAudioStreamClassID,        kAudioObjectClassID },
    { kObj_Volume, kAudioVolumeControlClassID, kAudioLevelControlClassID },
    { kObj_Mute,   kAudioMuteControlClassID,   kAudioBooleanControlClassID },
};
static const ObjectInfo kPlugInChildren[] = {
    { kObj_Device, kAudioDeviceClassID, kAudioObjectClassID },
};

// Objects matching the optional class qualifier (an array of AudioClassID). Writes up to maxOut.
static UInt32 FilterObjects(const ObjectInfo *objects, UInt32 count, UInt32 qualifierSize, const void *qualifier,
                            AudioObjectID *out, UInt32 maxOut) {
    UInt32 nq = qualifier != NULL ? qualifierSize / (UInt32)sizeof(AudioClassID) : 0;
    UInt32 matched = 0;
    for (UInt32 i = 0; i < count; i++) {
        bool match = nq == 0;
        for (UInt32 j = 0; j < nq && !match; j++) {
            AudioClassID c;
            memcpy(&c, (const char *)qualifier + j * sizeof(AudioClassID), sizeof(c));
            match = c == objects[i].classID || c == objects[i].baseClassID || c == kAudioObjectClassID;
        }
        if (match) {
            if (out != NULL && matched < maxOut) out[matched] = objects[i].objectID;
            matched++;
        }
    }
    return matched;
}

static UInt32 DeviceChildCount(AudioObjectPropertyScope scope) {
    return scope == kAudioObjectPropertyScopeInput ? 0 : (UInt32)(sizeof(kDeviceChildren) / sizeof(kDeviceChildren[0]));
}

static UInt32 StreamCount(AudioObjectPropertyScope scope) {
    return scope == kAudioObjectPropertyScopeInput ? 0 : 1;
}

static const AudioServerPlugInCustomPropertyInfo kCustomProperties[] = {
    { kSCV_PropertyLatency, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone },
    { kSCV_PropertyStatus,  kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone },
};
#define kNumCustomProperties ((UInt32)(sizeof(kCustomProperties) / sizeof(kCustomProperties[0])))

#define kChannelLayoutSize ((UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + kChannels * sizeof(AudioChannelDescription)))

// ---- Plug-in object ------------------------------------------------------------------------------

static bool PlugIn_Has(const AudioObjectPropertyAddress *a) {
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
    case kAudioObjectPropertyOwner:
    case kAudioObjectPropertyManufacturer:
    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyBoxList:
    case kAudioPlugInPropertyTranslateUIDToBox:
    case kAudioPlugInPropertyDeviceList:
    case kAudioPlugInPropertyTranslateUIDToDevice:
    case kAudioPlugInPropertyClockDeviceList:
    case kAudioPlugInPropertyTranslateUIDToClockDevice:
    case kAudioPlugInPropertyResourceBundle:
        return true;
    }
    return false;
}

static OSStatus PlugIn_Size(const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 *outSize) {
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:              *outSize = sizeof(AudioClassID); return noErr;
    case kAudioObjectPropertyOwner:              *outSize = sizeof(AudioObjectID); return noErr;
    case kAudioObjectPropertyManufacturer:
    case kAudioPlugInPropertyResourceBundle:     *outSize = sizeof(CFStringRef); return noErr;
    case kAudioObjectPropertyOwnedObjects:       *outSize = FilterObjects(kPlugInChildren, 1, qs, q, NULL, 0) * (UInt32)sizeof(AudioObjectID); return noErr;
    case kAudioPlugInPropertyDeviceList:         *outSize = sizeof(AudioObjectID); return noErr;
    case kAudioPlugInPropertyBoxList:
    case kAudioPlugInPropertyClockDeviceList:    *outSize = 0; return noErr;
    case kAudioPlugInPropertyTranslateUIDToBox:
    case kAudioPlugInPropertyTranslateUIDToDevice:
    case kAudioPlugInPropertyTranslateUIDToClockDevice: *outSize = sizeof(AudioObjectID); return noErr;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus PlugIn_Get(const AudioObjectPropertyAddress *a, UInt32 qs, const void *q,
                           UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass:          RETURN_VALUE(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass:              RETURN_VALUE(AudioClassID, kAudioPlugInClassID);
    case kAudioObjectPropertyOwner:              RETURN_VALUE(AudioObjectID, kAudioObjectUnknown);
    case kAudioObjectPropertyManufacturer:       RETURN_CFSTRING(kSCV_Manufacturer);
    case kAudioPlugInPropertyResourceBundle:     RETURN_CFSTRING("");
    case kAudioObjectPropertyOwnedObjects: {
        UInt32 max = inDataSize / (UInt32)sizeof(AudioObjectID);
        UInt32 n = FilterObjects(kPlugInChildren, 1, qs, q, (AudioObjectID *)outData, max);
        *outDataSize = (n < max ? n : max) * (UInt32)sizeof(AudioObjectID);
        return noErr;
    }
    case kAudioPlugInPropertyDeviceList: {
        UInt32 written = inDataSize >= sizeof(AudioObjectID) ? 1 : 0;
        if (written) { AudioObjectID d = kObj_Device; memcpy(outData, &d, sizeof(d)); }
        *outDataSize = written * (UInt32)sizeof(AudioObjectID);
        return noErr;
    }
    case kAudioPlugInPropertyBoxList:
    case kAudioPlugInPropertyClockDeviceList:
        *outDataSize = 0;
        return noErr;
    case kAudioPlugInPropertyTranslateUIDToDevice:
    case kAudioPlugInPropertyTranslateUIDToBox:
    case kAudioPlugInPropertyTranslateUIDToClockDevice: {
        if (qs != sizeof(CFStringRef) || q == NULL) return kAudioHardwareBadPropertySizeError;
        CFStringRef uid;
        memcpy(&uid, q, sizeof(uid));
        AudioObjectID result = kAudioObjectUnknown;
        if (a->mSelector == kAudioPlugInPropertyTranslateUIDToDevice && uid != NULL
            && CFGetTypeID(uid) == CFStringGetTypeID() && CFStringCompare(uid, CFSTR(kSCV_DeviceUID), 0) == kCFCompareEqualTo)
            result = kObj_Device;
        RETURN_VALUE(AudioObjectID, result);
    }
    }
    return kAudioHardwareUnknownPropertyError;
}

// ---- Device object -------------------------------------------------------------------------------

static bool Device_Has(const AudioObjectPropertyAddress *a) {
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
    case kAudioObjectPropertyOwner:
    case kAudioObjectPropertyName:
    case kAudioObjectPropertyManufacturer:
    case kAudioObjectPropertyModelName:
    case kAudioObjectPropertyOwnedObjects:
    case kAudioObjectPropertyCustomPropertyInfoList:
    case kAudioObjectPropertyControlList:
    case kAudioDevicePropertyDeviceUID:
    case kAudioDevicePropertyModelUID:
    case kAudioDevicePropertyTransportType:
    case kAudioDevicePropertyRelatedDevices:
    case kAudioDevicePropertyClockDomain:
    case kAudioDevicePropertyDeviceIsAlive:
    case kAudioDevicePropertyDeviceIsRunning:
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
    case kAudioDevicePropertyLatency:
    case kAudioDevicePropertyStreams:
    case kAudioDevicePropertySafetyOffset:
    case kAudioDevicePropertyNominalSampleRate:
    case kAudioDevicePropertyAvailableNominalSampleRates:
    case kAudioDevicePropertyIsHidden:
    case kAudioDevicePropertyPreferredChannelsForStereo:
    case kAudioDevicePropertyPreferredChannelLayout:
    case kAudioDevicePropertyZeroTimeStampPeriod:
    case kAudioDevicePropertyConfigurationApplication:
    case kAudioDevicePropertyClockIsStable:
    case kSCV_PropertyLatency:
    case kSCV_PropertyStatus:
        return true;
    }
    return false;
}

static OSStatus Device_Settable(const AudioObjectPropertyAddress *a, Boolean *out) {
    if (!Device_Has(a)) return kAudioHardwareUnknownPropertyError;
    *out = a->mSelector == kAudioDevicePropertyNominalSampleRate || a->mSelector == kSCV_PropertyLatency;
    return noErr;
}

static OSStatus Device_Size(const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 *outSize) {
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:                     *outSize = sizeof(AudioClassID); return noErr;
    case kAudioObjectPropertyOwner:                     *outSize = sizeof(AudioObjectID); return noErr;
    case kAudioObjectPropertyName:
    case kAudioObjectPropertyManufacturer:
    case kAudioObjectPropertyModelName:
    case kAudioDevicePropertyDeviceUID:
    case kAudioDevicePropertyModelUID:
    case kAudioDevicePropertyConfigurationApplication:  *outSize = sizeof(CFStringRef); return noErr;
    case kAudioObjectPropertyOwnedObjects:
        *outSize = FilterObjects(kDeviceChildren, DeviceChildCount(a->mScope), qs, q, NULL, 0) * (UInt32)sizeof(AudioObjectID);
        return noErr;
    case kAudioObjectPropertyCustomPropertyInfoList:    *outSize = kNumCustomProperties * (UInt32)sizeof(AudioServerPlugInCustomPropertyInfo); return noErr;
    case kAudioObjectPropertyControlList:               *outSize = 2 * (UInt32)sizeof(AudioObjectID); return noErr;
    case kAudioDevicePropertyRelatedDevices:            *outSize = sizeof(AudioObjectID); return noErr;
    case kAudioDevicePropertyStreams:                   *outSize = StreamCount(a->mScope) * (UInt32)sizeof(AudioObjectID); return noErr;
    case kAudioDevicePropertyTransportType:
    case kAudioDevicePropertyClockDomain:
    case kAudioDevicePropertyDeviceIsAlive:
    case kAudioDevicePropertyDeviceIsRunning:
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
    case kAudioDevicePropertyLatency:
    case kAudioDevicePropertySafetyOffset:
    case kAudioDevicePropertyIsHidden:
    case kAudioDevicePropertyZeroTimeStampPeriod:
    case kAudioDevicePropertyClockIsStable:             *outSize = sizeof(UInt32); return noErr;
    case kAudioDevicePropertyNominalSampleRate:         *outSize = sizeof(Float64); return noErr;
    case kAudioDevicePropertyAvailableNominalSampleRates: *outSize = kNumSampleRates * (UInt32)sizeof(AudioValueRange); return noErr;
    case kAudioDevicePropertyPreferredChannelsForStereo:  *outSize = 2 * (UInt32)sizeof(UInt32); return noErr;
    case kAudioDevicePropertyPreferredChannelLayout:    *outSize = kChannelLayoutSize; return noErr;
    case kSCV_PropertyLatency:
    case kSCV_PropertyStatus:                           *outSize = sizeof(CFPropertyListRef); return noErr;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Device_Get(const AudioObjectPropertyAddress *a, UInt32 qs, const void *q,
                           UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass:                 RETURN_VALUE(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass:                     RETURN_VALUE(AudioClassID, kAudioDeviceClassID);
    case kAudioObjectPropertyOwner:                     RETURN_VALUE(AudioObjectID, kObj_PlugIn);
    case kAudioObjectPropertyName:                      RETURN_CFSTRING(kSCV_DeviceName);
    case kAudioObjectPropertyManufacturer:              RETURN_CFSTRING(kSCV_Manufacturer);
    case kAudioObjectPropertyModelName:                 RETURN_CFSTRING(kSCV_ModelName);
    case kAudioDevicePropertyDeviceUID:                 RETURN_CFSTRING(kSCV_DeviceUID);
    case kAudioDevicePropertyModelUID:                  RETURN_CFSTRING(kSCV_ModelUID);
    case kAudioDevicePropertyConfigurationApplication:  RETURN_CFSTRING("com.apple.audio.AudioMIDISetup");
    case kAudioObjectPropertyOwnedObjects: {
        UInt32 max = inDataSize / (UInt32)sizeof(AudioObjectID);
        UInt32 n = FilterObjects(kDeviceChildren, DeviceChildCount(a->mScope), qs, q, (AudioObjectID *)outData, max);
        *outDataSize = (n < max ? n : max) * (UInt32)sizeof(AudioObjectID);
        return noErr;
    }
    case kAudioObjectPropertyCustomPropertyInfoList: {
        UInt32 max = inDataSize / (UInt32)sizeof(AudioServerPlugInCustomPropertyInfo);
        UInt32 n = kNumCustomProperties < max ? kNumCustomProperties : max;
        memcpy(outData, kCustomProperties, n * sizeof(AudioServerPlugInCustomPropertyInfo));
        *outDataSize = n * (UInt32)sizeof(AudioServerPlugInCustomPropertyInfo);
        return noErr;
    }
    case kAudioObjectPropertyControlList: {
        const AudioObjectID ids[2] = { kObj_Volume, kObj_Mute };
        UInt32 max = inDataSize / (UInt32)sizeof(AudioObjectID);
        UInt32 n = max < 2 ? max : 2;
        memcpy(outData, ids, n * sizeof(AudioObjectID));
        *outDataSize = n * (UInt32)sizeof(AudioObjectID);
        return noErr;
    }
    case kAudioDevicePropertyRelatedDevices: {
        UInt32 n = inDataSize >= sizeof(AudioObjectID) ? 1 : 0;
        if (n) { AudioObjectID d = kObj_Device; memcpy(outData, &d, sizeof(d)); }
        *outDataSize = n * (UInt32)sizeof(AudioObjectID);
        return noErr;
    }
    case kAudioDevicePropertyStreams: {
        UInt32 n = StreamCount(a->mScope);
        if (inDataSize < sizeof(AudioObjectID)) n = 0;
        if (n) { AudioObjectID s = kObj_Stream; memcpy(outData, &s, sizeof(s)); }
        *outDataSize = n * (UInt32)sizeof(AudioObjectID);
        return noErr;
    }
    case kAudioDevicePropertyTransportType:             RETURN_VALUE(UInt32, kAudioDeviceTransportTypeVirtual);
    case kAudioDevicePropertyClockDomain:               RETURN_VALUE(UInt32, 0);
    case kAudioDevicePropertyDeviceIsAlive:             RETURN_VALUE(UInt32, 1);
    case kAudioDevicePropertyDeviceIsRunning: {
        pthread_mutex_lock(&gLock);
        UInt32 running = S.ioStartCount > 0 ? 1 : 0;
        pthread_mutex_unlock(&gLock);
        RETURN_VALUE(UInt32, running);
    }
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        RETURN_VALUE(UInt32, a->mScope == kAudioObjectPropertyScopeInput ? 0 : 1);
    case kAudioDevicePropertyLatency: {
        pthread_mutex_lock(&gLock);
        UInt32 frames = S.latencyFrames;
        pthread_mutex_unlock(&gLock);
        RETURN_VALUE(UInt32, a->mScope == kAudioObjectPropertyScopeInput ? 0 : frames);
    }
    case kAudioDevicePropertySafetyOffset:              RETURN_VALUE(UInt32, 0);
    case kAudioDevicePropertyIsHidden:                  RETURN_VALUE(UInt32, 0);
    case kAudioDevicePropertyZeroTimeStampPeriod:       RETURN_VALUE(UInt32, kSCV_ZeroTimeStampPeriod);
    case kAudioDevicePropertyClockIsStable:             RETURN_VALUE(UInt32, 1);
    case kAudioDevicePropertyNominalSampleRate: {
        pthread_mutex_lock(&gLock);
        Float64 rate = S.sampleRate;
        pthread_mutex_unlock(&gLock);
        RETURN_VALUE(Float64, rate);
    }
    case kAudioDevicePropertyAvailableNominalSampleRates: {
        UInt32 max = inDataSize / (UInt32)sizeof(AudioValueRange);
        UInt32 n = kNumSampleRates < max ? kNumSampleRates : max;
        for (UInt32 i = 0; i < n; i++) {
            AudioValueRange r = { kSampleRates[i], kSampleRates[i] };
            memcpy((char *)outData + i * sizeof(r), &r, sizeof(r));
        }
        *outDataSize = n * (UInt32)sizeof(AudioValueRange);
        return noErr;
    }
    case kAudioDevicePropertyPreferredChannelsForStereo: {
        NEED_SIZE(2 * sizeof(UInt32));
        const UInt32 ch[2] = { 1, 2 };
        memcpy(outData, ch, sizeof(ch));
        *outDataSize = sizeof(ch);
        return noErr;
    }
    case kAudioDevicePropertyPreferredChannelLayout: {
        NEED_SIZE(kChannelLayoutSize);
        AudioChannelLayout *layout = (AudioChannelLayout *)outData;
        memset(layout, 0, kChannelLayoutSize);
        layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
        layout->mChannelBitmap = 0;
        layout->mNumberChannelDescriptions = kChannels;
        layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
        layout->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
        *outDataSize = kChannelLayoutSize;
        return noErr;
    }
    case kSCV_PropertyLatency: {
        NEED_SIZE(sizeof(CFPropertyListRef));
        pthread_mutex_lock(&gLock);
        Float64 latency = S.requestedLatency;
        pthread_mutex_unlock(&gLock);
        CFNumberRef n = CFNumberCreate(NULL, kCFNumberFloat64Type, &latency);
        if (n == NULL) return kAudioHardwareUnspecifiedError;
        CFPropertyListRef p = n;
        memcpy(outData, &p, sizeof(p));
        *outDataSize = sizeof(CFPropertyListRef);
        return noErr;
    }
    case kSCV_PropertyStatus: {
        NEED_SIZE(sizeof(CFPropertyListRef));
        CFPropertyListRef p = CopyStatus();
        if (p == NULL) return kAudioHardwareUnspecifiedError;
        memcpy(outData, &p, sizeof(p));
        *outDataSize = sizeof(CFPropertyListRef);
        return noErr;
    }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Device_Set(const AudioObjectPropertyAddress *a, pid_t pid, UInt32 inDataSize, const void *inData) {
    switch (a->mSelector) {
    case kAudioDevicePropertyNominalSampleRate: {
        if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        Float64 rate;
        memcpy(&rate, inData, sizeof(rate));
        return RequestSampleRate(rate);
    }
    case kSCV_PropertyLatency: {
        if (inDataSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        CFPropertyListRef v;
        memcpy(&v, inData, sizeof(v));
        return SetControllerLatency(pid, v);
    }
    }
    return Device_Has(a) ? kAudioHardwareUnsupportedOperationError : kAudioHardwareUnknownPropertyError;
}

// ---- Stream object -------------------------------------------------------------------------------

static bool Stream_Has(const AudioObjectPropertyAddress *a) {
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
    case kAudioObjectPropertyOwner:
    case kAudioObjectPropertyOwnedObjects:
    case kAudioStreamPropertyIsActive:
    case kAudioStreamPropertyDirection:
    case kAudioStreamPropertyTerminalType:
    case kAudioStreamPropertyStartingChannel:
    case kAudioStreamPropertyLatency:
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat:
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats:
        return true;
    }
    return false;
}

static OSStatus Stream_Settable(const AudioObjectPropertyAddress *a, Boolean *out) {
    if (!Stream_Has(a)) return kAudioHardwareUnknownPropertyError;
    *out = a->mSelector == kAudioStreamPropertyIsActive || a->mSelector == kAudioStreamPropertyVirtualFormat
        || a->mSelector == kAudioStreamPropertyPhysicalFormat;
    return noErr;
}

static OSStatus Stream_Size(const AudioObjectPropertyAddress *a, UInt32 *outSize) {
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:                 *outSize = sizeof(AudioClassID); return noErr;
    case kAudioObjectPropertyOwner:                 *outSize = sizeof(AudioObjectID); return noErr;
    case kAudioObjectPropertyOwnedObjects:          *outSize = 0; return noErr;
    case kAudioStreamPropertyIsActive:
    case kAudioStreamPropertyDirection:
    case kAudioStreamPropertyTerminalType:
    case kAudioStreamPropertyStartingChannel:
    case kAudioStreamPropertyLatency:               *outSize = sizeof(UInt32); return noErr;
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat:        *outSize = sizeof(AudioStreamBasicDescription); return noErr;
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats: *outSize = kNumSampleRates * (UInt32)sizeof(AudioStreamRangedDescription); return noErr;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Stream_Get(const AudioObjectPropertyAddress *a, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass:             RETURN_VALUE(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass:                 RETURN_VALUE(AudioClassID, kAudioStreamClassID);
    case kAudioObjectPropertyOwner:                 RETURN_VALUE(AudioObjectID, kObj_Device);
    case kAudioObjectPropertyOwnedObjects:          *outDataSize = 0; return noErr;
    case kAudioStreamPropertyIsActive: {
        pthread_mutex_lock(&gLock);
        UInt32 active = S.streamActive ? 1 : 0;
        pthread_mutex_unlock(&gLock);
        RETURN_VALUE(UInt32, active);
    }
    case kAudioStreamPropertyDirection:             RETURN_VALUE(UInt32, 0);   // 0 = output
    case kAudioStreamPropertyTerminalType:          RETURN_VALUE(UInt32, kAudioStreamTerminalTypeSpeaker);
    case kAudioStreamPropertyStartingChannel:       RETURN_VALUE(UInt32, 1);
    case kAudioStreamPropertyLatency:               RETURN_VALUE(UInt32, 0);
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat: {
        NEED_SIZE(sizeof(AudioStreamBasicDescription));
        pthread_mutex_lock(&gLock);
        Float64 rate = S.sampleRate;
        pthread_mutex_unlock(&gLock);
        AudioStreamBasicDescription d;
        FillASBD(&d, rate);
        memcpy(outData, &d, sizeof(d));
        *outDataSize = sizeof(d);
        return noErr;
    }
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats: {
        UInt32 max = inDataSize / (UInt32)sizeof(AudioStreamRangedDescription);
        UInt32 n = kNumSampleRates < max ? kNumSampleRates : max;
        for (UInt32 i = 0; i < n; i++) {
            AudioStreamRangedDescription r;
            memset(&r, 0, sizeof(r));
            FillASBD(&r.mFormat, kSampleRates[i]);
            r.mSampleRateRange.mMinimum = kSampleRates[i];
            r.mSampleRateRange.mMaximum = kSampleRates[i];
            memcpy((char *)outData + i * sizeof(r), &r, sizeof(r));
        }
        *outDataSize = n * (UInt32)sizeof(AudioStreamRangedDescription);
        return noErr;
    }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Stream_Set(const AudioObjectPropertyAddress *a, UInt32 inDataSize, const void *inData) {
    switch (a->mSelector) {
    case kAudioStreamPropertyIsActive: {
        if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        UInt32 v;
        memcpy(&v, inData, sizeof(v));
        pthread_mutex_lock(&gLock);
        bool changed = S.streamActive != (v != 0);
        S.streamActive = v != 0;
        pthread_mutex_unlock(&gLock);
        if (changed) {
            const AudioObjectPropertyAddress addr = { kAudioStreamPropertyIsActive, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
            Notify(kObj_Stream, 1, &addr);
        }
        return noErr;
    }
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat: {
        if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        AudioStreamBasicDescription d;
        memcpy(&d, inData, sizeof(d));
        if (!IsSupportedASBD(&d)) return kAudioDeviceUnsupportedFormatError;
        return RequestSampleRate(d.mSampleRate);
    }
    }
    return Stream_Has(a) ? kAudioHardwareUnsupportedOperationError : kAudioHardwareUnknownPropertyError;
}

// ---- Control objects -----------------------------------------------------------------------------

static bool Control_Has(AudioObjectID obj, const AudioObjectPropertyAddress *a) {
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
    case kAudioObjectPropertyOwner:
    case kAudioObjectPropertyOwnedObjects:
    case kAudioControlPropertyScope:
    case kAudioControlPropertyElement:
        return true;
    case kAudioLevelControlPropertyScalarValue:
    case kAudioLevelControlPropertyDecibelValue:
    case kAudioLevelControlPropertyDecibelRange:
    case kAudioLevelControlPropertyConvertScalarToDecibels:
    case kAudioLevelControlPropertyConvertDecibelsToScalar:
        return obj == kObj_Volume;
    case kAudioBooleanControlPropertyValue:
        return obj == kObj_Mute;
    }
    return false;
}

static OSStatus Control_Settable(AudioObjectID obj, const AudioObjectPropertyAddress *a, Boolean *out) {
    if (!Control_Has(obj, a)) return kAudioHardwareUnknownPropertyError;
    *out = a->mSelector == kAudioLevelControlPropertyScalarValue || a->mSelector == kAudioLevelControlPropertyDecibelValue
        || a->mSelector == kAudioBooleanControlPropertyValue;
    return noErr;
}

static OSStatus Control_Size(AudioObjectID obj, const AudioObjectPropertyAddress *a, UInt32 *outSize) {
    if (!Control_Has(obj, a)) return kAudioHardwareUnknownPropertyError;
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:                 *outSize = sizeof(AudioClassID); return noErr;
    case kAudioObjectPropertyOwner:                 *outSize = sizeof(AudioObjectID); return noErr;
    case kAudioObjectPropertyOwnedObjects:          *outSize = 0; return noErr;
    case kAudioControlPropertyScope:                *outSize = sizeof(AudioObjectPropertyScope); return noErr;
    case kAudioControlPropertyElement:              *outSize = sizeof(AudioObjectPropertyElement); return noErr;
    case kAudioLevelControlPropertyScalarValue:
    case kAudioLevelControlPropertyDecibelValue:
    case kAudioLevelControlPropertyConvertScalarToDecibels:
    case kAudioLevelControlPropertyConvertDecibelsToScalar: *outSize = sizeof(Float32); return noErr;
    case kAudioLevelControlPropertyDecibelRange:    *outSize = sizeof(AudioValueRange); return noErr;
    case kAudioBooleanControlPropertyValue:         *outSize = sizeof(UInt32); return noErr;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Control_Get(AudioObjectID obj, const AudioObjectPropertyAddress *a, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    if (!Control_Has(obj, a)) return kAudioHardwareUnknownPropertyError;
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass:
        RETURN_VALUE(AudioClassID, obj == kObj_Volume ? kAudioLevelControlClassID : kAudioBooleanControlClassID);
    case kAudioObjectPropertyClass:
        RETURN_VALUE(AudioClassID, obj == kObj_Volume ? kAudioVolumeControlClassID : kAudioMuteControlClassID);
    case kAudioObjectPropertyOwner:                 RETURN_VALUE(AudioObjectID, kObj_Device);
    case kAudioObjectPropertyOwnedObjects:          *outDataSize = 0; return noErr;
    case kAudioControlPropertyScope:                RETURN_VALUE(AudioObjectPropertyScope, kAudioObjectPropertyScopeOutput);
    case kAudioControlPropertyElement:              RETURN_VALUE(AudioObjectPropertyElement, kAudioObjectPropertyElementMain);
    case kAudioLevelControlPropertyScalarValue: {
        pthread_mutex_lock(&gLock);
        Float32 v = S.volume;
        pthread_mutex_unlock(&gLock);
        RETURN_VALUE(Float32, v);
    }
    case kAudioLevelControlPropertyDecibelValue: {
        pthread_mutex_lock(&gLock);
        Float32 v = S.volume;
        pthread_mutex_unlock(&gLock);
        RETURN_VALUE(Float32, sc_scalar_to_db(v));
    }
    case kAudioLevelControlPropertyDecibelRange: {
        AudioValueRange r = { kSCV_VolumeMinDB, kSCV_VolumeMaxDB };
        RETURN_VALUE(AudioValueRange, r);
    }
    case kAudioLevelControlPropertyConvertScalarToDecibels:
    case kAudioLevelControlPropertyConvertDecibelsToScalar: {
        // In-out: the value to convert arrives in outData.
        NEED_SIZE(sizeof(Float32));
        Float32 v;
        memcpy(&v, outData, sizeof(v));
        if (a->mSelector == kAudioLevelControlPropertyConvertScalarToDecibels) {
            v = sc_scalar_to_db(v < 0 ? 0 : (v > 1 ? 1 : v));
        } else {
            v = sc_db_to_scalar(v);
        }
        memcpy(outData, &v, sizeof(v));
        *outDataSize = sizeof(v);
        return noErr;
    }
    case kAudioBooleanControlPropertyValue: {
        pthread_mutex_lock(&gLock);
        UInt32 m = S.mute ? 1 : 0;
        pthread_mutex_unlock(&gLock);
        RETURN_VALUE(UInt32, m);
    }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Control_Set(AudioObjectID obj, const AudioObjectPropertyAddress *a, UInt32 inDataSize, const void *inData) {
    if (!Control_Has(obj, a)) return kAudioHardwareUnknownPropertyError;
    switch (a->mSelector) {
    case kAudioLevelControlPropertyScalarValue:
    case kAudioLevelControlPropertyDecibelValue: {
        if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
        Float32 v;
        memcpy(&v, inData, sizeof(v));
        if (isnan(v)) return kAudioHardwareIllegalOperationError;
        Float32 scalar = a->mSelector == kAudioLevelControlPropertyScalarValue
            ? (v < 0 ? 0 : (v > 1 ? 1 : v))
            : sc_db_to_scalar(v);
        pthread_mutex_lock(&gLock);
        bool changed = S.volume != scalar;
        S.volume = scalar;
        pthread_mutex_unlock(&gLock);
        if (changed) {
            const AudioObjectPropertyAddress addrs[] = {
                { kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
                { kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
            };
            Notify(kObj_Volume, 2, addrs);
            SchedulePersist();
        }
        return noErr;
    }
    case kAudioBooleanControlPropertyValue: {
        if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        UInt32 v;
        memcpy(&v, inData, sizeof(v));
        pthread_mutex_lock(&gLock);
        bool changed = S.mute != (v != 0);
        S.mute = v != 0;
        pthread_mutex_unlock(&gLock);
        if (changed) {
            const AudioObjectPropertyAddress addr = { kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
            Notify(kObj_Mute, 1, &addr);
            SchedulePersist();
        }
        return noErr;
    }
    }
    return kAudioHardwareUnsupportedOperationError;
}

// ---- Property dispatch ---------------------------------------------------------------------------

static Boolean SC_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                              const AudioObjectPropertyAddress *inAddress) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef || inAddress == NULL) return false;
    switch (inObjectID) {
    case kObj_PlugIn: return PlugIn_Has(inAddress);
    case kObj_Device: return Device_Has(inAddress);
    case kObj_Stream: return Stream_Has(inAddress);
    case kObj_Volume:
    case kObj_Mute:   return Control_Has(inObjectID, inAddress);
    }
    return false;
}

static OSStatus SC_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                      const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inAddress == NULL || outIsSettable == NULL) return kAudioHardwareIllegalOperationError;
    switch (inObjectID) {
    case kObj_PlugIn:
        if (!PlugIn_Has(inAddress)) return kAudioHardwareUnknownPropertyError;
        *outIsSettable = false;
        return noErr;
    case kObj_Device: return Device_Settable(inAddress, outIsSettable);
    case kObj_Stream: return Stream_Settable(inAddress, outIsSettable);
    case kObj_Volume:
    case kObj_Mute:   return Control_Settable(inObjectID, inAddress, outIsSettable);
    }
    return kAudioHardwareBadObjectError;
}

static OSStatus SC_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                       const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize,
                                       const void *inQualifierData, UInt32 *outDataSize) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inAddress == NULL || outDataSize == NULL) return kAudioHardwareIllegalOperationError;
    switch (inObjectID) {
    case kObj_PlugIn: return PlugIn_Size(inAddress, inQualifierDataSize, inQualifierData, outDataSize);
    case kObj_Device: return Device_Size(inAddress, inQualifierDataSize, inQualifierData, outDataSize);
    case kObj_Stream: return Stream_Size(inAddress, outDataSize);
    case kObj_Volume:
    case kObj_Mute:   return Control_Size(inObjectID, inAddress, outDataSize);
    }
    return kAudioHardwareBadObjectError;
}

static OSStatus SC_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                   const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize,
                                   const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inAddress == NULL || outDataSize == NULL || (outData == NULL && inDataSize > 0)) return kAudioHardwareIllegalOperationError;
    // A zero-sized read (possibly with no buffer) yields an empty list or a size error.
    char empty[sizeof(Float64)];
    if (outData == NULL) outData = empty;
    switch (inObjectID) {
    case kObj_PlugIn: return PlugIn_Get(inAddress, inQualifierDataSize, inQualifierData, inDataSize, outDataSize, outData);
    case kObj_Device: return Device_Get(inAddress, inQualifierDataSize, inQualifierData, inDataSize, outDataSize, outData);
    case kObj_Stream: return Stream_Get(inAddress, inDataSize, outDataSize, outData);
    case kObj_Volume:
    case kObj_Mute:   return Control_Get(inObjectID, inAddress, inDataSize, outDataSize, outData);
    }
    return kAudioHardwareBadObjectError;
}

static OSStatus SC_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                   const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize,
                                   const void *inQualifierData, UInt32 inDataSize, const void *inData) {
    (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inAddress == NULL || inData == NULL) return kAudioHardwareIllegalOperationError;
    switch (inObjectID) {
    case kObj_PlugIn:
        return PlugIn_Has(inAddress) ? kAudioHardwareUnsupportedOperationError : kAudioHardwareUnknownPropertyError;
    case kObj_Device: return Device_Set(inAddress, inClientProcessID, inDataSize, inData);
    case kObj_Stream: return Stream_Set(inAddress, inDataSize, inData);
    case kObj_Volume:
    case kObj_Mute:   return Control_Set(inObjectID, inAddress, inDataSize, inData);
    }
    return kAudioHardwareBadObjectError;
}

// ---- IO ------------------------------------------------------------------------------------------

static OSStatus SC_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObj_Device) return kAudioHardwareBadObjectError;
    OSStatus err = noErr;
    pthread_mutex_lock(&gLock);
    if (S.ioStartCount == UINT32_MAX) {
        err = kAudioHardwareIllegalOperationError;
    } else if (S.ioStartCount++ == 0) {
        S.anchorHostTime = mach_absolute_time();
        S.seed++;
        PublishClockLocked();
    }
    pthread_mutex_unlock(&gLock);
    return err;
}

static OSStatus SC_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObj_Device) return kAudioHardwareBadObjectError;
    OSStatus err = noErr;
    pthread_mutex_lock(&gLock);
    if (S.ioStartCount == 0) {
        err = kAudioHardwareNotRunningError;
    } else if (--S.ioStartCount == 0) {
        PublishClockLocked();
    }
    pthread_mutex_unlock(&gLock);
    return err;
}

// Real-time thread.
static OSStatus SC_IO_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                       Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObj_Device) return kAudioHardwareBadObjectError;
    if (outSampleTime == NULL || outHostTime == NULL || outSeed == NULL) return kAudioHardwareIllegalOperationError;
    uint64_t anchor, seed;
    uint32_t rate, running;
    if (!ReadClock(&anchor, &seed, &rate, &running) || !running) return kAudioHardwareNotRunningError;
    sc_zero_timestamp(anchor, mach_absolute_time(), kSCV_ZeroTimeStampPeriod, rate, gTimebase, outSampleTime, outHostTime);
    *outSeed = seed;
    return noErr;
}

static OSStatus SC_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                     UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObj_Device) return kAudioHardwareBadObjectError;
    if (outWillDo == NULL || outWillDoInPlace == NULL) return kAudioHardwareIllegalOperationError;
    *outWillDo = inOperationID == kAudioServerPlugInIOOperationWriteMix;
    *outWillDoInPlace = true;
    return noErr;
}

// Real-time thread.
static OSStatus SC_IO_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                       UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                       const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (inDriver != gDriverRef || inDeviceObjectID != kObj_Device) return kAudioHardwareBadObjectError;
    return noErr;
}

// Real-time thread. WriteMix: the mixed output in the stream's format (interleaved Float32 stereo);
// it is discarded. We only count it and note whether it was silent.
static OSStatus SC_IO_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID,
                                    UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                    const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer, void *ioSecondaryBuffer) {
    (void)inClientID; (void)ioSecondaryBuffer;
    if (inDriver != gDriverRef || inDeviceObjectID != kObj_Device || inStreamObjectID != kObj_Stream) return kAudioHardwareBadObjectError;
    if (inOperationID != kAudioServerPlugInIOOperationWriteMix) return noErr;
    atomic_fetch_add_explicit(&gIOCycles, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&gIOFrames, inIOBufferFrameSize, memory_order_relaxed);
    if (ioMainBuffer != NULL && inIOCycleInfo != NULL && inIOCycleInfo->mCurrentTime.mHostTime != 0) {
        const uint32_t *bits = (const uint32_t *)ioMainBuffer;
        uint32_t n = inIOBufferFrameSize * kChannels;
        uint32_t any = 0;
        for (uint32_t i = 0; i < n; i++) any |= bits[i] & 0x7FFFFFFFu;   // ignores -0.0
        if (any != 0) atomic_store_explicit(&gLastAudioHostTime, inIOCycleInfo->mCurrentTime.mHostTime, memory_order_relaxed);
    }
    return noErr;
}

// Real-time thread.
static OSStatus SC_IO_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                     UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                     const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (inDriver != gDriverRef || inDeviceObjectID != kObj_Device) return kAudioHardwareBadObjectError;
    return noErr;
}

// ---- Factory -------------------------------------------------------------------------------------

SC_EXPORT void *SyncCast_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID);

void *SyncCast_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (inRequestedTypeUUID == NULL || !CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) return NULL;
    atomic_fetch_add(&gRefCount, 1);
    return (void *)gDriverRef;
}
