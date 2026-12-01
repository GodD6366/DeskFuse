#include "DFVirtualMicrophoneConstants.h"
#include "deskfuse_audio_ring.h"

#include <CoreAudio/AudioHardware.h>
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
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

_Static_assert(DFAR_SAMPLE_RATE == DF_V2_SAMPLE_RATE, "sample rates must agree");
_Static_assert(DFAR_MAX_CHANNELS == DF_V2_MAX_CHANNELS, "channel limits must agree");
_Static_assert(DFAR_RESYNC_PREFILL_FRAMES == DF_V2_PREFILL_FRAMES,
    "ring and HAL prefill must agree");

/* 20 ms Opus/PCM packets arrive in 960-frame bursts. Hold 1200 frames (25 ms)
   behind write_index so 192/512-frame HAL callbacks never underrun between
   packets while keeping end-to-end virtual mic latency low. */
#define DF_V2_PLAYOUT_PREFILL_FRAMES (DF_V2_PREFILL_FRAMES * 5u)

typedef struct DFAudioDriver {
    AudioServerPlugInDriverInterface *interface;
    AudioServerPlugInHostRef host;
    _Atomic uint32_t ref_count;
    pthread_mutex_t state_lock;
    pthread_mutex_t io_lock;
    pthread_mutex_t clients_lock;
    pthread_t maintenance_thread;
    dispatch_semaphore_t maintenance_wake;
    _Atomic bool maintenance_started;
    _Atomic bool maintenance_stop;
    _Atomic bool io_running;
    uint32_t io_client_ids[32];
    uint32_t io_client_count;
    dfar_reader *ring_reader;
    _Atomic uint32_t stream_channels;
    _Atomic uint32_t buffer_frames;
    _Atomic uint64_t anchor_write;
    _Atomic uint64_t anchor_sample_bits;
    _Atomic uint64_t anchor_generation;
    _Atomic bool anchor_valid;
    uint64_t rebuffer_resume_write;
    uint64_t rebuffer_target_write;
    uint64_t last_attach_error_ticks;
    _Atomic uint64_t zero_anchor_host;
    _Atomic uint64_t zero_seed;
    double ticks_per_second;
    float scratch[DF_V2_MAX_BUFFER_FRAMES * DF_V2_MAX_CHANNELS];
} DFAudioDriver;

static AudioServerPlugInDriverInterface g_interface;
static DFAudioDriver g_driver;
static pthread_once_t g_timebase_once = PTHREAD_ONCE_INIT;
static os_log_t g_log;
static dispatch_queue_t g_notify_queue;
static _Atomic bool g_notify_enabled;

typedef struct DFPropertyNotification {
    AudioObjectID object_id;
    AudioObjectPropertyAddress address;
} DFPropertyNotification;

static HRESULT DFQueryInterface(void *in_driver, REFIID in_uuid, LPVOID *out_interface);
static ULONG DFAddRef(void *in_driver);
static ULONG DFRelease(void *in_driver);
static OSStatus DFInitialize(
    AudioServerPlugInDriverRef in_driver,
    AudioServerPlugInHostRef in_host);
static OSStatus DFCreateDevice(
    AudioServerPlugInDriverRef in_driver,
    CFDictionaryRef in_description,
    const AudioServerPlugInClientInfo *in_client_info,
    AudioObjectID *out_device_object_id);
static OSStatus DFDestroyDevice(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id);
static OSStatus DFAddDeviceClient(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    const AudioServerPlugInClientInfo *in_client_info);
static OSStatus DFRemoveDeviceClient(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    const AudioServerPlugInClientInfo *in_client_info);
static OSStatus DFPerformDeviceConfigurationChange(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    UInt64 in_change_action,
    void *in_change_info);
static OSStatus DFAbortDeviceConfigurationChange(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    UInt64 in_change_action,
    void *in_change_info);
static Boolean DFHasProperty(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_object_id,
    pid_t in_client_process_id,
    const AudioObjectPropertyAddress *in_address);
static OSStatus DFIsPropertySettable(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_object_id,
    pid_t in_client_process_id,
    const AudioObjectPropertyAddress *in_address,
    Boolean *out_is_settable);
static OSStatus DFGetPropertyDataSize(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_object_id,
    pid_t in_client_process_id,
    const AudioObjectPropertyAddress *in_address,
    UInt32 in_qualifier_data_size,
    const void *in_qualifier_data,
    UInt32 *out_data_size);
static OSStatus DFGetPropertyData(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_object_id,
    pid_t in_client_process_id,
    const AudioObjectPropertyAddress *in_address,
    UInt32 in_qualifier_data_size,
    const void *in_qualifier_data,
    UInt32 in_data_size,
    UInt32 *out_data_size,
    void *out_data);
static OSStatus DFSetPropertyData(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_object_id,
    pid_t in_client_process_id,
    const AudioObjectPropertyAddress *in_address,
    UInt32 in_qualifier_data_size,
    const void *in_qualifier_data,
    UInt32 in_data_size,
    const void *in_data);
static OSStatus DFStartIO(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    UInt32 in_client_id);
static OSStatus DFStopIO(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    UInt32 in_client_id);
static OSStatus DFGetZeroTimeStamp(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    UInt32 in_client_id,
    Float64 *out_sample_time,
    UInt64 *out_host_time,
    UInt64 *out_seed);
static OSStatus DFWillDoIOOperation(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    UInt32 in_client_id,
    UInt32 in_operation_id,
    Boolean *out_will_do,
    Boolean *out_will_do_in_place);
static OSStatus DFBeginIOOperation(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    UInt32 in_client_id,
    UInt32 in_operation_id,
    UInt32 in_io_buffer_frame_size,
    const AudioServerPlugInIOCycleInfo *in_io_cycle_info);
static OSStatus DFDoIOOperation(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    AudioObjectID in_stream_object_id,
    UInt32 in_client_id,
    UInt32 in_operation_id,
    UInt32 in_io_buffer_frame_size,
    const AudioServerPlugInIOCycleInfo *in_io_cycle_info,
    void *io_main_buffer,
    void *io_secondary_buffer);

static OSStatus DFEndIOOperation(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    UInt32 in_client_id,
    UInt32 in_operation_id,
    UInt32 in_io_buffer_frame_size,
    const AudioServerPlugInIOCycleInfo *in_io_cycle_info);

static void initialize_interface(void);

static DFAudioDriver *driver_from_ref(AudioServerPlugInDriverRef in_driver)
{
    return (DFAudioDriver *) (void *) in_driver;
}

static uint64_t monotonic_ticks(void)
{
    return (uint64_t) mach_absolute_time();
}

static double load_double(_Atomic uint64_t *storage)
{
    uint64_t bits = atomic_load_explicit(storage, memory_order_acquire);
    double value = 0;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static void store_double(_Atomic uint64_t *storage, double value)
{
    uint64_t bits = 0;
    memcpy(&bits, &value, sizeof(bits));
    atomic_store_explicit(storage, bits, memory_order_release);
}

static void compute_timebase(void)
{
    mach_timebase_info_data_t timebase = {0, 0};
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || timebase.numer == 0) {
        g_driver.ticks_per_second = 1.0e9;
        return;
    }
    g_driver.ticks_per_second =
        1.0e9 * (double) timebase.denom / (double) timebase.numer;
}

