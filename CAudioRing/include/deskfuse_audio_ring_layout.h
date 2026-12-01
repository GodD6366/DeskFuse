#ifndef DESKFUSE_AUDIO_RING_LAYOUT_H
#define DESKFUSE_AUDIO_RING_LAYOUT_H

#include <stdint.h>
#include <stddef.h>

#define DFAR_VERSION 3u
#define DFAR_HEADER_BYTES 384u
#define DFAR_SLOT_FRAMES 240u
#define DFAR_SLOT_DESCRIPTOR_BYTES 32u
#define DFAR_MAX_RING_BYTES (64u * 1024u * 1024u)

#define DFAR_SECURITY_BROKER 1u
#define DFAR_SECURITY_LAYOUT_SEALED 2u

typedef struct dfar_layout {
    uint32_t version;
    uint32_t header_bytes;
    uint64_t total_bytes;
    uint64_t capacity_frames;
    uint32_t sample_rate;
    uint32_t channel_count;
    uint32_t bytes_per_sample;
    uint32_t slot_frames;
    uint32_t slot_count;
    uint64_t slots_offset;
    uint64_t data_offset;
} dfar_layout;

static inline uint64_t dfar_align64(uint64_t value)
{
    return (value + 63u) & ~UINT64_C(63);
}

/*
 * The broker is the only creator of a ring. It computes the layout before
 * creating the unlinked POSIX shared-memory object. Both the publisher and the
 * reader adopt that exact layout and never derive bounds from mutable header
 * fields after the object is sealed.
 */
static inline int dfar_layout_compute(
    uint32_t channel_count,
    uint32_t requested_capacity_frames,
    uint32_t sample_rate,
    dfar_layout *out_layout)
{
    if (out_layout == NULL || channel_count < 1 || channel_count > 2 ||
        sample_rate != 48000u || requested_capacity_frames < 480u ||
        requested_capacity_frames > 480000u) {
        return 0;
    }
    uint64_t slot_count = ((uint64_t) requested_capacity_frames +
        DFAR_SLOT_FRAMES - 1u) / DFAR_SLOT_FRAMES;
    if (slot_count < 2u) {
        slot_count = 2u;
    }
    if (slot_count > 480000u / DFAR_SLOT_FRAMES) {
        return 0;
    }
    uint64_t capacity_frames = slot_count * DFAR_SLOT_FRAMES;
    uint64_t slots_offset = DFAR_HEADER_BYTES;
    uint64_t descriptors_bytes = slot_count * DFAR_SLOT_DESCRIPTOR_BYTES;
    if (slots_offset + descriptors_bytes > DFAR_MAX_RING_BYTES) {
        return 0;
    }
    uint64_t data_offset = dfar_align64(slots_offset + descriptors_bytes);
    uint64_t sample_bytes = capacity_frames * channel_count * sizeof(float);
    if (data_offset > DFAR_MAX_RING_BYTES ||
        sample_bytes > DFAR_MAX_RING_BYTES - data_offset) {
        return 0;
    }
    uint64_t total_bytes = data_offset + sample_bytes;
    if (total_bytes > DFAR_MAX_RING_BYTES) {
        return 0;
    }
    out_layout->version = DFAR_VERSION;
    out_layout->header_bytes = DFAR_HEADER_BYTES;
    out_layout->total_bytes = total_bytes;
    out_layout->capacity_frames = capacity_frames;
    out_layout->sample_rate = sample_rate;
    out_layout->channel_count = channel_count;
    out_layout->bytes_per_sample = (uint32_t) sizeof(float);
    out_layout->slot_frames = DFAR_SLOT_FRAMES;
    out_layout->slot_count = (uint32_t) slot_count;
    out_layout->slots_offset = slots_offset;
    out_layout->data_offset = data_offset;
    return 1;
}

static inline uint64_t dfar_layout_checksum(const dfar_layout *layout)
{
    if (layout == NULL) {
        return 0;
    }
    uint64_t hash = UINT64_C(1469598103934665603);
    const uint64_t values[] = {
        layout->version,
        layout->header_bytes,
        layout->total_bytes,
        layout->capacity_frames,
        layout->sample_rate,
        layout->channel_count,
        layout->bytes_per_sample,
        layout->slot_frames,
        layout->slot_count,
        layout->slots_offset,
        layout->data_offset,
    };
    for (size_t index = 0; index < sizeof(values) / sizeof(values[0]); ++index) {
        uint64_t value = values[index];
        for (unsigned byte = 0; byte < 8; ++byte) {
            hash ^= (value >> (byte * 8u)) & 0xffu;
            hash *= UINT64_C(1099511628211);
        }
    }
    return hash;
}

#endif
