// SPDX-License-Identifier: Apache-2.0
//
// In-process test harness for SyncCast.driver. Loads the built bundle the way the HAL does
// (CFPlugIn factory → AudioServerPlugInDriverInterface), plays the host (property-change
// notifications, storage, configuration-change protocol, a simulated IO thread) and exercises the
// driver. Prints measured numbers; exits non-zero on any failed check.
//
//   driver-harness <path/to/SyncCast.driver> [--seconds N] [--sim-minutes N]
//
// Nothing here touches Core Audio's server: the driver runs inside this process only.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <malloc/malloc.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ftw.h>
#include <sys/xattr.h>
#include <unistd.h>

#include "../src/SyncCastVirtualOutput.h"
#include "../src/sc_clock.h"
#include "../src/sc_volume.h"

enum { kPlugIn = 1, kDevice = 2, kStream = 3, kVolume = 4, kMute = 5 };
#define kGlobal kAudioObjectPropertyScopeGlobal
#define kOutput kAudioObjectPropertyScopeOutput
#define kInput  kAudioObjectPropertyScopeInput
#define kMain   kAudioObjectPropertyElementMain
// Client-API selectors (CoreAudio/AudioHardware.h, which a plug-in does not include). The HAL
// implements these itself; the driver must answer "no such property".
#define kSel_BufferFrameSize 0x6673697Au   /* 'fsiz' */
#define kSel_HogMode         0x6F696E6Bu   /* 'oink' */
#define kSel_VolumeScalar    0x766F6C6Du   /* 'volm' */

// ---- Checks --------------------------------------------------------------------------------------

static _Atomic int gChecks, gFailures;
#define CHECK(cond, ...) do { gChecks++; if (!(cond)) { gFailures++; printf("  FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)
#define SECTION(name) printf("\n== %s\n", name)
#define INFO(...) do { printf("  "); printf(__VA_ARGS__); printf("\n"); } while (0)

static const char *fourcc(UInt32 v, char buf[16]) {
    char c[4] = { (char)(v >> 24), (char)(v >> 16), (char)(v >> 8), (char)v };
    bool printable = true;
    for (int i = 0; i < 4; i++) if (c[i] < 32 || c[i] > 126) printable = false;
    if (printable) snprintf(buf, 16, "'%c%c%c%c'", c[0], c[1], c[2], c[3]);
    else snprintf(buf, 16, "%d", (int)v);
    return buf;
}

// ---- Clock helpers -------------------------------------------------------------------------------

static mach_timebase_info_data_t gTB;
static double ticksPerSecond(void) { return 1e9 * gTB.denom / gTB.numer; }
static double nowSeconds(void) { return (double)mach_absolute_time() / ticksPerSecond(); }
static uint64_t ticksToNs(uint64_t t) { return (uint64_t)((__uint128_t)t * gTB.numer / gTB.denom); }
static void sleepSeconds(double s) { if (s > 0) usleep((useconds_t)(s * 1e6)); }

// ---- Allocation probe -------------------------------------------------------------------------
// Counts heap allocations and frees made by a thread while it is inside the driver's IO calls, via
// libmalloc's malloc_logger hook (what malloc stack logging uses). No thread-local storage in the
// hook: first TLS access can itself allocate.

typedef void (malloc_logger_t)(uint32_t type, uintptr_t a1, uintptr_t a2, uintptr_t a3, uintptr_t result, uint32_t skip);
extern malloc_logger_t *malloc_logger;
#define kProbeSlots 8
static _Atomic(pthread_t) gInIO[kProbeSlots];
static _Atomic long gIOAllocs;
static bool gAllocProbeWorks;

static void probeLogger(uint32_t type, uintptr_t a1, uintptr_t a2, uintptr_t a3, uintptr_t result, uint32_t skip) {
    (void)a1; (void)a2; (void)a3; (void)result; (void)skip;
    if (!(type & (2u | 4u))) return;              // allocate / deallocate
    pthread_t self = pthread_self();
    for (int i = 0; i < kProbeSlots; i++)
        if (atomic_load_explicit(&gInIO[i], memory_order_relaxed) == self) { atomic_fetch_add(&gIOAllocs, 1); return; }
}

static inline void ioEnter(int slot) { atomic_store_explicit(&gInIO[slot], pthread_self(), memory_order_relaxed); }
static inline void ioLeave(int slot) { atomic_store_explicit(&gInIO[slot], (pthread_t)0, memory_order_relaxed); }

static void installAllocProbe(void) {
    malloc_logger = probeLogger;
    ioEnter(kProbeSlots - 1);
    void *volatile p = malloc(24);
    ioLeave(kProbeSlots - 1);
    free(p);
    gAllocProbeWorks = atomic_exchange(&gIOAllocs, 0) >= 1;
}

// ---- Host ----------------------------------------------------------------------------------------

typedef struct { AudioObjectID obj; AudioObjectPropertyAddress addr; double t; } Note;
static Note gNotes[8192];
static int gNoteCount;
static pthread_mutex_t gHostLock = PTHREAD_MUTEX_INITIALIZER;
static CFMutableDictionaryRef gStorage;
static int gStorageWrites;

enum { kModePerformStopped, kModePerformRunning, kModeAbort, kModeHold };
static _Atomic int gConfigMode = kModePerformStopped;
static _Atomic int gRequests, gPerforms, gAborts;
static uint64_t gHeldAction;
static bool gHeld;
static double gLastRequestAt, gLastPerformAt;
static dispatch_queue_t gHostQueue;
static AudioServerPlugInDriverRef gDriver;
#define DRV (*gDriver)

static OSStatus Host_PropertiesChanged(AudioServerPlugInHostRef h, AudioObjectID obj, UInt32 n, const AudioObjectPropertyAddress *addrs) {
    (void)h;
    pthread_mutex_lock(&gHostLock);
    for (UInt32 i = 0; i < n && gNoteCount < (int)(sizeof(gNotes) / sizeof(gNotes[0])); i++)
        gNotes[gNoteCount++] = (Note){ obj, addrs[i], nowSeconds() };
    pthread_mutex_unlock(&gHostLock);
    return noErr;
}

static OSStatus Host_CopyFromStorage(AudioServerPlugInHostRef h, CFStringRef key, CFPropertyListRef *out) {
    (void)h;
    pthread_mutex_lock(&gHostLock);
    CFPropertyListRef v = CFDictionaryGetValue(gStorage, key);
    *out = v != NULL ? CFPropertyListCreateDeepCopy(NULL, v, kCFPropertyListImmutable) : NULL;
    pthread_mutex_unlock(&gHostLock);
    return noErr;
}

static OSStatus Host_WriteToStorage(AudioServerPlugInHostRef h, CFStringRef key, CFPropertyListRef data) {
    (void)h;
    CFPropertyListRef copy = CFPropertyListCreateDeepCopy(NULL, data, kCFPropertyListImmutable);
    pthread_mutex_lock(&gHostLock);
    CFDictionarySetValue(gStorage, key, copy);
    gStorageWrites++;
    pthread_mutex_unlock(&gHostLock);
    CFRelease(copy);
    return noErr;
}

static OSStatus Host_DeleteFromStorage(AudioServerPlugInHostRef h, CFStringRef key) {
    (void)h;
    pthread_mutex_lock(&gHostLock);
    CFDictionaryRemoveValue(gStorage, key);
    pthread_mutex_unlock(&gHostLock);
    return noErr;
}

// ---- Simulated IO thread (what the HAL's IO thread does with a device) --------------------------

#define kIOFrames 512
typedef struct {
    UInt32 clientID;
    pthread_t thread;
    _Atomic int stop, pauseRequested, paused, running;
    int nonSilent;                 // write a tiny non-zero value into the mix (inaudible: the device discards it)
    // results
    uint64_t cycles, zts, ztsErrors, layoutErrors, monotonicErrors, periodErrors, seedChanges, resyncs;
    double maxPeriodErrTicks;
    double segStartSample, segLastSample; uint64_t segStartHost, segLastHost;
    double rateSampleSum, rateTickSum;   // accumulated over segments with ≥ 2 time stamps
    uint64_t maxZtsNs, sumZtsNs, maxOpNs, sumOpNs;
    uint64_t maxCycleGapTicks, pauseGapTicks;
    double maxObservationLagTicks;  // how long after its host time a new zero time stamp was first seen
    uint64_t lastSeed; double lastSample; uint64_t lastHost;
} SimIO;

static double deviceRate(void);

static void *simIOThread(void *arg) {
    SimIO *io = arg;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    static float bufStorage[4][kIOFrames * 2];
    float *buf = bufStorage[io->clientID & 3];
    int slot = (int)(io->clientID & 3);
    memset(buf, 0, sizeof(bufStorage[0]));
    if (io->nonSilent) buf[0] = 1e-6f;
    double rate = deviceRate();
    double tpf = ticksPerSecond() / rate;
    bool haveLast = false;
    uint64_t lastCycleT = 0, prePauseT = 0;
    bool afterPause = false;
    UInt64 cycleCounter = 0;
    while (!atomic_load(&io->stop)) {
        if (atomic_load(&io->pauseRequested)) {
            prePauseT = lastCycleT;
            atomic_store(&io->paused, 1);
            while (atomic_load(&io->pauseRequested) && !atomic_load(&io->stop)) usleep(200);
            atomic_store(&io->paused, 0);
            rate = deviceRate();
            tpf = ticksPerSecond() / rate;
            haveLast = false;
            afterPause = true;
            io->resyncs++;
            cycleCounter = 0;
            continue;
        }
        Float64 s; UInt64 h, seed;
        uint64_t t0 = mach_absolute_time();
        ioEnter(slot);
        OSStatus e = DRV->GetZeroTimeStamp(gDriver, kDevice, io->clientID, &s, &h, &seed);
        ioLeave(slot);
        uint64_t t1 = mach_absolute_time();
        uint64_t dz = ticksToNs(t1 - t0);
        io->sumZtsNs += dz; if (dz > io->maxZtsNs) io->maxZtsNs = dz;
        if (e != noErr) { io->ztsErrors++; usleep(1000); continue; }
        double tpp = tpf * kSCV_ZeroTimeStampPeriod;
        if (fmod(s, kSCV_ZeroTimeStampPeriod) != 0 || h > t1 || (double)h + tpp + 1 < (double)t0) io->layoutErrors++;
        if (!haveLast || seed != io->lastSeed) {
            if (haveLast) io->seedChanges++;
            if (io->segLastHost > io->segStartHost) {
                io->rateSampleSum += io->segLastSample - io->segStartSample;
                io->rateTickSum += (double)(io->segLastHost - io->segStartHost);
            }
            io->segStartSample = io->segLastSample = s;
            io->segStartHost = io->segLastHost = h;
            io->zts++;
        } else if (s != io->lastSample || h != io->lastHost) {
            if (s < io->lastSample || h < io->lastHost) io->monotonicErrors++;
            double k = (s - io->lastSample) / kSCV_ZeroTimeStampPeriod;
            double err = fabs((double)(h - io->lastHost) - k * tpp);
            if (err > io->maxPeriodErrTicks) io->maxPeriodErrTicks = err;
            if (err > 1.0 || k != floor(k) || k < 1) io->periodErrors++;
            double lag = (double)t0 - (double)h;
            if (lag > io->maxObservationLagTicks) io->maxObservationLagTicks = lag;
            io->segLastSample = s;
            io->segLastHost = h;
            io->zts++;
        }
        io->lastSeed = seed; io->lastSample = s; io->lastHost = h; haveLast = true;

        // One IO cycle: the current sample time from the latest zero time stamp, then WriteMix.
        double current = s + (double)(t1 - h) / tpf;
        AudioServerPlugInIOCycleInfo ci;
        memset(&ci, 0, sizeof(ci));
        ci.mIOCycleCounter = ++cycleCounter;
        ci.mNominalIOBufferFrameSize = kIOFrames;
        ci.mCurrentTime.mSampleTime = current;
        ci.mCurrentTime.mHostTime = t1;
        ci.mCurrentTime.mFlags = kAudioTimeStampSampleHostTimeValid;
        ci.mOutputTime = ci.mCurrentTime;
        ci.mOutputTime.mSampleTime = current + kIOFrames;
        ci.mMainHostTicksPerFrame = tpf;
        ci.mDeviceHostTicksPerFrame = tpf;
        uint64_t o0 = mach_absolute_time();
        ioEnter(slot);
        OSStatus e1 = DRV->BeginIOOperation(gDriver, kDevice, io->clientID, kAudioServerPlugInIOOperationWriteMix, kIOFrames, &ci);
        OSStatus e2 = DRV->DoIOOperation(gDriver, kDevice, kStream, io->clientID, kAudioServerPlugInIOOperationWriteMix, kIOFrames, &ci, buf, NULL);
        OSStatus e3 = DRV->EndIOOperation(gDriver, kDevice, io->clientID, kAudioServerPlugInIOOperationWriteMix, kIOFrames, &ci);
        ioLeave(slot);
        uint64_t dop = ticksToNs(mach_absolute_time() - o0);
        io->sumOpNs += dop; if (dop > io->maxOpNs) io->maxOpNs = dop;
        if (e1 || e2 || e3) io->ztsErrors++;
        io->cycles++;
        if (lastCycleT != 0 && !afterPause && t0 - lastCycleT > io->maxCycleGapTicks) io->maxCycleGapTicks = t0 - lastCycleT;
        if (afterPause && prePauseT != 0) { uint64_t g = t0 - prePauseT; if (g > io->pauseGapTicks) io->pauseGapTicks = g; }
        afterPause = false;
        lastCycleT = t0;
        mach_wait_until(t0 + (uint64_t)(kIOFrames * tpf));
    }
    return NULL;
}

static SimIO *gSims[4];
static int gSimCount;

