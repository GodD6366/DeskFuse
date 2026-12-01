#include "DFVirtualMicrophoneConstants.h"

#include <CoreAudio/AudioServerPlugIn.h>
#include <assert.h>
#include <dlfcn.h>
#include <stddef.h>

static void assert_running(AudioServerPlugInDriverRef driver, UInt32 expected)
{
    const AudioObjectPropertySelector selectors[] = {
        kAudioDevicePropertyDeviceIsRunning, kAudioDevicePropertyDeviceIsRunningSomewhere
    };
    for (size_t index = 0; index < sizeof(selectors) / sizeof(selectors[0]); ++index) {
        AudioObjectPropertyAddress address = { selectors[index],
            kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        UInt32 running = 0;
        UInt32 written = 0;
        assert((*driver)->GetPropertyData(driver, DF_V2_DEVICE_OBJECT_ID, 0, &address,
            0, NULL, sizeof(running), &written, &running) == noErr);
        assert(written == sizeof(running) && running == expected);
    }
}

int main(int argument_count, char **arguments)
{
    assert(argument_count == 2);
    void *bundle = dlopen(arguments[1], RTLD_NOW | RTLD_LOCAL);
    assert(bundle != NULL);
    void *(*factory)(CFAllocatorRef, CFUUIDRef) = dlsym(bundle, "DeskFuseV2AudioEntryPoint");
    assert(factory != NULL);
    AudioServerPlugInDriverRef driver = factory(NULL, kAudioServerPlugInTypeUUID);
    assert(driver != NULL);

    AudioObjectPropertyAddress address = { kAudioDevicePropertyPreferredChannelLayout,
        kAudioObjectPropertyScopeInput, kAudioObjectPropertyElementMain };
    AudioChannelLayout layout;
    UInt32 size = 0;
    UInt32 written = 0;
    assert((*driver)->GetPropertyDataSize(driver, DF_V2_DEVICE_OBJECT_ID, 0, &address, 0, NULL, &size) == noErr);
    assert(size == offsetof(AudioChannelLayout, mChannelDescriptions));
    assert((*driver)->GetPropertyData(driver, DF_V2_DEVICE_OBJECT_ID, 0, &address, 0, NULL, size, &written, &layout) == noErr);
    assert(written == size && layout.mNumberChannelDescriptions == 0);
    assert(layout.mChannelLayoutTag == kAudioChannelLayoutTag_Stereo);

    address.mSelector = kAudioDevicePropertyStreamConfiguration;
    address.mScope = kAudioObjectPropertyScopeOutput;
    AudioBufferList buffers;
    assert((*driver)->GetPropertyDataSize(driver, DF_V2_DEVICE_OBJECT_ID, 0, &address, 0, NULL, &size) == noErr);
    assert(size == offsetof(AudioBufferList, mBuffers));
    assert((*driver)->GetPropertyData(driver, DF_V2_DEVICE_OBJECT_ID, 0, &address, 0, NULL, size, &written, &buffers) == noErr);
    assert(written == size && buffers.mNumberBuffers == 0);

    address.mScope = kAudioObjectPropertyScopeGlobal;
    const AudioObjectPropertySelector selectors[] = {
        kAudioStreamPropertyAvailableVirtualFormats, kAudioStreamPropertyAvailablePhysicalFormats
    };
    for (size_t index = 0; index < sizeof(selectors) / sizeof(selectors[0]); ++index) {
        address.mSelector = selectors[index];
        AudioStreamRangedDescription formats[DF_V2_MAX_CHANNELS];
        assert((*driver)->GetPropertyDataSize(driver, DF_V2_STREAM_OBJECT_ID, 0, &address, 0, NULL, &size) == noErr);
        assert(size == sizeof(formats));
        assert((*driver)->GetPropertyData(driver, DF_V2_STREAM_OBJECT_ID, 0, &address, 0, NULL, size, &written, formats) == noErr);
        assert(written == size);
        for (UInt32 channels = 1; channels <= DF_V2_MAX_CHANNELS; ++channels) {
            assert(formats[channels - 1].mFormat.mChannelsPerFrame == channels);
            assert(formats[channels - 1].mFormat.mSampleRate == DF_V2_SAMPLE_RATE);
            assert(formats[channels - 1].mSampleRateRange.mMinimum == DF_V2_SAMPLE_RATE);
            assert(formats[channels - 1].mSampleRateRange.mMaximum == DF_V2_SAMPLE_RATE);
        }
    }
    assert_running(driver, 0);
    assert((*driver)->StartIO(driver, DF_V2_DEVICE_OBJECT_ID, 1) == noErr);
    assert_running(driver, 1);
    assert((*driver)->StartIO(driver, DF_V2_DEVICE_OBJECT_ID, 2) == noErr);
    assert((*driver)->StopIO(driver, DF_V2_DEVICE_OBJECT_ID, 1) == noErr);
    assert_running(driver, 1);
    assert((*driver)->StopIO(driver, DF_V2_DEVICE_OBJECT_ID, 2) == noErr);
    assert_running(driver, 0);
    return 0;
}
