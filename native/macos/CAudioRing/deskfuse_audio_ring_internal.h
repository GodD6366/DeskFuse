#ifndef DESKFUSE_AUDIO_RING_INTERNAL_H
#define DESKFUSE_AUDIO_RING_INTERNAL_H

#include "include/deskfuse_audio_ring_layout.h"

#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>

#define DFAR_MAGIC UINT64_C(0x444641523250434D)
#define DFAR_FLAG_WRITER_OPEN 1u
#define DFAR_FLAG_STEREO 2u

typedef enum dfar_publisher_state {
    DFAR_PUBLISHER_CLOSED = 0,
    DFAR_PUBLISHER_OPEN = 1
} dfar_publisher_state;

typedef enum dfar_reader_state {
    DFAR_READER_NONE = 0,
    DFAR_READER_ATTACHED = 1
} dfar_reader_state;

/*
 * A slot is the only unit the writer reuses. The writer writes a slot only
 * after the reader has released it, so the two sides never touch the same
 * sample bytes concurrently.
 */
typedef struct dfar_slot {
    _Atomic uint64_t sequence;
    uint64_t reserved[3];
} __attribute__((aligned(32))) dfar_slot;

typedef struct dfar_header {
    uint64_t magic;
    uint32_t version;
    uint32_t header_bytes;
    uint64_t total_bytes;
    uint64_t capacity_frames;
    uint32_t sample_rate;
    uint32_t channel_count;
    uint32_t bytes_per_sample;
    uint32_t flags;
    char device_uid[64];
    uint8_t nonce[32];
    uint64_t audio_session_id;
    uint64_t main_session_id;
    uint64_t main_generation;
    uint64_t publisher_pid;
    _Atomic uint64_t writer_epoch;
    _Atomic uint64_t reader_epoch;
    uint64_t created_ticks;
    _Atomic uint64_t writer_generation;
    _Atomic uint64_t heartbeat_ticks;
    _Atomic uint64_t reader_heartbeat_ticks;
    _Atomic uint64_t write_frame_index;
    _Atomic uint64_t read_frame_index;
    _Atomic uint64_t overrun_frames;
    _Atomic uint64_t underrun_frames;
    _Atomic uint32_t publisher_state;
    _Atomic uint32_t reader_state;
    _Atomic uint64_t dropped_frames;
    _Atomic uint64_t layout_checksum;
    uint32_t slot_frames;
    uint32_t slot_count;
    uint64_t slots_offset;
    uint64_t data_offset;
    uint32_t owner_uid;
    uint32_t owner_gid;
    uint32_t security_flags;
    uint32_t reserved_flags;
    _Atomic uint64_t discarded_frames;
    _Atomic uint64_t overrun_events;
    uint64_t broker_generation;
    uint64_t lease_token;
    _Atomic uint64_t reader_owner_pid;
    uint8_t reserved[24];
} __attribute__((aligned(64))) dfar_header;

_Static_assert(sizeof(dfar_header) == DFAR_HEADER_BYTES, "ring header size is frozen");
_Static_assert(sizeof(dfar_slot) == DFAR_SLOT_DESCRIPTOR_BYTES,
    "slot descriptor size is frozen");
_Static_assert(sizeof(_Atomic uint64_t) == 8, "64-bit atomics must be 8 bytes");
_Static_assert(sizeof(_Atomic uint32_t) == 4, "32-bit atomics must be 4 bytes");
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "ring requires lock-free 64-bit atomics");
_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "ring requires lock-free 32-bit atomics");
_Static_assert(offsetof(dfar_header, write_frame_index) == 224,
    "ring header offset drift");
_Static_assert(offsetof(dfar_header, read_frame_index) == 232,
    "ring header offset drift");
_Static_assert(offsetof(dfar_header, publisher_state) == 256,
    "ring header offset drift");
_Static_assert(offsetof(dfar_header, layout_checksum) == 272,
    "ring header offset drift");
_Static_assert(offsetof(dfar_header, slot_frames) == 280,
    "ring header offset drift");
_Static_assert(offsetof(dfar_header, data_offset) == 296,
    "ring header offset drift");
_Static_assert(offsetof(dfar_header, security_flags) == 312,
    "ring header offset drift");
_Static_assert(offsetof(dfar_header, lease_token) == 344,
    "ring header offset drift");

static inline dfar_slot *dfar_slots(dfar_header *header)
{
    return (dfar_slot *) ((uint8_t *) header + header->slots_offset);
}

static inline const dfar_slot *dfar_const_slots(const dfar_header *header)
{
    return (const dfar_slot *) ((const uint8_t *) header + header->slots_offset);
}

static inline float *dfar_data(dfar_header *header)
{
    return (float *) ((uint8_t *) header + header->data_offset);
}

static inline const float *dfar_const_data(const dfar_header *header)
{
    return (const float *) ((const uint8_t *) header + header->data_offset);
}

#endif
