#include "app/remote_host.hpp"

#ifdef _WIN32

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstring>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mftransform.h>
#include <windows.h>
#include <wmcodecdsp.h>

namespace dfw {
namespace {

constexpr std::size_t maximumPacket = 4 * 1024 * 1024;

template <class Interface>
struct Com {
    Interface* ptr = nullptr;
    ~Com() { reset(); }
    Com() = default;
    Com(const Com&) = delete;
    Com& operator=(const Com&) = delete;
    Interface* operator->() const { return ptr; }
    explicit operator bool() const { return ptr != nullptr; }
    Interface** put() { reset(); return &ptr; }
    void reset() {
        if (ptr) ptr->Release();
        ptr = nullptr;
    }
};

void checked(HRESULT result, const char* message) {
    if (FAILED(result)) throw WireError(message);
}

std::string utf8(const std::wstring& text) {
    if (text.empty()) return {};
    const int size = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text.data(),
                                        static_cast<int>(text.size()), nullptr, 0, nullptr, nullptr);
    if (size <= 0) return {};
    std::string result(static_cast<std::size_t>(size), '\0');
    WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text.data(), static_cast<int>(text.size()),
                        result.data(), size, nullptr, nullptr);
    return result;
}

std::optional<std::string> stringField(const Json& value, const char* key) {
    const auto* item = value.find(key);
    if (!item || !item->isString()) return std::nullopt;
    return item->asString();
}

std::optional<double> numberField(const Json& value, const char* key) {
    const auto* item = value.find(key);
    if (!item || !item->isNumber()) return std::nullopt;
    const auto result = item->asDouble();
    return std::isfinite(result) ? std::optional<double>(result) : std::nullopt;
}

std::optional<std::uint32_t> uintField(const Json& value, const char* key) {
    const auto* item = value.find(key);
    if (!item || !item->isInteger() || item->asInt() < 0 || item->asInt() > 0xFFFFFFFFLL) return std::nullopt;
    return static_cast<std::uint32_t>(item->asInt());
}

std::array<std::uint8_t, 16> decodeRemoteSessionUuid(std::string_view text) {
    std::array<std::uint8_t, 16> result{};
    std::size_t output = 0;
    int high = -1;
    for (const char c : text) {
        if (c == '-') continue;
        int value = -1;
        if (c >= '0' && c <= '9') value = c - '0';
        else if (c >= 'a' && c <= 'f') value = c - 'a' + 10;
        else if (c >= 'A' && c <= 'F') value = c - 'A' + 10;
        if (value < 0) throw WireError("无效的远程会话 ID");
        if (high < 0) high = value;
        else {
            if (output >= result.size()) throw WireError("无效的远程会话 ID");
            result[output++] = static_cast<std::uint8_t>((high << 4) | value);
            high = -1;
        }
    }
    if (output != result.size() || high >= 0) throw WireError("无效的远程会话 ID");
    return result;
}

std::vector<RemoteHost::Display> enumerateDisplays() {
    struct Search { std::vector<RemoteHost::Display> values; } search;
    EnumDisplayMonitors(nullptr, nullptr, [](HMONITOR monitor, HDC, LPRECT, LPARAM raw) -> BOOL {
        auto& state = *reinterpret_cast<Search*>(raw);
        MONITORINFOEXW info{};
        info.cbSize = sizeof(info);
        if (!GetMonitorInfoW(monitor, &info)) return TRUE;
        RemoteHost::Display display;
        display.id = static_cast<std::uint32_t>(state.values.size() + 1);
        display.name = utf8(info.szDevice);
        display.x = info.rcMonitor.left;
        display.y = info.rcMonitor.top;
        display.width = info.rcMonitor.right - info.rcMonitor.left;
        display.height = info.rcMonitor.bottom - info.rcMonitor.top;
        display.main = (info.dwFlags & MONITORINFOF_PRIMARY) != 0;
        display.scale = 1.0;
        state.values.push_back(std::move(display));
        return TRUE;
    }, reinterpret_cast<LPARAM>(&search));
    std::sort(search.values.begin(), search.values.end(), [](const auto& lhs, const auto& rhs) {
        if (lhs.main != rhs.main) return lhs.main > rhs.main;
        if (lhs.y != rhs.y) return lhs.y < rhs.y;
        return lhs.x < rhs.x;
    });
    for (std::size_t index = 0; index < search.values.size(); ++index) {
        search.values[index].id = static_cast<std::uint32_t>(index + 1);
    }
    return search.values;
}

