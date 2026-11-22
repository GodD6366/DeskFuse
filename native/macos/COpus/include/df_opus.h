#ifndef DESKFUSE_DF_OPUS_H
#define DESKFUSE_DF_OPUS_H

/*
 * Narrow C boundary over the vendored libopus 1.5.2 build.
 *
 * The Swift audio core owns session lifetime and synchronization. These
 * functions do not lock: an encoder or decoder must only be used by one caller
 * at a time. PCM is interleaved Float32 at the rate passed to create.
 */

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct DFOpusEncoder DFOpusEncoder;
typedef struct DFOpusDecoder DFOpusDecoder;

enum {
    DF_OPUS_APPLICATION_VOIP = 2048,
    DF_OPUS_APPLICATION_AUDIO = 2049,
    DF_OPUS_APPLICATION_RESTRICTED_LOWDELAY = 2051,
    DF_OPUS_SIGNAL_VOICE = 3001,
    DF_OPUS_SIGNAL_MUSIC = 3002,
    /* Largest libopus packet: one 1275-byte frame plus the TOC byte. */
    DF_OPUS_MAX_PACKET_BYTES = 1276,
};

/* Returns the libopus version compiled into this binary, for diagnostics. */
const char *df_opus_version_string(void);

/* Returns a stable description for a libopus error code. */
const char *df_opus_strerror(int32_t error);

DFOpusEncoder *df_opus_encoder_create(int32_t sample_rate,
                                      int32_t channels,
                                      int32_t application,
                                      int32_t *error);
void df_opus_encoder_destroy(DFOpusEncoder *encoder);

int32_t df_opus_encoder_set_bitrate(DFOpusEncoder *encoder, int32_t bitrate);
int32_t df_opus_encoder_set_complexity(DFOpusEncoder *encoder, int32_t complexity);
int32_t df_opus_encoder_set_vbr(DFOpusEncoder *encoder, int32_t enabled);
int32_t df_opus_encoder_set_dtx(DFOpusEncoder *encoder, int32_t enabled);
int32_t df_opus_encoder_set_inband_fec(DFOpusEncoder *encoder, int32_t enabled);
int32_t df_opus_encoder_set_packet_loss_percent(DFOpusEncoder *encoder, int32_t percent);
int32_t df_opus_encoder_set_signal(DFOpusEncoder *encoder, int32_t signal);
int32_t df_opus_encoder_set_expert_frame_duration(DFOpusEncoder *encoder, int32_t milliseconds);
int32_t df_opus_encoder_final_range(DFOpusEncoder *encoder, uint32_t *range);

/*
 * Encodes exactly frame_size interleaved samples per channel.
 * Returns the packet length in bytes, or a negative libopus error.
 */
int32_t df_opus_encode_float(DFOpusEncoder *encoder,
                             const float *pcm,
                             int32_t frame_size,
                             uint8_t *packet,
                             int32_t maximum_bytes);

DFOpusDecoder *df_opus_decoder_create(int32_t sample_rate,
                                      int32_t channels,
                                      int32_t *error);
void df_opus_decoder_destroy(DFOpusDecoder *decoder);

int32_t df_opus_decoder_reset(DFOpusDecoder *decoder);
int32_t df_opus_decoder_set_gain_q8(DFOpusDecoder *decoder, int32_t gain_q8);

/*
 * Decodes one packet into exactly frame_size interleaved samples per channel.
 * Returns frame_size, or a negative libopus error.
 */
int32_t df_opus_decode_float(DFOpusDecoder *decoder,
                             const uint8_t *packet,
                             int32_t packet_bytes,
                             float *pcm,
                             int32_t frame_size,
                             int32_t decode_fec);

/*
 * Native packet-loss concealment using the decoder's own state.
 * Returns frame_size, or a negative libopus error.
 */
int32_t df_opus_conceal_float(DFOpusDecoder *decoder,
                              float *pcm,
                              int32_t frame_size);

#ifdef __cplusplus
}
#endif

#endif /* DESKFUSE_DF_OPUS_H */
