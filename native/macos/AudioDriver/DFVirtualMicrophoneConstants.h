#ifndef DESKFUSE_V2_VIRTUAL_MICROPHONE_CONSTANTS_H
#define DESKFUSE_V2_VIRTUAL_MICROPHONE_CONSTANTS_H

#include <CoreAudio/CoreAudio.h>

/*
 * v2 identities are intentionally different from the v1 driver:
 *   v1 bundle: com.deskfuse.microphone.driver
 *   v1 UID:    com.deskfuse.microphone.input
 *   v1 UUID:   E88452E3-1C2E-42C1-A1A4-7B496BC3D527
 * The v2 bundle can coexist with a still-installed v1 driver; coreaudiod will
 * load both plugins because their CFPlugIn UUIDs and device UIDs differ.
 */
#define DF_V2_DRIVER_BUNDLE_ID "com.deskfuse.v2.audio.driver"
#define DF_V2_DRIVER_BUNDLE_NAME "DeskFuseV2AudioDriver"
#define DF_V2_DEVICE_UID "com.deskfuse.v2.virtual-microphone"
#define DF_V2_MODEL_UID "com.deskfuse.v2.audio.model"
#define DF_V2_DEVICE_NAME "DeskFuse Virtual Microphone"
#define DF_V2_STREAM_NAME "DeskFuse Virtual Microphone Input"
#define DF_V2_MANUFACTURER "DeskFuse"

#define DF_V2_SAMPLE_RATE 48000u
#define DF_V2_DEFAULT_CHANNELS 2u
#define DF_V2_MAX_CHANNELS 2u
#define DF_V2_MIN_BUFFER_FRAMES 32u
#define DF_V2_MAX_BUFFER_FRAMES 4096u
#define DF_V2_DEFAULT_BUFFER_FRAMES 512u
#define DF_V2_PREFILL_FRAMES 240u

#define DF_V2_PLUGIN_OBJECT_ID ((AudioObjectID) kAudioObjectPlugInObject)
#define DF_V2_DEVICE_OBJECT_ID ((AudioObjectID) 2)
#define DF_V2_STREAM_OBJECT_ID ((AudioObjectID) 3)

#endif