struct CapturedFrame {
    int width = 0;
    int height = 0;
    std::vector<std::uint32_t> bgra;
};

CapturedFrame captureDisplay(const RemoteHost::Display& display) {
    CapturedFrame frame;
    frame.width = display.width & ~1;
    frame.height = display.height & ~1;
    HDC screen = GetDC(nullptr);
    if (!screen) throw WireError("无法获取 Windows 桌面上下文");
    HDC memory = CreateCompatibleDC(screen);
    if (!memory) {
        ReleaseDC(nullptr, screen);
        throw WireError("无法创建桌面缓冲上下文");
    }
    BITMAPINFO info{};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = frame.width;
    info.bmiHeader.biHeight = -frame.height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    void* bits = nullptr;
    HBITMAP bitmap = CreateDIBSection(screen, &info, DIB_RGB_COLORS, &bits, nullptr, 0);
    if (!bitmap || !bits) {
        DeleteDC(memory);
        ReleaseDC(nullptr, screen);
        throw WireError("无法分配桌面画面缓冲");
    }
    HGDIOBJ previous = SelectObject(memory, bitmap);
    const bool copied = BitBlt(memory, 0, 0, frame.width, frame.height, screen, display.x, display.y,
                               SRCCOPY | CAPTUREBLT) != FALSE;
    SelectObject(memory, previous);
    if (copied) {
        frame.bgra.resize(static_cast<std::size_t>(frame.width) * frame.height);
        std::memcpy(frame.bgra.data(), bits, frame.bgra.size() * sizeof(std::uint32_t));
    }
    DeleteObject(bitmap);
    DeleteDC(memory);
    ReleaseDC(nullptr, screen);
    if (!copied) throw WireError("Windows 桌面采集失败");
    return frame;
}

std::vector<std::uint8_t> bgraToNv12(const CapturedFrame& source, int width, int height) {
    std::vector<std::uint8_t> output(static_cast<std::size_t>(width) * height * 3 / 2);
    auto pixel = [&](int x, int y) -> std::uint32_t {
        const int sx = std::clamp(x * source.width / width, 0, source.width - 1);
        const int sy = std::clamp(y * source.height / height, 0, source.height - 1);
        return source.bgra[static_cast<std::size_t>(sy) * source.width + sx];
    };
    auto yuv = [](std::uint32_t value, int& y, int& u, int& v) {
        const int b = static_cast<int>(value & 0xFF);
        const int g = static_cast<int>((value >> 8) & 0xFF);
        const int r = static_cast<int>((value >> 16) & 0xFF);
        y = std::clamp((66 * r + 129 * g + 25 * b + 128) / 256 + 16, 16, 235);
        u = std::clamp((-38 * r - 74 * g + 112 * b + 128) / 256 + 128, 16, 240);
        v = std::clamp((112 * r - 94 * g - 18 * b + 128) / 256 + 128, 16, 240);
    };
    auto* yPlane = output.data();
    auto* uvPlane = yPlane + static_cast<std::size_t>(width) * height;
    for (int y = 0; y < height; ++y) {
        for (int x = 0; x < width; ++x) {
            int luminance = 0, u = 0, v = 0;
            yuv(pixel(x, y), luminance, u, v);
            yPlane[static_cast<std::size_t>(y) * width + x] = static_cast<std::uint8_t>(luminance);
        }
    }
    for (int y = 0; y < height; y += 2) {
        for (int x = 0; x < width; x += 2) {
            int uSum = 0, vSum = 0;
            for (int dy = 0; dy < 2; ++dy) {
                for (int dx = 0; dx < 2; ++dx) {
                    int luminance = 0, u = 0, v = 0;
                    yuv(pixel(x + dx, y + dy), luminance, u, v);
                    uSum += u;
                    vSum += v;
                }
            }
            const auto offset = static_cast<std::size_t>(y / 2) * width + x;
            uvPlane[offset] = static_cast<std::uint8_t>(uSum / 4);
            uvPlane[offset + 1] = static_cast<std::uint8_t>(vSum / 4);
        }
    }
    return output;
}