static void simStart(SimIO *io) {
    OSStatus e = DRV->StartIO(gDriver, kDevice, io->clientID);
    CHECK(e == noErr, "StartIO(client %u) = %d", io->clientID, (int)e);
    atomic_store(&io->running, 1);
    pthread_mutex_lock(&gHostLock);
    gSims[gSimCount++] = io;
    pthread_mutex_unlock(&gHostLock);
    pthread_create(&io->thread, NULL, simIOThread, io);
}

static void simStop(SimIO *io) {
    atomic_store(&io->stop, 1);
    pthread_join(io->thread, NULL);
    pthread_mutex_lock(&gHostLock);
    for (int i = 0; i < gSimCount; i++) if (gSims[i] == io) { gSims[i] = gSims[--gSimCount]; break; }
    pthread_mutex_unlock(&gHostLock);
    atomic_store(&io->running, 0);
    OSStatus e = DRV->StopIO(gDriver, kDevice, io->clientID);
    CHECK(e == noErr, "StopIO(client %u) = %d", io->clientID, (int)e);
    if (io->segLastHost > io->segStartHost) {
        io->rateSampleSum += io->segLastSample - io->segStartSample;
        io->rateTickSum += (double)(io->segLastHost - io->segStartHost);
        io->segStartHost = io->segLastHost;
    }
}

// The host's side of a configuration change: stop IO, let the device perform, restart IO.
static void hostPerform(uint64_t action, void *info, int mode) {
    if (mode == kModeAbort) {
        DRV->AbortDeviceConfigurationChange(gDriver, kDevice, action, info);
        atomic_fetch_add(&gAborts, 1);
        return;
    }
    SimIO *sims[4]; int n;
    pthread_mutex_lock(&gHostLock);
    n = gSimCount;
    memcpy(sims, gSims, sizeof(sims));
    pthread_mutex_unlock(&gHostLock);
    if (mode == kModePerformStopped) {
        for (int i = 0; i < n; i++) {
            atomic_store(&sims[i]->pauseRequested, 1);
            while (!atomic_load(&sims[i]->paused) && !atomic_load(&sims[i]->stop)) usleep(100);
            DRV->StopIO(gDriver, kDevice, sims[i]->clientID);
        }
    }
    OSStatus e = DRV->PerformDeviceConfigurationChange(gDriver, kDevice, action, info);
    CHECK(e == noErr, "PerformDeviceConfigurationChange = %d", (int)e);
    if (mode == kModePerformStopped) {
        for (int i = 0; i < n; i++) {
            DRV->StartIO(gDriver, kDevice, sims[i]->clientID);
            atomic_store(&sims[i]->pauseRequested, 0);
        }
    }
    pthread_mutex_lock(&gHostLock);
    gLastPerformAt = nowSeconds();
    pthread_mutex_unlock(&gHostLock);
    atomic_fetch_add(&gPerforms, 1);
}

static OSStatus Host_RequestDeviceConfigurationChange(AudioServerPlugInHostRef h, AudioObjectID dev, UInt64 action, void *info) {
    (void)h;
    CHECK(dev == kDevice, "configuration change requested for object %u", dev);
    atomic_fetch_add(&gRequests, 1);
    int mode = atomic_load(&gConfigMode);
    pthread_mutex_lock(&gHostLock);
    gLastRequestAt = nowSeconds();
    if (mode == kModeHold) { gHeld = true; gHeldAction = action; }
    pthread_mutex_unlock(&gHostLock);
    if (mode != kModeHold) dispatch_async(gHostQueue, ^{ hostPerform(action, info, mode); });
    return noErr;
}

static AudioServerPlugInHostInterface gHostInterface = {
    .PropertiesChanged = Host_PropertiesChanged,
    .CopyFromStorage = Host_CopyFromStorage,
    .WriteToStorage = Host_WriteToStorage,
    .DeleteFromStorage = Host_DeleteFromStorage,
    .RequestDeviceConfigurationChange = Host_RequestDeviceConfigurationChange,
};

// ---- Property helpers ----------------------------------------------------------------------------

static AudioObjectPropertyAddress addr(AudioObjectPropertySelector s, AudioObjectPropertyScope sc) {
    return (AudioObjectPropertyAddress){ s, sc, kMain };
}

static OSStatus getData(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope sc,
                        UInt32 qs, const void *q, UInt32 size, void *out, UInt32 *outSize) {
    AudioObjectPropertyAddress a = addr(sel, sc);
    UInt32 got = 0;
    OSStatus e = DRV->GetPropertyData(gDriver, obj, getpid(), &a, qs, q, size, &got, out);
    if (outSize) *outSize = got;
    return e;
}

static OSStatus setData(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope sc, UInt32 size, const void *in) {
    AudioObjectPropertyAddress a = addr(sel, sc);
    return DRV->SetPropertyData(gDriver, obj, getpid(), &a, 0, NULL, size, in);
}

static UInt32 getU32(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope sc) {
    UInt32 v = 0xDEADBEEF, n = 0;
    OSStatus e = getData(obj, sel, sc, 0, NULL, sizeof(v), &v, &n);
    char b[16];
    CHECK(e == noErr && n == sizeof(v), "get %s on %u: err %d size %u", fourcc(sel, b), obj, (int)e, n);
    return v;
}

static __attribute__((unused)) Float64 getF64(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope sc) {
    Float64 v = NAN; UInt32 n = 0;
    OSStatus e = getData(obj, sel, sc, 0, NULL, sizeof(v), &v, &n);
    char b[16];
    CHECK(e == noErr && n == sizeof(v), "get %s on %u: err %d size %u", fourcc(sel, b), obj, (int)e, n);
    return v;
}

static Float32 getF32(AudioObjectID obj, AudioObjectPropertySelector sel) {
    Float32 v = NAN; UInt32 n = 0;
    OSStatus e = getData(obj, sel, kGlobal, 0, NULL, sizeof(v), &v, &n);
    char b[16];
    CHECK(e == noErr && n == sizeof(v), "get %s on %u: err %d size %u", fourcc(sel, b), obj, (int)e, n);
    return v;
}

static CFTypeRef getCF(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope sc) {
    CFTypeRef v = NULL; UInt32 n = 0;
    OSStatus e = getData(obj, sel, sc, 0, NULL, sizeof(v), &v, &n);
    char b[16];
    CHECK(e == noErr && n == sizeof(v) && v != NULL, "get %s on %u: err %d size %u", fourcc(sel, b), obj, (int)e, n);
    return e == noErr ? v : NULL;
}

static bool cfStringEquals(CFTypeRef v, const char *s) {
    if (v == NULL || CFGetTypeID(v) != CFStringGetTypeID()) return false;
    CFStringRef ref = CFStringCreateWithCString(NULL, s, kCFStringEncodingUTF8);
    bool eq = CFStringCompare((CFStringRef)v, ref, 0) == kCFCompareEqualTo;
    CFRelease(ref);
    return eq;
}

static void checkString(AudioObjectID obj, AudioObjectPropertySelector sel, const char *expected) {
    CFTypeRef v = getCF(obj, sel, kGlobal);
    char b[16];
    CHECK(cfStringEquals(v, expected), "%s on %u is not \"%s\"", fourcc(sel, b), obj, expected);
    if (v) CFRelease(v);
}

static double dictDouble(CFDictionaryRef d, const char *key) {
    CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
    CFTypeRef v = CFDictionaryGetValue(d, k);
    CFRelease(k);
    double out = NAN;
    if (v != NULL && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)v, kCFNumberFloat64Type, &out);
    if (v != NULL && CFGetTypeID(v) == CFBooleanGetTypeID()) out = CFBooleanGetValue((CFBooleanRef)v) ? 1 : 0;
    return out;
}

static CFDictionaryRef status(void) {
    CFTypeRef v = getCF(kDevice, kSCV_PropertyStatus, kGlobal);
    CHECK(v != NULL && CFGetTypeID(v) == CFDictionaryGetTypeID(), "status is not a dictionary");
    return (CFDictionaryRef)v;
}

static double statusValue(const char *key) {
    CFDictionaryRef d = status();
    double v = d ? dictDouble(d, key) : NAN;
    if (d) CFRelease(d);
    return v;
}

static OSStatus setLatencyNumber(double seconds) {
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberFloat64Type, &seconds);
    CFPropertyListRef p = n;
    OSStatus e = setData(kDevice, kSCV_PropertyLatency, kGlobal, sizeof(p), &p);
    CFRelease(n);
    return e;
}

static OSStatus setLatencyLease(double seconds, double lease) {
    CFNumberRef a = CFNumberCreate(NULL, kCFNumberFloat64Type, &seconds);
    CFNumberRef b = CFNumberCreate(NULL, kCFNumberFloat64Type, &lease);
    const void *keys[] = { CFSTR(kSCV_KeyLatency), CFSTR(kSCV_KeyLease) };
    const void *vals[] = { a, b };
    CFDictionaryRef d = CFDictionaryCreate(NULL, keys, vals, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFPropertyListRef p = d;
    OSStatus e = setData(kDevice, kSCV_PropertyLatency, kGlobal, sizeof(p), &p);
    CFRelease(d); CFRelease(a); CFRelease(b);
    return e;
}

static UInt32 latencyFrames(void) { return getU32(kDevice, kAudioDevicePropertyLatency, kOutput); }
static double deviceRate(void) {
    Float64 v = 0; UInt32 n = 0;
    getData(kDevice, kAudioDevicePropertyNominalSampleRate, kGlobal, 0, NULL, sizeof(v), &v, &n);
    return v;
}

// Polls until the reported output latency equals `frames`. Returns seconds waited or -1.
static double waitLatency(UInt32 frames, double timeout) {
    double t0 = nowSeconds();
    while (nowSeconds() - t0 < timeout) {
        UInt32 v = 0, n = 0;
        getData(kDevice, kAudioDevicePropertyLatency, kOutput, 0, NULL, sizeof(v), &v, &n);
        if (v == frames) return nowSeconds() - t0;
        usleep(2000);
    }
    return -1;
}

static double waitRate(double rate, double timeout) {
    double t0 = nowSeconds();
    while (nowSeconds() - t0 < timeout) {
        if (deviceRate() == rate) return nowSeconds() - t0;
        usleep(2000);
    }
    return -1;
}

static int countNotes(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope sc, int since) {
    int c = 0;
    pthread_mutex_lock(&gHostLock);
    for (int i = since; i < gNoteCount; i++)
        if (gNotes[i].obj == obj && gNotes[i].addr.mSelector == sel && (sc == kAudioObjectPropertyScopeWildcard || gNotes[i].addr.mScope == sc)) c++;
    pthread_mutex_unlock(&gHostLock);
    return c;
}

static int noteMark(void) {
    pthread_mutex_lock(&gHostLock);
    int n = gNoteCount;
    pthread_mutex_unlock(&gHostLock);
    return n;
}

static void drainHostQueue(void) { dispatch_sync(gHostQueue, ^{}); }

// ---- Quarantine guard -------------------------------------------------------------------------
// Loading quarantined, un-notarized code makes macOS run a Gatekeeper assessment and put a dialog
// on the user's screen. Refuse to load anything that carries the quarantine attribute.

static int gQuarantined;
static char gQuarantinedPath[1024];

static int quarantineVisit(const char *path, const struct stat *sb, int flag, struct FTW *ftw) {
    (void)sb; (void)flag; (void)ftw;
    if (getxattr(path, "com.apple.quarantine", NULL, 0, 0, XATTR_NOFOLLOW) >= 0) {
        if (gQuarantined++ == 0) snprintf(gQuarantinedPath, sizeof(gQuarantinedPath), "%s", path);
    }
    return 0;
}

static bool bundleIsQuarantineFree(const char *path) {
    gQuarantined = 0;
    if (nftw(path, quarantineVisit, 16, FTW_PHYS) != 0) {
        printf("cannot inspect %s\n", path);
        return false;
    }
    if (gQuarantined) {
        printf("REFUSING to load %s: %d item(s) carry com.apple.quarantine (first: %s).\n"
               "Loading it would make macOS assess it and show a Gatekeeper dialog. Use a copy made with\n"
               "`ditto --noextattr --noqtn` outside iCloud-synced folders (scripts/build-driver.sh --test does).\n",
               path, gQuarantined, gQuarantinedPath);
        return false;
    }
    return true;
}

// ---- Tests: loading ------------------------------------------------------------------------------

static CFPlugInRef gPlugIn;

static bool loadDriver(const char *path) {
    SECTION("Load the bundle the way the HAL does");
    if (!bundleIsQuarantineFree(path)) exit(3);
    INFO("no com.apple.quarantine anywhere in the bundle");
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), true);
    gPlugIn = CFPlugInCreate(NULL, url);
    CFRelease(url);
    CHECK(gPlugIn != NULL, "CFPlugInCreate failed for %s", path);
    if (!gPlugIn) return false;
    CFBundleRef bundle = CFPlugInGetBundle(gPlugIn);
    CFStringRef bid = CFBundleGetIdentifier(bundle);
    CHECK(bid && cfStringEquals(bid, kSCV_BundleID), "bundle identifier");
    CFArrayRef factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, gPlugIn);
    CFIndex nf = factories ? CFArrayGetCount(factories) : 0;
    CHECK(nf == 1, "expected 1 AudioServerPlugIn factory, found %ld", (long)nf);
    if (nf < 1) return false;
    CFUUIDRef factory = CFArrayGetValueAtIndex(factories, 0);
    IUnknownVTbl **unknown = (IUnknownVTbl **)CFPlugInInstanceCreate(NULL, factory, kAudioServerPlugInTypeUUID);
    CFRelease(factories);
    CHECK(unknown != NULL, "CFPlugInInstanceCreate returned NULL");
    if (!unknown) return false;
    void *driver = NULL;
    HRESULT hr = (*unknown)->QueryInterface(unknown, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &driver);
    CHECK(hr == S_OK && driver != NULL, "QueryInterface(driver interface) = %d", (int)hr);
    void *other = (void *)1;
    CFUUIDRef bogus = CFUUIDCreateFromString(NULL, CFSTR("01234567-89AB-CDEF-0123-456789ABCDEF"));
    hr = (*unknown)->QueryInterface(unknown, CFUUIDGetUUIDBytes(bogus), &other);
    CFRelease(bogus);
    CHECK(hr == E_NOINTERFACE && other == NULL, "QueryInterface(unknown UUID) = %d", (int)hr);
    void *iu = NULL;
    hr = (*unknown)->QueryInterface(unknown, CFUUIDGetUUIDBytes(IUnknownUUID), &iu);
    CHECK(hr == S_OK && iu == (void *)unknown, "QueryInterface(IUnknown)");
    (*unknown)->Release(unknown);
    (*unknown)->Release(unknown);
    gDriver = driver;

    // The factory itself refuses other plug-in types.
    void *(*create)(CFAllocatorRef, CFUUIDRef) = CFBundleGetFunctionPointerForName(bundle, CFSTR("SyncCast_Create"));
    CHECK(create != NULL, "SyncCast_Create not exported");
    if (create) CHECK(create(NULL, kAudioServerPlugInDriverInterfaceUUID) == NULL, "factory accepted a wrong type UUID");
    INFO("factory → IUnknown → AudioServerPlugInDriverInterface: ok");
    return gDriver != NULL;
}

