#include "deskfuse_audio_ring.h"
#include "deskfuse_audio_ring_internal.h"
#include "deskfuse_audio_broker_client.h"
#include "include/deskfuse_audio_broker_protocol.h"

#include <errno.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <pwd.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

struct dfar_publisher {
    int fd;
    size_t mapping_size;
    dfar_header *header;
    dfar_slot *slots;
    float *data;
    dfar_layout layout;
    uint32_t channels;
    uint64_t write_slot;
    uint64_t frames_written;
    uint64_t epoch;
    dfab_lease *lease;
    uint64_t lease_token;
    uint64_t broker_generation;
    char ring_name[DFAB_MAX_NAME_BYTES];
};

struct dfar_reader {
    int fd;
    size_t mapping_size;
    dfar_header *header;
    const dfar_slot *slots;
    const float *data;
    dfar_layout layout;
    uint32_t channels;
    uint32_t sample_rate;
    uint64_t capacity_frames;
    uint64_t timeout_ticks;
    uint64_t epoch;
    uint64_t last_generation;
    uint64_t read_slot;
    uint32_t read_offset;
    uint64_t read_frame;
    uint64_t layout_checksum;
    uint64_t broker_generation;
    uint32_t owner_uid;
    char ring_name[DFAB_MAX_NAME_BYTES];
};

static const char g_default_device_uid[] = "com.deskfuse.v2.virtual-microphone";

static void set_error(dfar_error *error, int32_t code, const char *format, ...)
{
    if (error == NULL) {
        return;
    }
    error->code = code;
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(error->message, sizeof(error->message), format, arguments);
    va_end(arguments);
}

static uint64_t now_ticks(void)
{
    return (uint64_t) mach_absolute_time();
}

static uint64_t nanoseconds_to_ticks(uint64_t nanoseconds)
{
    static mach_timebase_info_data_t timebase = {0, 0};
    static int initialized = 0;
    if (!initialized) {
        mach_timebase_info_data_t info = {0, 0};
        if (mach_timebase_info(&info) == KERN_SUCCESS && info.numer != 0) {
            timebase = info;
        }
        initialized = 1;
    }
    if (timebase.numer == 0) {
        return nanoseconds;
    }
    return nanoseconds * timebase.denom / timebase.numer;
}

static uint64_t timeout_ticks(void)
{
    /* 750 ms. The driver mutes after this without a writer heartbeat. */
    return nanoseconds_to_ticks(750ull * 1000ull * 1000ull);
}

static uint64_t make_epoch(uint64_t now)
{
    uint64_t value = now ^ ((uint64_t) getpid() << 32);
    arc4random_buf(&value, sizeof(value));
    value ^= now;
    if (value == 0) {
        value = 1;
    }
    return value;
}

static void fill_nonce(uint8_t *nonce, size_t size)
{
    arc4random_buf(nonce, size);
    uint8_t any = 0;
    for (size_t index = 0; index < size; ++index) {
        any |= nonce[index];
    }
    if (any == 0) {
        nonce[0] = 1;
    }
}

static uid_t coreaudiod_uid(void)
{
    struct passwd *entry = getpwnam("_coreaudiod");
    return entry != NULL ? entry->pw_uid : (uid_t) -1;
}

static int fd_is_secure(int fd, const dfar_layout *layout, dfar_error *error)
{
    struct stat information;
    if (fstat(fd, &information) != 0) {
        set_error(error, DFAR_ERR_SYSTEM, "cannot inspect ring fd (%s)", strerror(errno));
        return 0;
    }
    if (information.st_size != (off_t) layout->total_bytes ||
        layout->total_bytes < DFAR_HEADER_BYTES ||
        layout->total_bytes > DFAR_MAX_RING_BYTES) {
        set_error(error, DFAR_ERR_INSECURE, "ring fd size is outside the allowed range");
        return 0;
    }
    if ((information.st_mode & (S_IRWXG | S_IRWXO)) != 0) {
        set_error(error, DFAR_ERR_INSECURE, "ring fd is group/world accessible");
        return 0;
    }
    if (information.st_uid != 0 && information.st_uid != geteuid() &&
        information.st_uid != coreaudiod_uid()) {
        set_error(error, DFAR_ERR_INSECURE, "ring fd has an unexpected owner");
        return 0;
    }
    return 1;
}

