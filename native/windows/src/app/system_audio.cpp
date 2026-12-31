#include "app/system_audio.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <utility>

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <mmsystem.h>
#include <mmreg.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#endif

namespace dfw {

void SystemAudioPort::push(Bytes samples) {
    if (samples.size() != frameBytes) return;
    std::lock_guard guard(mutex_);
    if (frames_.size() == 3) frames_.pop_front();
    frames_.push_back(std::move(samples));
}

std::deque<Bytes> SystemAudioPort::drain() {
    std::lock_guard guard(mutex_);
    std::deque<Bytes> frames;
    frames.swap(frames_);
    return frames;
}

SystemAudioBus::~SystemAudioBus() {
    {
        std::lock_guard guard(mutex_);
        stopping_ = true;
    }
    changed_.notify_one();
    if (worker_.joinable()) worker_.join();
}

std::shared_ptr<SystemAudioPort> SystemAudioBus::attach(bool capture) {
    auto port = std::make_shared<SystemAudioPort>(capture);
    std::lock_guard guard(mutex_);
    if (!worker_.joinable()) worker_ = std::thread([this] { run(); });
    pending_.push_back(port);
    changed_.notify_one();
    return port;
}

#ifdef _WIN32
namespace {

// This thread owns all COM interfaces and WinMM buffers. The engine never
// invokes an audio driver, even on lock, disconnection or a mode change.
class Loopback {
  public:
    ~Loopback() {
        if (stream_) stream_->Stop();
        if (reader_) reader_->Release();
        if (stream_) stream_->Release();
        if (device_) device_->Release();
        if (devices_) devices_->Release();
        CoTaskMemFree(format_);
    }

    bool start() {
        if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                                    IID_PPV_ARGS(&devices_))) ||
            FAILED(devices_->GetDefaultAudioEndpoint(eRender, eConsole, &device_)) ||
            FAILED(device_->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                                     reinterpret_cast<void**>(&stream_))) ||
            FAILED(stream_->GetMixFormat(&format_))) return false;
        const auto& fmt = *format_;
        auto tag = fmt.wFormatTag;
        if (tag == WAVE_FORMAT_EXTENSIBLE && fmt.cbSize >= 22) {
            tag = static_cast<WORD>(reinterpret_cast<WAVEFORMATEXTENSIBLE*>(format_)->SubFormat.Data1);
        }
        floating_ = tag == WAVE_FORMAT_IEEE_FLOAT;
        if ((floating_ && fmt.wBitsPerSample != 32) ||
            (!floating_ && (tag != WAVE_FORMAT_PCM ||
                (fmt.wBitsPerSample != 16 && fmt.wBitsPerSample != 24 && fmt.wBitsPerSample != 32))) ||
            !fmt.nChannels || fmt.nChannels > 32 || fmt.nSamplesPerSec < 8000 ||
            fmt.nSamplesPerSec > 384000 || fmt.nBlockAlign != fmt.nChannels * (fmt.wBitsPerSample / 8)) return false;
        return SUCCEEDED(stream_->Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK,
                                              1000000, 0, format_, nullptr)) &&
               SUCCEEDED(stream_->GetService(IID_PPV_ARGS(&reader_))) && SUCCEEDED(stream_->Start());
    }

    bool read(const std::vector<std::shared_ptr<SystemAudioPort>>& destinations) {
        // Do a limited amount of work per pass to service stop/revoke promptly.
        for (int i = 0; i < 8; ++i) {
            UINT32 frames = 0;
            if (FAILED(reader_->GetNextPacketSize(&frames))) return false;
            if (!frames) break;
            BYTE* bytes = nullptr;
            DWORD flags = 0;
            if (FAILED(reader_->GetBuffer(&bytes, &frames, &flags, nullptr, nullptr))) return false;
            if (flags & AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY) {
                packet_.clear();
                phase_ = 0;
            }
            for (UINT32 frame = 0; frame < frames; ++frame) {
                const float current = flags & AUDCLNT_BUFFERFLAGS_SILENT
                    ? 0.0f : mono(bytes + frame * format_->nBlockAlign);
                phase_ += 48000;
                while (phase_ >= format_->nSamplesPerSec) {
                    phase_ -= format_->nSamplesPerSec;
                    const float value = current + (previous_ - current) * (phase_ / 48000.0f);
                    const auto pcm = static_cast<std::int16_t>(std::clamp(value, -1.0f, 1.0f) * 32767.0f);
                    storeLE16(packet_, static_cast<std::uint16_t>(pcm));
                    if (packet_.size() == SystemAudioPort::frameBytes) {
                        for (auto& port : destinations) port->push(packet_);
                        packet_.clear();
                    }
                }
                previous_ = current;
            }
            if (FAILED(reader_->ReleaseBuffer(frames))) return false;
        }
        return true;
    }

  private:
    float mono(const BYTE* input) const {
        float sum = 0;
        for (unsigned i = 0; i < format_->nChannels; ++i, input += format_->wBitsPerSample / 8) {
            if (floating_) {
                float value;
                std::memcpy(&value, input, sizeof(value));
                if (std::isfinite(value)) sum += std::clamp(value, -1.0f, 1.0f);
            } else {
                // Place little-endian signed PCM in the high bits of an Int32.
                const unsigned size = format_->wBitsPerSample / 8;
                std::int32_t value = 0;
                std::memcpy(reinterpret_cast<BYTE*>(&value) + 4 - size, input, size);
                sum += value / 2147483648.0f;
            }
        }
        return sum / format_->nChannels;
    }

    IMMDeviceEnumerator* devices_ = nullptr;
    IMMDevice* device_ = nullptr;
    IAudioClient* stream_ = nullptr;
    IAudioCaptureClient* reader_ = nullptr;
    WAVEFORMATEX* format_ = nullptr;
    bool floating_ = false;
    std::uint32_t phase_ = 0;
    float previous_ = 0;
    Bytes packet_;
};