// ---- Tests: object and property model ------------------------------------------------------------

typedef struct { AudioObjectID obj; AudioObjectPropertySelector sel; AudioObjectPropertyScope scope; int has; int settable; int size; int elem; } PropSpec;
// size: exact byte size; elem: element size for variable-length lists (0 = fixed size).

static bool isCFProperty(AudioObjectPropertySelector sel) {
    switch (sel) {
    case kAudioObjectPropertyName: case kAudioObjectPropertyManufacturer: case kAudioObjectPropertyModelName:
    case kAudioDevicePropertyDeviceUID: case kAudioDevicePropertyModelUID: case kAudioDevicePropertyConfigurationApplication:
    case kAudioPlugInPropertyResourceBundle: case kSCV_PropertyLatency: case kSCV_PropertyStatus:
        return true;
    }
    return false;
}

static void testPropertyModel(void) {
    SECTION("Object and property model");
    const int CF = (int)sizeof(CFTypeRef), U = 4, ID = 4;
    const PropSpec specs[] = {
        // plug-in
        { kPlugIn, kAudioObjectPropertyBaseClass, kGlobal, 1, 0, U, 0 },
        { kPlugIn, kAudioObjectPropertyClass, kGlobal, 1, 0, U, 0 },
        { kPlugIn, kAudioObjectPropertyOwner, kGlobal, 1, 0, ID, 0 },
        { kPlugIn, kAudioObjectPropertyManufacturer, kGlobal, 1, 0, CF, 0 },
        { kPlugIn, kAudioObjectPropertyOwnedObjects, kGlobal, 1, 0, ID, ID },
        { kPlugIn, kAudioPlugInPropertyBoxList, kGlobal, 1, 0, 0, ID },
        { kPlugIn, kAudioPlugInPropertyDeviceList, kGlobal, 1, 0, ID, ID },
        { kPlugIn, kAudioPlugInPropertyClockDeviceList, kGlobal, 1, 0, 0, ID },
        { kPlugIn, kAudioPlugInPropertyResourceBundle, kGlobal, 1, 0, CF, 0 },
        { kPlugIn, kAudioObjectPropertyName, kGlobal, 0, 0, 0, 0 },
        { kPlugIn, kAudioObjectPropertyCustomPropertyInfoList, kGlobal, 0, 0, 0, 0 },
        // device
        { kDevice, kAudioObjectPropertyBaseClass, kGlobal, 1, 0, U, 0 },
        { kDevice, kAudioObjectPropertyClass, kGlobal, 1, 0, U, 0 },
        { kDevice, kAudioObjectPropertyOwner, kGlobal, 1, 0, ID, 0 },
        { kDevice, kAudioObjectPropertyName, kGlobal, 1, 0, CF, 0 },
        { kDevice, kAudioObjectPropertyManufacturer, kGlobal, 1, 0, CF, 0 },
        { kDevice, kAudioObjectPropertyModelName, kGlobal, 1, 0, CF, 0 },
        { kDevice, kAudioObjectPropertyOwnedObjects, kGlobal, 1, 0, 3 * ID, ID },
        { kDevice, kAudioObjectPropertyOwnedObjects, kOutput, 1, 0, 3 * ID, ID },
        { kDevice, kAudioObjectPropertyOwnedObjects, kInput, 1, 0, 0, ID },
        { kDevice, kAudioObjectPropertyCustomPropertyInfoList, kGlobal, 1, 0, 2 * (int)sizeof(AudioServerPlugInCustomPropertyInfo), (int)sizeof(AudioServerPlugInCustomPropertyInfo) },
        { kDevice, kAudioObjectPropertyControlList, kGlobal, 1, 0, 2 * ID, ID },
        { kDevice, kAudioDevicePropertyDeviceUID, kGlobal, 1, 0, CF, 0 },
        { kDevice, kAudioDevicePropertyModelUID, kGlobal, 1, 0, CF, 0 },
        { kDevice, kAudioDevicePropertyConfigurationApplication, kGlobal, 1, 0, CF, 0 },
        { kDevice, kAudioDevicePropertyTransportType, kGlobal, 1, 0, U, 0 },
        { kDevice, kAudioDevicePropertyRelatedDevices, kGlobal, 1, 0, ID, ID },
        { kDevice, kAudioDevicePropertyClockDomain, kGlobal, 1, 0, U, 0 },
        { kDevice, kAudioDevicePropertyDeviceIsAlive, kGlobal, 1, 0, U, 0 },
        { kDevice, kAudioDevicePropertyDeviceIsRunning, kGlobal, 1, 0, U, 0 },
        { kDevice, kAudioDevicePropertyDeviceCanBeDefaultDevice, kOutput, 1, 0, U, 0 },
        { kDevice, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kOutput, 1, 0, U, 0 },
        { kDevice, kAudioDevicePropertyLatency, kOutput, 1, 0, U, 0 },
        { kDevice, kAudioDevicePropertyLatency, kInput, 1, 0, U, 0 },
        { kDevice, kAudioDevicePropertyStreams, kGlobal, 1, 0, ID, ID },
        { kDevice, kAudioDevicePropertyStreams, kOutput, 1, 0, ID, ID },
        { kDevice, kAudioDevicePropertyStreams, kInput, 1, 0, 0, ID },
        { kDevice, kAudioDevicePropertySafetyOffset, kOutput, 1, 0, U, 0 },
        { kDevice, kAudioDevicePropertyNominalSampleRate, kGlobal, 1, 1, 8, 0 },
        { kDevice, kAudioDevicePropertyAvailableNominalSampleRates, kGlobal, 1, 0, 2 * (int)sizeof(AudioValueRange), (int)sizeof(AudioValueRange) },
        { kDevice, kAudioDevicePropertyIsHidden, kGlobal, 1, 0, U, 0 },
        { kDevice, kAudioDevicePropertyPreferredChannelsForStereo, kOutput, 1, 0, 2 * U, 0 },
        { kDevice, kAudioDevicePropertyPreferredChannelLayout, kOutput, 1, 0, (int)(offsetof(AudioChannelLayout, mChannelDescriptions) + 2 * sizeof(AudioChannelDescription)), 0 },
        { kDevice, kAudioDevicePropertyZeroTimeStampPeriod, kGlobal, 1, 0, U, 0 },
        { kDevice, kAudioDevicePropertyClockIsStable, kGlobal, 1, 0, U, 0 },
        { kDevice, kSCV_PropertyLatency, kGlobal, 1, 1, CF, 0 },
        { kDevice, kSCV_PropertyStatus, kGlobal, 1, 0, CF, 0 },
        // asked for by the HAL / clients, deliberately not implemented (the host or defaults cover them)
        { kDevice, kAudioDevicePropertyIcon, kGlobal, 0, 0, 0, 0 },
        { kDevice, kAudioObjectPropertyIdentify, kGlobal, 0, 0, 0, 0 },
        { kDevice, kAudioObjectPropertySerialNumber, kGlobal, 0, 0, 0, 0 },
        { kDevice, kAudioObjectPropertyFirmwareVersion, kGlobal, 0, 0, 0, 0 },
        { kDevice, kAudioDevicePropertyClockAlgorithm, kGlobal, 0, 0, 0, 0 },
        { kDevice, kSel_BufferFrameSize, kGlobal, 0, 0, 0, 0 },
        { kDevice, kSel_HogMode, kGlobal, 0, 0, 0, 0 },
        { kDevice, kAudioObjectPropertyElementName, kOutput, 0, 0, 0, 0 },
        { kDevice, kSel_VolumeScalar, kOutput, 0, 0, 0, 0 },
        { kDevice, 'zzzz', kGlobal, 0, 0, 0, 0 },
        // stream
        { kStream, kAudioObjectPropertyBaseClass, kGlobal, 1, 0, U, 0 },
        { kStream, kAudioObjectPropertyClass, kGlobal, 1, 0, U, 0 },
        { kStream, kAudioObjectPropertyOwner, kGlobal, 1, 0, ID, 0 },
        { kStream, kAudioObjectPropertyOwnedObjects, kGlobal, 1, 0, 0, ID },
        { kStream, kAudioStreamPropertyIsActive, kGlobal, 1, 1, U, 0 },
        { kStream, kAudioStreamPropertyDirection, kGlobal, 1, 0, U, 0 },
        { kStream, kAudioStreamPropertyTerminalType, kGlobal, 1, 0, U, 0 },
        { kStream, kAudioStreamPropertyStartingChannel, kGlobal, 1, 0, U, 0 },
        { kStream, kAudioStreamPropertyLatency, kGlobal, 1, 0, U, 0 },
        { kStream, kAudioStreamPropertyVirtualFormat, kGlobal, 1, 1, (int)sizeof(AudioStreamBasicDescription), 0 },
        { kStream, kAudioStreamPropertyPhysicalFormat, kGlobal, 1, 1, (int)sizeof(AudioStreamBasicDescription), 0 },
        { kStream, kAudioStreamPropertyAvailableVirtualFormats, kGlobal, 1, 0, 2 * (int)sizeof(AudioStreamRangedDescription), (int)sizeof(AudioStreamRangedDescription) },
        { kStream, kAudioStreamPropertyAvailablePhysicalFormats, kGlobal, 1, 0, 2 * (int)sizeof(AudioStreamRangedDescription), (int)sizeof(AudioStreamRangedDescription) },
        { kStream, kAudioObjectPropertyName, kGlobal, 0, 0, 0, 0 },
        // volume
        { kVolume, kAudioObjectPropertyBaseClass, kGlobal, 1, 0, U, 0 },
        { kVolume, kAudioObjectPropertyClass, kGlobal, 1, 0, U, 0 },
        { kVolume, kAudioObjectPropertyOwner, kGlobal, 1, 0, ID, 0 },
        { kVolume, kAudioObjectPropertyOwnedObjects, kGlobal, 1, 0, 0, ID },
        { kVolume, kAudioControlPropertyScope, kGlobal, 1, 0, U, 0 },
        { kVolume, kAudioControlPropertyElement, kGlobal, 1, 0, U, 0 },
        { kVolume, kAudioLevelControlPropertyScalarValue, kGlobal, 1, 1, 4, 0 },
        { kVolume, kAudioLevelControlPropertyDecibelValue, kGlobal, 1, 1, 4, 0 },
        { kVolume, kAudioLevelControlPropertyDecibelRange, kGlobal, 1, 0, (int)sizeof(AudioValueRange), 0 },
        { kVolume, kAudioLevelControlPropertyConvertScalarToDecibels, kGlobal, 1, 0, 4, 0 },
        { kVolume, kAudioLevelControlPropertyConvertDecibelsToScalar, kGlobal, 1, 0, 4, 0 },
        { kVolume, kAudioBooleanControlPropertyValue, kGlobal, 0, 0, 0, 0 },
        // mute
        { kMute, kAudioObjectPropertyBaseClass, kGlobal, 1, 0, U, 0 },
        { kMute, kAudioObjectPropertyClass, kGlobal, 1, 0, U, 0 },
        { kMute, kAudioObjectPropertyOwner, kGlobal, 1, 0, ID, 0 },
        { kMute, kAudioObjectPropertyOwnedObjects, kGlobal, 1, 0, 0, ID },
        { kMute, kAudioControlPropertyScope, kGlobal, 1, 0, U, 0 },
        { kMute, kAudioControlPropertyElement, kGlobal, 1, 0, U, 0 },
        { kMute, kAudioBooleanControlPropertyValue, kGlobal, 1, 1, U, 0 },
        { kMute, kAudioLevelControlPropertyScalarValue, kGlobal, 0, 0, 0, 0 },
    };
    int nspecs = (int)(sizeof(specs) / sizeof(specs[0]));
    int implemented = 0;
    for (int i = 0; i < nspecs; i++) {
        const PropSpec *p = &specs[i];
        AudioObjectPropertyAddress a = addr(p->sel, p->scope);
        char b[16];
        const char *name = fourcc(p->sel, b);
        Boolean has = DRV->HasProperty(gDriver, p->obj, getpid(), &a);
        CHECK(has == (p->has != 0), "HasProperty(%u, %s) = %d", p->obj, name, has);
        Boolean settable = 2;
        OSStatus e = DRV->IsPropertySettable(gDriver, p->obj, getpid(), &a, &settable);
        UInt32 size = 0xFFFF;
        OSStatus es = DRV->GetPropertyDataSize(gDriver, p->obj, getpid(), &a, 0, NULL, &size);
        if (!p->has) {
            CHECK(e == kAudioHardwareUnknownPropertyError, "IsPropertySettable(%u, %s) on missing property = %d", p->obj, name, (int)e);
            CHECK(es == kAudioHardwareUnknownPropertyError, "GetPropertyDataSize(%u, %s) on missing property = %d", p->obj, name, (int)es);
            unsigned char buf[64]; UInt32 got = 0;
            OSStatus eg = DRV->GetPropertyData(gDriver, p->obj, getpid(), &a, 0, NULL, sizeof(buf), &got, buf);
            CHECK(eg == kAudioHardwareUnknownPropertyError, "GetPropertyData(%u, %s) on missing property = %d", p->obj, name, (int)eg);
            Float64 junk = 0;
            OSStatus ex = DRV->SetPropertyData(gDriver, p->obj, getpid(), &a, 0, NULL, sizeof(junk), &junk);
            CHECK(ex == kAudioHardwareUnknownPropertyError, "SetPropertyData(%u, %s) on missing property = %d", p->obj, name, (int)ex);
            continue;
        }
        implemented++;
        CHECK(e == noErr && settable == (p->settable != 0), "IsPropertySettable(%u, %s) = %d/%d", p->obj, name, (int)e, settable);
        CHECK(es == noErr && (int)size == p->size, "GetPropertyDataSize(%u, %s) = %d, %u (want %d)", p->obj, name, (int)es, size, p->size);
        // Exact-size read (conversions are in-out: seed them).
        unsigned char buf[512];
        memset(buf, 0, sizeof(buf));
        UInt32 got = 0;
        OSStatus eg = DRV->GetPropertyData(gDriver, p->obj, getpid(), &a, 0, NULL, size, &got, buf);
        CHECK(eg == noErr && got == size, "GetPropertyData(%u, %s) exact = %d, %u", p->obj, name, (int)eg, got);
        if (eg == noErr && isCFProperty(p->sel)) {   // CF objects: +1, release them
            CFTypeRef ref; memcpy(&ref, buf, sizeof(ref));
            CHECK(ref != NULL, "NULL CF object for %s", name);
            if (ref) CFRelease(ref);
        }
        // Oversized buffer: same answer.
        got = 0;
        eg = DRV->GetPropertyData(gDriver, p->obj, getpid(), &a, 0, NULL, sizeof(buf), &got, buf);
        CHECK(eg == noErr && got == size, "GetPropertyData(%u, %s) oversized = %d, %u", p->obj, name, (int)eg, got);
        if (eg == noErr && isCFProperty(p->sel)) { CFTypeRef ref; memcpy(&ref, buf, sizeof(ref)); if (ref) CFRelease(ref); }
        // Short buffer: fixed-size → size error; lists → truncated to whole elements.
        if (size > 0) {
            got = 0xFFFF;
            eg = DRV->GetPropertyData(gDriver, p->obj, getpid(), &a, 0, NULL, size - 1, &got, buf);
            if (p->elem == 0) CHECK(eg == kAudioHardwareBadPropertySizeError, "short read of %s on %u = %d", name, p->obj, (int)eg);
            else CHECK(eg == noErr && got == ((size - 1) / (UInt32)p->elem) * (UInt32)p->elem, "short list read of %s on %u = %d, %u", name, p->obj, (int)eg, got);
        }
    }
    INFO("%d property addresses checked (%d implemented, %d deliberately absent)", nspecs, implemented, nspecs - implemented);

    // Values.
    CHECK(getU32(kPlugIn, kAudioObjectPropertyClass, kGlobal) == kAudioPlugInClassID, "plug-in class");
    CHECK(getU32(kPlugIn, kAudioObjectPropertyOwner, kGlobal) == kAudioObjectUnknown, "plug-in owner");
    checkString(kPlugIn, kAudioObjectPropertyManufacturer, kSCV_Manufacturer);
    checkString(kPlugIn, kAudioPlugInPropertyResourceBundle, "");
    CHECK(getU32(kPlugIn, kAudioPlugInPropertyDeviceList, kGlobal) == kDevice, "device list");
    CHECK(getU32(kPlugIn, kAudioObjectPropertyOwnedObjects, kGlobal) == kDevice, "plug-in owned objects");
    CHECK(getU32(kDevice, kAudioObjectPropertyClass, kGlobal) == kAudioDeviceClassID, "device class");
    CHECK(getU32(kDevice, kAudioObjectPropertyBaseClass, kGlobal) == kAudioObjectClassID, "device base class");
    CHECK(getU32(kDevice, kAudioObjectPropertyOwner, kGlobal) == kPlugIn, "device owner");
    checkString(kDevice, kAudioObjectPropertyName, kSCV_DeviceName);
    checkString(kDevice, kAudioObjectPropertyManufacturer, kSCV_Manufacturer);
    checkString(kDevice, kAudioObjectPropertyModelName, kSCV_ModelName);
    checkString(kDevice, kAudioDevicePropertyDeviceUID, kSCV_DeviceUID);
    checkString(kDevice, kAudioDevicePropertyModelUID, kSCV_ModelUID);
    checkString(kDevice, kAudioDevicePropertyConfigurationApplication, "com.apple.audio.AudioMIDISetup");
    CHECK(getU32(kDevice, kAudioDevicePropertyTransportType, kGlobal) == kAudioDeviceTransportTypeVirtual, "transport type");
    CHECK(getU32(kDevice, kAudioDevicePropertyRelatedDevices, kGlobal) == kDevice, "related devices");
    CHECK(getU32(kDevice, kAudioDevicePropertyClockDomain, kGlobal) == 0, "clock domain");
    CHECK(getU32(kDevice, kAudioDevicePropertyDeviceIsAlive, kGlobal) == 1, "alive");
    CHECK(getU32(kDevice, kAudioDevicePropertyDeviceIsRunning, kGlobal) == 0, "not running");
    CHECK(getU32(kDevice, kAudioDevicePropertyDeviceCanBeDefaultDevice, kOutput) == 1, "can be default output");
    CHECK(getU32(kDevice, kAudioDevicePropertyDeviceCanBeDefaultDevice, kInput) == 0, "cannot be default input");
    CHECK(getU32(kDevice, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kOutput) == 1, "can be system output");
    CHECK(getU32(kDevice, kAudioDevicePropertyLatency, kOutput) == 0, "initial latency 0");
    CHECK(getU32(kDevice, kAudioDevicePropertyLatency, kInput) == 0, "input latency 0");
    CHECK(getU32(kDevice, kAudioDevicePropertySafetyOffset, kOutput) == 0, "safety offset 0");
    CHECK(getU32(kDevice, kAudioDevicePropertyStreams, kOutput) == kStream, "output stream");
    CHECK(getU32(kDevice, kAudioDevicePropertyIsHidden, kGlobal) == 0, "not hidden");
    CHECK(getU32(kDevice, kAudioDevicePropertyZeroTimeStampPeriod, kGlobal) == kSCV_ZeroTimeStampPeriod, "ZTS period");
    CHECK(kSCV_ZeroTimeStampPeriod >= 10923, "ZTS period below HAL minimum");
    CHECK(getU32(kDevice, kAudioDevicePropertyClockIsStable, kGlobal) == 1, "clock stable");
    CHECK(getU32(kStream, kAudioStreamPropertyDirection, kGlobal) == 0, "stream direction output");
    CHECK(getU32(kStream, kAudioStreamPropertyTerminalType, kGlobal) == kAudioStreamTerminalTypeSpeaker, "terminal type");
    CHECK(getU32(kStream, kAudioStreamPropertyStartingChannel, kGlobal) == 1, "starting channel");
    CHECK(getU32(kStream, kAudioStreamPropertyLatency, kGlobal) == 0, "stream latency 0");
    CHECK(getU32(kStream, kAudioStreamPropertyIsActive, kGlobal) == 1, "stream active");
    CHECK(getU32(kStream, kAudioObjectPropertyOwner, kGlobal) == kDevice, "stream owner");
    CHECK(getU32(kVolume, kAudioObjectPropertyClass, kGlobal) == kAudioVolumeControlClassID, "volume class");
    CHECK(getU32(kVolume, kAudioObjectPropertyBaseClass, kGlobal) == kAudioLevelControlClassID, "volume base class");
    CHECK(getU32(kVolume, kAudioControlPropertyScope, kGlobal) == kOutput, "volume scope");
    CHECK(getU32(kVolume, kAudioControlPropertyElement, kGlobal) == kMain, "volume element");
    CHECK(getU32(kMute, kAudioObjectPropertyClass, kGlobal) == kAudioMuteControlClassID, "mute class");
    CHECK(getU32(kMute, kAudioObjectPropertyBaseClass, kGlobal) == kAudioBooleanControlClassID, "mute base class");
    CHECK(getU32(kMute, kAudioControlPropertyScope, kGlobal) == kOutput, "mute scope");

    // Lists and qualifiers.
    AudioObjectID ids[8]; UInt32 got = 0;
    OSStatus e = getData(kDevice, kAudioObjectPropertyOwnedObjects, kGlobal, 0, NULL, sizeof(ids), ids, &got);
    CHECK(e == noErr && got == 12 && ids[0] == kStream && ids[1] == kVolume && ids[2] == kMute, "device owned objects");
    AudioClassID q1 = kAudioLevelControlClassID;
    e = getData(kDevice, kAudioObjectPropertyOwnedObjects, kGlobal, sizeof(q1), &q1, sizeof(ids), ids, &got);
    CHECK(e == noErr && got == 4 && ids[0] == kVolume, "owned objects filtered by level-control class");
    AudioClassID q2[2] = { kAudioBooleanControlClassID, kAudioStreamClassID };
    e = getData(kDevice, kAudioObjectPropertyOwnedObjects, kGlobal, sizeof(q2), q2, sizeof(ids), ids, &got);
    CHECK(e == noErr && got == 8 && ids[0] == kStream && ids[1] == kMute, "owned objects filtered by two classes");
    UInt32 qsize = 0xFF;
    AudioObjectPropertyAddress oa = addr(kAudioObjectPropertyOwnedObjects, kGlobal);
    e = DRV->GetPropertyDataSize(gDriver, kDevice, getpid(), &oa, sizeof(q1), &q1, &qsize);
    CHECK(e == noErr && qsize == 4, "qualified size of owned objects = %u", qsize);
    AudioClassID q3 = kAudioDeviceClassID;
    e = getData(kPlugIn, kAudioObjectPropertyOwnedObjects, kGlobal, sizeof(q3), &q3, sizeof(ids), ids, &got);
    CHECK(e == noErr && got == 4 && ids[0] == kDevice, "plug-in owned objects filtered by device class");
    AudioClassID q4 = kAudioStreamClassID;
    e = getData(kPlugIn, kAudioObjectPropertyOwnedObjects, kGlobal, sizeof(q4), &q4, sizeof(ids), ids, &got);
    CHECK(e == noErr && got == 0, "plug-in owns no streams");
    e = getData(kDevice, kAudioObjectPropertyControlList, kGlobal, 0, NULL, sizeof(ids), ids, &got);
    CHECK(e == noErr && got == 8 && ids[0] == kVolume && ids[1] == kMute, "control list");
    e = getData(kDevice, kAudioDevicePropertyStreams, kInput, 0, NULL, sizeof(ids), ids, &got);
    CHECK(e == noErr && got == 0, "no input streams");

    CFStringRef uid = CFSTR(kSCV_DeviceUID), wrong = CFSTR("something.else");
    AudioObjectID found = 99;
    e = getData(kPlugIn, kAudioPlugInPropertyTranslateUIDToDevice, kGlobal, sizeof(uid), &uid, sizeof(found), &found, &got);
    CHECK(e == noErr && found == kDevice, "translate UID → device");
    e = getData(kPlugIn, kAudioPlugInPropertyTranslateUIDToDevice, kGlobal, sizeof(wrong), &wrong, sizeof(found), &found, &got);
    CHECK(e == noErr && found == kAudioObjectUnknown, "translate unknown UID");
    e = getData(kPlugIn, kAudioPlugInPropertyTranslateUIDToDevice, kGlobal, 0, NULL, sizeof(found), &found, &got);
    CHECK(e == kAudioHardwareBadPropertySizeError, "translate UID without qualifier = %d", (int)e);
    e = getData(kPlugIn, kAudioPlugInPropertyTranslateUIDToBox, kGlobal, sizeof(uid), &uid, sizeof(found), &found, &got);
    CHECK(e == noErr && found == kAudioObjectUnknown, "no boxes");
    e = getData(kPlugIn, kAudioPlugInPropertyTranslateUIDToClockDevice, kGlobal, sizeof(uid), &uid, sizeof(found), &found, &got);
    CHECK(e == noErr && found == kAudioObjectUnknown, "no clock devices");

    AudioValueRange rates[4];
    e = getData(kDevice, kAudioDevicePropertyAvailableNominalSampleRates, kGlobal, 0, NULL, sizeof(rates), rates, &got);
    CHECK(e == noErr && got == 2 * sizeof(AudioValueRange) && rates[0].mMinimum == 44100 && rates[1].mMinimum == 48000, "available rates");
    UInt32 stereo[2];
    e = getData(kDevice, kAudioDevicePropertyPreferredChannelsForStereo, kOutput, 0, NULL, sizeof(stereo), stereo, &got);
    CHECK(e == noErr && stereo[0] == 1 && stereo[1] == 2, "stereo pair");
    unsigned char lbuf[256];
    e = getData(kDevice, kAudioDevicePropertyPreferredChannelLayout, kOutput, 0, NULL, sizeof(lbuf), lbuf, &got);
    AudioChannelLayout *layout = (AudioChannelLayout *)lbuf;
    CHECK(e == noErr && layout->mNumberChannelDescriptions == 2 && layout->mChannelDescriptions[0].mChannelLabel == kAudioChannelLabel_Left
          && layout->mChannelDescriptions[1].mChannelLabel == kAudioChannelLabel_Right, "channel layout L/R");

    AudioStreamBasicDescription f;
    e = getData(kStream, kAudioStreamPropertyPhysicalFormat, kGlobal, 0, NULL, sizeof(f), &f, &got);
    CHECK(e == noErr && f.mFormatID == kAudioFormatLinearPCM && (f.mFormatFlags & kAudioFormatFlagIsFloat) && f.mChannelsPerFrame == 2
          && f.mBitsPerChannel == 32 && f.mBytesPerFrame == 8 && f.mFramesPerPacket == 1 && f.mSampleRate == deviceRate(), "physical format");
    AudioStreamRangedDescription rf[4];
    e = getData(kStream, kAudioStreamPropertyAvailableVirtualFormats, kGlobal, 0, NULL, sizeof(rf), rf, &got);
    CHECK(e == noErr && got == 2 * sizeof(AudioStreamRangedDescription) && rf[0].mFormat.mSampleRate == 44100 && rf[1].mSampleRateRange.mMaximum == 48000, "available formats");

    AudioServerPlugInCustomPropertyInfo ci[4];
    e = getData(kDevice, kAudioObjectPropertyCustomPropertyInfoList, kGlobal, 0, NULL, sizeof(ci), ci, &got);
    CHECK(e == noErr && got == 2 * sizeof(ci[0]) && ci[0].mSelector == kSCV_PropertyLatency && ci[0].mPropertyDataType == kAudioServerPlugInCustomPropertyDataTypeCFPropertyList
          && ci[0].mQualifierDataType == kAudioServerPlugInCustomPropertyDataTypeNone && ci[1].mSelector == kSCV_PropertyStatus, "custom property info list");

    CFTypeRef lat = getCF(kDevice, kSCV_PropertyLatency, kGlobal);
    double latv = -1;
    CHECK(lat && CFGetTypeID(lat) == CFNumberGetTypeID() && CFNumberGetValue(lat, kCFNumberFloat64Type, &latv) && latv == 0, "custom latency reads 0");
    if (lat) CFRelease(lat);
    CFDictionaryRef st = status();
    if (st) {
        CFTypeRef ver = CFDictionaryGetValue(st, CFSTR(kSCV_StatusVersion));
        CHECK(cfStringEquals(ver, kSCV_Version), "status version");
        CHECK(dictDouble(st, kSCV_StatusLatencyFrames) == 0 && dictDouble(st, kSCV_StatusLeaseRemaining) == 0
              && dictDouble(st, kSCV_StatusControllerPID) == 0 && dictDouble(st, kSCV_StatusSinceAudio) == -1, "initial status");
        CFRelease(st);
    }
}

