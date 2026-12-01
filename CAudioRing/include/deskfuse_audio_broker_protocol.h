#ifndef DESKFUSE_AUDIO_BROKER_PROTOCOL_H
#define DESKFUSE_AUDIO_BROKER_PROTOCOL_H

#include <stdint.h>

#define DFAB_SERVICE_APP "com.deskfuse.v2.audio.broker.app"
#define DFAB_SERVICE_CORE "com.deskfuse.v2.audio.broker.coreaudio"

#define DFAB_OP_ACQUIRE "acquire"
#define DFAB_OP_READY "ready"
#define DFAB_OP_RELEASE "release"
#define DFAB_OP_READER "reader"

#define DFAB_KEY_OP "op"
#define DFAB_KEY_STATUS "status"
#define DFAB_KEY_ERROR "error"
#define DFAB_KEY_FD "fd"
#define DFAB_KEY_TOKEN "lease_token"
#define DFAB_KEY_BROKER_GENERATION "broker_generation"
#define DFAB_KEY_RING_NAME "ring_name"
#define DFAB_KEY_CHANNELS "channels"
#define DFAB_KEY_CAPACITY "capacity_frames"
#define DFAB_KEY_SAMPLE_RATE "sample_rate"
#define DFAB_KEY_SLOT_FRAMES "slot_frames"
#define DFAB_KEY_SLOT_COUNT "slot_count"
#define DFAB_KEY_TOTAL_BYTES "total_bytes"
#define DFAB_KEY_SLOTS_OFFSET "slots_offset"
#define DFAB_KEY_DATA_OFFSET "data_offset"
#define DFAB_KEY_LAYOUT_CHECKSUM "layout_checksum"
#define DFAB_KEY_DEVICE_UID "device_uid"

#define DFAB_MAX_NAME_BYTES 96u
#define DFAB_MAX_ERROR_BYTES 192u
#define DFAB_MAX_UIDS 8u
#define DFAB_REPLY_TIMEOUT_MS 2000u

typedef enum dfab_status {
    DFAB_OK = 0,
    DFAB_ERR_UNAVAILABLE = 1,
    DFAB_ERR_DENIED = 2,
    DFAB_ERR_BUSY = 3,
    DFAB_ERR_INVALID = 4,
    DFAB_ERR_NOT_OPEN = 5,
    DFAB_ERR_INTERNAL = 6,
    DFAB_ERR_UNSUPPORTED = 7,
    DFAB_ERR_SECURITY = 8
} dfab_status;

#endif
