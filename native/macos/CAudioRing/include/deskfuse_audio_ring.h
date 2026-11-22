/*
 * DeskFuse v2 virtual microphone shared-memory ring.
 *
 * This is a single-writer / single-reader bounded PCM ring shared between the
 * DeskFuse app (publisher) and the AudioServerPlugIn HAL driver (reader).
 *
 * The public header deliberately keeps the shared layout opaque. Both sides
 * link the same implementation, so offsets and atomics cannot drift between
 * the Swift publisher and the C driver.
 *
 * Production access is broker-mediated: a root XPC broker creates an unnamed
 * POSIX shared-memory object with mode 0600, unlinks the name immediately, and
 * passes the file descriptor only to a code-signing-verified app peer and to
 * coreaudiod. There is no direct 0666 name-based path.
 */

#ifndef DESKFUSE_AUDIO_RING_H
#define DESKFUSE_AUDIO_RING_H

#include "deskfuse_audio_ring_layout.h"

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define DFAR_SAMPLE_RATE 48000u
#define DFAR_MAX_CHANNELS 2u
#define DFAR_MIN_CAPACITY_FRAMES 480u
#define DFAR_MAX_CAPACITY_FRAMES 480000u
#define DFAR_DEFAULT_CAPACITY_FRAMES 24000u
#define DFAR_RESYNC_PREFILL_FRAMES DFAR_SLOT_FRAMES
#define DFAR_TAKEOVER_MULTIPLIER 4u
#define DFAR_PUBLISHER_STATE_OPEN 1u

typedef struct dfar_publisher dfar_publisher;
typedef struct dfar_reader dfar_reader;

typedef enum dfar_status {
    DFAR_OK = 0,
    DFAR_ERR_INVALID_ARGUMENT = 1,
    DFAR_ERR_INVALID_LAYOUT = 2,
    DFAR_ERR_NOT_OPEN = 3,
    DFAR_ERR_ALREADY_OPEN = 4,
    DFAR_ERR_BUSY = 5,
    DFAR_ERR_STALE = 6,
    DFAR_ERR_SYSTEM = 7,
    DFAR_ERR_CLOSED = 8,
    DFAR_ERR_INSECURE = 9,
    DFAR_ERR_BROKER = 10,
    DFAR_ERR_SECURITY = 11
} dfar_status;

typedef enum dfar_read_result {
    DFAR_READ_OK = 0,
    DFAR_READ_SILENT = 1,
    DFAR_READ_UNDERRUN = 2,
    DFAR_READ_OVERRUN = 3,
    DFAR_READ_NOT_OPEN = 4,
    DFAR_READ_STALE = 5,
    DFAR_READ_LAYOUT = 6
} dfar_read_result;

typedef struct dfar_error {
    int32_t code;
    char message[192];
} dfar_error;

typedef struct dfar_publisher_options {
    const char *device_uid;
    uint32_t sample_rate;
    uint32_t channel_count;
    uint32_t capacity_frames;
    uint64_t audio_session_id;
    uint64_t main_session_id;
    uint64_t main_generation;
} dfar_publisher_options;

typedef struct dfar_reader_options {
    const char *expected_device_uid;
    /* 0 disables the corresponding main-session check. */
    uint64_t expected_main_session_id;
    uint64_t expected_main_generation;
} dfar_reader_options;

typedef struct dfar_write_result {
    uint64_t frames_written;
    uint64_t frames_dropped;
    uint64_t writer_generation;
} dfar_write_result;

typedef struct dfar_publisher_statistics {
    uint64_t frames_written;
    uint64_t frames_dropped;
    uint64_t overrun_frames;
    uint64_t overrun_events;
    uint64_t discarded_frames;
    uint64_t capacity_frames;
    uint64_t writer_generation;
    uint64_t broker_generation;
    uint32_t channel_count;
    uint32_t sample_rate;
    uint32_t slot_frames;
    uint32_t slot_count;
    uint32_t reader_present;
    uint32_t publisher_open;
} dfar_publisher_statistics;