// ---- Tests: hostile calls --------------------------------------------------------------------------

static void testHostile(void) {
    SECTION("Hostile calls");
    AudioServerPlugInDriverInterface *fakeTable = *gDriver;
    AudioServerPlugInDriverRef bogus = &fakeTable;   // right table, wrong reference
    AudioObjectPropertyAddress a = addr(kAudioObjectPropertyName, kGlobal);
    UInt32 sz = 0, got = 0;
    unsigned char buf[64];
    CHECK(!DRV->HasProperty(bogus, kDevice, 0, &a), "HasProperty with a foreign driver ref");
    CHECK(DRV->GetPropertyDataSize(bogus, kDevice, 0, &a, 0, NULL, &sz) == kAudioHardwareBadObjectError, "size with a foreign driver ref");
    CHECK(DRV->GetPropertyData(bogus, kDevice, 0, &a, 0, NULL, sizeof(buf), &got, buf) == kAudioHardwareBadObjectError, "get with a foreign driver ref");
    CHECK(DRV->StartIO(bogus, kDevice, 1) == kAudioHardwareBadObjectError, "StartIO with a foreign driver ref");
    Float64 st; UInt64 ht, seed;
    CHECK(DRV->GetZeroTimeStamp(bogus, kDevice, 1, &st, &ht, &seed) == kAudioHardwareBadObjectError, "ZTS with a foreign driver ref");
    for (AudioObjectID obj = 0; obj < 12; obj++) {
        if (obj >= kPlugIn && obj <= kMute) continue;
        Boolean b = 0;
        CHECK(!DRV->HasProperty(gDriver, obj, 0, &a), "HasProperty on object %u", obj);
        CHECK(DRV->IsPropertySettable(gDriver, obj, 0, &a, &b) == kAudioHardwareBadObjectError, "settable on object %u", obj);
        CHECK(DRV->GetPropertyDataSize(gDriver, obj, 0, &a, 0, NULL, &sz) == kAudioHardwareBadObjectError, "size on object %u", obj);
        CHECK(DRV->GetPropertyData(gDriver, obj, 0, &a, 0, NULL, sizeof(buf), &got, buf) == kAudioHardwareBadObjectError, "get on object %u", obj);
        UInt32 v = 0;
        CHECK(DRV->SetPropertyData(gDriver, obj, 0, &a, 0, NULL, sizeof(v), &v) == kAudioHardwareBadObjectError, "set on object %u", obj);
        CHECK(DRV->StartIO(gDriver, obj, 1) == kAudioHardwareBadObjectError, "StartIO on object %u", obj);
        CHECK(DRV->GetZeroTimeStamp(gDriver, obj, 1, &st, &ht, &seed) == kAudioHardwareBadObjectError, "ZTS on object %u", obj);
        CHECK(DRV->PerformDeviceConfigurationChange(gDriver, obj, 1, NULL) == kAudioHardwareBadObjectError, "perform on object %u", obj);
    }
    CHECK(!DRV->HasProperty(gDriver, kDevice, 0, NULL), "HasProperty(NULL address)");
    CHECK(DRV->GetPropertyData(gDriver, kDevice, 0, NULL, 0, NULL, sizeof(buf), &got, buf) == kAudioHardwareIllegalOperationError, "get(NULL address)");
    CHECK(DRV->GetPropertyData(gDriver, kDevice, 0, &a, 0, NULL, sizeof(buf), NULL, buf) == kAudioHardwareIllegalOperationError, "get(NULL outDataSize)");
    CHECK(DRV->GetPropertyData(gDriver, kDevice, 0, &a, 0, NULL, 8, &got, NULL) == kAudioHardwareIllegalOperationError, "get(NULL outData)");
    CHECK(DRV->GetPropertyDataSize(gDriver, kDevice, 0, &a, 0, NULL, NULL) == kAudioHardwareIllegalOperationError, "size(NULL out)");
    CHECK(DRV->IsPropertySettable(gDriver, kDevice, 0, &a, NULL) == kAudioHardwareIllegalOperationError, "settable(NULL out)");
    CHECK(DRV->SetPropertyData(gDriver, kDevice, 0, &a, 0, NULL, 8, NULL) == kAudioHardwareIllegalOperationError, "set(NULL data)");
    // Zero-sized reads.
    AudioObjectPropertyAddress dl = addr(kAudioPlugInPropertyDeviceList, kGlobal);
    got = 77;
    CHECK(DRV->GetPropertyData(gDriver, kPlugIn, 0, &dl, 0, NULL, 0, &got, NULL) == noErr && got == 0, "zero-sized list read");
    AudioObjectPropertyAddress nr = addr(kAudioDevicePropertyNominalSampleRate, kGlobal);
    CHECK(DRV->GetPropertyData(gDriver, kDevice, 0, &nr, 0, NULL, 0, &got, NULL) == kAudioHardwareBadPropertySizeError, "zero-sized scalar read");
    // Writes that are not allowed or malformed.
    CFStringRef name = CFSTR("x");
    CHECK(setData(kDevice, kAudioObjectPropertyName, kGlobal, sizeof(name), &name) == kAudioHardwareUnsupportedOperationError, "set read-only name");
    UInt32 one = 1;
    CHECK(setData(kDevice, 'zzzz', kGlobal, sizeof(one), &one) == kAudioHardwareUnknownPropertyError, "set unknown selector");
    CHECK(setData(kPlugIn, kAudioPlugInPropertyDeviceList, kGlobal, sizeof(one), &one) == kAudioHardwareUnsupportedOperationError, "set plug-in device list");
    CHECK(setData(kDevice, kAudioDevicePropertyNominalSampleRate, kGlobal, 2, &one) == kAudioHardwareBadPropertySizeError, "short sample-rate write");
    CHECK(setData(kStream, kAudioStreamPropertyPhysicalFormat, kGlobal, 8, &one) == kAudioHardwareBadPropertySizeError, "short format write");
    CHECK(setData(kVolume, kAudioLevelControlPropertyScalarValue, kGlobal, 2, &one) == kAudioHardwareBadPropertySizeError, "short volume write");
    CHECK(setData(kMute, kAudioBooleanControlPropertyValue, kGlobal, 1, &one) == kAudioHardwareBadPropertySizeError, "short mute write");
    CHECK(setData(kVolume, kAudioLevelControlPropertyDecibelRange, kGlobal, sizeof(one), &one) == kAudioHardwareUnsupportedOperationError, "set dB range");
    CHECK(setData(kDevice, kSCV_PropertyLatency, kGlobal, 4, &one) == kAudioHardwareBadPropertySizeError, "short latency write");
    CHECK(setData(kDevice, kSCV_PropertyStatus, kGlobal, sizeof(void *), &name) == kAudioHardwareUnsupportedOperationError, "set status");
    CHECK(DRV->CreateDevice(gDriver, NULL, NULL, NULL) == kAudioHardwareUnsupportedOperationError, "CreateDevice");
    CHECK(DRV->DestroyDevice(gDriver, kDevice) == kAudioHardwareUnsupportedOperationError, "DestroyDevice");
    CHECK(DRV->AddDeviceClient(gDriver, kDevice, NULL) == kAudioHardwareIllegalOperationError, "AddDeviceClient(NULL)");
    CHECK(DRV->AddDeviceClient(gDriver, kStream, NULL) == kAudioHardwareBadObjectError, "AddDeviceClient(stream)");
    CHECK(DRV->Initialize(gDriver, &gHostInterface) == noErr, "second Initialize is harmless");
    CHECK(DRV->GetZeroTimeStamp(gDriver, kDevice, 1, NULL, &ht, &seed) == kAudioHardwareIllegalOperationError, "ZTS(NULL out)");
    CHECK(DRV->StopIO(gDriver, kDevice, 1) == kAudioHardwareNotRunningError, "StopIO while stopped");
    CHECK(DRV->GetZeroTimeStamp(gDriver, kDevice, 1, &st, &ht, &seed) == kAudioHardwareNotRunningError, "ZTS while stopped");
    void *out = NULL;
    CHECK(DRV->QueryInterface(gDriver, CFUUIDGetUUIDBytes(IUnknownUUID), NULL) == kAudioHardwareIllegalOperationError, "QueryInterface(NULL out)");
    CHECK(DRV->QueryInterface(bogus, CFUUIDGetUUIDBytes(IUnknownUUID), &out) == kAudioHardwareBadObjectError, "QueryInterface(foreign ref)");
    // Bad latency values.
    double values[] = { NAN, -1.0, INFINITY, -INFINITY };
    for (int i = 0; i < 4; i++) CHECK(setLatencyNumber(values[i]) == kAudioHardwareIllegalOperationError, "latency %g accepted", values[i]);
    CFStringRef s = CFSTR("0.5");
    CFPropertyListRef p = s;
    CHECK(setData(kDevice, kSCV_PropertyLatency, kGlobal, sizeof(p), &p) == kAudioHardwareIllegalOperationError, "string latency accepted");
    p = NULL;
    CHECK(setData(kDevice, kSCV_PropertyLatency, kGlobal, sizeof(p), &p) == kAudioHardwareIllegalOperationError, "NULL latency accepted");
    CFDictionaryRef empty = CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    p = empty;
    CHECK(setData(kDevice, kSCV_PropertyLatency, kGlobal, sizeof(p), &p) == kAudioHardwareIllegalOperationError, "dictionary without latency accepted");
    CFRelease(empty);
    CHECK(setLatencyLease(0.2, -1) == kAudioHardwareIllegalOperationError, "negative lease accepted");
    CHECK(setLatencyLease(0.2, NAN) == kAudioHardwareIllegalOperationError, "NaN lease accepted");
    Float32 nanv = NAN;
    CHECK(setData(kVolume, kAudioLevelControlPropertyScalarValue, kGlobal, sizeof(nanv), &nanv) == kAudioHardwareIllegalOperationError, "NaN volume accepted");
    CHECK(atomic_load(&gRequests) == 0, "hostile calls caused %d configuration requests", atomic_load(&gRequests));
    CHECK(latencyFrames() == 0, "hostile calls changed the latency");
    INFO("foreign driver refs, %d bad object ids, NULL pointers, short buffers, read-only writes, bad values: rejected", 7);
}

