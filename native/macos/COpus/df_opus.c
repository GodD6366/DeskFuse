#include "df_opus.h"

#include <stdlib.h>

#include "opus.h"

struct DFOpusEncoder {
    OpusEncoder *encoder;
};

struct DFOpusDecoder {
    OpusDecoder *decoder;
};

const char *df_opus_version_string(void) {
    return opus_get_version_string();
}

const char *df_opus_strerror(int32_t error) {
    return opus_strerror(error);
}

DFOpusEncoder *df_opus_encoder_create(int32_t sample_rate,
                                      int32_t channels,
                                      int32_t application,
                                      int32_t *error) {
    if (error == NULL || sample_rate <= 0 || channels <= 0) {
        if (error != NULL) {
            *error = OPUS_BAD_ARG;
        }
        return NULL;
    }
    DFOpusEncoder *wrapper = calloc(1, sizeof(DFOpusEncoder));
    if (wrapper == NULL) {
        *error = OPUS_ALLOC_FAIL;
        return NULL;
    }
    wrapper->encoder = opus_encoder_create(sample_rate, channels, application, error);
    if (wrapper->encoder == NULL) {
        free(wrapper);
        return NULL;
    }
    return wrapper;
}

void df_opus_encoder_destroy(DFOpusEncoder *encoder) {
    if (encoder == NULL) {
        return;
    }
    opus_encoder_destroy(encoder->encoder);
    encoder->encoder = NULL;
    free(encoder);
}

int32_t df_opus_encoder_set_bitrate(DFOpusEncoder *encoder, int32_t bitrate) {
    if (encoder == NULL) {
        return OPUS_BAD_ARG;
    }
    return opus_encoder_ctl(encoder->encoder, OPUS_SET_BITRATE(bitrate));
}

int32_t df_opus_encoder_set_complexity(DFOpusEncoder *encoder, int32_t complexity) {
    if (encoder == NULL) {
        return OPUS_BAD_ARG;
    }
    return opus_encoder_ctl(encoder->encoder, OPUS_SET_COMPLEXITY(complexity));
}

int32_t df_opus_encoder_set_vbr(DFOpusEncoder *encoder, int32_t enabled) {
    if (encoder == NULL) {
        return OPUS_BAD_ARG;
    }
    return opus_encoder_ctl(encoder->encoder, OPUS_SET_VBR(enabled != 0));
}

int32_t df_opus_encoder_set_dtx(DFOpusEncoder *encoder, int32_t enabled) {
    if (encoder == NULL) {
        return OPUS_BAD_ARG;
    }
    return opus_encoder_ctl(encoder->encoder, OPUS_SET_DTX(enabled != 0));
}

int32_t df_opus_encoder_set_inband_fec(DFOpusEncoder *encoder, int32_t enabled) {
    if (encoder == NULL) {
        return OPUS_BAD_ARG;
    }
    return opus_encoder_ctl(encoder->encoder, OPUS_SET_INBAND_FEC(enabled != 0));
}

int32_t df_opus_encoder_set_packet_loss_percent(DFOpusEncoder *encoder, int32_t percent) {
    if (encoder == NULL) {
        return OPUS_BAD_ARG;
    }
    return opus_encoder_ctl(encoder->encoder, OPUS_SET_PACKET_LOSS_PERC(percent));
}

int32_t df_opus_encoder_set_signal(DFOpusEncoder *encoder, int32_t signal) {
    if (encoder == NULL) {
        return OPUS_BAD_ARG;
    }
    return opus_encoder_ctl(encoder->encoder, OPUS_SET_SIGNAL(signal));
}

int32_t df_opus_encoder_set_expert_frame_duration(DFOpusEncoder *encoder, int32_t milliseconds) {
    if (encoder == NULL) {
        return OPUS_BAD_ARG;
    }
    int frame_duration;
    switch (milliseconds) {
    case 5:
        frame_duration = OPUS_FRAMESIZE_5_MS;
        break;
    case 10:
        frame_duration = OPUS_FRAMESIZE_10_MS;
        break;
    case 20:
        frame_duration = OPUS_FRAMESIZE_20_MS;
        break;
    default:
        return OPUS_BAD_ARG;
    }
    return opus_encoder_ctl(encoder->encoder, OPUS_SET_EXPERT_FRAME_DURATION(frame_duration));
}

int32_t df_opus_encoder_final_range(DFOpusEncoder *encoder, uint32_t *range) {
    if (encoder == NULL || range == NULL) {
        return OPUS_BAD_ARG;
    }
    return opus_encoder_ctl(encoder->encoder, OPUS_GET_FINAL_RANGE(range));
}

int32_t df_opus_encode_float(DFOpusEncoder *encoder,
                             const float *pcm,
                             int32_t frame_size,
                             uint8_t *packet,
                             int32_t maximum_bytes) {
    if (encoder == NULL || pcm == NULL || packet == NULL ||
        frame_size <= 0 || maximum_bytes <= 0 ||
        maximum_bytes > DF_OPUS_MAX_PACKET_BYTES) {
        return OPUS_BAD_ARG;
    }
    return opus_encode_float(encoder->encoder, pcm, frame_size, packet, maximum_bytes);
}

DFOpusDecoder *df_opus_decoder_create(int32_t sample_rate,
                                      int32_t channels,
                                      int32_t *error) {
    if (error == NULL || sample_rate <= 0 || channels <= 0) {
        if (error != NULL) {
            *error = OPUS_BAD_ARG;
        }
        return NULL;
    }
    DFOpusDecoder *wrapper = calloc(1, sizeof(DFOpusDecoder));
    if (wrapper == NULL) {
        *error = OPUS_ALLOC_FAIL;
        return NULL;
    }
    wrapper->decoder = opus_decoder_create(sample_rate, channels, error);
    if (wrapper->decoder == NULL) {
        free(wrapper);
        return NULL;
    }
    return wrapper;
}

void df_opus_decoder_destroy(DFOpusDecoder *decoder) {
    if (decoder == NULL) {
        return;
    }
    opus_decoder_destroy(decoder->decoder);
    decoder->decoder = NULL;
    free(decoder);
}

int32_t df_opus_decoder_reset(DFOpusDecoder *decoder) {
    if (decoder == NULL) {
        return OPUS_BAD_ARG;
    }
    return opus_decoder_ctl(decoder->decoder, OPUS_RESET_STATE);
}

int32_t df_opus_decoder_set_gain_q8(DFOpusDecoder *decoder, int32_t gain_q8) {
    if (decoder == NULL) {
        return OPUS_BAD_ARG;
    }
    return opus_decoder_ctl(decoder->decoder, OPUS_SET_GAIN(gain_q8));
}

int32_t df_opus_decode_float(DFOpusDecoder *decoder,
                             const uint8_t *packet,
                             int32_t packet_bytes,
                             float *pcm,
                             int32_t frame_size,
                             int32_t decode_fec) {
    if (decoder == NULL || pcm == NULL || frame_size <= 0 ||
        packet_bytes < 0 || (packet == NULL && packet_bytes != 0)) {
        return OPUS_BAD_ARG;
    }
    return opus_decode_float(decoder->decoder, packet, packet_bytes, pcm, frame_size,
                             decode_fec != 0);
}

int32_t df_opus_conceal_float(DFOpusDecoder *decoder,
                              float *pcm,
                              int32_t frame_size) {
    if (decoder == NULL || pcm == NULL || frame_size <= 0) {
        return OPUS_BAD_ARG;
    }
    return opus_decode_float(decoder->decoder, NULL, 0, pcm, frame_size, 0);
}