struct EncodedFrame {
    bool keyFrame = false;
    std::vector<std::uint8_t> sps;
    std::vector<std::uint8_t> pps;
    std::vector<std::uint8_t> avcc;
};

class H264Encoder {
  public:
    ~H264Encoder() { reset(); }
    void reset() {
        transform_.reset();
        inputType_.reset();
        outputType_.reset();
        width_ = height_ = 0;
    }
    void configure(int width, int height, int fps, int bitrate);
    std::optional<EncodedFrame> encode(const std::vector<std::uint8_t>& nv12,
                                       std::int64_t timestamp, bool forceKeyFrame);
  private:
    Com<IMFTransform> transform_;
    Com<IMFMediaType> inputType_;
    Com<IMFMediaType> outputType_;
    int width_ = 0;
    int height_ = 0;
};

}  // namespace

void H264Encoder::configure(int width, int height, int fps, int bitrate) {
    reset();
    width_ = width;
    height_ = height;
    checked(CoCreateInstance(CLSID_CMSH264EncoderMFT, nullptr, CLSCTX_INPROC_SERVER,
                             IID_PPV_ARGS(transform_.put())), "无法创建 Windows H.264 编码器");
    checked(MFCreateMediaType(inputType_.put()), "无法创建 H.264 输入类型");
    checked(inputType_->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video), "无法设置视频输入类型");
    checked(inputType_->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12), "无法设置 H.264 输入格式");
    checked(MFSetAttributeSize(inputType_.ptr, MF_MT_FRAME_SIZE, width, height), "无法设置输入尺寸");
    checked(MFSetAttributeRatio(inputType_.ptr, MF_MT_FRAME_RATE, fps, 1), "无法设置输入帧率");
    checked(inputType_->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive), "无法设置输入隔行模式");
    checked(transform_->SetInputType(0, inputType_.ptr, 0), "无法设置 H.264 输入类型");

    checked(MFCreateMediaType(outputType_.put()), "无法创建 H.264 输出类型");
    checked(outputType_->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video), "无法设置视频输出类型");
    checked(outputType_->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264), "无法设置 H.264 输出格式");
    checked(MFSetAttributeSize(outputType_.ptr, MF_MT_FRAME_SIZE, width, height), "无法设置输出尺寸");
    checked(MFSetAttributeRatio(outputType_.ptr, MF_MT_FRAME_RATE, fps, 1), "无法设置输出帧率");
    checked(outputType_->SetUINT32(MF_MT_AVG_BITRATE, bitrate), "无法设置 H.264 码率");
    checked(outputType_->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive), "无法设置输出隔行模式");
    checked(transform_->SetOutputType(0, outputType_.ptr, 0), "无法设置 H.264 输出类型");
    checked(transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0), "无法启动 H.264 编码器");
    checked(transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0), "无法开始 H.264 编码流");
}