// ---- Tests: volume / mute ------------------------------------------------------------------------

static void testVolume(void) {
    SECTION("Volume and mute");
    Float32 v = getF32(kVolume, kAudioLevelControlPropertyScalarValue);
    CHECK(fabsf(v - 0.25f) < 1e-6f, "volume restored from host storage: %f", v);
    Float32 db = getF32(kVolume, kAudioLevelControlPropertyDecibelValue);
    CHECK(fabsf(db - 40.0f * log10f(0.25f)) < 1e-3f, "dB for 0.25: %f", db);
    AudioValueRange r; UInt32 got;
    getData(kVolume, kAudioLevelControlPropertyDecibelRange, kGlobal, 0, NULL, sizeof(r), &r, &got);
    CHECK(r.mMinimum == kSCV_VolumeMinDB && r.mMaximum == kSCV_VolumeMaxDB, "dB range");
    INFO("restored volume 0.25 → %.2f dB; range %.0f…%.0f dB", db, r.mMinimum, r.mMaximum);

    int mark = noteMark(), writes0 = gStorageWrites;
    Float32 half = 0.5f;
    CHECK(setData(kVolume, kAudioLevelControlPropertyScalarValue, kGlobal, sizeof(half), &half) == noErr, "set scalar");
    CHECK(countNotes(kVolume, kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeWildcard, mark) == 1
          && countNotes(kVolume, kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeWildcard, mark) == 1, "scalar change notified");
    db = getF32(kVolume, kAudioLevelControlPropertyDecibelValue);
    CHECK(fabsf(db - (-12.0412f)) < 1e-3f, "0.5 → %f dB", db);
    mark = noteMark();
    CHECK(setData(kVolume, kAudioLevelControlPropertyScalarValue, kGlobal, sizeof(half), &half) == noErr, "set same scalar");
    CHECK(countNotes(kVolume, kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeWildcard, mark) == 0, "unchanged value not notified");
    Float32 m6 = -6.0f;
    CHECK(setData(kVolume, kAudioLevelControlPropertyDecibelValue, kGlobal, sizeof(m6), &m6) == noErr, "set dB");
    v = getF32(kVolume, kAudioLevelControlPropertyScalarValue);
    CHECK(fabsf(v - powf(10.0f, -6.0f / 40.0f)) < 1e-5f, "-6 dB → scalar %f", v);
    struct { int sel; Float32 in, want; } clamps[] = {
        { kAudioLevelControlPropertyScalarValue, 2.0f, 1.0f },
        { kAudioLevelControlPropertyScalarValue, -1.0f, 0.0f },
        { kAudioLevelControlPropertyDecibelValue, 10.0f, 1.0f },
        { kAudioLevelControlPropertyDecibelValue, -200.0f, 0.0f },
    };
    for (int i = 0; i < 4; i++) {
        CHECK(setData(kVolume, (AudioObjectPropertySelector)clamps[i].sel, kGlobal, sizeof(Float32), &clamps[i].in) == noErr, "clamp set");
        v = getF32(kVolume, kAudioLevelControlPropertyScalarValue);
        CHECK(v == clamps[i].want, "clamp %g → %f", clamps[i].in, v);
    }
    CHECK(getF32(kVolume, kAudioLevelControlPropertyDecibelValue) == kSCV_VolumeMinDB, "scalar 0 → min dB");
    // Conversions are in-out.
    Float32 c = 0.5f;
    getData(kVolume, kAudioLevelControlPropertyConvertScalarToDecibels, kGlobal, 0, NULL, sizeof(c), &c, &got);
    CHECK(fabsf(c + 12.0412f) < 1e-3f, "convert 0.5 → %f dB", c);
    c = -12.0412f;
    getData(kVolume, kAudioLevelControlPropertyConvertDecibelsToScalar, kGlobal, 0, NULL, sizeof(c), &c, &got);
    CHECK(fabsf(c - 0.5f) < 1e-4f, "convert -12.04 dB → %f", c);
    c = 1.0f / 16.0f;
    getData(kVolume, kAudioLevelControlPropertyConvertScalarToDecibels, kGlobal, 0, NULL, sizeof(c), &c, &got);
    INFO("taper: one volume-key step (1/16) = %.1f dB, 0.5 = -12.0 dB, floor %.0f dB", c, kSCV_VolumeMinDB);
    for (int i = 0; i <= 1000; i++) {   // round trip over the range
        float s = (float)i / 1000.0f;
        float back = sc_db_to_scalar(sc_scalar_to_db(s));
        if (sc_scalar_to_db(s) > kSCV_VolumeMinDB) CHECK(fabsf(back - s) < 1e-5f, "round trip %f → %f", s, back);
    }

    mark = noteMark();
    UInt32 on = 1;
    CHECK(setData(kMute, kAudioBooleanControlPropertyValue, kGlobal, sizeof(on), &on) == noErr, "set mute");
    CHECK(getU32(kMute, kAudioBooleanControlPropertyValue, kGlobal) == 1, "mute reads 1");
    CHECK(countNotes(kMute, kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeWildcard, mark) == 1, "mute notified");
    mark = noteMark();
    setData(kMute, kAudioBooleanControlPropertyValue, kGlobal, sizeof(on), &on);
    CHECK(countNotes(kMute, kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeWildcard, mark) == 0, "unchanged mute not notified");
    // Persisted through host storage (written from the driver's queue).
    double t0 = nowSeconds();
    bool persisted = false;
    while (nowSeconds() - t0 < 2 && !persisted) {
        pthread_mutex_lock(&gHostLock);
        CFDictionaryRef d = CFDictionaryGetValue(gStorage, CFSTR("settings"));
        if (d && gStorageWrites > writes0 && dictDouble(d, "mute") == 1 && dictDouble(d, "volume") == 0) persisted = true;
        pthread_mutex_unlock(&gHostLock);
        if (!persisted) usleep(5000);
    }
    CHECK(persisted, "volume/mute persisted to host storage");
    UInt32 off = 0;
    setData(kMute, kAudioBooleanControlPropertyValue, kGlobal, sizeof(off), &off);
    Float32 back = 0.25f;
    setData(kVolume, kAudioLevelControlPropertyScalarValue, kGlobal, sizeof(back), &back);
    INFO("set/notify/clamp/convert/persist: ok (%d storage writes)", gStorageWrites - writes0);
}