class Playback {
  public:
    ~Playback() {
        if (!device_) return;
        waveOutReset(device_);
        for (auto& slot : slots_) {
            if (slot.header.dwFlags & WHDR_PREPARED)
                waveOutUnprepareHeader(device_, &slot.header, sizeof(WAVEHDR));
        }
        waveOutClose(device_);
    }

    bool open() {
        WAVEFORMATEX format{WAVE_FORMAT_PCM, 1, 48000, 96000, 2, 16, 0};
        if (waveOutOpen(&device_, WAVE_MAPPER, &format, 0, 0, CALLBACK_NULL) != MMSYSERR_NOERROR)
            return false;
        for (auto& slot : slots_) {
            slot.header.lpData = slot.bytes.data();
            slot.header.dwBufferLength = static_cast<DWORD>(slot.bytes.size());
            if (waveOutPrepareHeader(device_, &slot.header, sizeof(WAVEHDR)) != MMSYSERR_NOERROR)
                return false;
        }
        return true;
    }

    bool play(SystemAudioPort& port) {
        for (auto& frame : port.drain()) {
            auto& slot = slots_[next_];
            if (slot.header.dwFlags & WHDR_INQUEUE) continue;
            std::memcpy(slot.bytes.data(), frame.data(), frame.size());
            if (waveOutWrite(device_, &slot.header, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) return false;
            next_ = (next_ + 1) % slots_.size();
        }
        return true;
    }

  private:
    struct Slot {
        WAVEHDR header{};
        std::array<char, SystemAudioPort::frameBytes> bytes{};
    };
    HWAVEOUT device_ = nullptr;
    std::array<Slot, 4> slots_;
    std::size_t next_ = 0;
};

struct Endpoint {
    std::weak_ptr<SystemAudioPort> port;
    std::unique_ptr<Playback> output;
};

}  // namespace
#endif

void SystemAudioBus::run() {
#ifdef _WIN32
    const bool comReady = SUCCEEDED(CoInitializeEx(nullptr, COINIT_MULTITHREADED));
    std::unique_ptr<Loopback> loopback;
    std::vector<Endpoint> endpoints;
    while (true) {
        {
            std::unique_lock lock(mutex_);
            const auto changed = [this] { return stopping_ || !pending_.empty(); };
            if (endpoints.empty()) changed_.wait(lock, changed);
            else changed_.wait_for(lock, std::chrono::milliseconds(5), changed);
            if (stopping_) break;
            for (auto& port : pending_) endpoints.push_back({std::move(port), nullptr});
            pending_.clear();
        }
        std::erase_if(endpoints, [](auto& entry) {
            auto port = entry.port.lock();
            return !port || port->failed.load();
        });
        std::vector<std::shared_ptr<SystemAudioPort>> destinations;
        for (auto& entry : endpoints) {
            auto port = entry.port.lock();
            if (!port) continue;
            if (port->capture) {
                destinations.push_back(std::move(port));
            } else {
                if (!entry.output) {
                    entry.output = std::make_unique<Playback>();
                    if (!entry.output->open()) { port->failed = true; continue; }
                    port->ready = true;
                }
                if (!entry.output->play(*port)) port->failed = true;
            }
        }
        if (destinations.empty()) {
            loopback.reset();
        } else {
            if (!loopback && comReady) {
                loopback = std::make_unique<Loopback>();
                if (!loopback->start()) loopback.reset();
            }
            if (!loopback || !loopback->read(destinations)) {
                for (auto& port : destinations) port->failed = true;
                loopback.reset();
            } else {
                for (auto& port : destinations) port->ready = true;
            }
        }
    }
    endpoints.clear();
    loopback.reset();
    if (comReady) CoUninitialize();
#endif
}

}  // namespace dfw
