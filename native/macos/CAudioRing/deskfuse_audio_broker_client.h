#ifndef DESKFUSE_AUDIO_BROKER_CLIENT_H
#define DESKFUSE_AUDIO_BROKER_CLIENT_H

#include "deskfuse_audio_ring_layout.h"

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct dfab_lease dfab_lease;

typedef struct dfab_publisher_grant {
    int fd;
    dfar_layout layout;
    uint64_t lease_token;
    uint64_t broker_generation;
    char ring_name[96];
} dfab_publisher_grant;

typedef struct dfab_reader_grant {
    int fd;
    dfar_layout layout;
    uint64_t broker_generation;
    char ring_name[96];
} dfab_reader_grant;

int dfab_publisher_acquire(
    uint32_t channel_count,
    uint32_t capacity_frames,
    uint32_t sample_rate,
    const char *device_uid,
    dfab_publisher_grant *out_grant,
    dfab_lease **out_lease,
    char *error,
    size_t error_size);

int dfab_publisher_ready(
    dfab_lease *lease,
    uint64_t lease_token,
    const dfar_layout *layout,
    char *error,
    size_t error_size);

int dfab_reader_acquire(
    dfab_reader_grant *out_grant,
    char *error,
    size_t error_size);

void dfab_lease_release(dfab_lease *lease);
int dfab_lease_is_valid(const dfab_lease *lease);

const char *dfab_status_message(int status);

#ifdef __cplusplus
}
#endif

#endif