// ---- Tests: start/stop refcounting -----------------------------------------------------------------

static void testRefcount(void) {
    SECTION("Start/stop reference counting and clients");
    AudioServerPlugInClientInfo c1 = { 11, getpid(), true, CFSTR("test.one") }, c2 = { 12, getpid(), true, NULL };
    CHECK(DRV->AddDeviceClient(gDriver, kDevice, &c1) == noErr && DRV->AddDeviceClient(gDriver, kDevice, &c2) == noErr, "add clients");
    CHECK(statusValue(kSCV_StatusClients) == 2, "two clients");
    Float64 s; UInt64 h, seed1, seed2;
    CHECK(DRV->StartIO(gDriver, kDevice, 11) == noErr, "start 1");
    CHECK(DRV->GetZeroTimeStamp(gDriver, kDevice, 11, &s, &h, &seed1) == noErr, "ZTS after start");
    CHECK(DRV->StartIO(gDriver, kDevice, 12) == noErr, "start 2");
    CHECK(getU32(kDevice, kAudioDevicePropertyDeviceIsRunning, kGlobal) == 1, "running");
    CHECK(statusValue(kSCV_StatusIORunning) == 2, "two running");
    CHECK(DRV->StopIO(gDriver, kDevice, 11) == noErr, "stop 1");
    CHECK(getU32(kDevice, kAudioDevicePropertyDeviceIsRunning, kGlobal) == 1, "still running with one client");
    UInt64 seedMid;
    CHECK(DRV->GetZeroTimeStamp(gDriver, kDevice, 12, &s, &h, &seedMid) == noErr && seedMid == seed1, "time line unchanged while a client remains");
    CHECK(DRV->StopIO(gDriver, kDevice, 12) == noErr, "stop 2");
    CHECK(getU32(kDevice, kAudioDevicePropertyDeviceIsRunning, kGlobal) == 0, "stopped");
    CHECK(DRV->GetZeroTimeStamp(gDriver, kDevice, 12, &s, &h, &seed2) == kAudioHardwareNotRunningError, "ZTS after last stop");
    CHECK(DRV->StopIO(gDriver, kDevice, 12) == kAudioHardwareNotRunningError, "unbalanced stop rejected");
    CHECK(DRV->StartIO(gDriver, kDevice, 11) == noErr, "restart");
    CHECK(DRV->GetZeroTimeStamp(gDriver, kDevice, 11, &s, &h, &seed2) == noErr && seed2 != seed1 && s == 0, "restart begins a new time line (seed %llu → %llu)",
          (unsigned long long)seed1, (unsigned long long)seed2);
    // Many clients.
    for (UInt32 i = 0; i < 1000; i++) DRV->StartIO(gDriver, kDevice, 100 + i);
    CHECK(statusValue(kSCV_StatusIORunning) == 1001, "1001 running");
    for (UInt32 i = 0; i < 1000; i++) DRV->StopIO(gDriver, kDevice, 100 + i);
    CHECK(DRV->StopIO(gDriver, kDevice, 11) == noErr && getU32(kDevice, kAudioDevicePropertyDeviceIsRunning, kGlobal) == 0, "all stopped");
    CHECK(DRV->RemoveDeviceClient(gDriver, kDevice, &c1) == noErr && DRV->RemoveDeviceClient(gDriver, kDevice, &c2) == noErr, "remove clients");
    CHECK(DRV->RemoveDeviceClient(gDriver, kDevice, &c2) == noErr && statusValue(kSCV_StatusClients) == 0, "client count floors at 0");
    INFO("2 clients, 1001 concurrent starts, unbalanced stop, restart: ok");
}

// ---- Tests: IO operations --------------------------------------------------------------------------

static void testIOOperations(void) {
    SECTION("IO operations");
    const UInt32 ops[] = { kAudioServerPlugInIOOperationThread, kAudioServerPlugInIOOperationCycle, kAudioServerPlugInIOOperationReadInput,
        kAudioServerPlugInIOOperationConvertInput, kAudioServerPlugInIOOperationProcessInput, kAudioServerPlugInIOOperationProcessOutput,
        kAudioServerPlugInIOOperationMixOutput, kAudioServerPlugInIOOperationProcessMix, kAudioServerPlugInIOOperationConvertMix,
        kAudioServerPlugInIOOperationWriteMix, 'xxxx' };
    for (unsigned i = 0; i < sizeof(ops) / sizeof(ops[0]); i++) {
        Boolean will = 2, inPlace = 2;
        OSStatus e = DRV->WillDoIOOperation(gDriver, kDevice, 1, ops[i], &will, &inPlace);
        char b[16];
        CHECK(e == noErr && will == (ops[i] == kAudioServerPlugInIOOperationWriteMix) && inPlace == 1, "WillDo %s = %d/%d", fourcc(ops[i], b), will, inPlace);
    }
    Boolean w, ip;
    CHECK(DRV->WillDoIOOperation(gDriver, kStream, 1, kAudioServerPlugInIOOperationWriteMix, &w, &ip) == kAudioHardwareBadObjectError, "WillDo on a stream");
    CHECK(DRV->WillDoIOOperation(gDriver, kDevice, 1, kAudioServerPlugInIOOperationWriteMix, NULL, &ip) == kAudioHardwareIllegalOperationError, "WillDo NULL");
    float buf[64] = { 0 };
    AudioServerPlugInIOCycleInfo ci = { 0 };
    ci.mCurrentTime.mHostTime = mach_absolute_time();
    CHECK(DRV->DoIOOperation(gDriver, kDevice, kVolume, 1, kAudioServerPlugInIOOperationWriteMix, 32, &ci, buf, NULL) == kAudioHardwareBadObjectError, "WriteMix on a non-stream");
    double c0 = statusValue(kSCV_StatusIOCycles), f0 = statusValue(kSCV_StatusIOFrames);
    CHECK(DRV->DoIOOperation(gDriver, kDevice, kStream, 1, kAudioServerPlugInIOOperationWriteMix, 32, &ci, buf, NULL) == noErr, "WriteMix silent");
    CHECK(statusValue(kSCV_StatusSinceAudio) == -1, "silence is not audio");
    buf[7] = -0.0f;
    DRV->DoIOOperation(gDriver, kDevice, kStream, 1, kAudioServerPlugInIOOperationWriteMix, 32, &ci, buf, NULL);
    CHECK(statusValue(kSCV_StatusSinceAudio) == -1, "-0.0 is silence");
    buf[9] = 1e-7f;   // discarded by the device; never reaches a speaker
    DRV->DoIOOperation(gDriver, kDevice, kStream, 1, kAudioServerPlugInIOOperationWriteMix, 32, &ci, buf, NULL);
    double since = statusValue(kSCV_StatusSinceAudio);
    CHECK(since >= 0 && since < 1, "non-silent buffer noticed (%.3f s ago)", since);
    CHECK(statusValue(kSCV_StatusIOCycles) == c0 + 3 && statusValue(kSCV_StatusIOFrames) == f0 + 96, "IO counters");
    CHECK(DRV->DoIOOperation(gDriver, kDevice, kStream, 1, kAudioServerPlugInIOOperationProcessOutput, 32, &ci, buf, NULL) == noErr, "unused op is a no-op");
    CHECK(statusValue(kSCV_StatusIOCycles) == c0 + 3, "only WriteMix counts");
    CHECK(DRV->BeginIOOperation(gDriver, kDevice, 1, kAudioServerPlugInIOOperationWriteMix, 32, &ci) == noErr
          && DRV->EndIOOperation(gDriver, kDevice, 1, kAudioServerPlugInIOOperationWriteMix, 32, &ci) == noErr, "begin/end");
    CHECK(DRV->BeginIOOperation(gDriver, kStream, 1, kAudioServerPlugInIOOperationWriteMix, 32, &ci) == kAudioHardwareBadObjectError, "begin on a stream");
    INFO("only WriteMix (in place); counters and silence detection: ok");
}

// ---- Tests: zero time stamps, simulated -------------------------------------------------------------

static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint64_t nextRand(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng; }