static void initialize_interface(void)
{
    g_driver.interface = &g_interface;
    g_driver.ref_count = 1;
    pthread_mutex_init(&g_driver.state_lock, NULL);
    pthread_mutexattr_t io_attributes;
    pthread_mutexattr_init(&io_attributes);
    pthread_mutexattr_settype(&io_attributes, PTHREAD_MUTEX_ERRORCHECK);
    pthread_mutex_init(&g_driver.io_lock, &io_attributes);
    pthread_mutexattr_destroy(&io_attributes);
    pthread_mutex_init(&g_driver.clients_lock, NULL);
    g_driver.stream_channels = DF_V2_DEFAULT_CHANNELS;
    g_driver.buffer_frames = DF_V2_DEFAULT_BUFFER_FRAMES;
    g_driver.anchor_valid = false;
    g_driver.rebuffer_resume_write = 0;
    g_driver.rebuffer_target_write = 0;
    g_driver.last_attach_error_ticks = 0;
    g_driver.ring_reader = NULL;
    g_driver.maintenance_wake = dispatch_semaphore_create(0);
    g_driver.host = NULL;
    g_log = os_log_create("com.deskfuse.v2.audio.driver", "driver");
    g_notify_queue = dispatch_queue_create(
        "com.deskfuse.v2.audio.driver.notify", DISPATCH_QUEUE_SERIAL);
    atomic_store_explicit(&g_notify_enabled, false, memory_order_relaxed);

    g_interface._reserved = NULL;
    g_interface.QueryInterface = DFQueryInterface;
    g_interface.AddRef = DFAddRef;
    g_interface.Release = DFRelease;
    g_interface.Initialize = DFInitialize;
    g_interface.CreateDevice = DFCreateDevice;
    g_interface.DestroyDevice = DFDestroyDevice;
    g_interface.AddDeviceClient = DFAddDeviceClient;
    g_interface.RemoveDeviceClient = DFRemoveDeviceClient;
    g_interface.PerformDeviceConfigurationChange = DFPerformDeviceConfigurationChange;
    g_interface.AbortDeviceConfigurationChange = DFAbortDeviceConfigurationChange;
    g_interface.HasProperty = DFHasProperty;
    g_interface.IsPropertySettable = DFIsPropertySettable;
    g_interface.GetPropertyDataSize = DFGetPropertyDataSize;
    g_interface.GetPropertyData = DFGetPropertyData;
    g_interface.SetPropertyData = DFSetPropertyData;
    g_interface.StartIO = DFStartIO;
    g_interface.StopIO = DFStopIO;
    g_interface.GetZeroTimeStamp = DFGetZeroTimeStamp;
    g_interface.WillDoIOOperation = DFWillDoIOOperation;
    g_interface.BeginIOOperation = DFBeginIOOperation;
    g_interface.DoIOOperation = DFDoIOOperation;
    g_interface.EndIOOperation = DFEndIOOperation;
}

__attribute__((visibility("default"))) void *DeskFuseV2AudioEntryPoint(
    CFAllocatorRef in_allocator,
    CFUUIDRef in_requested_type_uuid)
{
    (void) in_allocator;
    if (in_requested_type_uuid == NULL ||
        !CFEqual(in_requested_type_uuid, kAudioServerPlugInTypeUUID)) {
        return NULL;
    }
    pthread_once(&g_timebase_once, compute_timebase);
    static pthread_once_t interface_once = PTHREAD_ONCE_INIT;
    pthread_once(&interface_once, initialize_interface);
    return (void *) &g_driver;
}

static HRESULT DFQueryInterface(void *in_driver, REFIID in_uuid, LPVOID *out_interface)
{
    if (out_interface == NULL) {
        return E_POINTER;
    }
    CFUUIDBytes requested = in_uuid;
    CFUUIDBytes unknown = CFUUIDGetUUIDBytes(IUnknownUUID);
    CFUUIDBytes driver_interface = CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID);
    if (memcmp(&requested, &unknown, sizeof(requested)) != 0 &&
        memcmp(&requested, &driver_interface, sizeof(requested)) != 0) {
        *out_interface = NULL;
        return E_NOINTERFACE;
    }
    *out_interface = in_driver;
    DFAddRef(in_driver);
    return S_OK;
}

static ULONG DFAddRef(void *in_driver)
{
    DFAudioDriver *driver = driver_from_ref((AudioServerPlugInDriverRef) in_driver);
    if (driver == NULL) {
        return 0;
    }
    return atomic_fetch_add_explicit(&driver->ref_count, 1, memory_order_acq_rel) + 1;
}

/*
 * Takes the blocking IO lock. DoIOOperation only ever takes it with
 * pthread_mutex_trylock, so this waits for an in-flight callback to finish and
 * then guarantees no callback can hold the old reader. The caller may close
 * the returned reader after dropping the lock.
 */
static dfar_reader *detach_reader_locked(DFAudioDriver *driver)
{
    pthread_mutex_lock(&driver->io_lock);
    dfar_reader *reader = driver->ring_reader;
    driver->ring_reader = NULL;
    driver->rebuffer_resume_write = 0;
    driver->rebuffer_target_write = 0;
    atomic_store_explicit(&driver->anchor_valid, false, memory_order_release);
    pthread_mutex_unlock(&driver->io_lock);
    return reader;
}

/* Returns 1 for the first IO client, 0 for an already-active client, -1 on overflow. */
static int begin_io_client(DFAudioDriver *driver, UInt32 client_id)
{
    pthread_mutex_lock(&driver->clients_lock);
    for (uint32_t index = 0; index < driver->io_client_count; ++index) {
        if (driver->io_client_ids[index] == client_id) {
            pthread_mutex_unlock(&driver->clients_lock);
            return 0;
        }
    }
    if (driver->io_client_count >= 32) {
        pthread_mutex_unlock(&driver->clients_lock);
        return -1;
    }
    driver->io_client_ids[driver->io_client_count++] = client_id;
    int first = driver->io_client_count == 1 ? 1 : 0;
    pthread_mutex_unlock(&driver->clients_lock);
    return first;
}

/* Returns 1 when the last IO client stopped, 0 otherwise. */
static int end_io_client(DFAudioDriver *driver, UInt32 client_id)
{
    int last = 0;
    pthread_mutex_lock(&driver->clients_lock);
    for (uint32_t index = 0; index < driver->io_client_count; ++index) {
        if (driver->io_client_ids[index] == client_id) {
            for (uint32_t move = index + 1; move < driver->io_client_count; ++move) {
                driver->io_client_ids[move - 1] = driver->io_client_ids[move];
            }
            driver->io_client_count -= 1;
            last = driver->io_client_count == 0 ? 1 : 0;
            break;
        }
    }
    pthread_mutex_unlock(&driver->clients_lock);
    return last;
}

static ULONG DFRelease(void *in_driver)
{
    DFAudioDriver *driver = driver_from_ref((AudioServerPlugInDriverRef) in_driver);
    if (driver == NULL) {
        return 0;
    }
    uint32_t remaining = atomic_fetch_sub_explicit(
        &driver->ref_count, 1, memory_order_acq_rel) - 1;
    if (remaining == 0) {
        atomic_store_explicit(&driver->maintenance_stop, true, memory_order_release);
        atomic_store_explicit(&g_notify_enabled, false, memory_order_release);
        if (driver->maintenance_wake != NULL) {
            dispatch_semaphore_signal(driver->maintenance_wake);
        }
        if (atomic_load_explicit(&driver->maintenance_started, memory_order_acquire) &&
            !pthread_equal(pthread_self(), driver->maintenance_thread)) {
            pthread_join(driver->maintenance_thread, NULL);
            atomic_store_explicit(&driver->maintenance_started, false, memory_order_release);
        }
        atomic_store_explicit(&driver->io_running, false, memory_order_release);
        pthread_mutex_lock(&driver->clients_lock);
        driver->io_client_count = 0;
        pthread_mutex_unlock(&driver->clients_lock);
        dfar_reader *reader = detach_reader_locked(driver);
        if (reader != NULL) {
            dfar_reader_close(reader);
        }
    }
    return remaining;
}