std::optional<EncodedFrame> H264Encoder::encode(const std::vector<std::uint8_t>& nv12,
                                                std::int64_t timestamp, bool forceKeyFrame) {
    if (!transform_) return std::nullopt;
    if (forceKeyFrame) {
        checked(transform_->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0), "无法刷新 H.264 编码器");
        checked(transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0), "无法重启 H.264 编码器");
        checked(transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0), "无法重启 H.264 编码流");
    }
    Com<IMFSample> input;
    Com<IMFMediaBuffer> inputBuffer;
    checked(MFCreateSample(input.put()), "无法创建 H.264 输入帧");
    checked(MFCreateMemoryBuffer(static_cast<DWORD>(nv12.size()), inputBuffer.put()), "无法创建 H.264 输入缓冲");
    BYTE* bytes = nullptr;
    checked(inputBuffer->Lock(&bytes, nullptr, nullptr), "无法写入 H.264 输入缓冲");
    std::memcpy(bytes, nv12.data(), nv12.size());
    inputBuffer->Unlock();
    checked(inputBuffer->SetCurrentLength(static_cast<DWORD>(nv12.size())), "无法设置 H.264 输入长度");
    checked(input->AddBuffer(inputBuffer.ptr), "无法绑定 H.264 输入缓冲");
    checked(input->SetSampleTime(timestamp), "无法设置 H.264 时间戳");
    checked(input->SetSampleDuration(333333), "无法设置 H.264 帧时长");
    checked(transform_->ProcessInput(0, input.ptr, 0), "H.264 编码输入失败");

    MFT_OUTPUT_STREAM_INFO info{};
    checked(transform_->GetOutputStreamInfo(0, &info), "无法读取 H.264 输出信息");
    const bool providesSamples = (info.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES) != 0;
    Com<IMFSample> output;
    Com<IMFMediaBuffer> outputBuffer;
    if (!providesSamples) {
        checked(MFCreateSample(output.put()), "无法创建 H.264 输出帧");
        checked(MFCreateMemoryBuffer(std::max<DWORD>(info.cbSize, 64 * 1024), outputBuffer.put()), "无法创建 H.264 输出缓冲");
        checked(output->AddBuffer(outputBuffer.ptr), "无法绑定 H.264 输出缓冲");
    }
    MFT_OUTPUT_DATA_BUFFER data{};
    data.pSample = output.ptr;
    DWORD status = 0;
    const auto result = transform_->ProcessOutput(0, 1, &data, &status);
    if (data.pEvents) data.pEvents->Release();
    if (result == MF_E_TRANSFORM_NEED_MORE_INPUT) return std::nullopt;
    checked(result, "H.264 编码输出失败");
    Com<IMFMediaBuffer> buffer;
    checked(data.pSample->ConvertToContiguousBuffer(buffer.put()), "无法读取 H.264 输出缓冲");
    BYTE* encoded = nullptr;
    DWORD length = 0;
    checked(buffer->Lock(&encoded, nullptr, &length), "无法锁定 H.264 输出缓冲");
    std::vector<std::uint8_t> bytesOut(encoded, encoded + length);
    buffer->Unlock();
    if (providesSamples && data.pSample) data.pSample->Release();

    EncodedFrame frame;
    auto appendNal = [&](std::span<const std::uint8_t> nal) {
        if (nal.empty()) return;
        const auto type = nal[0] & 0x1F;
        if (type == 7) frame.sps.assign(nal.begin(), nal.end());
        else if (type == 8) frame.pps.assign(nal.begin(), nal.end());
        else {
            storeLE32(frame.avcc, static_cast<std::uint32_t>(nal.size()));
            append(frame.avcc, nal);
        }
        if (type == 5) frame.keyFrame = true;
    };
    auto startCodeLength = [&](std::size_t index) -> std::size_t {
        if (index + 3 <= bytesOut.size() && bytesOut[index] == 0 && bytesOut[index + 1] == 0 && bytesOut[index + 2] == 1) return 3;
        if (index + 4 <= bytesOut.size() && bytesOut[index] == 0 && bytesOut[index + 1] == 0 && bytesOut[index + 2] == 0 && bytesOut[index + 3] == 1) return 4;
        return 0;
    };
    std::size_t start = 0;
    while (start < bytesOut.size() && startCodeLength(start) == 0) ++start;
    if (start < bytesOut.size()) {
        while (start < bytesOut.size()) {
            const auto prefix = startCodeLength(start);
            const auto nalStart = start + prefix;
            std::size_t next = nalStart;
            while (next < bytesOut.size() && startCodeLength(next) == 0) ++next;
            appendNal(std::span<const std::uint8_t>(bytesOut.data() + nalStart, next - nalStart));
            start = next;
        }
    } else {
        std::size_t offset = 0;
        while (offset + 4 <= bytesOut.size()) {
            const auto size = loadLE32(bytesOut.data() + offset);
            offset += 4;
            if (!size || offset + size > bytesOut.size()) break;
            appendNal(std::span<const std::uint8_t>(bytesOut.data() + offset, size));
            offset += size;
        }
    }
    return frame.avcc.empty() ? std::nullopt : std::optional<EncodedFrame>(std::move(frame));
}