static void testClockSimulated(double minutes) {
    SECTION("Zero time stamps over simulated time (the driver's own arithmetic, fed simulated host times)");
    const sc_timebase tbs[] = { { 125, 3 }, { 1, 1 } };     // Apple silicon (24 MHz), Intel (ns)
    const uint32_t rates[] = { 44100, 48000 };
    for (int ti = 0; ti < 2; ti++) for (int ri = 0; ri < 2; ri++) {
        sc_timebase tb = tbs[ti];
        uint32_t rate = rates[ri];
        double tps = 1e9 * tb.denom / tb.numer;
        double tpp = tps * kSCV_ZeroTimeStampPeriod / rate;
        // Start at an arbitrary uptime; a second pass starts ~30 days in.
        for (int pass = 0; pass < 2; pass++) {
            uint64_t anchor = pass == 0 ? 123456789ull : (uint64_t)(30.0 * 86400 * tps) + 987654321ull;
            uint64_t now = anchor;
            uint64_t end = anchor + (uint64_t)(minutes * 60 * tps);
            double lastS = -1; uint64_t lastH = 0;
            long steps = 0, stamps = 0, layout = 0, mono = 0, period = 0;
            double maxDev = 0;
            while (now < end) {
                now += 1 + nextRand() % (uint64_t)(0.02 * tps);    // 0–20 ms steps
                double s; uint64_t h;
                sc_zero_timestamp(anchor, now, kSCV_ZeroTimeStampPeriod, rate, tb, &s, &h);
                steps++;
                uint64_t n = (uint64_t)(s / kSCV_ZeroTimeStampPeriod);
                if (fmod(s, kSCV_ZeroTimeStampPeriod) != 0 || h > now || (double)(now - h) >= tpp + 1) layout++;
                double exact = (double)n * tpp;   // ideal offset of this period start
                double dev = fabs((double)(h - anchor) - exact);
                if (dev > maxDev) maxDev = dev;
                if (s != lastS) {
                    if (lastS >= 0) {
                        if (s < lastS || h < lastH) mono++;
                        double k = (s - lastS) / kSCV_ZeroTimeStampPeriod;
                        if (fabs((double)(h - lastH) - k * tpp) > 1.0) period++;
                    }
                    stamps++;
                    lastS = s; lastH = h;
                }
            }
            double measuredRate = lastS / ((double)(lastH - anchor) / tps);
            double ppm = (measuredRate / rate - 1) * 1e6;
            CHECK(layout == 0 && mono == 0 && period == 0 && maxDev <= 1.0 && fabs(ppm) < 1e-3,
                  "tb %u/%u %u Hz pass %d: layout %ld mono %ld period %ld dev %.2f ppm %.6f", tb.numer, tb.denom, rate, pass, layout, mono, period, maxDev, ppm);
            if (pass == 0)
                INFO("timebase %3u/%u, %u Hz: %.0f simulated min, %ld calls, %ld stamps, max |host − ideal| %.2f ticks, rate error %+.6f ppm, 0 errors",
                     tb.numer, tb.denom, rate, minutes, steps, stamps, maxDev, ppm);
        }
    }
    // Edge cases: time before/at the anchor, exact boundaries.
    double s; uint64_t h;
    sc_zero_timestamp(1000, 999, kSCV_ZeroTimeStampPeriod, 48000, (sc_timebase){ 125, 3 }, &s, &h);
    CHECK(s == 0 && h == 1000, "now before anchor");
    uint64_t b = sc_period_offset(7, kSCV_ZeroTimeStampPeriod, 44100, (sc_timebase){ 125, 3 });
    sc_zero_timestamp(0, b, kSCV_ZeroTimeStampPeriod, 44100, (sc_timebase){ 125, 3 }, &s, &h);
    CHECK(s == 7.0 * kSCV_ZeroTimeStampPeriod && h == b, "exactly at a boundary");
    sc_zero_timestamp(0, b - 1, kSCV_ZeroTimeStampPeriod, 44100, (sc_timebase){ 125, 3 }, &s, &h);
    CHECK(s == 6.0 * kSCV_ZeroTimeStampPeriod, "one tick before a boundary");
}

// ---- Tests: zero time stamps through the bundle in real time ------------------------------------------

static void reportSim(const char *label, SimIO *io, double rate) {
    double tps = ticksPerSecond();
    double measured = io->rateTickSum > 0 ? io->rateSampleSum / (io->rateTickSum / tps) : 0;
    double ppm = measured > 0 ? (measured / rate - 1) * 1e6 : NAN;
    INFO("%s: %llu cycles, %llu zero time stamps, rate %.4f Hz (%+.4f ppm vs host clock), max period error %.2f ticks",
         label, (unsigned long long)io->cycles, (unsigned long long)io->zts, measured, ppm, io->maxPeriodErrTicks);
    INFO("%s: GetZeroTimeStamp avg %.0f ns max %.1f µs; WriteMix cycle avg %.0f ns max %.1f µs; new stamp seen ≤ %.1f ms after its host time",
         label, io->cycles ? (double)io->sumZtsNs / (double)io->cycles : 0, io->maxZtsNs / 1000.0,
         io->cycles ? (double)io->sumOpNs / (double)io->cycles : 0, io->maxOpNs / 1000.0, io->maxObservationLagTicks / tps * 1000);
    CHECK(io->ztsErrors == 0 && io->layoutErrors == 0 && io->monotonicErrors == 0 && io->periodErrors == 0,
          "%s: errors zts %llu layout %llu monotonic %llu period %llu", label, (unsigned long long)io->ztsErrors,
          (unsigned long long)io->layoutErrors, (unsigned long long)io->monotonicErrors, (unsigned long long)io->periodErrors);
    // Period start times are whole host ticks, so the measured rate can be off by ≤ 1 tick over the span.
    double bound = io->rateTickSum > 0 ? 1.5 / io->rateTickSum * 1e6 : 0;
    CHECK(io->zts >= 2 && fabs(ppm) <= bound, "%s: rate %+.4f ppm (resolution bound %.4f ppm)", label, ppm, bound);
}

static void testClockRealTime(double seconds) {
    SECTION("Zero time stamps through the bundle, real time, simulated HAL IO thread (512-frame cycles)");
    for (int pass = 0; pass < 2; pass++) {
        double rate = pass == 0 ? 48000 : 44100;
        if (deviceRate() != rate) {
            setData(kDevice, kAudioDevicePropertyNominalSampleRate, kGlobal, sizeof(rate), &rate);
            CHECK(waitRate(rate, 3) >= 0, "rate change to %.0f", rate);
        }
        SimIO io = { .clientID = 21 + (UInt32)pass };
        long allocs0 = atomic_load(&gIOAllocs);
        simStart(&io);
        sleepSeconds(seconds);
        simStop(&io);
        char label[32];
        snprintf(label, sizeof(label), "%.0f Hz, %.0f s", rate, seconds);
        reportSim(label, &io, rate);
        long allocs = atomic_load(&gIOAllocs) - allocs0;
        if (gAllocProbeWorks) CHECK(allocs == 0, "%ld heap allocations inside IO calls", allocs);
    }
    // Hot-loop cost (the per-cycle numbers above include waking a sleeping thread).
    CHECK(DRV->StartIO(gDriver, kDevice, 29) == noErr, "bench start");
    Float64 bs; UInt64 bh, bseed;
    const int iterations = 200000;
    float mix[kIOFrames * 2] = { 0 };
    AudioServerPlugInIOCycleInfo bci = { 0 };
    bci.mCurrentTime.mHostTime = mach_absolute_time();
    ioEnter(0);
    uint64_t b0 = mach_absolute_time();
    for (int i = 0; i < iterations; i++) DRV->GetZeroTimeStamp(gDriver, kDevice, 29, &bs, &bh, &bseed);
    uint64_t b1 = mach_absolute_time();
    for (int i = 0; i < iterations; i++) DRV->DoIOOperation(gDriver, kDevice, kStream, 29, kAudioServerPlugInIOOperationWriteMix, kIOFrames, &bci, mix, NULL);
    uint64_t b2 = mach_absolute_time();
    ioLeave(0);
    CHECK(DRV->StopIO(gDriver, kDevice, 29) == noErr, "bench stop");
    INFO("hot loop: GetZeroTimeStamp %.0f ns/call; WriteMix of 512 silent frames %.0f ns/call (%d calls each)",
         (double)ticksToNs(b1 - b0) / iterations, (double)ticksToNs(b2 - b1) / iterations, iterations);
    if (gAllocProbeWorks) {
        CHECK(atomic_load(&gIOAllocs) == 0, "%ld heap operations inside IO calls", atomic_load(&gIOAllocs));
        INFO("heap allocations/frees inside GetZeroTimeStamp/Begin/Do/EndIOOperation: %ld (malloc_logger probe active)", atomic_load(&gIOAllocs));
    }
    else INFO("allocation probe not effective on this system; see the static IO-path check in build-driver.sh");
}

// ---- Tests: configuration changes ------------------------------------------------------------------

static void testSampleRateChange(void) {
    SECTION("Sample-rate change (request → perform)");
    atomic_store(&gConfigMode, kModePerformStopped);
    int r0 = atomic_load(&gRequests);
    double rate = 96000;
    CHECK(setData(kDevice, kAudioDevicePropertyNominalSampleRate, kGlobal, sizeof(rate), &rate) == kAudioDeviceUnsupportedFormatError, "96 kHz rejected");
    rate = deviceRate();
    CHECK(setData(kDevice, kAudioDevicePropertyNominalSampleRate, kGlobal, sizeof(rate), &rate) == noErr, "same rate accepted");
    sleepSeconds(0.05);
    CHECK(atomic_load(&gRequests) == r0, "no request for an unsupported or unchanged rate");
    double target = rate == 48000 ? 44100 : 48000;
    // Held by the host first: nothing may change before perform.
    atomic_store(&gConfigMode, kModeHold);
    double t0 = nowSeconds();
    CHECK(setData(kDevice, kAudioDevicePropertyNominalSampleRate, kGlobal, sizeof(target), &target) == noErr, "set rate");
    double tw0 = nowSeconds();
    while (atomic_load(&gRequests) == r0 && nowSeconds() - tw0 < 2) usleep(1000);
    CHECK(atomic_load(&gRequests) == r0 + 1, "exactly one request");
    CHECK(deviceRate() == rate, "rate not applied before perform");
    atomic_store(&gConfigMode, kModePerformStopped);
    pthread_mutex_lock(&gHostLock);
    uint64_t heldAction = gHeldAction; gHeld = false;
    pthread_mutex_unlock(&gHostLock);
    dispatch_sync(gHostQueue, ^{ hostPerform(heldAction, NULL, kModePerformStopped); });
    double waited = waitRate(target, 3);
    CHECK(waited >= 0, "rate applied");
    AudioStreamBasicDescription f; UInt32 got;
    getData(kStream, kAudioStreamPropertyVirtualFormat, kGlobal, 0, NULL, sizeof(f), &f, &got);
    CHECK(f.mSampleRate == target, "stream format follows");
    INFO("%.0f → %.0f Hz applied by perform %.1f ms after the set (request sent from the driver queue)", rate, target, (nowSeconds() - t0) * 1000);
    // Through the stream format.
    f.mSampleRate = rate;
    CHECK(setData(kStream, kAudioStreamPropertyPhysicalFormat, kGlobal, sizeof(f), &f) == noErr, "set format");
    CHECK(waitRate(rate, 3) >= 0, "format rate applied");
    f.mChannelsPerFrame = 1;
    CHECK(setData(kStream, kAudioStreamPropertyPhysicalFormat, kGlobal, sizeof(f), &f) == kAudioDeviceUnsupportedFormatError, "mono rejected");
    f.mChannelsPerFrame = 2; f.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked; f.mBitsPerChannel = 32;
    CHECK(setData(kStream, kAudioStreamPropertyPhysicalFormat, kGlobal, sizeof(f), &f) == kAudioDeviceUnsupportedFormatError, "integer rejected");
    // Persisted.
    drainHostQueue();
    sleepSeconds(0.05);
    pthread_mutex_lock(&gHostLock);
    CFDictionaryRef d = CFDictionaryGetValue(gStorage, CFSTR("settings"));
    double stored = d ? dictDouble(d, "sampleRate") : 0;
    pthread_mutex_unlock(&gHostLock);
    CHECK(stored == rate, "sample rate persisted (%.0f)", stored);
    // Aborted change: nothing changes.
    atomic_store(&gConfigMode, kModeAbort);
    int a0 = atomic_load(&gAborts);
    CHECK(setData(kDevice, kAudioDevicePropertyNominalSampleRate, kGlobal, sizeof(target), &target) == noErr, "set rate (to be aborted)");
    double tw = nowSeconds();
    while (atomic_load(&gAborts) == a0 && nowSeconds() - tw < 2) usleep(2000);
    drainHostQueue();
    CHECK(atomic_load(&gAborts) == a0 + 1 && deviceRate() == rate, "aborted change left the rate at %.0f", deviceRate());
    atomic_store(&gConfigMode, kModePerformStopped);
}