static dfar_reader *open_ring_reader(DFAudioDriver *driver)
{
    dfar_reader_options options;
    memset(&options, 0, sizeof(options));
    options.expected_device_uid = DF_V2_DEVICE_UID;
    dfar_error error;
    memset(&error, 0, sizeof(error));
    dfar_reader *reader = NULL;
    dfar_status status = dfar_reader_open(&options, &reader, &error);
    if (status != DFAR_OK) {
        if (status != DFAR_ERR_NOT_OPEN && g_log != NULL && driver != NULL) {
            uint64_t now = monotonic_ticks();
            uint64_t min_interval = (uint64_t) (driver->ticks_per_second * 2.0);
            if (driver->last_attach_error_ticks == 0 ||
                (now > driver->last_attach_error_ticks &&
                 now - driver->last_attach_error_ticks >= min_interval)) {
                driver->last_attach_error_ticks = now;
                os_log_error(g_log, "ring reader attach failed: status=%d error=%{public}s",
                    (int) status, dfar_error_message(&error));
            }
        }
        return NULL;
    }
    if (driver != NULL) {
        driver->last_attach_error_ticks = 0;
    }
    return reader;
}

static void try_attach_reader(DFAudioDriver *driver)
{
    if (!atomic_load_explicit(&driver->io_running, memory_order_acquire)) {
        return;
    }
    dfar_reader *fresh = open_ring_reader(driver);
    if (fresh == NULL) {
        return;
    }
    dfar_reader *old = NULL;
    int installed = 0;
    pthread_mutex_lock(&driver->io_lock);
    if (atomic_load_explicit(&driver->io_running, memory_order_acquire)) {
        old = driver->ring_reader;
        driver->ring_reader = fresh;
        driver->rebuffer_resume_write = 0;
        driver->rebuffer_target_write = 0;
        atomic_store_explicit(&driver->anchor_valid, false, memory_order_release);
        installed = 1;
    }
    pthread_mutex_unlock(&driver->io_lock);
    if (installed) {
        if (old != NULL) {
            dfar_reader_close(old);
        }
    } else {
        dfar_reader_close(fresh);
    }
}

static bool reader_needs_reattach(dfar_reader *reader)
{
    if (reader == NULL) {
        return true;
    }
    dfar_ring_snapshot snapshot;
    if (dfar_reader_snapshot(reader, &snapshot) != DFAR_OK) {
        return true;
    }
    if (snapshot.publisher_state != DFAR_PUBLISHER_STATE_OPEN) {
        return true;
    }
    uint64_t now = monotonic_ticks();
    uint64_t heartbeat = snapshot.heartbeat_ticks;
    if (heartbeat == 0) {
        return true;
    }
    return now > heartbeat && now - heartbeat > dfar_heartbeat_timeout_ticks();
}

static void *maintenance_main(void *context)
{
    DFAudioDriver *driver = (DFAudioDriver *) context;
    while (!atomic_load_explicit(&driver->maintenance_stop, memory_order_acquire)) {
        bool running = atomic_load_explicit(&driver->io_running, memory_order_acquire);
        bool has_reader = false;
        if (running) {
            dfar_reader *stale = NULL;
            bool needs_attach = false;
            pthread_mutex_lock(&driver->io_lock);
            dfar_reader *current = driver->ring_reader;
            if (current == NULL) {
                needs_attach = true;
            } else if (reader_needs_reattach(current)) {
                stale = current;
                driver->ring_reader = NULL;
                driver->rebuffer_resume_write = 0;
                driver->rebuffer_target_write = 0;
                atomic_store_explicit(&driver->anchor_valid, false, memory_order_release);
                needs_attach = true;
            } else {
                has_reader = true;
            }
            pthread_mutex_unlock(&driver->io_lock);
            if (stale != NULL) {
                dfar_reader_close(stale);
            }
            if (needs_attach) {
                try_attach_reader(driver);
                pthread_mutex_lock(&driver->io_lock);
                has_reader = driver->ring_reader != NULL;
                pthread_mutex_unlock(&driver->io_lock);
            }
        }
        int64_t delay_ns = (running && !has_reader)
            ? (50ll * 1000ll * 1000ll)
            : (200ll * 1000ll * 1000ll);
        if (driver->maintenance_wake != NULL) {
            dispatch_semaphore_wait(driver->maintenance_wake,
                dispatch_time(DISPATCH_TIME_NOW, delay_ns));
        } else {
            struct timespec delay;
            delay.tv_sec = 0;
            delay.tv_nsec = (long) delay_ns;
            nanosleep(&delay, NULL);
        }
    }
    return NULL;
}

static void deliver_property_notification(void *context)
{
    DFPropertyNotification *notification = (DFPropertyNotification *) context;
    if (notification == NULL) {
        return;
    }
    if (atomic_load_explicit(&g_notify_enabled, memory_order_acquire) &&
        g_driver.host != NULL && g_driver.host->PropertiesChanged != NULL) {
        g_driver.host->PropertiesChanged(
            g_driver.host, notification->object_id, 1, &notification->address);
    }
    free(notification);
}

static void notify_property(
    DFAudioDriver *driver,
    AudioObjectID object_id,
    AudioObjectPropertySelector selector,
    AudioObjectPropertyScope scope)
{
    if (driver->host == NULL || driver->host->PropertiesChanged == NULL ||
        g_notify_queue == NULL ||
        !atomic_load_explicit(&g_notify_enabled, memory_order_acquire)) {
        return;
    }
    DFPropertyNotification *notification =
        (DFPropertyNotification *) calloc(1, sizeof(DFPropertyNotification));
    if (notification == NULL) {
        return;
    }
    notification->object_id = object_id;
    notification->address.mSelector = selector;
    notification->address.mScope = scope;
    notification->address.mElement = 0;
    dispatch_async_f(g_notify_queue, notification, deliver_property_notification);
}