typedef struct dfar_ring_snapshot {
    uint64_t write_frame_index;
    uint64_t read_frame_index;
    uint64_t writer_generation;
    uint64_t overrun_frames;
    uint64_t overrun_events;
    uint64_t discarded_frames;
    uint64_t heartbeat_ticks;
    uint64_t layout_checksum;
    uint64_t broker_generation;
    uint32_t channel_count;
    uint32_t sample_rate;
    uint32_t slot_frames;
    uint32_t slot_count;
    uint32_t publisher_state;
    uint32_t reader_attached;
    uint32_t owner_uid;
    uint32_t security_flags;
} dfar_ring_snapshot;

const char *dfar_default_device_uid(void);
uint64_t dfar_now_ticks(void);
uint64_t dfar_heartbeat_timeout_ticks(void);
const char *dfar_error_message(const dfar_error *error);

/*
 * Acquires a broker lease, creates/initializes the ring through the broker-
 * supplied file descriptor, and publishes the sealed layout. A live writer is
 * never preempted: the broker serializes leases and holds a cross-process
 * exclusive lock for the publisher's lifetime. If the broker is not installed
 * or rejects the peer, this returns DFAR_ERR_BROKER/DFAR_ERR_SECURITY and no
 * ring is created. Never call from a real-time HAL callback.
 */
dfar_status dfar_publisher_open(
    const dfar_publisher_options *options,
    dfar_publisher **out_publisher,
    dfar_error *out_error);

/*
 * Bounded single-writer append. Never blocks on the reader. A packet is
 * dropped as a whole when the slot queue cannot hold it; the writer never
 * overwrites a slot the reader has not released. Not real-time safe in the
 * HAL sense: the caller must not use it from DoIOOperation.
 */
dfar_status dfar_publisher_write(
    dfar_publisher *publisher,
    const float *interleaved,
    uint32_t frames,
    dfar_write_result *out_result);

dfar_status dfar_publisher_write_silence(
    dfar_publisher *publisher,
    uint32_t frames,
    dfar_write_result *out_result);

/*
 * Refreshes the liveness heartbeat. This only mutes a reader after an abort;
 * it is not ownership or authentication.
 */
dfar_status dfar_publisher_keepalive(dfar_publisher *publisher);

dfar_status dfar_publisher_statistics_get(
    const dfar_publisher *publisher,
    dfar_publisher_statistics *out_statistics);

void dfar_publisher_close(dfar_publisher *publisher);

/*
 * Asks the broker for the active console user's ring descriptor and claims the
 * single reader epoch. Do this from StartIO or a non-real-time maintenance
 * thread, never from DoIOOperation.
 */
dfar_status dfar_reader_open(
    const dfar_reader_options *options,
    dfar_reader **out_reader,
    dfar_error *out_error);

/*
 * Real-time-safe: atomics, bounds checks, and memcpy only. Always fills exactly
 * `frames * channel_count` samples. Stale heartbeat, a closed writer, layout
 * mutation, underrun, and a reader that fell too far behind all produce silence
 * or a bounded resync rather than stale or torn PCM.
 */
dfar_read_result dfar_reader_read_at(
    dfar_reader *reader,
    uint64_t start_frame_index,
    float *destination,
    uint32_t frames,
    uint64_t host_ticks);

dfar_status dfar_reader_snapshot(
    const dfar_reader *reader,
    dfar_ring_snapshot *out_snapshot);

uint64_t dfar_reader_write_index(const dfar_reader *reader);
uint64_t dfar_reader_generation(const dfar_reader *reader);
uint32_t dfar_reader_channel_count(const dfar_reader *reader);
uint32_t dfar_reader_sample_rate(const dfar_reader *reader);
void dfar_reader_close(dfar_reader *reader);

#ifdef __cplusplus
}
#endif

#endif