RemoteHost::RemoteHost(Send send, InputAllowed inputAllowed, Log log)
    : send_(std::move(send)), inputAllowed_(std::move(inputAllowed)), log_(std::move(log)) {}

RemoteHost::~RemoteHost() { stop(); }

void RemoteHost::stop() {
    stopRequested_ = true;
    if (captureThread_.joinable()) captureThread_.join();
    releaseInput();
    active_ = false;
    paused_ = false;
    keyFrameRequested_ = true;
    sessionID_.clear();
}

void RemoteHost::receive(Bytes bytes) {
    inbound_.insert(inbound_.end(), bytes.begin(), bytes.end());
    std::size_t offset = 0;
    while (inbound_.size() - offset >= 5) {
        const auto length = loadLE32(inbound_.data() + offset);
        if (!length || length > maximumPacket) throw WireError("远程桌面消息过大");
        if (inbound_.size() - offset < 4 + length) break;
        receivePacket(inbound_[offset + 4],
                      std::span<const std::uint8_t>(inbound_.data() + offset + 5, length - 1));
        offset += 4 + length;
    }
    if (offset) inbound_.erase(inbound_.begin(), inbound_.begin() + static_cast<std::ptrdiff_t>(offset));
    if (inbound_.size() > maximumPacket) throw WireError("远程桌面消息缓冲过大");
}

void RemoteHost::receivePacket(std::uint8_t tag, std::span<const std::uint8_t> body) {
    if (tag == 1) receiveControl(std::string(body.begin(), body.end()));
    else if (tag != 2) throw WireError("未知远程桌面消息");
}

void RemoteHost::sendControl(const std::string& type, Json::Object values) {
    if (!send_) return;
    const auto json = Json(Json::Object{{type, Json(std::move(values))}}).dump();
    Bytes packet;
    storeLE32(packet, static_cast<std::uint32_t>(json.size() + 1));
    packet.push_back(1);
    append(packet, json);
    send_(std::move(packet));
}

void RemoteHost::sendFailure(const std::string& sessionID, const std::string& message,
                             const std::string& code) {
    sendControl("failure", {{"sessionID", sessionID}, {"message", message}, {"code", code}});
}

void RemoteHost::receiveControl(const std::string& text) {
    const auto json = Json::parse(text);
    if (!json || !json->isObject()) throw WireError("无法读取远程桌面控制包");
    if (const auto* request = json->find("listDisplays")) {
        if (const auto id = stringField(*request, "requestID")) listDisplays(*id);
    } else if (const auto* request = json->find("startDesktop")) {
        const auto session = stringField(*request, "sessionID");
        const auto display = uintField(*request, "displayID");
        if (session && display) startDesktop(*session, *display, stringField(*request, "quality").value_or("balanced"));
    } else if (const auto* request = json->find("stop")) {
        if (const auto session = stringField(*request, "sessionID")) stopSession(*session, true);
    } else if (json->find("releaseInput")) {
        releaseInput();
    } else if (const auto* request = json->find("setStreamPaused")) {
        if (const auto* paused = request->find("paused"); paused && paused->isBool()) paused_ = paused->asBool();
    } else if (json->find("requestKeyFrame") || json->find("updateQuality")) {
        keyFrameRequested_ = true;
    } else if (const auto* request = json->find("mouse")) {
        handleMouse(*request);
    } else if (const auto* request = json->find("scroll")) {
        handleScroll(*request);
    } else if (const auto* request = json->find("key")) {
        handleKey(*request);
    } else if (const auto* request = json->find("textCommit")) {
        handleText(*request);
    }
}

void RemoteHost::listDisplays(const std::string& requestID) {
    Json::Array items;
    for (const auto& display : enumerateDisplays()) {
        items.emplace_back(Json::Object{
            {"displayID", Json(display.id)}, {"name", Json(display.name)},
            {"width", Json(static_cast<std::int64_t>(display.width / display.scale))},
            {"height", Json(static_cast<std::int64_t>(display.height / display.scale))},
            {"pixelWidth", Json(display.width)}, {"pixelHeight", Json(display.height)},
            {"scaleFactor", Json(display.scale)}, {"refreshHz", Json(60.0)},
            {"isMain", Json(display.main)}, {"isVirtual", Json(false)},
            {"originX", Json(static_cast<double>(display.x) / display.scale)},
            {"originY", Json(static_cast<double>(display.y) / display.scale)},
        });
    }
    sendControl("displays", {{"requestID", requestID}, {"items", Json(std::move(items))}});
}