static OSStatus DFInitialize(
    AudioServerPlugInDriverRef in_driver,
    AudioServerPlugInHostRef in_host)
{
    DFAudioDriver *driver = driver_from_ref(in_driver);
    if (driver == NULL || in_host == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    driver->host = in_host;
    atomic_store_explicit(&g_notify_enabled, true, memory_order_release);
    if (!atomic_load_explicit(&driver->maintenance_started, memory_order_acquire)) {
        atomic_store_explicit(&driver->maintenance_stop, false, memory_order_release);
        if (pthread_create(&driver->maintenance_thread, NULL, maintenance_main, driver) == 0) {
            atomic_store_explicit(&driver->maintenance_started, true, memory_order_release);
        }
    }
    os_log_info(g_log, "initialized; bundle=%{public}s uid=%{public}s",
        DF_V2_DRIVER_BUNDLE_ID, DF_V2_DEVICE_UID);
    return kAudioHardwareNoError;
}

static OSStatus DFCreateDevice(
    AudioServerPlugInDriverRef in_driver,
    CFDictionaryRef in_description,
    const AudioServerPlugInClientInfo *in_client_info,
    AudioObjectID *out_device_object_id)
{
    (void) in_driver;
    (void) in_description;
    (void) in_client_info;
    if (out_device_object_id != NULL) {
        *out_device_object_id = kAudioObjectUnknown;
    }
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus DFDestroyDevice(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id)
{
    (void) in_driver;
    (void) in_device_object_id;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus DFAddDeviceClient(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    const AudioServerPlugInClientInfo *in_client_info)
{
    (void) in_driver;
    (void) in_device_object_id;
    (void) in_client_info;
    return kAudioHardwareNoError;
}

static OSStatus DFRemoveDeviceClient(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    const AudioServerPlugInClientInfo *in_client_info)
{
    (void) in_driver;
    (void) in_device_object_id;
    (void) in_client_info;
    return kAudioHardwareNoError;
}

static OSStatus DFPerformDeviceConfigurationChange(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    UInt64 in_change_action,
    void *in_change_info)
{
    (void) in_driver;
    (void) in_device_object_id;
    (void) in_change_action;
    (void) in_change_info;
    return kAudioHardwareNoError;
}

static OSStatus DFAbortDeviceConfigurationChange(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    UInt64 in_change_action,
    void *in_change_info)
{
    (void) in_driver;
    (void) in_device_object_id;
    (void) in_change_action;
    (void) in_change_info;
    return kAudioHardwareNoError;
}

static Boolean is_plugin(AudioObjectID object_id)
{
    return object_id == DF_V2_PLUGIN_OBJECT_ID;
}

static Boolean is_device(AudioObjectID object_id)
{
    return object_id == DF_V2_DEVICE_OBJECT_ID;
}

static Boolean is_stream(AudioObjectID object_id)
{
    return object_id == DF_V2_STREAM_OBJECT_ID;
}

static Boolean scope_is_output(AudioObjectPropertyScope scope)
{
    return scope == kAudioObjectPropertyScopeOutput;
}

static OSStatus write_u32(
    UInt32 value,
    UInt32 in_data_size,
    UInt32 *out_data_size,
    void *out_data)
{
    *out_data_size = sizeof(UInt32);
    if (in_data_size < sizeof(UInt32) || out_data == NULL) {
        return kAudioHardwareBadPropertySizeError;
    }
    *(UInt32 *) out_data = value;
    return kAudioHardwareNoError;
}

static OSStatus write_f64(
    Float64 value,
    UInt32 in_data_size,
    UInt32 *out_data_size,
    void *out_data)
{
    *out_data_size = sizeof(Float64);
    if (in_data_size < sizeof(Float64) || out_data == NULL) {
        return kAudioHardwareBadPropertySizeError;
    }
    *(Float64 *) out_data = value;
    return kAudioHardwareNoError;
}

static OSStatus write_object_id(
    AudioObjectID value,
    UInt32 in_data_size,
    UInt32 *out_data_size,
    void *out_data)
{
    *out_data_size = sizeof(AudioObjectID);
    if (in_data_size < sizeof(AudioObjectID) || out_data == NULL) {
        return kAudioHardwareBadPropertySizeError;
    }
    *(AudioObjectID *) out_data = value;
    return kAudioHardwareNoError;
}

static OSStatus write_class_id(
    AudioClassID value,
    UInt32 in_data_size,
    UInt32 *out_data_size,
    void *out_data)
{
    *out_data_size = sizeof(AudioClassID);
    if (in_data_size < sizeof(AudioClassID) || out_data == NULL) {
        return kAudioHardwareBadPropertySizeError;
    }
    *(AudioClassID *) out_data = value;
    return kAudioHardwareNoError;
}

static OSStatus write_string(
    CFStringRef value,
    UInt32 in_data_size,
    UInt32 *out_data_size,
    void *out_data)
{
    *out_data_size = sizeof(CFStringRef);
    if (in_data_size < sizeof(CFStringRef) || out_data == NULL) {
        return kAudioHardwareBadPropertySizeError;
    }
    *(CFStringRef *) out_data = CFRetain(value);
    return kAudioHardwareNoError;
}

static void stream_format(uint32_t channels, AudioStreamBasicDescription *format)
{
    memset(format, 0, sizeof(*format));
    format->mSampleRate = DF_V2_SAMPLE_RATE;
    format->mFormatID = kAudioFormatLinearPCM;
    format->mFormatFlags = kAudioFormatFlagIsFloat |
        kAudioFormatFlagsNativeEndian |
        kAudioFormatFlagIsPacked;
    format->mBytesPerPacket = sizeof(float) * channels;
    format->mFramesPerPacket = 1;
    format->mBytesPerFrame = sizeof(float) * channels;
    format->mChannelsPerFrame = channels;
    format->mBitsPerChannel = 32;
    format->mReserved = 0;
}

static OSStatus write_stream_format(
    uint32_t channels,
    UInt32 in_data_size,
    UInt32 *out_data_size,
    void *out_data)
{
    *out_data_size = sizeof(AudioStreamBasicDescription);
    if (in_data_size < sizeof(AudioStreamBasicDescription) || out_data == NULL) {
        return kAudioHardwareBadPropertySizeError;
    }
    stream_format(channels, (AudioStreamBasicDescription *) out_data);
    return kAudioHardwareNoError;
}

static OSStatus write_available_formats(
    UInt32 in_data_size,
    UInt32 *out_data_size,
    void *out_data)
{
    UInt32 needed = sizeof(AudioStreamRangedDescription) * DF_V2_MAX_CHANNELS;
    *out_data_size = needed;
    if (in_data_size < needed || out_data == NULL) {
        return kAudioHardwareBadPropertySizeError;
    }
    AudioStreamRangedDescription *formats = (AudioStreamRangedDescription *) out_data;
    for (uint32_t channels = 1; channels <= DF_V2_MAX_CHANNELS; ++channels) {
        stream_format(channels, &formats[channels - 1].mFormat);
        formats[channels - 1].mSampleRateRange = (AudioValueRange){DF_V2_SAMPLE_RATE, DF_V2_SAMPLE_RATE};
    }
    return kAudioHardwareNoError;
}

static OSStatus write_stream_configuration(
    AudioObjectPropertyScope scope,
    uint32_t channels,
    UInt32 in_data_size,
    UInt32 *out_data_size,
    void *out_data)
{
    *out_data_size = scope_is_output(scope) ? offsetof(AudioBufferList, mBuffers) : sizeof(AudioBufferList);
    if (in_data_size < *out_data_size || out_data == NULL) {
        return kAudioHardwareBadPropertySizeError;
    }
    AudioBufferList *list = (AudioBufferList *) out_data;
    if (scope_is_output(scope)) {
        list->mNumberBuffers = 0;
        return kAudioHardwareNoError;
    }
    list->mNumberBuffers = 1;
    list->mBuffers[0].mNumberChannels = channels;
    list->mBuffers[0].mDataByteSize = 0;
    list->mBuffers[0].mData = NULL;
    return kAudioHardwareNoError;
}

static OSStatus write_channel_layout(
    uint32_t channels,
    UInt32 in_data_size,
    UInt32 *out_data_size,
    void *out_data)
{
    *out_data_size = offsetof(AudioChannelLayout, mChannelDescriptions);
    if (in_data_size < *out_data_size || out_data == NULL) {
        return kAudioHardwareBadPropertySizeError;
    }
    AudioChannelLayout *layout = (AudioChannelLayout *) out_data;
    memset(layout, 0, *out_data_size);
    layout->mChannelLayoutTag =
        channels == 2 ? kAudioChannelLayoutTag_Stereo : kAudioChannelLayoutTag_Mono;
    return kAudioHardwareNoError;
}

static OSStatus write_value_range(
    Float64 minimum,
    Float64 maximum,
    UInt32 in_data_size,
    UInt32 *out_data_size,
    void *out_data)
{
    *out_data_size = sizeof(AudioValueRange);
    if (in_data_size < sizeof(AudioValueRange) || out_data == NULL) {
        return kAudioHardwareBadPropertySizeError;
    }
    AudioValueRange *range = (AudioValueRange *) out_data;
    range->mMinimum = minimum;
    range->mMaximum = maximum;
    return kAudioHardwareNoError;
}

static OSStatus DFGetPropertyDataSize(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_object_id,
    pid_t in_client_process_id,
    const AudioObjectPropertyAddress *in_address,
    UInt32 in_qualifier_data_size,
    const void *in_qualifier_data,
    UInt32 *out_data_size)
{
    (void) in_driver;
    (void) in_client_process_id;
    (void) in_qualifier_data_size;
    (void) in_qualifier_data;
    if (in_address == NULL || out_data_size == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    *out_data_size = 0;
    AudioObjectPropertySelector selector = in_address->mSelector;
    AudioObjectPropertyScope scope = in_address->mScope;

    if (is_plugin(in_object_id)) {
        switch (selector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *out_data_size = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioObjectPropertyOwnedObjects:
            *out_data_size = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioPlugInPropertyBundleID:
        case kAudioPlugInPropertyResourceBundle:
            *out_data_size = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyCustomPropertyInfoList:
        case kAudioObjectPropertyControlList:
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
        }
    }

    if (is_device(in_object_id)) {
        switch (selector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *out_data_size = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceIsRunningSomewhere:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyBufferFrameSize:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertySupportsMixing:
        case kAudioDevicePropertyHogMode:
            *out_data_size = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyNominalSampleRate:
            *out_data_size = sizeof(Float64);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyAvailableNominalSampleRates:
        case kAudioDevicePropertyBufferFrameSizeRange:
            *out_data_size = sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyPreferredChannelsForStereo:
            *out_data_size = sizeof(UInt32) * 2;
            return kAudioHardwareNoError;
        case kAudioDevicePropertyPreferredChannelLayout:
            *out_data_size = offsetof(AudioChannelLayout, mChannelDescriptions);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyStreams:
        case kAudioObjectPropertyOwnedObjects:
            *out_data_size = scope_is_output(scope) ? 0 : sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyStreamConfiguration:
            *out_data_size = scope_is_output(scope) ? offsetof(AudioBufferList, mBuffers) : sizeof(AudioBufferList);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyRelatedDevices:
            *out_data_size = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyControlList:
            return kAudioHardwareNoError;
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kAudioObjectPropertyElementName:
        case kAudioObjectPropertyElementCategoryName:
            *out_data_size = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
        }
    }

    if (is_stream(in_object_id)) {
        switch (selector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *out_data_size = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyLatency:
            *out_data_size = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            *out_data_size = sizeof(AudioStreamBasicDescription);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            *out_data_size = sizeof(AudioStreamRangedDescription) * DF_V2_MAX_CHANNELS;
            return kAudioHardwareNoError;
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
            *out_data_size = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyControlList:
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
        }
    }

    return kAudioHardwareBadObjectError;
}

static OSStatus DFGetPropertyData(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_object_id,
    pid_t in_client_process_id,
    const AudioObjectPropertyAddress *in_address,
    UInt32 in_qualifier_data_size,
    const void *in_qualifier_data,
    UInt32 in_data_size,
    UInt32 *out_data_size,
    void *out_data)
{
    (void) in_client_process_id;
    if (in_address == NULL || out_data_size == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    DFAudioDriver *driver = driver_from_ref(in_driver);
    if (driver == NULL) {
        return kAudioHardwareBadObjectError;
    }
    AudioObjectPropertySelector selector = in_address->mSelector;
    AudioObjectPropertyScope scope = in_address->mScope;
    AudioObjectPropertyElement element = in_address->mElement;
    uint32_t channels = atomic_load_explicit(&driver->stream_channels, memory_order_acquire);

    if (is_plugin(in_object_id)) {
        switch (selector) {
        case kAudioObjectPropertyBaseClass:
            return write_class_id(kAudioObjectClassID, in_data_size, out_data_size, out_data);
        case kAudioObjectPropertyClass:
            return write_class_id(kAudioPlugInClassID, in_data_size, out_data_size, out_data);
        case kAudioObjectPropertyOwner:
            return write_object_id(kAudioObjectUnknown, in_data_size, out_data_size, out_data);
        case kAudioObjectPropertyName:
            return write_string(CFSTR(DF_V2_DEVICE_NAME), in_data_size, out_data_size, out_data);
        case kAudioObjectPropertyManufacturer:
            return write_string(CFSTR(DF_V2_MANUFACTURER), in_data_size, out_data_size, out_data);
        case kAudioPlugInPropertyBundleID:
            return write_string(CFSTR(DF_V2_DRIVER_BUNDLE_ID),
                in_data_size, out_data_size, out_data);
        case kAudioPlugInPropertyResourceBundle:
            return write_string(CFSTR(""), in_data_size, out_data_size, out_data);
        case kAudioPlugInPropertyDeviceList:
        case kAudioObjectPropertyOwnedObjects:
            return write_object_id(DF_V2_DEVICE_OBJECT_ID,
                in_data_size, out_data_size, out_data);
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            if (in_qualifier_data_size != sizeof(CFStringRef) || in_qualifier_data == NULL) {
                *out_data_size = sizeof(AudioObjectID);
                return kAudioHardwareBadPropertySizeError;
            }
            CFStringRef uid = *(CFStringRef const *) in_qualifier_data;
            AudioObjectID result = kAudioObjectUnknown;
            if (uid != NULL &&
                (CFStringCompare(uid, CFSTR(DF_V2_DEVICE_UID), 0) == kCFCompareEqualTo ||
                 CFStringCompare(uid, CFSTR(DF_V2_MODEL_UID), 0) == kCFCompareEqualTo)) {
                result = DF_V2_DEVICE_OBJECT_ID;
            }
            return write_object_id(result, in_data_size, out_data_size, out_data);
        }
        case kAudioObjectPropertyCustomPropertyInfoList:
        case kAudioObjectPropertyControlList:
            *out_data_size = 0;
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
        }
    }

    if (is_device(in_object_id)) {
        switch (selector) {
        case kAudioObjectPropertyBaseClass:
            return write_class_id(kAudioObjectClassID, in_data_size, out_data_size, out_data);
        case kAudioObjectPropertyClass:
            return write_class_id(kAudioDeviceClassID, in_data_size, out_data_size, out_data);
        case kAudioObjectPropertyOwner:
            return write_object_id(DF_V2_PLUGIN_OBJECT_ID,
                in_data_size, out_data_size, out_data);
        case kAudioObjectPropertyName:
            return write_string(CFSTR(DF_V2_DEVICE_NAME), in_data_size, out_data_size, out_data);
        case kAudioObjectPropertyManufacturer:
            return write_string(CFSTR(DF_V2_MANUFACTURER), in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyDeviceUID:
            return write_string(CFSTR(DF_V2_DEVICE_UID), in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyModelUID:
            return write_string(CFSTR(DF_V2_MODEL_UID), in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyTransportType:
            return write_u32(kAudioDeviceTransportTypeVirtual,
                in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyClockDomain:
            return write_u32(0, in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyDeviceIsAlive:
            return write_u32(1, in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceIsRunningSomewhere:
            return write_u32(atomic_load_explicit(&driver->io_running,
                memory_order_acquire) ? 1u : 0u, in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            return write_u32(scope_is_output(scope) ? 0 : 1, in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            return write_u32(0, in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyLatency:
            return write_u32(
                atomic_load_explicit(&driver->buffer_frames, memory_order_acquire) +
                    DF_V2_PREFILL_FRAMES,
                in_data_size, out_data_size, out_data);
        case kAudioDevicePropertySafetyOffset:
            return write_u32(0, in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyZeroTimeStampPeriod:
            return write_u32(atomic_load_explicit(&driver->buffer_frames,
                memory_order_acquire), in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyBufferFrameSize:
            return write_u32(atomic_load_explicit(&driver->buffer_frames,
                memory_order_acquire), in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyBufferFrameSizeRange:
            return write_value_range(DF_V2_MIN_BUFFER_FRAMES, DF_V2_MAX_BUFFER_FRAMES,
                in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyNominalSampleRate:
            return write_f64(DF_V2_SAMPLE_RATE, in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyAvailableNominalSampleRates:
            return write_value_range(DF_V2_SAMPLE_RATE, DF_V2_SAMPLE_RATE,
                in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyStreams:
            if (scope_is_output(scope)) {
                *out_data_size = 0;
                return kAudioHardwareNoError;
            }
            return write_object_id(DF_V2_STREAM_OBJECT_ID,
                in_data_size, out_data_size, out_data);
        case kAudioObjectPropertyOwnedObjects:
            if (scope_is_output(scope)) {
                *out_data_size = 0;
                return kAudioHardwareNoError;
            }
            return write_object_id(DF_V2_STREAM_OBJECT_ID,
                in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyRelatedDevices:
            return write_object_id(DF_V2_DEVICE_OBJECT_ID,
                in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyStreamConfiguration:
            return write_stream_configuration(scope, channels,
                in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyPreferredChannelLayout:
            return write_channel_layout(channels, in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            *out_data_size = sizeof(UInt32) * 2;
            if (in_data_size < sizeof(UInt32) * 2 || out_data == NULL) {
                return kAudioHardwareBadPropertySizeError;
            }
            UInt32 *pair = (UInt32 *) out_data;
            pair[0] = 1;
            pair[1] = channels == 2 ? 2 : 1;
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyIsHidden:
            return write_u32(0, in_data_size, out_data_size, out_data);
        case kAudioDevicePropertySupportsMixing:
            return write_u32(1, in_data_size, out_data_size, out_data);
        case kAudioDevicePropertyHogMode:
            return write_u32((UInt32) -1, in_data_size, out_data_size, out_data);
        case kAudioObjectPropertyControlList:
            *out_data_size = 0;
            return kAudioHardwareNoError;
        case kAudioObjectPropertyElementName:
            if (element == 0) {
                return write_string(CFSTR(DF_V2_DEVICE_NAME),
                    in_data_size, out_data_size, out_data);
            }
            if (element == 1) {
                return write_string(CFSTR("Input 1"),
                    in_data_size, out_data_size, out_data);
            }
            if (element == 2) {
                return write_string(CFSTR("Input 2"),
                    in_data_size, out_data_size, out_data);
            }
            return write_string(CFSTR("Input"), in_data_size, out_data_size, out_data);
        case kAudioObjectPropertyElementCategoryName:
            return write_string(CFSTR("Input"), in_data_size, out_data_size, out_data);
        default:
            return kAudioHardwareUnknownPropertyError;
        }
    }

    if (is_stream(in_object_id)) {
        switch (selector) {
        case kAudioObjectPropertyBaseClass:
            return write_class_id(kAudioObjectClassID, in_data_size, out_data_size, out_data);
        case kAudioObjectPropertyClass:
            return write_class_id(kAudioStreamClassID, in_data_size, out_data_size, out_data);
        case kAudioObjectPropertyOwner:
            return write_object_id(DF_V2_DEVICE_OBJECT_ID,
                in_data_size, out_data_size, out_data);
        case kAudioObjectPropertyName:
            return write_string(CFSTR(DF_V2_STREAM_NAME),
                in_data_size, out_data_size, out_data);
        case kAudioObjectPropertyManufacturer:
            return write_string(CFSTR(DF_V2_MANUFACTURER),
                in_data_size, out_data_size, out_data);
        case kAudioStreamPropertyIsActive:
            return write_u32(1, in_data_size, out_data_size, out_data);
        case kAudioStreamPropertyDirection:
            return write_u32(1,
                in_data_size, out_data_size, out_data);
        case kAudioStreamPropertyStartingChannel:
            return write_u32(1, in_data_size, out_data_size, out_data);
        case kAudioStreamPropertyTerminalType:
            return write_u32(kAudioStreamTerminalTypeMicrophone,
                in_data_size, out_data_size, out_data);
        case kAudioStreamPropertyLatency:
            return write_u32(0, in_data_size, out_data_size, out_data);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            return write_stream_format(channels, in_data_size, out_data_size, out_data);
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return write_available_formats(in_data_size, out_data_size, out_data);
        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyControlList:
            *out_data_size = 0;
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
        }
    }

    return kAudioHardwareBadObjectError;
}

static Boolean DFHasProperty(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_object_id,
    pid_t in_client_process_id,
    const AudioObjectPropertyAddress *in_address)
{
    if (in_address == NULL) {
        return false;
    }
    UInt32 size = 0;
    OSStatus status = DFGetPropertyDataSize(
        in_driver, in_object_id, in_client_process_id, in_address, 0, NULL, &size);
    return status == kAudioHardwareNoError;
}

static Boolean is_stream_format_selector(AudioObjectPropertySelector selector)
{
    return selector == kAudioStreamPropertyVirtualFormat ||
        selector == kAudioStreamPropertyPhysicalFormat;
}

static OSStatus DFIsPropertySettable(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_object_id,
    pid_t in_client_process_id,
    const AudioObjectPropertyAddress *in_address,
    Boolean *out_is_settable)
{
    (void) in_client_process_id;
    if (in_address == NULL || out_is_settable == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    DFAudioDriver *driver = driver_from_ref(in_driver);
    if (driver == NULL) {
        return kAudioHardwareBadObjectError;
    }
    *out_is_settable = false;
    if (is_device(in_object_id)) {
        switch (in_address->mSelector) {
        case kAudioDevicePropertyBufferFrameSize:
            *out_is_settable = !atomic_load_explicit(
                &driver->io_running, memory_order_acquire);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyNominalSampleRate:
            *out_is_settable = true;
            return kAudioHardwareNoError;
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceIsRunningSomewhere:
        case kAudioDevicePropertyHogMode:
            return kAudioHardwareNoError;
        default:
            break;
        }
    }
    if (is_stream(in_object_id) && is_stream_format_selector(in_address->mSelector)) {
        if (in_address->mScope == kAudioObjectPropertyScopeOutput) {
            return kAudioHardwareNoError;
        }
        *out_is_settable = !atomic_load_explicit(
            &driver->io_running, memory_order_acquire);
        return kAudioHardwareNoError;
    }
    UInt32 size = 0;
    OSStatus status = DFGetPropertyDataSize(
        in_driver, in_object_id, in_client_process_id, in_address, 0, NULL, &size);
    return status;
}

static OSStatus DFSetPropertyData(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_object_id,
    pid_t in_client_process_id,
    const AudioObjectPropertyAddress *in_address,
    UInt32 in_qualifier_data_size,
    const void *in_qualifier_data,
    UInt32 in_data_size,
    const void *in_data)
{
    (void) in_client_process_id;
    (void) in_qualifier_data_size;
    (void) in_qualifier_data;
    if (in_address == NULL || in_data == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    DFAudioDriver *driver = driver_from_ref(in_driver);
    if (driver == NULL) {
        return kAudioHardwareBadObjectError;
    }
    if (is_device(in_object_id)) {
        if (in_address->mSelector == kAudioDevicePropertyBufferFrameSize) {
            if (in_data_size < sizeof(UInt32)) {
                return kAudioHardwareBadPropertySizeError;
            }
            UInt32 frames = *(const UInt32 *) in_data;
            if (frames < DF_V2_MIN_BUFFER_FRAMES || frames > DF_V2_MAX_BUFFER_FRAMES) {
                return kAudioHardwareIllegalOperationError;
            }
            if (atomic_load_explicit(&driver->io_running, memory_order_acquire)) {
                return kAudioHardwareIllegalOperationError;
            }
            atomic_store_explicit(&driver->buffer_frames, frames, memory_order_release);
            notify_property(driver, DF_V2_DEVICE_OBJECT_ID,
                kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal);
            notify_property(driver, DF_V2_DEVICE_OBJECT_ID,
                kAudioDevicePropertyZeroTimeStampPeriod, kAudioObjectPropertyScopeGlobal);
            notify_property(driver, DF_V2_DEVICE_OBJECT_ID,
                kAudioDevicePropertyLatency, kAudioObjectPropertyScopeGlobal);
            return kAudioHardwareNoError;
        }
        if (in_address->mSelector == kAudioDevicePropertyNominalSampleRate) {
            if (in_data_size < sizeof(Float64)) {
                return kAudioHardwareBadPropertySizeError;
            }
            Float64 rate = *(const Float64 *) in_data;
            return rate == DF_V2_SAMPLE_RATE
                ? kAudioHardwareNoError
                : kAudioHardwareIllegalOperationError;
        }
        return kAudioHardwareUnsupportedOperationError;
    }
    if (is_stream(in_object_id) && is_stream_format_selector(in_address->mSelector)) {
        if (in_address->mScope == kAudioObjectPropertyScopeOutput) {
            return kAudioHardwareUnsupportedOperationError;
        }
        if (in_data_size < sizeof(AudioStreamBasicDescription)) {
            return kAudioHardwareBadPropertySizeError;
        }
        const AudioStreamBasicDescription *format =
            (const AudioStreamBasicDescription *) in_data;
        if (format->mSampleRate != DF_V2_SAMPLE_RATE ||
            format->mFormatID != kAudioFormatLinearPCM ||
            format->mChannelsPerFrame < 1 ||
            format->mChannelsPerFrame > DF_V2_MAX_CHANNELS ||
            format->mBitsPerChannel != 32 ||
            format->mFramesPerPacket != 1 ||
            format->mBytesPerPacket != sizeof(float) * format->mChannelsPerFrame ||
            format->mBytesPerFrame != sizeof(float) * format->mChannelsPerFrame ||
            (format->mFormatFlags & kAudioFormatFlagIsFloat) == 0 ||
            (format->mFormatFlags & kAudioFormatFlagIsPacked) == 0 ||
            (format->mFormatFlags & (kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsNonInterleaved)) != 0) {
            return kAudioHardwareIllegalOperationError;
        }
        if (atomic_load_explicit(&driver->io_running, memory_order_acquire)) {
            return kAudioHardwareIllegalOperationError;
        }
        atomic_store_explicit(&driver->stream_channels,
            (uint32_t) format->mChannelsPerFrame, memory_order_release);
        notify_property(driver, DF_V2_STREAM_OBJECT_ID,
            kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeInput);
        notify_property(driver, DF_V2_STREAM_OBJECT_ID,
            kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeInput);
        notify_property(driver, DF_V2_DEVICE_OBJECT_ID,
            kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput);
        notify_property(driver, DF_V2_DEVICE_OBJECT_ID,
            kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeGlobal);
        return kAudioHardwareNoError;
    }
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus DFStartIO(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    UInt32 in_client_id)
{
    (void) in_client_id;
    DFAudioDriver *driver = driver_from_ref(in_driver);
    if (driver == NULL || in_device_object_id != DF_V2_DEVICE_OBJECT_ID) {
        return kAudioHardwareBadObjectError;
    }
    int first = begin_io_client(driver, in_client_id);
    if (first < 0) {
        return kAudioHardwareIllegalOperationError;
    }
    if (first == 0) {
        return kAudioHardwareNoError;
    }
    atomic_store_explicit(&driver->zero_anchor_host, monotonic_ticks(),
        memory_order_release);
    atomic_fetch_add_explicit(&driver->zero_seed, 1, memory_order_acq_rel);
    atomic_store_explicit(&driver->io_running, true, memory_order_release);
    atomic_store_explicit(&driver->anchor_valid, false, memory_order_release);
    atomic_store_explicit(&driver->anchor_generation, 0, memory_order_release);
    if (driver->maintenance_wake != NULL) {
        dispatch_semaphore_signal(driver->maintenance_wake);
    }
    notify_property(driver, DF_V2_DEVICE_OBJECT_ID,
        kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal);
    notify_property(driver, DF_V2_DEVICE_OBJECT_ID,
        kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal);
    return kAudioHardwareNoError;
}

static OSStatus DFStopIO(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    UInt32 in_client_id)
{
    (void) in_client_id;
    DFAudioDriver *driver = driver_from_ref(in_driver);
    if (driver == NULL || in_device_object_id != DF_V2_DEVICE_OBJECT_ID) {
        return kAudioHardwareBadObjectError;
    }
    if (end_io_client(driver, in_client_id) == 0) {
        return kAudioHardwareNoError;
    }
    atomic_store_explicit(&driver->io_running, false, memory_order_release);
    atomic_store_explicit(&driver->anchor_valid, false, memory_order_release);
    dfar_reader *reader = detach_reader_locked(driver);
    if (reader != NULL) {
        dfar_reader_close(reader);
    }
    notify_property(driver, DF_V2_DEVICE_OBJECT_ID,
        kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal);
    notify_property(driver, DF_V2_DEVICE_OBJECT_ID,
        kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal);
    return kAudioHardwareNoError;
}

static OSStatus DFGetZeroTimeStamp(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    UInt32 in_client_id,
    Float64 *out_sample_time,
    UInt64 *out_host_time,
    UInt64 *out_seed)
{
    (void) in_client_id;
    DFAudioDriver *driver = driver_from_ref(in_driver);
    if (driver == NULL || in_device_object_id != DF_V2_DEVICE_OBJECT_ID) {
        return kAudioHardwareBadObjectError;
    }
    if (!atomic_load_explicit(&driver->io_running, memory_order_acquire)) {
        return kAudioHardwareNotRunningError;
    }
    if (out_sample_time == NULL || out_host_time == NULL || out_seed == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    uint64_t now = monotonic_ticks();
    uint64_t anchor = atomic_load_explicit(&driver->zero_anchor_host,
        memory_order_acquire);
    double seconds = 0;
    if (now >= anchor && driver->ticks_per_second > 0) {
        seconds = (double) (now - anchor) / driver->ticks_per_second;
    }
    uint32_t period = atomic_load_explicit(&driver->buffer_frames, memory_order_acquire);
    if (period == 0) { return kAudioHardwareIllegalOperationError; }
    // HAL timestamps describe the most recent zero-period boundary, not the
    // wall-clock point at which GetZeroTimeStamp happened to be called.
    double sample = floor(seconds * (double) DF_V2_SAMPLE_RATE / period) * period;
    *out_sample_time = sample;
    *out_host_time = anchor + (uint64_t) (sample * driver->ticks_per_second / DF_V2_SAMPLE_RATE);
    *out_seed = atomic_load_explicit(&driver->zero_seed, memory_order_acquire);
    return kAudioHardwareNoError;
}

static OSStatus DFWillDoIOOperation(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    UInt32 in_client_id,
    UInt32 in_operation_id,
    Boolean *out_will_do,
    Boolean *out_will_do_in_place)
{
    (void) in_driver;
    (void) in_client_id;
    if (in_device_object_id != DF_V2_DEVICE_OBJECT_ID ||
        out_will_do == NULL || out_will_do_in_place == NULL) {
        return kAudioHardwareBadObjectError;
    }
    *out_will_do = in_operation_id == kAudioServerPlugInIOOperationReadInput;
    *out_will_do_in_place = true;
    return kAudioHardwareNoError;
}

static OSStatus DFBeginIOOperation(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    UInt32 in_client_id,
    UInt32 in_operation_id,
    UInt32 in_io_buffer_frame_size,
    const AudioServerPlugInIOCycleInfo *in_io_cycle_info)
{
    (void) in_driver;
    (void) in_client_id;
    (void) in_operation_id;
    (void) in_io_buffer_frame_size;
    (void) in_io_cycle_info;
    return in_device_object_id == DF_V2_DEVICE_OBJECT_ID
        ? kAudioHardwareNoError
        : kAudioHardwareBadObjectError;
}

static void adapt_scratch_to_output(
    const float *scratch,
    uint32_t ring_channels,
    float *output,
    uint32_t output_channels,
    uint32_t frames)
{
    if (ring_channels == output_channels) {
        memcpy(output, scratch, (size_t) frames * output_channels * sizeof(float));
        return;
    }
    if (ring_channels == 1 && output_channels == 2) {
        for (uint32_t frame = 0; frame < frames; ++frame) {
            float sample = scratch[frame];
            output[frame * 2] = sample;
            output[frame * 2 + 1] = sample;
        }
        return;
    }
    if (ring_channels == 2 && output_channels == 1) {
        for (uint32_t frame = 0; frame < frames; ++frame) {
            output[frame] = 0.5f * (scratch[frame * 2] + scratch[frame * 2 + 1]);
        }
        return;
    }
    memset(output, 0, (size_t) frames * output_channels * sizeof(float));
}

static OSStatus DFDoIOOperation(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    AudioObjectID in_stream_object_id,
    UInt32 in_client_id,
    UInt32 in_operation_id,
    UInt32 in_io_buffer_frame_size,
    const AudioServerPlugInIOCycleInfo *in_io_cycle_info,
    void *io_main_buffer,
    void *io_secondary_buffer)
{
    (void) in_client_id;
    (void) io_secondary_buffer;
    DFAudioDriver *driver = driver_from_ref(in_driver);
    if (driver == NULL || in_device_object_id != DF_V2_DEVICE_OBJECT_ID ||
        in_stream_object_id != DF_V2_STREAM_OBJECT_ID) {
        return kAudioHardwareBadObjectError;
    }
    if (in_operation_id != kAudioServerPlugInIOOperationReadInput) {
        return kAudioHardwareNoError;
    }
    if (io_main_buffer == NULL || in_io_buffer_frame_size > DF_V2_MAX_BUFFER_FRAMES) {
        return kAudioHardwareIllegalOperationError;
    }
    uint32_t output_channels = atomic_load_explicit(
        &driver->stream_channels, memory_order_acquire);
    if (output_channels < 1 || output_channels > DF_V2_MAX_CHANNELS) {
        return kAudioHardwareIllegalOperationError;
    }
    if (in_io_buffer_frame_size == 0) { return kAudioHardwareNoError; }
    // ReadInput receives one stream's raw native-format sample buffer. It is
    // not an AudioBufferList (the host already selected the stream).
    uint32_t frames = in_io_buffer_frame_size;
    float *output = (float *) io_main_buffer;
    size_t output_bytes = (size_t) frames * output_channels * sizeof(float);

    /*
     * DoIOOperation is not assumed to be serialized by the host. A
     * non-blocking lock makes concurrent callbacks produce silence instead of
     * sharing scratch or racing the reader cursor. StopIO/maintenance use the
     * blocking side, so they cannot free a reader while a callback uses it.
     */
    if (pthread_mutex_trylock(&driver->io_lock) != 0) {
        memset(output, 0, output_bytes);
        return kAudioHardwareNoError;
    }
    OSStatus status = kAudioHardwareNoError;
    dfar_reader *reader = driver->ring_reader;
    if (reader == NULL ||
        !atomic_load_explicit(&driver->io_running, memory_order_acquire) ||
        in_io_cycle_info == NULL) {
        memset(output, 0, output_bytes);
        goto finished;
    }

    uint64_t generation = dfar_reader_generation(reader);
    bool anchored = atomic_load_explicit(&driver->anchor_valid, memory_order_acquire);
    uint64_t anchor_generation = atomic_load_explicit(
        &driver->anchor_generation, memory_order_acquire);
    double sample_time = in_io_cycle_info->mInputTime.mSampleTime;
    uint64_t min_prefill = (uint64_t) frames + (uint64_t) DF_V2_PLAYOUT_PREFILL_FRAMES;
    if (!anchored || generation != anchor_generation) {
        uint64_t cur_write = dfar_reader_write_index(reader);
        driver->rebuffer_resume_write = 0;
        if (cur_write < min_prefill) {
            driver->rebuffer_target_write = min_prefill;
            atomic_store_explicit(&driver->anchor_generation, generation, memory_order_release);
            atomic_store_explicit(&driver->anchor_valid, true, memory_order_release);
            memset(output, 0, output_bytes);
            goto finished;
        }
        driver->rebuffer_target_write = 0;
        atomic_store_explicit(&driver->anchor_write, cur_write, memory_order_release);
        store_double(&driver->anchor_sample_bits, sample_time);
        atomic_store_explicit(&driver->anchor_generation, generation, memory_order_release);
        atomic_store_explicit(&driver->anchor_valid, true, memory_order_release);
    }

    if (driver->rebuffer_target_write != 0) {
        uint64_t cur_write = dfar_reader_write_index(reader);
        if (cur_write < driver->rebuffer_target_write) {
            memset(output, 0, output_bytes);
            goto finished;
        }
        driver->rebuffer_target_write = 0;
        atomic_store_explicit(&driver->anchor_write, cur_write, memory_order_release);
        store_double(&driver->anchor_sample_bits, sample_time);
        atomic_store_explicit(&driver->anchor_generation, generation, memory_order_release);
        atomic_store_explicit(&driver->anchor_valid, true, memory_order_release);
    }

    double anchor_sample = load_double(&driver->anchor_sample_bits);
    double delta = sample_time - anchor_sample;
    if (!isfinite(delta) || delta < -0.5 || delta > 3600.0 * DF_V2_SAMPLE_RATE) {
        atomic_store_explicit(&driver->anchor_write,
            dfar_reader_write_index(reader), memory_order_release);
        store_double(&driver->anchor_sample_bits, sample_time);
        atomic_store_explicit(&driver->anchor_generation, generation, memory_order_release);
        delta = 0;
    }
    uint64_t anchor_write = atomic_load_explicit(
        &driver->anchor_write, memory_order_acquire);
    // AudioTimeStamp.mSampleTime is measured in sample frames, not seconds.
    int64_t advance = (int64_t) llround(delta);
    int64_t desired = (int64_t) anchor_write + advance -
        (int64_t) frames - (int64_t) DF_V2_PLAYOUT_PREFILL_FRAMES;
    if (desired < 0) {
        memset(output, 0, output_bytes);
        goto finished;
    }
    uint32_t ring_channels = dfar_reader_channel_count(reader);
    if (ring_channels < 1 || ring_channels > DF_V2_MAX_CHANNELS) {
        memset(output, 0, output_bytes);
        goto finished;
    }
    dfar_read_result read_result = dfar_reader_read_at(
        reader, (uint64_t) desired, driver->scratch, frames,
        in_io_cycle_info->mInputTime.mHostTime);
    if (read_result == DFAR_READ_OVERRUN) {
        /* Reader fell far behind: jump forward to keep one HAL buffer plus
           playout prefill behind the writer. */
        double next_sample = sample_time + (double) frames;
        uint64_t write_index = dfar_reader_write_index(reader);
        atomic_store_explicit(&driver->anchor_write, write_index, memory_order_release);
        store_double(&driver->anchor_sample_bits, next_sample);
        atomic_store_explicit(&driver->anchor_generation, generation, memory_order_release);
        atomic_store_explicit(&driver->anchor_valid, true, memory_order_release);
    } else if (read_result == DFAR_READ_UNDERRUN) {
        /* Writer stalled: wait until fresh audio accumulates to fill one HAL
           buffer plus playout prefill so we never replay the tail. */
        uint64_t write_index = dfar_reader_write_index(reader);
        driver->rebuffer_resume_write = write_index;
        driver->rebuffer_target_write = write_index + min_prefill;
    }
    adapt_scratch_to_output(driver->scratch, ring_channels, output,
        output_channels, frames);
    if (frames < in_io_buffer_frame_size) {
        size_t copied = (size_t) frames * output_channels;
        size_t total = (size_t) in_io_buffer_frame_size * output_channels;
        memset(output + copied, 0, (total - copied) * sizeof(float));
    }

finished:
    pthread_mutex_unlock(&driver->io_lock);
    return status;
}

static OSStatus DFEndIOOperation(
    AudioServerPlugInDriverRef in_driver,
    AudioObjectID in_device_object_id,
    UInt32 in_client_id,
    UInt32 in_operation_id,
    UInt32 in_io_buffer_frame_size,
    const AudioServerPlugInIOCycleInfo *in_io_cycle_info)
{
    (void) in_driver;
    (void) in_client_id;
    (void) in_operation_id;
    (void) in_io_buffer_frame_size;
    (void) in_io_cycle_info;
    return in_device_object_id == DF_V2_DEVICE_OBJECT_ID
        ? kAudioHardwareNoError
        : kAudioHardwareBadObjectError;
}