static dfar_status map_ring_fd(
    int fd,
    const dfar_layout *layout,
    void **out_mapping,
    dfar_error *error)
{
    if (!fd_is_secure(fd, layout, error)) {
        return DFAR_ERR_INSECURE;
    }
    void *mapping = mmap(NULL, (size_t) layout->total_bytes,
        PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (mapping == MAP_FAILED) {
        set_error(error, DFAR_ERR_SYSTEM, "cannot map ring fd (%s)", strerror(errno));
        return DFAR_ERR_SYSTEM;
    }
    *out_mapping = mapping;
    return DFAR_OK;
}

static int header_is_valid(
    const dfar_header *header,
    const dfar_layout *layout,
    const char *expected_uid,
    dfar_error *error)
{
    if (header->magic != DFAR_MAGIC) {
        set_error(error, DFAR_ERR_INVALID_LAYOUT, "ring magic mismatch");
        return 0;
    }
    if (header->version != layout->version ||
        header->header_bytes != DFAR_HEADER_BYTES ||
        header->total_bytes != layout->total_bytes ||
        header->capacity_frames != layout->capacity_frames ||
        header->sample_rate != layout->sample_rate ||
        header->channel_count != layout->channel_count ||
        header->bytes_per_sample != layout->bytes_per_sample ||
        header->slot_frames != layout->slot_frames ||
        header->slot_count != layout->slot_count ||
        header->slots_offset != layout->slots_offset ||
        header->data_offset != layout->data_offset) {
        set_error(error, DFAR_ERR_INVALID_LAYOUT, "ring layout changed after sealing");
        return 0;
    }
    if (header->security_flags != (DFAR_SECURITY_BROKER | DFAR_SECURITY_LAYOUT_SEALED)) {
        set_error(error, DFAR_ERR_INSECURE, "ring is not broker-sealed");
        return 0;
    }
    if (atomic_load_explicit(&header->layout_checksum, memory_order_acquire) !=
        dfar_layout_checksum(layout)) {
        set_error(error, DFAR_ERR_INVALID_LAYOUT, "ring layout checksum mismatch");
        return 0;
    }
    if (header->device_uid[sizeof(header->device_uid) - 1] != '\0' ||
        header->device_uid[0] == '\0') {
        set_error(error, DFAR_ERR_INVALID_LAYOUT, "ring device UID is invalid");
        return 0;
    }
    if (expected_uid != NULL && strcmp(header->device_uid, expected_uid) != 0) {
        set_error(error, DFAR_ERR_INVALID_LAYOUT, "ring device UID mismatch");
        return 0;
    }
    if (atomic_load_explicit(&header->publisher_state, memory_order_acquire) > 1 ||
        atomic_load_explicit(&header->reader_state, memory_order_acquire) > 1) {
        set_error(error, DFAR_ERR_INVALID_LAYOUT, "ring lifecycle state is invalid");
        return 0;
    }
    if (atomic_load_explicit(&header->writer_generation, memory_order_acquire) == 0) {
        set_error(error, DFAR_ERR_INVALID_LAYOUT, "ring writer generation is zero");
        return 0;
    }
    uint8_t nonce_or = 0;
    for (size_t index = 0; index < sizeof(header->nonce); ++index) {
        nonce_or |= header->nonce[index];
    }
    if (nonce_or == 0) {
        set_error(error, DFAR_ERR_INVALID_LAYOUT, "ring nonce is zero");
        return 0;
    }
    return 1;
}

static int layout_matches_header(const dfar_header *header, const dfar_reader *reader)
{
    return atomic_load_explicit(&header->layout_checksum, memory_order_acquire) ==
            reader->layout_checksum &&
        header->magic == DFAR_MAGIC &&
        header->version == reader->layout.version &&
        header->header_bytes == DFAR_HEADER_BYTES &&
        header->total_bytes == reader->layout.total_bytes &&
        header->capacity_frames == reader->capacity_frames &&
        header->sample_rate == reader->sample_rate &&
        header->channel_count == reader->channels &&
        header->slot_frames == reader->layout.slot_frames &&
        header->slot_count == reader->layout.slot_count &&
        header->slots_offset == reader->layout.slots_offset &&
        header->data_offset == reader->layout.data_offset;
}

static void zero_frames(float *destination, uint32_t frames, uint32_t channels)
{
    if (destination != NULL && frames > 0) {
        memset(destination, 0, (size_t) frames * channels * sizeof(float));
    }
}

const char *dfar_default_device_uid(void)
{
    return g_default_device_uid;
}

uint64_t dfar_now_ticks(void)
{
    return now_ticks();
}

uint64_t dfar_heartbeat_timeout_ticks(void)
{
    return timeout_ticks();
}

const char *dfar_error_message(const dfar_error *error)
{
    if (error == NULL || error->message[0] == '\0') {
        return "no detail";
    }
    return error->message;
}

dfar_status dfar_publisher_open(
    const dfar_publisher_options *options,
    dfar_publisher **out_publisher,
    dfar_error *out_error)
{
    if (out_publisher != NULL) {
        *out_publisher = NULL;
    }
    if (out_publisher == NULL || options == NULL) {
        set_error(out_error, DFAR_ERR_INVALID_ARGUMENT, "publisher options are missing");
        return DFAR_ERR_INVALID_ARGUMENT;
    }
    const char *uid = options->device_uid != NULL
        ? options->device_uid
        : g_default_device_uid;
    uint32_t rate = options->sample_rate != 0 ? options->sample_rate : DFAR_SAMPLE_RATE;
    uint32_t channels = options->channel_count != 0 ? options->channel_count : 1;
    uint32_t capacity = options->capacity_frames != 0
        ? options->capacity_frames
        : DFAR_DEFAULT_CAPACITY_FRAMES;

    if (uid[0] == '\0' || strlen(uid) >= 64) {
        set_error(out_error, DFAR_ERR_INVALID_ARGUMENT, "invalid device UID");
        return DFAR_ERR_INVALID_ARGUMENT;
    }
    dfar_layout layout;
    if (!dfar_layout_compute(channels, capacity, rate, &layout)) {
        set_error(out_error, DFAR_ERR_INVALID_ARGUMENT,
            "invalid ring configuration (48 kHz, 1-2 channels, bounded capacity)");
        return DFAR_ERR_INVALID_ARGUMENT;
    }

    dfab_publisher_grant grant;
    dfab_lease *lease = NULL;
    char broker_error[DFAB_MAX_ERROR_BYTES] = {0};
    int broker_status = dfab_publisher_acquire(channels, capacity, rate, uid,
        &grant, &lease, broker_error, sizeof(broker_error));
    if (broker_status != DFAB_OK) {
        dfar_status mapped = DFAR_ERR_BROKER;
        if (broker_status == DFAB_ERR_BUSY) {
            mapped = DFAR_ERR_ALREADY_OPEN;
        } else if (broker_status == DFAB_ERR_DENIED ||
            broker_status == DFAB_ERR_SECURITY) {
            mapped = DFAR_ERR_SECURITY;
        } else if (broker_status == DFAB_ERR_INVALID) {
            mapped = DFAR_ERR_INVALID_ARGUMENT;
        }
        set_error(out_error, mapped,
            "secure audio broker rejected publisher: %s", broker_error);
        return mapped;
    }

    void *mapping = NULL;
    dfar_status status = map_ring_fd(grant.fd, &grant.layout, &mapping, out_error);
    if (status != DFAR_OK) {
        close(grant.fd);
        dfab_lease_release(lease);
        return status;
    }

    dfar_header *header = (dfar_header *) mapping;
    /* The broker creates a fresh unnamed object. A non-zero magic here means
       the fd was not the object this lease was created for. */
    if (header->magic != 0) {
        set_error(out_error, DFAR_ERR_INSECURE, "broker fd is not a fresh ring");
        munmap(mapping, (size_t) grant.layout.total_bytes);
        close(grant.fd);
        dfab_lease_release(lease);
        return DFAR_ERR_INSECURE;
    }

    struct stat information;
    if (fstat(grant.fd, &information) != 0) {
        set_error(out_error, DFAR_ERR_SYSTEM, "cannot inspect broker fd (%s)", strerror(errno));
        munmap(mapping, (size_t) grant.layout.total_bytes);
        close(grant.fd);
        dfab_lease_release(lease);
        return DFAR_ERR_SYSTEM;
    }

    memset(header, 0, DFAR_HEADER_BYTES);
    memset(header->device_uid, 0, sizeof(header->device_uid));
    snprintf(header->device_uid, sizeof(header->device_uid), "%s", uid);
    header->magic = DFAR_MAGIC;
    header->version = layout.version;
    header->header_bytes = DFAR_HEADER_BYTES;
    header->total_bytes = layout.total_bytes;
    header->capacity_frames = layout.capacity_frames;
    header->sample_rate = layout.sample_rate;
    header->channel_count = layout.channel_count;
    header->bytes_per_sample = layout.bytes_per_sample;
    header->flags = DFAR_FLAG_WRITER_OPEN |
        (layout.channel_count == 2 ? DFAR_FLAG_STEREO : 0);
    fill_nonce(header->nonce, sizeof(header->nonce));
    header->audio_session_id = options->audio_session_id;
    header->main_session_id = options->main_session_id;
    header->main_generation = options->main_generation;
    header->publisher_pid = (uint64_t) getpid();
    header->created_ticks = now_ticks();
    header->writer_generation = 1;
    header->slot_frames = layout.slot_frames;
    header->slot_count = layout.slot_count;
    header->slots_offset = layout.slots_offset;
    header->data_offset = layout.data_offset;
    header->owner_uid = (uint32_t) information.st_uid;
    header->owner_gid = (uint32_t) information.st_gid;
    header->security_flags = DFAR_SECURITY_BROKER | DFAR_SECURITY_LAYOUT_SEALED;
    header->broker_generation = grant.broker_generation;
    header->lease_token = grant.lease_token;
    atomic_store_explicit(&header->layout_checksum,
        dfar_layout_checksum(&layout), memory_order_release);
    const uint64_t epoch = make_epoch(now_ticks());
    atomic_store_explicit(&header->writer_epoch, epoch, memory_order_release);
    atomic_store_explicit(&header->heartbeat_ticks, now_ticks(), memory_order_release);
    atomic_store_explicit(&header->write_frame_index, 0, memory_order_relaxed);
    atomic_store_explicit(&header->read_frame_index, 0, memory_order_relaxed);
    atomic_store_explicit(&header->overrun_frames, 0, memory_order_relaxed);
    atomic_store_explicit(&header->underrun_frames, 0, memory_order_relaxed);
    atomic_store_explicit(&header->dropped_frames, 0, memory_order_relaxed);
    atomic_store_explicit(&header->discarded_frames, 0, memory_order_relaxed);
    atomic_store_explicit(&header->overrun_events, 0, memory_order_relaxed);
    atomic_store_explicit(&header->reader_state, DFAR_READER_NONE, memory_order_relaxed);
    atomic_store_explicit(&header->reader_epoch, 0, memory_order_relaxed);
    /* The broker creates a fresh zeroed object, but make the empty slot queue
       deterministic even if a platform reuses backing pages. */
    memset((uint8_t *) mapping + DFAR_HEADER_BYTES, 0,
        (size_t) layout.total_bytes - DFAR_HEADER_BYTES);
    atomic_store_explicit(&header->publisher_state,
        DFAR_PUBLISHER_OPEN, memory_order_release);

    char ready_error[DFAB_MAX_ERROR_BYTES] = {0};
    if (dfab_publisher_ready(lease, grant.lease_token, &grant.layout,
            ready_error, sizeof(ready_error)) != DFAB_OK) {
        atomic_store_explicit(&header->publisher_state,
            DFAR_PUBLISHER_CLOSED, memory_order_release);
        atomic_store_explicit(&header->writer_epoch, 0, memory_order_release);
        munmap(mapping, (size_t) layout.total_bytes);
        close(grant.fd);
        dfab_lease_release(lease);
        set_error(out_error, DFAR_ERR_SECURITY,
            "secure audio broker did not seal publisher: %s", ready_error);
        return DFAR_ERR_SECURITY;
    }

    dfar_publisher *publisher = (dfar_publisher *) calloc(1, sizeof(dfar_publisher));
    if (publisher == NULL) {
        atomic_store_explicit(&header->publisher_state,
            DFAR_PUBLISHER_CLOSED, memory_order_release);
        atomic_store_explicit(&header->writer_epoch, 0, memory_order_release);
        munmap(mapping, (size_t) layout.total_bytes);
        close(grant.fd);
        dfab_lease_release(lease);
        set_error(out_error, DFAR_ERR_SYSTEM, "out of memory");
        return DFAR_ERR_SYSTEM;
    }
    publisher->fd = grant.fd;
    publisher->mapping_size = (size_t) layout.total_bytes;
    publisher->header = header;
    publisher->slots = (dfar_slot *) ((uint8_t *) mapping + layout.slots_offset);
    publisher->data = (float *) ((uint8_t *) mapping + layout.data_offset);
    publisher->layout = layout;
    publisher->channels = layout.channel_count;
    publisher->write_slot = 0;
    publisher->frames_written = 0;
    publisher->epoch = epoch;
    publisher->lease = lease;
    publisher->lease_token = grant.lease_token;
    publisher->broker_generation = grant.broker_generation;
    snprintf(publisher->ring_name, sizeof(publisher->ring_name), "%s", grant.ring_name);
    *out_publisher = publisher;
    return DFAR_OK;
}

static int publisher_is_current(const dfar_publisher *publisher)
{
    if (publisher == NULL || publisher->header == NULL ||
        !dfab_lease_is_valid(publisher->lease)) {
        return 0;
    }
    return atomic_load_explicit(&publisher->header->publisher_state,
               memory_order_acquire) == DFAR_PUBLISHER_OPEN &&
        atomic_load_explicit(&publisher->header->writer_epoch,
            memory_order_acquire) == publisher->epoch;
}

dfar_status dfar_publisher_write(
    dfar_publisher *publisher,
    const float *interleaved,
    uint32_t frames,
    dfar_write_result *out_result)
{
    if (out_result != NULL) {
        memset(out_result, 0, sizeof(*out_result));
    }
    if (publisher == NULL || (interleaved == NULL && frames > 0)) {
        return DFAR_ERR_INVALID_ARGUMENT;
    }
    if (!publisher_is_current(publisher)) {
        return DFAR_ERR_CLOSED;
    }
    if (frames == 0) {
        return DFAR_OK;
    }
    dfar_header *header = publisher->header;
    const uint32_t channels = publisher->channels;
    const uint32_t slot_frames = publisher->layout.slot_frames;
    const uint32_t slot_count = publisher->layout.slot_count;
    const uint64_t needed = ((uint64_t) frames + slot_frames - 1u) / slot_frames;

    uint64_t read_slot = atomic_load_explicit(&header->read_frame_index,
        memory_order_acquire) / slot_frames;
    if (read_slot > publisher->write_slot) {
        read_slot = publisher->write_slot;
    }
    uint64_t used = publisher->write_slot - read_slot;
    if (used > slot_count) {
        used = slot_count;
    }
    uint64_t free_slots = slot_count - used;

    /* A packet is an indivisible unit. If it cannot fit, drop all of it rather
       than overwriting a slot the reader may still own. */
    if (needed > free_slots) {
        atomic_fetch_add_explicit(&header->dropped_frames, frames, memory_order_relaxed);
        atomic_fetch_add_explicit(&header->overrun_frames, frames, memory_order_relaxed);
        atomic_fetch_add_explicit(&header->overrun_events, 1, memory_order_relaxed);
        if (out_result != NULL) {
            out_result->frames_written = 0;
            out_result->frames_dropped = frames;
            out_result->writer_generation = header->writer_generation;
        }
        return DFAR_OK;
    }

    uint64_t source_frame = 0;
    uint64_t slot_index = publisher->write_slot;
    for (uint64_t index = 0; index < needed; ++index) {
        uint64_t ring_index = slot_index % slot_count;
        uint32_t copy_frames = (uint32_t) (frames - source_frame);
        if (copy_frames > slot_frames) {
            copy_frames = slot_frames;
        }
        float *destination = publisher->data +
            ring_index * slot_frames * channels;
        if (copy_frames > 0) {
            memcpy(destination, interleaved + source_frame * channels,
                (size_t) copy_frames * channels * sizeof(float));
        }
        if (copy_frames < slot_frames) {
            memset(destination + (size_t) copy_frames * channels, 0,
                (size_t) (slot_frames - copy_frames) * channels * sizeof(float));
        }
        atomic_store_explicit(&publisher->slots[ring_index].sequence,
            slot_index + 1u, memory_order_release);
        source_frame += copy_frames;
        slot_index += 1;
    }

    publisher->write_slot = slot_index;
    publisher->frames_written += frames;
    atomic_store_explicit(&header->write_frame_index,
        slot_index * slot_frames, memory_order_release);
    atomic_store_explicit(&header->heartbeat_ticks, now_ticks(), memory_order_release);
    if (out_result != NULL) {
        out_result->frames_written = frames;
        out_result->frames_dropped = 0;
        out_result->writer_generation = header->writer_generation;
    }
    return DFAR_OK;
}

dfar_status dfar_publisher_write_silence(
    dfar_publisher *publisher,
    uint32_t frames,
    dfar_write_result *out_result)
{
    if (out_result != NULL) {
        memset(out_result, 0, sizeof(*out_result));
    }
    if (publisher == NULL) {
        return DFAR_ERR_INVALID_ARGUMENT;
    }
    float zeros[DFAR_SLOT_FRAMES * DFAR_MAX_CHANNELS] = {0};
    uint64_t total_written = 0;
    uint64_t total_dropped = 0;
    while (frames > 0) {
        uint32_t chunk = frames > DFAR_SLOT_FRAMES ? DFAR_SLOT_FRAMES : frames;
        dfar_write_result result;
        dfar_status status = dfar_publisher_write(publisher, zeros, chunk, &result);
        if (status != DFAR_OK) {
            return status;
        }
        total_written += result.frames_written;
        total_dropped += result.frames_dropped;
        frames -= chunk;
    }
    if (out_result != NULL) {
        out_result->frames_written = total_written;
        out_result->frames_dropped = total_dropped;
        out_result->writer_generation =
            atomic_load_explicit(&publisher->header->writer_generation,
                memory_order_relaxed);
    }
    return DFAR_OK;
}

dfar_status dfar_publisher_keepalive(dfar_publisher *publisher)
{
    if (!publisher_is_current(publisher)) {
        return DFAR_ERR_CLOSED;
    }
    atomic_store_explicit(&publisher->header->heartbeat_ticks, now_ticks(),
        memory_order_release);
    return DFAR_OK;
}

dfar_status dfar_publisher_statistics_get(
    const dfar_publisher *publisher,
    dfar_publisher_statistics *out_statistics)
{
    if (publisher == NULL || out_statistics == NULL) {
        return DFAR_ERR_INVALID_ARGUMENT;
    }
    const dfar_header *header = publisher->header;
    uint64_t now = now_ticks();
    uint64_t heartbeat = atomic_load_explicit(&header->reader_heartbeat_ticks,
        memory_order_acquire);
    uint64_t reader_epoch = atomic_load_explicit(&header->reader_epoch, memory_order_acquire);
    uint32_t reader_present = reader_epoch != 0 &&
        (now < heartbeat || now - heartbeat < timeout_ticks());
    memset(out_statistics, 0, sizeof(*out_statistics));
    out_statistics->frames_written = publisher->frames_written;
    out_statistics->frames_dropped =
        atomic_load_explicit(&header->dropped_frames, memory_order_relaxed);
    out_statistics->overrun_frames =
        atomic_load_explicit(&header->overrun_frames, memory_order_relaxed);
    out_statistics->overrun_events =
        atomic_load_explicit(&header->overrun_events, memory_order_relaxed);
    out_statistics->discarded_frames =
        atomic_load_explicit(&header->discarded_frames, memory_order_relaxed);
    out_statistics->capacity_frames = publisher->layout.capacity_frames;
    out_statistics->writer_generation =
        atomic_load_explicit(&header->writer_generation, memory_order_relaxed);
    out_statistics->broker_generation = publisher->broker_generation;
    out_statistics->channel_count = publisher->channels;
    out_statistics->sample_rate = publisher->layout.sample_rate;
    out_statistics->slot_frames = publisher->layout.slot_frames;
    out_statistics->slot_count = publisher->layout.slot_count;
    out_statistics->reader_present = reader_present;
    out_statistics->publisher_open = publisher_is_current(publisher) ? 1u : 0u;
    return DFAR_OK;
}

void dfar_publisher_close(dfar_publisher *publisher)
{
    if (publisher == NULL) {
        return;
    }
    if (publisher->header != NULL) {
        dfar_header *header = publisher->header;
        if (atomic_load_explicit(&header->writer_epoch, memory_order_acquire) ==
            publisher->epoch) {
            atomic_store_explicit(&header->publisher_state,
                DFAR_PUBLISHER_CLOSED, memory_order_release);
            atomic_store_explicit(&header->heartbeat_ticks, now_ticks(),
                memory_order_release);
            header->flags &= ~DFAR_FLAG_WRITER_OPEN;
            atomic_store_explicit(&header->writer_epoch, 0, memory_order_release);
        }
        munmap(header, publisher->mapping_size);
    }
    if (publisher->fd >= 0) {
        close(publisher->fd);
    }
    if (publisher->lease != NULL) {
        dfab_lease_release(publisher->lease);
    }
    free(publisher);
}

dfar_status dfar_reader_open(
    const dfar_reader_options *options,
    dfar_reader **out_reader,
    dfar_error *out_error)
{
    if (out_reader != NULL) {
        *out_reader = NULL;
    }
    if (out_reader == NULL || options == NULL) {
        set_error(out_error, DFAR_ERR_INVALID_ARGUMENT, "reader options are missing");
        return DFAR_ERR_INVALID_ARGUMENT;
    }

    dfab_reader_grant grant;
    char broker_error[DFAB_MAX_ERROR_BYTES] = {0};
    int broker_status = dfab_reader_acquire(&grant, broker_error, sizeof(broker_error));
    if (broker_status != DFAB_OK) {
        dfar_status mapped = DFAR_ERR_BROKER;
        if (broker_status == DFAB_ERR_NOT_OPEN) {
            mapped = DFAR_ERR_NOT_OPEN;
        } else if (broker_status == DFAB_ERR_DENIED ||
            broker_status == DFAB_ERR_SECURITY) {
            mapped = DFAR_ERR_SECURITY;
        } else if (broker_status == DFAB_ERR_INVALID) {
            mapped = DFAR_ERR_INVALID_ARGUMENT;
        } else if (broker_status == DFAB_ERR_BUSY) {
            mapped = DFAR_ERR_BUSY;
        }
        set_error(out_error, mapped,
            "secure audio broker rejected reader: %s", broker_error);
        return mapped;
    }

    void *mapping = NULL;
    dfar_status status = map_ring_fd(grant.fd, &grant.layout, &mapping, out_error);
    if (status != DFAR_OK) {
        close(grant.fd);
        return status;
    }
    dfar_header *header = (dfar_header *) mapping;
    if (!header_is_valid(header, &grant.layout, options->expected_device_uid, out_error)) {
        munmap(mapping, (size_t) grant.layout.total_bytes);
        close(grant.fd);
        return DFAR_ERR_INVALID_LAYOUT;
    }
    if (options->expected_main_session_id != 0 &&
        header->main_session_id != options->expected_main_session_id) {
        set_error(out_error, DFAR_ERR_STALE, "ring main session does not match");
        munmap(mapping, (size_t) grant.layout.total_bytes);
        close(grant.fd);
        return DFAR_ERR_STALE;
    }
    if (options->expected_main_generation != 0 &&
        header->main_generation != options->expected_main_generation) {
        set_error(out_error, DFAR_ERR_STALE, "ring main generation does not match");
        munmap(mapping, (size_t) grant.layout.total_bytes);
        close(grant.fd);
        return DFAR_ERR_STALE;
    }

    const uint64_t now = now_ticks();
    const uint64_t epoch = make_epoch(now);
    int claimed = 0;
    for (unsigned attempt = 0; attempt < 8; ++attempt) {
        uint64_t current = atomic_load_explicit(&header->reader_epoch, memory_order_acquire);
        if (current == 0) {
            if (atomic_compare_exchange_strong_explicit(&header->reader_epoch, &current, epoch,
                    memory_order_acq_rel, memory_order_acquire)) {
                claimed = 1;
                break;
            }
            continue;
        }
        // A missed heartbeat does not prove another reader has stopped
        // touching PCM. Only a dead process may lose ownership; a live but
        // suspended callback must never overlap a replacement reader.
        uint64_t owner = atomic_load_explicit(&header->reader_owner_pid, memory_order_acquire);
        if (owner > 0 && owner <= INT32_MAX && kill((pid_t) owner, 0) != 0 && errno == ESRCH) {
            if (atomic_compare_exchange_strong_explicit(&header->reader_epoch, &current, epoch,
                    memory_order_acq_rel, memory_order_acquire)) {
                claimed = 1;
                break;
            }
        } else { break; }
    }
    if (!claimed) {
        set_error(out_error, DFAR_ERR_BUSY, "another live reader owns the ring");
        munmap(mapping, (size_t) grant.layout.total_bytes);
        close(grant.fd);
        return DFAR_ERR_BUSY;
    }

    atomic_store_explicit(&header->reader_owner_pid, (uint64_t) getpid(), memory_order_release);
    dfar_reader *reader = (dfar_reader *) calloc(1, sizeof(dfar_reader));
    if (reader == NULL) {
        atomic_store_explicit(&header->reader_epoch, 0, memory_order_release);
        munmap(mapping, (size_t) grant.layout.total_bytes);
        close(grant.fd);
        set_error(out_error, DFAR_ERR_SYSTEM, "out of memory");
        return DFAR_ERR_SYSTEM;
    }
    reader->fd = grant.fd;
    reader->mapping_size = (size_t) grant.layout.total_bytes;
    reader->header = header;
    reader->slots = (const dfar_slot *) ((const uint8_t *) mapping +
        grant.layout.slots_offset);
    reader->data = (const float *) ((const uint8_t *) mapping + grant.layout.data_offset);
    reader->layout = grant.layout;
    reader->channels = grant.layout.channel_count;
    reader->sample_rate = grant.layout.sample_rate;
    reader->capacity_frames = grant.layout.capacity_frames;
    reader->timeout_ticks = timeout_ticks();
    reader->epoch = epoch;
    reader->last_generation = header->writer_generation;
    reader->layout_checksum = dfar_layout_checksum(&grant.layout);
    reader->broker_generation = grant.broker_generation;
    reader->owner_uid = header->owner_uid;
    uint64_t write_slot = atomic_load_explicit(&header->write_frame_index,
        memory_order_acquire) / grant.layout.slot_frames;
    uint64_t initial_backlog_slots = 4; /* 4 * 240 = 960 frames (20 ms) */
    reader->read_slot = write_slot > initial_backlog_slots
        ? write_slot - initial_backlog_slots
        : 0;
    reader->read_offset = 0;
    reader->read_frame = reader->read_slot * grant.layout.slot_frames;
    snprintf(reader->ring_name, sizeof(reader->ring_name), "%s", grant.ring_name);
    atomic_store_explicit(&header->reader_heartbeat_ticks, now, memory_order_release);
    atomic_store_explicit(&header->reader_state, DFAR_READER_ATTACHED, memory_order_release);
    *out_reader = reader;
    return DFAR_OK;
}

dfar_read_result dfar_reader_read_at(
    dfar_reader *reader,
    uint64_t start_frame_index,
    float *destination,
    uint32_t frames,
    uint64_t host_ticks)
{
    if (reader == NULL || destination == NULL || frames == 0 ||
        frames > DFAR_MAX_CAPACITY_FRAMES) {
        return DFAR_READ_STALE;
    }
    dfar_header *header = reader->header;
    const uint32_t channels = reader->channels;
    const uint32_t slot_frames = reader->layout.slot_frames;
    const uint32_t slot_count = reader->layout.slot_count;

    if (!layout_matches_header(header, reader)) {
        zero_frames(destination, frames, channels);
        return DFAR_READ_LAYOUT;
    }
    if (atomic_load_explicit(&header->reader_epoch, memory_order_acquire) != reader->epoch) {
        zero_frames(destination, frames, channels);
        return DFAR_READ_STALE;
    }

    const uint64_t now = host_ticks != 0 ? host_ticks : now_ticks();
    const uint64_t heartbeat = atomic_load_explicit(&header->heartbeat_ticks,
        memory_order_acquire);
    const uint32_t publisher_state = atomic_load_explicit(&header->publisher_state,
        memory_order_acquire);
    const uint64_t writer_epoch = atomic_load_explicit(&header->writer_epoch,
        memory_order_acquire);
    const uint64_t generation = atomic_load_explicit(&header->writer_generation,
        memory_order_acquire);
    uint64_t write_frame = atomic_load_explicit(&header->write_frame_index,
        memory_order_acquire);
    uint64_t write_slot = write_frame / slot_frames;

    if (generation != reader->last_generation) {
        reader->last_generation = generation;
        reader->read_slot = write_slot > 0 ? write_slot - 1 : 0;
        reader->read_offset = 0;
        reader->read_frame = reader->read_slot * slot_frames;
        zero_frames(destination, frames, channels);
        atomic_store_explicit(&header->reader_heartbeat_ticks, now, memory_order_release);
        return DFAR_READ_SILENT;
    }
    if (publisher_state != DFAR_PUBLISHER_OPEN || writer_epoch == 0 ||
        heartbeat == 0 ||
        (now > heartbeat && now - heartbeat > reader->timeout_ticks)) {
        reader->read_slot = write_slot;
        reader->read_offset = 0;
        reader->read_frame = reader->read_slot * slot_frames;
        zero_frames(destination, frames, channels);
        atomic_store_explicit(&header->reader_heartbeat_ticks, now, memory_order_release);
        atomic_store_explicit(&header->read_frame_index,
            reader->read_slot * slot_frames, memory_order_release);
        return DFAR_READ_SILENT;
    }

    if (reader->read_slot > write_slot) {
        reader->read_slot = write_slot;
        reader->read_offset = 0;
        reader->read_frame = reader->read_slot * slot_frames;
    }

    uint64_t requested_slot = start_frame_index / slot_frames;
    uint32_t requested_offset = (uint32_t) (start_frame_index % slot_frames);
    uint64_t cursor_frame = reader->read_slot * slot_frames + reader->read_offset;
    uint64_t target_slot = reader->read_slot;
    uint32_t target_offset = reader->read_offset;

    if (start_frame_index > cursor_frame) {
        if (requested_slot > write_slot) {
            zero_frames(destination, frames, channels);
            atomic_fetch_add_explicit(&header->underrun_frames, frames,
                memory_order_relaxed);
            atomic_store_explicit(&header->reader_heartbeat_ticks, now,
                memory_order_release);
            return DFAR_READ_UNDERRUN;
        }
        target_slot = requested_slot;
        target_offset = requested_offset;
    } else if (write_slot >= reader->read_slot + slot_count) {
        /* The writer is full and the reader is not keeping up. Discard whole
           slots until only the prefill remains, then read near-real-time. */
        uint64_t prefill_slots = (DFAR_RESYNC_PREFILL_FRAMES + slot_frames - 1u) /
            slot_frames;
        target_slot = write_slot > prefill_slots ? write_slot - prefill_slots : 0;
        target_offset = 0;
    }

    if (target_slot > reader->read_slot ||
        (target_slot == reader->read_slot && target_offset > reader->read_offset)) {
        uint64_t target_frame = target_slot * slot_frames + target_offset;
        if (target_frame > cursor_frame) {
            atomic_fetch_add_explicit(&header->discarded_frames,
                target_frame - cursor_frame, memory_order_relaxed);
        }
        reader->read_slot = target_slot;
        reader->read_offset = target_offset;
        reader->read_frame = target_frame;
        atomic_store_explicit(&header->read_frame_index,
            reader->read_slot * slot_frames, memory_order_release);
    }

    uint64_t copied = 0;
    dfar_read_result result = DFAR_READ_OK;
    while (copied < frames) {
        if (reader->read_slot >= write_slot) {
            result = DFAR_READ_UNDERRUN;
            break;
        }
        uint64_t ring_index = reader->read_slot % slot_count;
        uint64_t sequence = atomic_load_explicit(&reader->slots[ring_index].sequence,
            memory_order_acquire);
        if (sequence != reader->read_slot + 1u) {
            result = DFAR_READ_LAYOUT;
            break;
        }
        uint32_t available = slot_frames - reader->read_offset;
        uint64_t remaining = (uint64_t) frames - copied;
        uint32_t chunk = available;
        if ((uint64_t) chunk > remaining) {
            chunk = (uint32_t) remaining;
        }
        const float *source = reader->data +
            ring_index * (size_t) slot_frames * channels +
            (size_t) reader->read_offset * channels;
        memcpy(destination + copied * channels, source,
            (size_t) chunk * channels * sizeof(float));
        copied += chunk;
        reader->read_offset += chunk;
        if (reader->read_offset == slot_frames) {
            reader->read_slot += 1;
            reader->read_offset = 0;
            atomic_store_explicit(&header->read_frame_index,
                reader->read_slot * slot_frames, memory_order_release);
        }
    }

    reader->read_frame = reader->read_slot * slot_frames + reader->read_offset;
    if (result == DFAR_READ_LAYOUT || result == DFAR_READ_STALE) {
        zero_frames(destination, frames, channels);
    } else if (copied < frames) {
        zero_frames(destination + copied * channels, frames - (uint32_t) copied, channels);
        atomic_fetch_add_explicit(&header->underrun_frames,
            frames - (uint32_t) copied, memory_order_relaxed);
    }
    if (!layout_matches_header(header, reader)) {
        zero_frames(destination, frames, channels);
        atomic_store_explicit(&header->reader_heartbeat_ticks, now, memory_order_release);
        return DFAR_READ_LAYOUT;
    }
    atomic_store_explicit(&header->reader_heartbeat_ticks, now, memory_order_release);
    return result;
}

dfar_status dfar_reader_snapshot(
    const dfar_reader *reader,
    dfar_ring_snapshot *out_snapshot)
{
    if (reader == NULL || out_snapshot == NULL) {
        return DFAR_ERR_INVALID_ARGUMENT;
    }
    const dfar_header *header = reader->header;
    memset(out_snapshot, 0, sizeof(*out_snapshot));
    out_snapshot->write_frame_index =
        atomic_load_explicit(&header->write_frame_index, memory_order_acquire);
    out_snapshot->read_frame_index =
        atomic_load_explicit(&header->read_frame_index, memory_order_acquire);
    out_snapshot->writer_generation = header->writer_generation;
    out_snapshot->overrun_frames =
        atomic_load_explicit(&header->overrun_frames, memory_order_relaxed);
    out_snapshot->overrun_events =
        atomic_load_explicit(&header->overrun_events, memory_order_relaxed);
    out_snapshot->discarded_frames =
        atomic_load_explicit(&header->discarded_frames, memory_order_relaxed);
    out_snapshot->heartbeat_ticks =
        atomic_load_explicit(&header->heartbeat_ticks, memory_order_acquire);
    out_snapshot->layout_checksum = reader->layout_checksum;
    out_snapshot->broker_generation = reader->broker_generation;
    out_snapshot->channel_count = reader->channels;
    out_snapshot->sample_rate = reader->sample_rate;
    out_snapshot->slot_frames = reader->layout.slot_frames;
    out_snapshot->slot_count = reader->layout.slot_count;
    out_snapshot->publisher_state =
        atomic_load_explicit(&header->publisher_state, memory_order_acquire);
    out_snapshot->reader_attached =
        atomic_load_explicit(&header->reader_epoch, memory_order_acquire) != 0 ? 1u : 0u;
    out_snapshot->owner_uid = reader->owner_uid;
    out_snapshot->security_flags = header->security_flags;
    return DFAR_OK;
}

uint64_t dfar_reader_write_index(const dfar_reader *reader)
{
    if (reader == NULL) {
        return 0;
    }
    return atomic_load_explicit(&reader->header->write_frame_index,
        memory_order_acquire);
}

uint64_t dfar_reader_generation(const dfar_reader *reader)
{
    if (reader == NULL) {
        return 0;
    }
    return atomic_load_explicit(&reader->header->writer_generation,
        memory_order_acquire);
}

uint32_t dfar_reader_channel_count(const dfar_reader *reader)
{
    return reader != NULL ? reader->channels : 0;
}

uint32_t dfar_reader_sample_rate(const dfar_reader *reader)
{
    return reader != NULL ? reader->sample_rate : 0;
}

void dfar_reader_close(dfar_reader *reader)
{
    if (reader == NULL) {
        return;
    }
    if (reader->header != NULL &&
        atomic_load_explicit(&reader->header->reader_epoch, memory_order_acquire) ==
            reader->epoch) {
        atomic_store_explicit(&reader->header->reader_state, DFAR_READER_NONE,
            memory_order_release);
        atomic_store_explicit(&reader->header->reader_owner_pid, 0, memory_order_release);
        atomic_store_explicit(&reader->header->reader_epoch, 0, memory_order_release);
    }
    if (reader->header != NULL) {
        munmap(reader->header, reader->mapping_size);
    }
    if (reader->fd >= 0) {
        close(reader->fd);
    }
    free(reader);
}