void RemoteHost::startDesktop(const std::string& sessionID, std::uint32_t displayID,
                              const std::string& quality) {
    stopSession(sessionID_, false);
    const auto all = enumerateDisplays();
    const auto found = std::find_if(all.begin(), all.end(), [&](const auto& item) { return item.id == displayID; });
    if (found == all.end()) {
        sendFailure(sessionID, "Windows 显示器不存在。");
        return;
    }
    display_ = *found;
    sessionID_ = sessionID;
    sourceWidth_ = display_.width;
    sourceHeight_ = display_.height;
    sourceScale_ = display_.scale;
    inputPermitted_ = inputAllowed_ && inputAllowed_();
    const int maxEdge = quality == "ultra" ? 2560 : (quality == "smooth" ? 1440 : 1920);
    const double factor = std::min(1.0, static_cast<double>(maxEdge) / std::max(display_.width, display_.height));
    const int targetWidth = std::max(2, static_cast<int>(display_.width * factor) & ~1);
    const int targetHeight = std::max(2, static_cast<int>(display_.height * factor) & ~1);
    const int fps = quality == "smooth" ? 30 : 60;
    sendControl("surface", {{"_0", Json(Json::Object{
        {"sessionID", sessionID}, {"kind", "desktop"}, {"title", "Windows 桌面"},
        {"displayID", Json(displayID)}, {"logicalWidth", Json(display_.width / display_.scale)},
        {"logicalHeight", Json(display_.height / display_.scale)}, {"pixelWidth", Json(targetWidth)},
        {"pixelHeight", Json(targetHeight)}, {"scaleFactor", Json(display_.scale)},
        {"inputPermitted", Json(inputPermitted_)}, {"isVirtualDisplay", Json(false)},
        {"showsMenuBar", Json(true)}, {"hasMenuBar", Json(true)}, {"applicationState", "active"},
    })}});
    stopRequested_ = false;
    paused_ = false;
    keyFrameRequested_ = true;
    active_ = true;
    const auto displaySession = sessionID_;
    captureThread_ = std::thread([this, display = *found, displaySession, targetWidth, targetHeight, fps] {
        captureLoop(display, displaySession, targetWidth, targetHeight, fps, inputPermitted_);
    });
}

void RemoteHost::stopSession(const std::string& sessionID, bool notify) {
    if (!sessionID_.empty() && !sessionID.empty() && sessionID != sessionID_) return;
    const auto previous = sessionID_;
    stop();
    if (notify && !previous.empty()) sendControl("stop", {{"sessionID", previous}});
}