static void testLatency(void) {
    SECTION("Latency: custom property → configuration change → kAudioDevicePropertyLatency");
    atomic_store(&gConfigMode, kModePerformStopped);
    double rate = deviceRate();
    int mark = noteMark(), r0 = atomic_load(&gRequests);
    double t0 = nowSeconds();
    CHECK(setLatencyNumber(0.25) == noErr, "set 0.25 s");
    CHECK(countNotes(kDevice, kSCV_PropertyLatency, kGlobal, mark) >= 1, "custom property change notified at once");
    double w = waitLatency((UInt32)llround(0.25 * rate), 3);
    CHECK(w >= 0, "latency applied");
    INFO("0.25 s → %u frames at %.0f Hz, applied %.1f ms after the set", latencyFrames(), rate, (nowSeconds() - t0) * 1000);
    CHECK(atomic_load(&gRequests) == r0 + 1, "one request");
    CHECK(getU32(kDevice, kAudioDevicePropertyLatency, kInput) == 0, "input scope stays 0");
    CHECK(getU32(kDevice, kAudioDevicePropertySafetyOffset, kOutput) == 0 && getU32(kStream, kAudioStreamPropertyLatency, kGlobal) == 0, "safety offset and stream latency stay 0");
    sleepSeconds(0.05);
    CHECK(countNotes(kDevice, kAudioDevicePropertyLatency, kOutput, mark) == 1, "kAudioDevicePropertyLatency notified once after perform");
    CFDictionaryRef st = status();
    if (st) {
        CHECK(fabs(dictDouble(st, kSCV_StatusLatencySeconds) - 0.25) < 1e-12 && dictDouble(st, kSCV_StatusLatencyFrames) == llround(0.25 * rate), "status latency");
        CHECK(dictDouble(st, kSCV_StatusControllerPID) == getpid(), "controller pid recorded");
        double lr = dictDouble(st, kSCV_StatusLeaseRemaining);
        CHECK(lr > 4.5 && lr <= kSCV_DefaultLeaseSeconds, "default lease (%.2f s left)", lr);
        CHECK(dictDouble(st, kSCV_StatusChangePending) == 0, "nothing pending");
        CFRelease(st);
    }
    CFTypeRef lat = getCF(kDevice, kSCV_PropertyLatency, kGlobal);
    double lv = 0;
    if (lat) { CFNumberGetValue(lat, kCFNumberFloat64Type, &lv); CFRelease(lat); }
    CHECK(lv == 0.25, "custom property reads back 0.25");

    // Renewal with the same value: no configuration change, no notification, lease extended.
    sleepSeconds(0.5);
    mark = noteMark(); r0 = atomic_load(&gRequests);
    CHECK(setLatencyNumber(0.25) == noErr, "renew");
    sleepSeconds(0.05);
    CHECK(atomic_load(&gRequests) == r0 && countNotes(kDevice, kSCV_PropertyLatency, kGlobal, mark) == 0, "renewal is silent");
    CHECK(statusValue(kSCV_StatusLeaseRemaining) > 4.8, "renewal extends the lease");

    // Rate change recomputes frames from seconds.
    double other = rate == 48000 ? 44100 : 48000;
    setData(kDevice, kAudioDevicePropertyNominalSampleRate, kGlobal, sizeof(other), &other);
    CHECK(waitRate(other, 3) >= 0 && waitLatency((UInt32)llround(0.25 * other), 1) >= 0, "latency follows the rate: %u frames at %.0f Hz", latencyFrames(), other);
    setData(kDevice, kAudioDevicePropertyNominalSampleRate, kGlobal, sizeof(rate), &rate);
    CHECK(waitRate(rate, 3) >= 0 && waitLatency((UInt32)llround(0.25 * rate), 1) >= 0, "and back");

    // Rate limit: a latency-only change right after another waits for kSCV_MinChangeInterval.
    sleepSeconds(1.1);
    setLatencyNumber(0.30);
    CHECK(waitLatency((UInt32)llround(0.30 * rate), 1) >= 0, "0.30 applied");
    double tA = nowSeconds();
    setLatencyNumber(0.35);
    double w2 = waitLatency((UInt32)llround(0.35 * rate), 3);
    double spacing = nowSeconds() - tA;
    CHECK(w2 >= 0 && spacing >= kSCV_MinChangeInterval - 0.05, "second change spaced %.3f s after the first", spacing);
    INFO("rate limit: back-to-back latency changes applied %.3f s apart (minimum %.1f s)", spacing, kSCV_MinChangeInterval);

    // Coalescing: with the host holding the request, several sets collapse into one perform.
    sleepSeconds(1.1);
    atomic_store(&gConfigMode, kModeHold);
    r0 = atomic_load(&gRequests);
    setLatencyNumber(0.40);
    sleepSeconds(0.05);
    setLatencyNumber(0.45);
    setLatencyNumber(0.60);
    sleepSeconds(0.05);
    CHECK(atomic_load(&gRequests) == r0 + 1, "one outstanding request for 3 sets (%d)", atomic_load(&gRequests) - r0);
    CHECK(latencyFrames() == (UInt32)llround(0.35 * rate), "nothing applied before perform");
    CHECK(statusValue(kSCV_StatusChangePending) == 1, "status shows the pending change");
    atomic_store(&gConfigMode, kModePerformStopped);
    pthread_mutex_lock(&gHostLock);
    uint64_t action = gHeldAction; gHeld = false;
    pthread_mutex_unlock(&gHostLock);
    dispatch_sync(gHostQueue, ^{ hostPerform(action, NULL, kModePerformStopped); });
    CHECK(latencyFrames() == (UInt32)llround(0.60 * rate), "perform applied the latest value (%u frames)", latencyFrames());

    // Clamping.
    sleepSeconds(1.1);
    setLatencyNumber(20.0);
    CHECK(waitLatency((UInt32)llround(kSCV_MaxLatencySeconds * rate), 3) >= 0, "20 s clamped to %.0f s", kSCV_MaxLatencySeconds);

    // Lease expiry: the controller goes away → latency falls back to 0.
    sleepSeconds(1.1);
    CHECK(setLatencyLease(0.5, 0.4) == noErr, "set with a 0.4 s lease");
    CHECK(waitLatency((UInt32)llround(0.5 * rate), 3) >= 0, "0.5 s applied");
    double tSet = nowSeconds();
    mark = noteMark();
    double expiries0 = statusValue(kSCV_StatusLeaseExpiries);
    double wz = waitLatency(0, 4);
    double fellBack = nowSeconds() - tSet;
    CHECK(wz >= 0, "fell back to 0 after the lease");
    CHECK(statusValue(kSCV_StatusLeaseExpiries) == expiries0 + 1 && statusValue(kSCV_StatusControllerPID) == 0, "expiry counted, controller cleared");
    CHECK(countNotes(kDevice, kSCV_PropertyLatency, kGlobal, mark) >= 1, "expiry notified");
    lat = getCF(kDevice, kSCV_PropertyLatency, kGlobal);
    lv = -1;
    if (lat) { CFNumberGetValue(lat, kCFNumberFloat64Type, &lv); CFRelease(lat); }
    CHECK(lv == 0, "custom property reads 0 after expiry");
    INFO("lease 0.4 s: latency back to 0 frames %.3f s after it was applied (expiry at 0.4 s, then held to the %.1f s minimum spacing)", fellBack, kSCV_MinChangeInterval);

    // Explicit clear.
    sleepSeconds(1.1);
    setLatencyNumber(0.2);
    CHECK(waitLatency((UInt32)llround(0.2 * rate), 3) >= 0, "0.2 applied");
    sleepSeconds(1.1);
    CHECK(setLatencyNumber(0) == noErr, "clear");
    CHECK(waitLatency(0, 3) >= 0 && statusValue(kSCV_StatusLeaseRemaining) == 0, "cleared; no lease");

    // Abort → the next renewal retries.
    sleepSeconds(1.1);
    atomic_store(&gConfigMode, kModeAbort);
    int a0 = atomic_load(&gAborts);
    setLatencyNumber(0.7);
    double tw = nowSeconds();
    while (atomic_load(&gAborts) == a0 && nowSeconds() - tw < 2) usleep(2000);
    drainHostQueue();
    CHECK(latencyFrames() == 0, "aborted change not applied");
    atomic_store(&gConfigMode, kModePerformStopped);
    setLatencyNumber(0.7);
    CHECK(waitLatency((UInt32)llround(0.7 * rate), 3) >= 0, "renewal after abort applies it");
    sleepSeconds(1.1);
    setLatencyNumber(0);
    CHECK(waitLatency(0, 3) >= 0, "cleared");
}

static void testLatencyWhileRunning(double seconds) {
    SECTION("Latency changes while IO runs (host stops IO, performs, restarts)");
    atomic_store(&gConfigMode, kModePerformStopped);
    double rate = deviceRate();
    SimIO a = { .clientID = 31 }, b = { .clientID = 32, .nonSilent = 1 };
    simStart(&a);
    simStart(&b);
    sleepSeconds(seconds / 3);
    double t0 = nowSeconds();
    setLatencyNumber(0.36);
    CHECK(waitLatency((UInt32)llround(0.36 * rate), 3) >= 0, "applied while running");
    double applied = nowSeconds() - t0;
    sleepSeconds(seconds / 3);
    sleepSeconds(1.1 - seconds / 3 > 0 ? 1.1 - seconds / 3 : 0);
    setLatencyNumber(2.06);
    CHECK(waitLatency((UInt32)llround(2.06 * rate), 3) >= 0, "second change applied");
    sleepSeconds(seconds / 3);
    simStop(&a);
    simStop(&b);
    double tps = ticksPerSecond();
    INFO("two clients running; latency 0 → 0.36 s → 2.06 s; first applied %.1f ms after the set", applied * 1000);
    INFO("harness host (not the real HAL): IO paused per change ≤ %.2f ms (client A) / %.2f ms (client B); %llu/%llu resyncs; %llu seed changes",
         a.pauseGapTicks / tps * 1000, b.pauseGapTicks / tps * 1000, (unsigned long long)a.resyncs, (unsigned long long)b.resyncs,
         (unsigned long long)a.seedChanges);
    CHECK(a.resyncs == 2 && b.resyncs == 2, "each change paused both clients once");
    CHECK(a.ztsErrors == 0 && b.ztsErrors == 0 && a.periodErrors == 0 && a.monotonicErrors == 0 && b.layoutErrors == 0, "time stamps stayed valid across changes");
    double since = statusValue(kSCV_StatusSinceAudio);
    CHECK(since >= 0 && since < 1, "non-silent client noticed");
    sleepSeconds(1.1);
    setLatencyNumber(0);
    CHECK(waitLatency(0, 3) >= 0, "cleared");

    // A host that performs without stopping IO, with a sample-rate change: re-anchor, new seed.
    SECTION("Sample-rate change performed while IO keeps running (defensive path)");
    atomic_store(&gConfigMode, kModePerformRunning);
    SimIO c = { .clientID = 33 };
    simStart(&c);
    sleepSeconds(0.5);
    double other = rate == 48000 ? 44100 : 48000;
    setData(kDevice, kAudioDevicePropertyNominalSampleRate, kGlobal, sizeof(other), &other);
    CHECK(waitRate(other, 3) >= 0, "rate applied while running");
    sleepSeconds(0.5);
    simStop(&c);
    INFO("client saw %llu seed change(s); errors: zts %llu layout %llu monotonic %llu", (unsigned long long)c.seedChanges,
         (unsigned long long)c.ztsErrors, (unsigned long long)c.layoutErrors, (unsigned long long)c.monotonicErrors);
    CHECK(c.seedChanges == 1, "new time line announced through the seed");
    CHECK(c.ztsErrors == 0 && c.monotonicErrors == 0, "no errors across the re-anchor");
    atomic_store(&gConfigMode, kModePerformStopped);
    setData(kDevice, kAudioDevicePropertyNominalSampleRate, kGlobal, sizeof(rate), &rate);
    CHECK(waitRate(rate, 3) >= 0, "rate restored");
}

// ---- Main ----------------------------------------------------------------------------------------

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (argc < 2) {
        fprintf(stderr, "usage: %s <SyncCast.driver> [--seconds N] [--sim-minutes N]\n", argv[0]);
        return 2;
    }
    double seconds = 4, simMinutes = 60;
    for (int i = 2; i < argc; i++) {
        if (!strcmp(argv[i], "--seconds") && i + 1 < argc) seconds = atof(argv[++i]);
        else if (!strcmp(argv[i], "--sim-minutes") && i + 1 < argc) simMinutes = atof(argv[++i]);
        else { fprintf(stderr, "unknown option %s\n", argv[i]); return 2; }
    }
    if (seconds < 1) seconds = 1;
    mach_timebase_info(&gTB);
    printf("SyncCast virtual output — in-process driver harness\n");
    printf("bundle: %s\nhost timebase %u/%u (%.0f ticks/s)\n", argv[1], gTB.numer, gTB.denom, ticksPerSecond());
    installAllocProbe();
    gHostQueue = dispatch_queue_create("harness.host", DISPATCH_QUEUE_SERIAL);
    gStorage = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    {   // What a previous run of the driver would have stored.
        double vol = 0.25, rate = 48000;
        CFNumberRef v = CFNumberCreate(NULL, kCFNumberFloat64Type, &vol), r = CFNumberCreate(NULL, kCFNumberFloat64Type, &rate);
        const void *keys[] = { CFSTR("volume"), CFSTR("sampleRate"), CFSTR("mute") };
        const void *vals[] = { v, r, kCFBooleanFalse };
        CFDictionaryRef d = CFDictionaryCreate(NULL, keys, vals, 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFDictionarySetValue(gStorage, CFSTR("settings"), d);
        CFRelease(d); CFRelease(v); CFRelease(r);
    }
    if (!loadDriver(argv[1])) { printf("\nFAILED: could not load the driver\n"); return 1; }
    OSStatus e = DRV->Initialize(gDriver, &gHostInterface);
    CHECK(e == noErr, "Initialize = %d", (int)e);
    double t0 = nowSeconds();
    testPropertyModel();
    testHostile();
    testVolume();
    testRefcount();
    testIOOperations();
    testClockSimulated(simMinutes);
    testSampleRateChange();
    testClockRealTime(seconds);
    testLatency();
    testLatencyWhileRunning(seconds);
    SECTION("Summary");
    INFO("configuration requests %d, performs %d, aborts %d; %d notifications; %d storage writes; %.1f s",
         atomic_load(&gRequests), atomic_load(&gPerforms), atomic_load(&gAborts), gNoteCount, gStorageWrites, nowSeconds() - t0);
    if (gFailures == 0) printf("\nPASS: %d checks\n", atomic_load(&gChecks));
    else printf("\nFAIL: %d of %d checks failed\n", atomic_load(&gFailures), atomic_load(&gChecks));
    return gFailures == 0 ? 0 : 1;
}