void RemoteHost::captureLoop(Display display, std::string sessionID, int targetWidth,
                             int targetHeight, int targetFPS, bool inputPermitted) {
    (void)inputPermitted;
    const auto com = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    const bool comReady = SUCCEEDED(com) || com == RPC_E_CHANGED_MODE;
    if (FAILED(MFStartup(MF_VERSION))) {
        sendFailure(sessionID, "Windows Media Foundation 不可用。", "encoderUnavailable");
        active_ = false;
        if (comReady && com != RPC_E_CHANGED_MODE) CoUninitialize();
        return;
    }
    try {
        H264Encoder encoder;
        encoder.configure(targetWidth, targetHeight, targetFPS, targetFPS >= 60 ? 9000000 : 4000000);
        std::vector<std::uint8_t> sps;
        std::vector<std::uint8_t> pps;
        std::uint64_t sequence = 0;
        auto nextFrame = std::chrono::steady_clock::now();
        while (!stopRequested_) {
            nextFrame += std::chrono::milliseconds(1000 / std::max(1, targetFPS));
            if (!paused_) {
                const auto captured = captureDisplay(display);
                const auto nv12 = bgraToNv12(captured, targetWidth, targetHeight);
                const auto timestamp = std::chrono::duration_cast<std::chrono::nanoseconds>(
                    std::chrono::steady_clock::now().time_since_epoch()).count();
                const bool force = keyFrameRequested_.exchange(false) || sequence == 0;
                if (const auto encoded = encoder.encode(nv12, timestamp / 100, force)) {
                    if (!encoded->sps.empty()) sps = encoded->sps;
                    if (!encoded->pps.empty()) pps = encoded->pps;
                    if (encoded->keyFrame && (sps.empty() || pps.empty())) continue;
                    Bytes body;
                    const auto uuid = decodeRemoteSessionUuid(sessionID);
                    body.insert(body.end(), uuid.begin(), uuid.end());
                    body.push_back(1);
                    body.push_back(encoded->keyFrame ? 1 : 0);
                    storeLE16(body, static_cast<std::uint16_t>(targetWidth));
                    storeLE16(body, static_cast<std::uint16_t>(targetHeight));
                    storeLE64(body, ++sequence);
                    storeLE64(body, static_cast<std::uint64_t>(timestamp));
                    storeLE32(body, std::bit_cast<std::uint32_t>(static_cast<float>(display.width / display.scale)));
                    storeLE32(body, std::bit_cast<std::uint32_t>(static_cast<float>(display.height / display.scale)));
                    storeLE16(body, 0);
                    storeLE16(body, static_cast<std::uint16_t>(encoded->keyFrame ? sps.size() : 0));
                    storeLE16(body, static_cast<std::uint16_t>(encoded->keyFrame ? pps.size() : 0));
                    storeLE32(body, static_cast<std::uint32_t>(encoded->avcc.size()));
                    if (encoded->keyFrame) {
                        append(body, sps);
                        append(body, pps);
                    }
                    append(body, encoded->avcc);
                    Bytes packet;
                    storeLE32(packet, static_cast<std::uint32_t>(body.size() + 1));
                    packet.push_back(2);
                    append(packet, body);
                    if (send_) send_(std::move(packet));
                }
            }
            std::this_thread::sleep_until(nextFrame);
        }
    } catch (const std::exception& error) {
        if (log_) log_(error.what(), "ERROR", "remote-host");
        sendFailure(sessionID, "Windows 桌面采集或编码失败。", "captureUnavailable");
    }
    MFShutdown();
    if (comReady && com != RPC_E_CHANGED_MODE) CoUninitialize();
    active_ = false;
}

void RemoteHost::handleMouse(const Json& value) {
    if (!active_ || !inputPermitted_) return;
    const auto x = numberField(value, "x");
    const auto y = numberField(value, "y");
    const auto action = uintField(value, "action");
    const auto button = uintField(value, "button").value_or(0);
    if (!x || !y || !action || button >= 3) return;
    SetCursorPos(display_.x + static_cast<int>(*x * display_.scale),
                 display_.y + static_cast<int>(*y * display_.scale));
    if (*action == 0 || *action == 3) return;
    const DWORD down[] = {MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_MIDDLEDOWN};
    const DWORD up[] = {MOUSEEVENTF_LEFTUP, MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_MIDDLEUP};
    INPUT input{};
    input.type = INPUT_MOUSE;
    input.mi.dwFlags = *action == 1 ? down[button] : up[button];
    SendInput(1, &input, sizeof(input));
    const auto b = static_cast<std::uint8_t>(button);
    if (*action == 1) heldButtons_.push_back(b);
    else heldButtons_.erase(std::remove(heldButtons_.begin(), heldButtons_.end(), b), heldButtons_.end());
}

void RemoteHost::handleScroll(const Json& value) {
    if (!active_ || !inputPermitted_) return;
    const auto x = numberField(value, "x");
    const auto y = numberField(value, "y");
    const auto dx = numberField(value, "deltaX");
    const auto dy = numberField(value, "deltaY");
    if (!x || !y || !dx || !dy) return;
    SetCursorPos(display_.x + static_cast<int>(*x * display_.scale),
                 display_.y + static_cast<int>(*y * display_.scale));
    INPUT input{};
    input.type = INPUT_MOUSE;
    if (std::abs(*dy) >= std::abs(*dx)) {
        input.mi.dwFlags = MOUSEEVENTF_WHEEL;
        input.mi.mouseData = static_cast<DWORD>(std::clamp(*dy * 40.0, -1200.0, 1200.0));
    } else {
        input.mi.dwFlags = MOUSEEVENTF_HWHEEL;
        input.mi.mouseData = static_cast<DWORD>(std::clamp(*dx * 40.0, -1200.0, 1200.0));
    }
    SendInput(1, &input, sizeof(input));
}

std::optional<WORD> remoteVirtualKey(std::uint32_t code) {
    constexpr WORD letters[] = {'A','S','D','F','H','G','Z','X','C','V','B','Q','W','E','R','Y','T','U','I','O','P','L','J','K','N','M'};
    if (code < std::size(letters)) return letters[code];
    constexpr WORD digits[] = {'1','2','3','4','5','6','7','8','9','0'};
    if (code >= 29 && code <= 38) return digits[code - 29];
    switch (code) {
        case 36: return VK_RETURN; case 48: return VK_TAB; case 49: return VK_SPACE;
        case 51: return VK_BACK; case 53: return VK_ESCAPE; case 55: return VK_LWIN;
        case 54: return VK_RWIN; case 56: return VK_LSHIFT; case 60: return VK_RSHIFT;
        case 58: return VK_LMENU; case 61: return VK_RMENU; case 59: return VK_LCONTROL;
        case 62: return VK_RCONTROL; case 117: return VK_DELETE; case 115: return VK_HOME;
        case 119: return VK_END; case 116: return VK_PRIOR; case 121: return VK_NEXT;
        case 123: return VK_LEFT; case 124: return VK_RIGHT; case 125: return VK_DOWN; case 126: return VK_UP;
        default: return std::nullopt;
    }
}

void RemoteHost::handleKey(const Json& value) {
    if (!active_ || !inputPermitted_) return;
    const auto code = uintField(value, "keyCode");
    const auto action = uintField(value, "action");
    if (!code || !action) return;
    const auto key = remoteVirtualKey(*code);
    if (!key) return;
    bool down = *action == 0;
    if (*action == 2) down = (GetAsyncKeyState(*key) & 0x8000) == 0;
    INPUT input{};
    input.type = INPUT_KEYBOARD;
    input.ki.wVk = *key;
    input.ki.dwFlags = down ? 0 : KEYEVENTF_KEYUP;
    SendInput(1, &input, sizeof(input));
    if (down) heldKeys_.push_back(*key);
    else heldKeys_.erase(std::remove(heldKeys_.begin(), heldKeys_.end(), *key), heldKeys_.end());
}

void RemoteHost::handleText(const Json& value) {
    if (!active_ || !inputPermitted_) return;
    const auto text = stringField(value, "text");
    if (!text || text->empty()) return;
    const int size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text->data(),
                                         static_cast<int>(text->size()), nullptr, 0);
    if (size <= 0) return;
    std::wstring wide(static_cast<std::size_t>(size), L'\0');
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text->data(), static_cast<int>(text->size()), wide.data(), size);
    std::vector<INPUT> inputs;
    inputs.reserve(wide.size() * 2);
    for (const auto unit : wide) {
        INPUT down{}; down.type = INPUT_KEYBOARD; down.ki.wScan = unit; down.ki.dwFlags = KEYEVENTF_UNICODE;
        INPUT up = down; up.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
        inputs.push_back(down); inputs.push_back(up);
    }
    if (!inputs.empty()) SendInput(static_cast<UINT>(inputs.size()), inputs.data(), sizeof(INPUT));
}

void RemoteHost::releaseInput() {
    for (const auto key : heldKeys_) {
        INPUT input{}; input.type = INPUT_KEYBOARD; input.ki.wVk = key; input.ki.dwFlags = KEYEVENTF_KEYUP;
        SendInput(1, &input, sizeof(input));
    }
    for (const auto button : heldButtons_) {
        const DWORD flags[] = {MOUSEEVENTF_LEFTUP, MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_MIDDLEUP};
        if (button >= 3) continue;
        INPUT input{}; input.type = INPUT_MOUSE; input.mi.dwFlags = flags[button];
        SendInput(1, &input, sizeof(input));
    }
    heldKeys_.clear();
    heldButtons_.clear();
}

}  // namespace dfw

#endif
