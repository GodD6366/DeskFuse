#include "app/remote_view.hpp"
#include "app/remote_host.hpp"

#include <algorithm>
#include <array>
#include <bit>
#include <cstring>
#include <map>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mftransform.h>
#include <optional>
#include <windowsx.h>

#include "common/json.hpp"

namespace dfw {
namespace {
constexpr std::size_t maxRecord = 4 * 1024 * 1024;
constexpr std::uint32_t maxDecodedBytes = 16 * 1024 * 1024;
constexpr wchar_t className[] = L"DeskFuseMacDesktop";
constexpr CLSID h264Decoder{0x62CE7E72, 0x4C71, 0x4D20, {0xB1, 0x5D, 0x45, 0x28, 0x31, 0xA8, 0x7D, 0x9D}};

template <class Interface> struct Com {
    Interface* ptr = nullptr;
    ~Com() { reset(); }
    Com() = default;
    Com(const Com&) = delete;
    Com& operator=(const Com&) = delete;
    void reset() { if (ptr) ptr->Release(); ptr = nullptr; }
    Interface** put() { reset(); return &ptr; }
    Interface* operator->() const { return ptr; }
};

void checked(HRESULT result) {
    if (FAILED(result)) throw WireError("无法解码 Mac 桌面视频");
}

struct Nv12Lut {
    std::array<int, 256> y{};
    std::array<int, 256> cbToB{};
    std::array<int, 256> cbToG{};
    std::array<int, 256> crToG{};
    std::array<int, 256> crToR{};
    std::array<std::uint8_t, 1024> clamp{};

    Nv12Lut() {
        for (int i = 0; i < 256; ++i) {
            y[i] = 298 * std::max(0, i - 16) + 128;
            const int c = i - 128;
            cbToB[i] = 541 * c;
            cbToG[i] = -55 * c;
            crToG[i] = -136 * c;
            crToR[i] = 459 * c;
        }
        for (int i = 0; i < 1024; ++i) {
            const int v = i - 384;
            clamp[i] = static_cast<std::uint8_t>(v < 0 ? 0 : (v > 255 ? 255 : v));
        }
    }
};

const Nv12Lut& nv12Lut() {
    static const Nv12Lut lut;
    return lut;
}

void convertNv12ToBgra32(const BYTE* data, UINT32 width, UINT32 height, UINT32 stride,
                         std::uint32_t* outPixels) {
    const auto& lut = nv12Lut();
    const BYTE* uvBase = data + static_cast<std::size_t>(stride) * height;
    // Process 2x2 pixel blocks so each shared (U, V) chroma sample is decoded once.
    for (UINT32 row = 0; row < height; row += 2) {
        const BYTE* yRow0 = data + static_cast<std::size_t>(row) * stride;
        const BYTE* yRow1 = yRow0 + stride;
        const BYTE* uvRow = uvBase + static_cast<std::size_t>(row >> 1) * stride;
        std::uint32_t* dst0 = outPixels + static_cast<std::size_t>(row) * width;
        std::uint32_t* dst1 = dst0 + width;
        for (UINT32 col = 0; col < width; col += 2) {
            const int u = uvRow[col];
            const int v = uvRow[col + 1];
            const int cB = lut.cbToB[u];
            const int cG = lut.cbToG[u] + lut.crToG[v];
            const int cR = lut.crToR[v];

            const auto pack = [&](int yVal) -> std::uint32_t {
                const int b = ((yVal + cB) >> 8) + 384;
                const int g = ((yVal + cG) >> 8) + 384;
                const int r = ((yVal + cR) >> 8) + 384;
                return 0xFF000000u |
                       (static_cast<std::uint32_t>(lut.clamp[r]) << 16) |
                       (static_cast<std::uint32_t>(lut.clamp[g]) << 8) |
                       static_cast<std::uint32_t>(lut.clamp[b]);
            };

            dst0[col] = pack(lut.y[yRow0[col]]);
            dst0[col + 1] = pack(lut.y[yRow0[col + 1]]);
            dst1[col] = pack(lut.y[yRow1[col]]);
            dst1[col + 1] = pack(lut.y[yRow1[col + 1]]);
        }
    }
}

void createInputSample(Com<IMFSample>& sample, std::span<const std::uint8_t> input) {
    checked(MFCreateSample(sample.put()));
    Com<IMFMediaBuffer> buffer;
    checked(MFCreateMemoryBuffer(static_cast<DWORD>(input.size()), buffer.put()));
    if (!input.empty()) {
        BYTE* bytes = nullptr;
        checked(buffer->Lock(&bytes, nullptr, nullptr));
        std::memcpy(bytes, input.data(), input.size());
        buffer->Unlock();
        checked(buffer->SetCurrentLength(static_cast<DWORD>(input.size())));
    }
    checked(sample->AddBuffer(buffer.ptr));
}

void ensureReusableOutputSample(Com<IMFSample>& sample, Com<IMFMediaBuffer>& buffer, DWORD& capacity,
                                DWORD required) {
    if (!sample.ptr || !buffer.ptr || capacity < required) {
        sample.reset();
        buffer.reset();
        const DWORD allocSize = std::max<DWORD>(required, 64 * 1024);
        checked(MFCreateSample(sample.put()));
        checked(MFCreateMemoryBuffer(allocSize, buffer.put()));
        checked(sample->AddBuffer(buffer.ptr));
        capacity = allocSize;
    }
    checked(buffer->SetCurrentLength(0));
}

class Decoder {
  public:
    ~Decoder() { reset(); if (started) MFShutdown(); }

    void reset() {
        transform.reset();
        for (int i = 0; i < 2; ++i) {
            outputSamples[i].reset();
            outputBuffers[i].reset();
            outputCapacities[i] = 0;
        }
        releaseDib();
        width = height = stride = 0;
        hasFrame = false;
    }

    void feed(std::span<const std::uint8_t> encoded, UINT32 frameWidth, UINT32 frameHeight, bool keyFrame,
              LONGLONG sampleTime) {
        if (!transform.ptr || frameWidth != inputWidth || frameHeight != inputHeight) {
            if (!keyFrame) return;
            reset();
            if (!started) { checked(MFStartup(MF_VERSION, MFSTARTUP_LITE)); started = true; }
            checked(CoCreateInstance(h264Decoder, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(transform.put())));
            Com<IMFAttributes> attributes;
            if (SUCCEEDED(transform->GetAttributes(attributes.put()))) attributes->SetUINT32(MF_LOW_LATENCY, TRUE);
            Com<IMFMediaType> type;
            checked(MFCreateMediaType(type.put()));
            checked(type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video));
            checked(type->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264));
            checked(type->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive));
            checked(MFSetAttributeSize(type.ptr, MF_MT_FRAME_SIZE, frameWidth, frameHeight));
            checked(transform->SetInputType(0, type.ptr, 0));
            inputWidth = frameWidth; inputHeight = frameHeight; selectOutput();
            checked(transform->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0));
            checked(transform->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0));
        }
        Com<IMFSample> sample;
        createInputSample(sample, encoded);
        checked(sample->SetSampleTime(sampleTime));
        checked(sample->SetSampleDuration(10000000 / 30));
        if (keyFrame) sample->SetUINT32(MFSampleExtension_CleanPoint, TRUE);
        auto result = transform->ProcessInput(0, sample.ptr, 0);
        if (result == MF_E_NOTACCEPTING) { drain(); result = transform->ProcessInput(0, sample.ptr, 0); }
        checked(result);
        drain();
    }

    UINT32 width = 0, height = 0;
    HDC dibDc = nullptr;
    HBITMAP dibBitmap = nullptr;
    HGDIOBJ dibOldBitmap = nullptr;
    std::uint32_t* dibPixels = nullptr;
    UINT32 dibWidth = 0, dibHeight = 0;
    bool hasFrame = false;

  private:
    bool started = false;
    Com<IMFTransform> transform;
    Com<IMFSample> outputSamples[2];
    Com<IMFMediaBuffer> outputBuffers[2];
    DWORD outputCapacities[2] = {0, 0};
    UINT32 inputWidth = 0, inputHeight = 0, stride = 0;

    void releaseDib() {
        if (dibDc && dibOldBitmap) {
            SelectObject(dibDc, dibOldBitmap);
            dibOldBitmap = nullptr;
        }
        if (dibBitmap) {
            DeleteObject(dibBitmap);
            dibBitmap = nullptr;
        }
        if (dibDc) {
            DeleteDC(dibDc);
            dibDc = nullptr;
        }
        dibPixels = nullptr;
        dibWidth = dibHeight = 0;
    }

    void ensureDib(UINT32 targetW, UINT32 targetH) {
        if (dibBitmap && dibDc && dibPixels && dibWidth == targetW && dibHeight == targetH) return;
        releaseDib();
        BITMAPINFO info{};
        info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        info.bmiHeader.biWidth = static_cast<LONG>(targetW);
        info.bmiHeader.biHeight = -static_cast<LONG>(targetH);
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        info.bmiHeader.biCompression = BI_RGB;
        void* bits = nullptr;
        dibDc = CreateCompatibleDC(nullptr);
        if (!dibDc) throw WireError("无法创建桌面绘制上下文");
        dibBitmap = CreateDIBSection(dibDc, &info, DIB_RGB_COLORS, &bits, nullptr, 0);
        if (!dibBitmap || !bits) {
            releaseDib();
            throw WireError("无法分配桌面画面缓冲");
        }
        dibOldBitmap = SelectObject(dibDc, dibBitmap);
        dibPixels = static_cast<std::uint32_t*>(bits);
        dibWidth = targetW;
        dibHeight = targetH;
    }

    void selectOutput() {
        for (DWORD index = 0;; ++index) {
            Com<IMFMediaType> type;
            checked(transform->GetOutputAvailableType(0, index, type.put()));
            GUID subtype{};
            if (FAILED(type->GetGUID(MF_MT_SUBTYPE, &subtype)) || subtype != MFVideoFormat_NV12) continue;
            if (FAILED(transform->SetOutputType(0, type.ptr, 0))) continue;
            checked(MFGetAttributeSize(type.ptr, MF_MT_FRAME_SIZE, &width, &height));
            if (FAILED(type->GetUINT32(MF_MT_DEFAULT_STRIDE, &stride))) stride = width;
            if (!width || !height || width > remoteMaxEdge || height > remoteMaxEdge || width % 2 || height % 2 ||
                stride < width || stride > remoteMaxEdge + 128 || stride * height * 3 / 2 > maxDecodedBytes) throw WireError("桌面画面尺寸无效");
            return;
        }
    }

    void drain() {
        Com<IMFSample> latestReturned;
        int latestSlot = -1;
        for (int pass = 0; pass < 8; ++pass) {
            MFT_OUTPUT_STREAM_INFO info{};
            checked(transform->GetOutputStreamInfo(0, &info));
            const bool providesSamples = (info.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES) != 0;
            MFT_OUTPUT_DATA_BUFFER result{};
            const int writeSlot = (latestSlot == 0) ? 1 : 0;
            if (!providesSamples) {
                if (info.cbSize > maxDecodedBytes) throw WireError("桌面画面缓冲区过大");
                const DWORD needed = std::max<DWORD>(info.cbSize, stride * height * 3 / 2);
                ensureReusableOutputSample(outputSamples[writeSlot], outputBuffers[writeSlot],
                                           outputCapacities[writeSlot], needed);
                result.pSample = outputSamples[writeSlot].ptr;
            }
            DWORD status = 0;
            const auto code = transform->ProcessOutput(0, 1, &result, &status);
            if (result.pEvents) result.pEvents->Release();
            if (code == MF_E_TRANSFORM_NEED_MORE_INPUT) {
                if (providesSamples && result.pSample) result.pSample->Release();
                break;
            }
            if (code == MF_E_TRANSFORM_STREAM_CHANGE) {
                if (providesSamples && result.pSample) result.pSample->Release();
                latestReturned.reset();
                latestSlot = -1;
                selectOutput();
                continue;
            }
            if (FAILED(code)) {
                if (providesSamples && result.pSample) result.pSample->Release();
                checked(code);
            }
            if (!result.pSample) continue;
            if (!providesSamples && result.pSample == outputSamples[writeSlot].ptr) {
                latestReturned.reset();
                latestSlot = writeSlot;
            } else {
                latestReturned.reset();
                latestReturned.ptr = result.pSample;
                latestSlot = -1;
            }
        }

        IMFSample* sampleToConvert = (latestSlot >= 0) ? outputSamples[latestSlot].ptr : latestReturned.ptr;
        if (!sampleToConvert) return;
        Com<IMFMediaBuffer> buffer;
        checked(sampleToConvert->ConvertToContiguousBuffer(buffer.put()));
        const auto luminanceBytes = static_cast<std::size_t>(stride) * height;
        const auto length = luminanceBytes * 3 / 2;
        ensureDib(width, height);
        BYTE* data = nullptr;
        DWORD available = 0;
        checked(buffer->Lock(&data, nullptr, &available));
        if (available < length) { buffer->Unlock(); throw WireError("桌面画面不完整"); }
        convertNv12ToBgra32(data, width, height, stride, dibPixels);
        buffer->Unlock();
        hasFrame = true;
    }
};

std::wstring wide(std::string_view text) {
    const auto count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(), static_cast<int>(text.size()), nullptr, 0);
    std::wstring result(count, L'\0');
    if (count) MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(), static_cast<int>(text.size()), result.data(), count);
    return result;
}

std::string field(const Json& json, const char* key) {
    const auto* value = json.find(key);
    return value && value->isString() ? value->asString() : std::string{};
}

bool flag(const Json& json, const char* key) {
    const auto* value = json.find(key);
    return value && value->isBool() && value->asBool();
}

std::wstring caption(std::string_view text) {
    auto value = wide(text.substr(0, 1024));
    std::replace_if(value.begin(), value.end(), [](wchar_t c) { return c < 32; }, L' ');
    return value;
}

std::optional<int> macKey(WPARAM key, LPARAM flags) {
    constexpr int letters[] = {0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6};
    constexpr int digits[] = {29, 18, 19, 20, 21, 23, 22, 26, 28, 25};
    if (key >= 'A' && key <= 'Z') return letters[key - 'A'];
    if (key >= '0' && key <= '9') return digits[key - '0'];
    const bool extended = (flags & (1 << 24)) != 0;
    if (key == VK_CONTROL) return extended ? 62 : 59;
    if (key == VK_MENU) return extended ? 61 : 58;
    if (key == VK_SHIFT) return ((flags >> 16) & 0xff) == 0x36 ? 60 : 56;
    static const std::map<WPARAM, int> codes = {{VK_RETURN, 36}, {VK_TAB, 48}, {VK_SPACE, 49},
        {VK_BACK, 51}, {VK_ESCAPE, 53}, {VK_LWIN, 55}, {VK_RWIN, 54}, {VK_CAPITAL, 57},
        {VK_LEFT, 123}, {VK_RIGHT, 124}, {VK_DOWN, 125}, {VK_UP, 126}, {VK_DELETE, 117},
        {VK_HOME, 115}, {VK_END, 119}, {VK_PRIOR, 116}, {VK_NEXT, 121}, {VK_OEM_MINUS, 27},
        {VK_OEM_PLUS, 24}, {VK_OEM_1, 41}, {VK_OEM_2, 44}, {VK_OEM_3, 50}, {VK_OEM_4, 33},
        {VK_OEM_5, 42}, {VK_OEM_6, 30}, {VK_OEM_7, 39}, {VK_OEM_COMMA, 43}, {VK_OEM_PERIOD, 47},
        {VK_F1, 122}, {VK_F2, 120}, {VK_F3, 99}, {VK_F4, 118}, {VK_F5, 96}, {VK_F6, 97},
        {VK_F7, 98}, {VK_F8, 100}, {VK_F9, 101}, {VK_F10, 109}, {VK_F11, 103}, {VK_F12, 111}};
    if (auto iter = codes.find(key); iter != codes.end()) return iter->second;
    return {};
}

int modifiers() {
    return ((GetKeyState(VK_SHIFT) < 0) ? 1 << 17 : 0) |
           ((GetKeyState(VK_CONTROL) < 0) ? 1 << 18 : 0) |
           ((GetKeyState(VK_MENU) < 0) ? 1 << 19 : 0) |
           ((GetKeyState(VK_LWIN) < 0 || GetKeyState(VK_RWIN) < 0) ? 1 << 20 : 0) |
           ((GetKeyState(VK_CAPITAL) & 1) ? 1 << 16 : 0);
}
}  // namespace

struct RemoteViewWindow::Impl {
    Impl(HWND windowOwner, RemoteTarget remoteTarget, std::function<void(Bytes)> send)
        : owner(windowOwner), target(std::move(remoteTarget)), sendFramed(std::move(send)) {}

    HWND owner, window = nullptr;
    RemoteTarget target;
    std::function<void(Bytes)> sendFramed;
    bool application() const { return target.kind == RemoteTarget::Kind::application; }
    bool virtualSurface() const { return target.kind != RemoteTarget::Kind::desktop; }
    bool menuVisible = false;
    bool windowOnly = false;
    bool paused = false;
    std::vector<std::pair<std::uint32_t, std::wstring>> appWindows;
    std::uint32_t activeWindow = 0;
    std::wstring status;
    Bytes encodedBuffer;
    Decoder decoder;
    Uuid request{}, session{};
    bool tracking = false, allowed = false, receivedSurface = false;
    bool needKeyFrame = true;
    std::uint64_t lastSequence = 0;
    std::uint64_t lastKeyFrameRequestMs = 0;
    std::uint64_t lastMouseMoveSentMs = 0;
    unsigned heldButtons = 0;
    bool trackingLeave = false;
    bool fullScreen = false;
    int panX = 0, panY = 0;
    RemoteViewScale windowScale = RemoteViewScale::fit, fullScale = RemoteViewScale::adaptive;
    RemoteViewScale scale() const { return fullScreen ? fullScale : windowScale; }
    bool viewOnly = false;
    bool canControl() const { return tracking && allowed && !viewOnly; }
    std::vector<std::pair<std::uint32_t, std::wstring>> displays;
    std::uint32_t activeDisplay = 0, mainDisplay = 0;
    struct Resolution { const char* wire; const wchar_t* title; };
    static constexpr std::array resolutions{
        Resolution{"uhd", L"3840 × 2160 (4K)"}, Resolution{"ultra", L"2560 × 1440"},
        Resolution{"balanced", L"1920 × 1080"}, Resolution{"smooth", L"1440 × 810"}
    };
    bool supports4K = false;
    std::optional<unsigned> fixedQuality;
    unsigned effectiveQuality() const {
        // Negotiate 4K only after the host advertises it. Older hosts accept ultra.
        if (fixedQuality && (*fixedQuality != 0 || supports4K)) return *fixedQuality;
        return supports4K ? 0u : 1u;
    }

    void updateQualityIfChanged(unsigned previous) {
        const auto quality = effectiveQuality();
        if (previous != quality)
            send("updateQuality", {{"sessionID", uuidString(session)}, {"quality", resolutions[quality].wire}});
    }

    static constexpr UINT menuCommand = 0x1f10;
    bool handlingFullScreenKey = false;
    WINDOWPLACEMENT windowedPlacement{sizeof(WINDOWPLACEMENT)};
    HWND menuButton = nullptr, fullButton = nullptr, statusButton = nullptr;
    HWND controlButton = nullptr, closeButton = nullptr;
    std::wstring surfaceTitle;
    std::pair<double, double> surfaceSize{};
    bool fittingSurface = false;
    COLORREF titleTint = CLR_INVALID;
    bool emptyWindows = false;
    bool userSized = false, pinned = false, highContrast = false, dark = false;
    static constexpr UINT_PTR hideControls = 3;

    int px(int value) const { return MulDiv(value, GetDpiForWindow(window), 96); }

    void applyTheme() {
        HIGHCONTRASTW contrast{sizeof(HIGHCONTRASTW)};
        highContrast = SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(contrast), &contrast, 0)
            && (contrast.dwFlags & HCF_HIGHCONTRASTON);
        DWORD light = 1, size = sizeof(light);
        RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                     L"AppsUseLightTheme", RRF_RT_REG_DWORD, nullptr, &light, &size);
        // Match the remote application's titlebar where the compositor supports it.
        const auto tint = highContrast ? CLR_INVALID : titleTint;
        const auto linear = [](double c) {
            c /= 255.;
            return c <= 0.04045 ? c / 12.92 : std::pow((c + 0.055) / 1.055, 2.4);
        };
        const bool darkTint = 0.2126 * linear(GetRValue(tint)) + 0.7152 * linear(GetGValue(tint)) +
                              0.0722 * linear(GetBValue(tint)) < 0.179;
        dark = !highContrast && (!application() || (tint == CLR_INVALID ? !light : darkTint));
        if (auto dwm = LoadLibraryExW(L"dwmapi.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32)) {
            using SetAttribute = HRESULT(WINAPI*)(HWND, DWORD, LPCVOID, DWORD);
            if (auto set = reinterpret_cast<SetAttribute>(GetProcAddress(dwm, "DwmSetWindowAttribute"))) {
                const BOOL immersiveDark = dark;
                const auto text = tint == CLR_INVALID ? CLR_INVALID : dark ? RGB(255, 255, 255) : RGB(0, 0, 0);
                set(window, 20 /* DWMWA_USE_IMMERSIVE_DARK_MODE */, &immersiveDark, sizeof(immersiveDark));
                set(window, 35 /* DWMWA_CAPTION_COLOR */, &tint, sizeof(tint));
                set(window, 36 /* DWMWA_TEXT_COLOR */, &text, sizeof(text));
            }
            FreeLibrary(dwm);
        }
        RedrawWindow(window, nullptr, nullptr, RDW_INVALIDATE | RDW_ALLCHILDREN);
    }

    void updateTint(const Json* color) {
        COLORREF next = CLR_INVALID;
        if (color) {
            const auto channel = [color](const char* name) {
                const auto* field = color->find(name);
                if (!field || !field->isNumber()) return -1;
                const auto value = field->asDouble();
                return value >= 0 && value <= 1 ? int(std::lround(value * 255)) : -1;
            };
            const int r = channel("r"), g = channel("g"), b = channel("b");
            if (r >= 0 && g >= 0 && b >= 0) next = RGB(r, g, b);
        }
        if (titleTint != next) {
            titleTint = next;
            applyTheme();
        }
    }

    // Measure the real non-client frame so the remote image fills the client area.
    void fitWindow(double width, double height) {
        if (userSized || fullScreen || IsZoomed(window) || IsIconic(window) ||
            !(width >= 1 && width <= 32768 && height >= 1 && height <= 32768)) return;
        MONITORINFO monitor{sizeof(MONITORINFO)};
        if (!GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &monitor)) return;
        const auto& work = monitor.rcWork;
        RECT outer{}, client{};
        GetWindowRect(window, &outer);
        GetClientRect(window, &client);
        const int frameW = outer.right - outer.left - client.right;
        const int frameH = outer.bottom - outer.top - client.bottom;
        const double ratio = std::min({GetDpiForWindow(window) / 96.,
            (0.92 * (work.right - work.left) - frameW) / width,
            (0.92 * (work.bottom - work.top) - frameH) / height});
        if (ratio <= 0) return;
        const int w = int(std::lround(width * ratio)) + frameW;
        const int h = int(std::lround(height * ratio)) + frameH;
        fittingSurface = true;
        SetWindowPos(window, nullptr, (work.left + work.right - w) / 2, (work.top + work.bottom - h) / 2,
                     w, h, SWP_NOZORDER | SWP_NOACTIVATE | (application() && receivedSurface ? SWP_NOMOVE : 0));
        fittingSurface = false;
    }

    void drawText(HDC dc, const std::wstring& value, RECT rect, COLORREF color, int size, int weight,
                  UINT format = DT_SINGLELINE | DT_CENTER | DT_VCENTER | DT_END_ELLIPSIS) const {
        const auto font = CreateFontW(-px(size), 0, 0, 0, weight, FALSE, FALSE, FALSE, DEFAULT_CHARSET,
                                      0, 0, CLEARTYPE_QUALITY, DEFAULT_PITCH, L"Segoe UI");
        const auto old = SelectObject(dc, font);
        SetBkMode(dc, TRANSPARENT);
        SetTextColor(dc, color);
        DrawTextW(dc, value.c_str(), -1, &rect, format | DT_NOPREFIX);
        SelectObject(dc, old);
        DeleteObject(font);
    }

    void drawStatus(HDC dc, const RECT& client) const {
        const auto bg = highContrast ? GetSysColor(COLOR_WINDOW) : dark ? RGB(20, 21, 25) : RGB(250, 250, 252);
        const auto fg = highContrast ? GetSysColor(COLOR_WINDOWTEXT) : dark ? RGB(246, 246, 249) : RGB(24, 26, 31);
        const auto detail = highContrast ? fg : dark ? RGB(175, 180, 193) : RGB(89, 94, 106);
        SetDCBrushColor(dc, bg);
        FillRect(dc, &client, static_cast<HBRUSH>(GetStockObject(DC_BRUSH)));
        const int x = client.right / 2, y = client.bottom / 2 - (tracking && !emptyWindows ? 0 : px(24));
        const int half = std::min(x - px(16), px(265));
        if (auto icon = reinterpret_cast<HICON>(SendMessageW(window, WM_GETICON, ICON_BIG, 0)))
            DrawIconEx(dc, x - px(24), y - px(62), icon, px(48), px(48), 0, nullptr, DI_NORMAL);
        const auto title = application() ? caption(target.name) : virtualSurface() ? L"虚拟显示器" : L"远程桌面";
        drawText(dc, title, {x - half, y, x + half, y + px(26)}, fg, 18, FW_SEMIBOLD);
        drawText(dc, emptyWindows ? L"应用仍在远端运行，当前没有可见窗口。" : status,
                 {x - half, y + px(32), x + half, y + px(88)}, detail, 14, FW_NORMAL,
                 DT_CENTER | DT_WORDBREAK | DT_END_ELLIPSIS);
    }

    void layoutControls() const {
        RECT client{};
        GetClientRect(window, &client);
        const auto place = [this](HWND control, int x, int y, int w) {
            if (!control) return;
            const int h = px(34);
            SetWindowPos(control, nullptr, x, y, w, h, SWP_NOZORDER | SWP_NOACTIVATE);
            if (auto region = CreateRoundRectRgn(0, 0, w + 1, h + 1, h, h))
                if (!SetWindowRgn(control, region, TRUE)) DeleteObject(region);
        };
        const int extra = application() ? px(152) : 0;
        const int menuWidth = std::clamp(int(client.right) - px(100) - extra, px(82), px(216));
        const int start = (client.right - menuWidth - px(88) - extra) / 2;
        const int next = start + menuWidth + px(6);
        place(menuButton, start, px(10), menuWidth);
        place(fullButton, next, px(10), px(82));
        place(controlButton, next + px(88), px(10), px(82));
        place(closeButton, next + px(176), px(10), px(58));
        place(statusButton, (client.right - px(144)) / 2, client.bottom / 2 + px(70), px(144));
    }

    void drawButton(const DRAWITEMSTRUCT& item) const {
        const auto dc = item.hDC;
        const int saved = SaveDC(dc);
        const bool pressed = item.itemState & ODS_SELECTED;
        const bool light = !dark && item.hwndItem != statusButton;
        const auto bg = highContrast ? GetSysColor(pressed ? COLOR_HIGHLIGHT : COLOR_BTNFACE)
            : light ? (pressed ? RGB(222, 226, 236) : RGB(250, 250, 252))
                    : (pressed ? RGB(61, 65, 75) : RGB(32, 34, 41));
        const auto fg = highContrast ? GetSysColor(pressed ? COLOR_HIGHLIGHTTEXT : COLOR_BTNTEXT)
            : light ? RGB(24, 26, 31) : RGB(250, 250, 252);
        auto r = item.rcItem;
        SetDCBrushColor(dc, bg);
        SetDCPenColor(dc, highContrast ? fg : light ? RGB(198, 202, 210) : RGB(90, 94, 104));
        SelectObject(dc, GetStockObject(DC_BRUSH));
        SelectObject(dc, GetStockObject(DC_PEN));
        RoundRect(dc, 0, 0, r.right, r.bottom, r.bottom, r.bottom);
        if (item.hwndItem == menuButton) {
            const auto dot = !tracking ? RGB(236, 112, 99) : !decoder.hasFrame ? RGB(86, 146, 255) :
                             canControl() ? RGB(43, 188, 102) : RGB(234, 157, 46);
            SetDCBrushColor(dc, highContrast ? fg : dot);
            SelectObject(dc, GetStockObject(NULL_PEN));
            Ellipse(dc, px(14), px(13), px(22), px(21));
            const auto label = receivedSurface && !canControl() ? L"仅查看" :
                application() ? caption(target.name) : caption(target.peerName);
            if (r.right >= px(150))
                drawText(dc, label.empty() ? L"DeskFuse" : label, {px(30), 0, r.right - px(80), r.bottom},
                         fg, 13, FW_SEMIBOLD, DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS);
            drawText(dc, L"菜单", {r.right - px(60), 0, r.right - px(27), r.bottom}, fg, 13, FW_NORMAL);
            SelectObject(dc, GetStockObject(DC_PEN));
            SetDCPenColor(dc, fg);
            const POINT chevron[] = {{r.right - px(24), px(15)}, {r.right - px(20), px(19)},
                                     {r.right - px(16), px(15)}};
            Polyline(dc, chevron, 3);
        } else {
            wchar_t title[32]{};
            GetWindowTextW(item.hwndItem, title, 32);
            drawText(dc, title, r, fg, 13, FW_SEMIBOLD);
        }
        RestoreDC(dc, saved);
    }

    bool canHideControls() const {
        return decoder.hasFrame && !emptyWindows && !pinned && !(application() && viewOnly);
    }

    void revealControls() const {
        if (!menuButton || !fullButton) return;
        ShowWindow(menuButton, SW_SHOWNOACTIVATE);
        ShowWindow(fullButton, SW_SHOWNOACTIVATE);
        if (controlButton) ShowWindow(controlButton, SW_SHOWNOACTIVATE);
        if (closeButton) ShowWindow(closeButton, SW_SHOWNOACTIVATE);
        if (canHideControls()) SetTimer(window, hideControls, 2400, nullptr);
    }

    bool coverMonitor() {
        MONITORINFO monitor{sizeof(MONITORINFO)};
        if (!GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &monitor)) return false;
        const auto& r = monitor.rcMonitor;
        return SetWindowPos(window, HWND_TOP, r.left, r.top, r.right - r.left, r.bottom - r.top,
                            SWP_FRAMECHANGED | SWP_NOACTIVATE);
    }

    void toggleFullScreen() {
        panX = panY = 0;
        if (!fullScreen) {
            if (!GetWindowPlacement(window, &windowedPlacement)) return;
            if (windowedPlacement.showCmd == SW_HIDE) windowedPlacement.showCmd = SW_SHOWNORMAL;
            if (IsZoomed(window)) ShowWindow(window, SW_RESTORE);
            SetWindowLongPtrW(window, GWL_STYLE, (GetWindowLongPtrW(window, GWL_STYLE) & ~WS_OVERLAPPEDWINDOW) | WS_POPUP);
            fullScreen = true;
            if (coverMonitor()) return;
        }
        fullScreen = false;
        SetWindowLongPtrW(window, GWL_STYLE, (GetWindowLongPtrW(window, GWL_STYLE) & ~WS_POPUP) | WS_OVERLAPPEDWINDOW);
        SetWindowPlacement(window, &windowedPlacement);
        SetWindowPos(window, nullptr, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_FRAMECHANGED);
    }

    void send(const char* type, Json::Object values) {
        const auto json = Json(Json::Object{{type, Json(std::move(values))}}).dump();
        Bytes data;
        storeLE32(data, static_cast<std::uint32_t>(json.size() + 1));
        data.push_back(1);
        append(data, json);
        sendFramed(std::move(data));
    }

    void sessionCommand(const char* type) {
        if (session != Uuid{}) send(type, {{"sessionID", uuidString(session)}});
    }

    void releaseControl() {
        heldButtons = 0;
        if (GetCapture() == window) ReleaseCapture();
        if (tracking) sessionCommand("releaseInput");
    }

    void updateTitle() {
        auto label = surfaceTitle;
        if (label.empty()) label = application() ? caption(target.name) : virtualSurface() ? L"虚拟显示器" : L"远程桌面";
        auto peer = caption(target.peerName);
        if (peer.empty()) peer = L"DeskFuse";
        auto title = application() ? label + L" — " + peer : peer + L" — " + label;
        if (receivedSurface && !canControl()) title += L"（仅查看）";
        SetWindowTextW(window, title.c_str());
        if (menuButton) InvalidateRect(menuButton, nullptr, FALSE);
        if (controlButton) {
            EnableWindow(controlButton, allowed);
            SetWindowTextW(controlButton, !allowed ? L"仅查看" : viewOnly ? L"恢复控制" : L"暂停控制");
        }
        if (statusButton) {
            SetWindowTextW(statusButton, emptyWindows ? L"新建或唤起窗口" : L"重新连接");
            ShowWindow(statusButton, !tracking || (emptyWindows && canControl()) ? SW_SHOWNOACTIVATE : SW_HIDE);
        }
    }

    enum Command : UINT {
        enterFull = 1, disconnect, refresh, onlyView, lockScreen, nextDisplay, pinControls, reconnect,
        toggleMenuBar, activateApplication, adaptive, actual, fit, automaticResolution,
        firstResolution, firstDisplay = firstResolution + resolutions.size()
    };

    void showMenu() {
        HMENU menu = CreatePopupMenu();
        if (!menu) return;
        revealControls();
        KillTimer(window, hideControls);
        const auto submenu = [menu](const wchar_t* title) {
            HMENU child = CreatePopupMenu();
            AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(child), title);
            return child;
        };
        const auto checked = [](bool value) { return value ? MF_CHECKED : MF_UNCHECKED; };
        const bool ready = tracking && receivedSurface;
        if (ready && application()) {
            const auto applications = submenu(L"应用窗口");
            const auto disabled = canControl() ? MF_ENABLED : MF_GRAYED;
            if (!windowOnly) AppendMenuW(applications, disabled | checked(menuVisible), toggleMenuBar, L"显示远端菜单栏");
            AppendMenuW(applications, disabled, activateApplication, windowOnly ? L"激活应用窗口" : L"激活或新建窗口");
            for (UINT i = 0; i < appWindows.size(); ++i) {
                AppendMenuW(applications, disabled | checked(appWindows[i].first == activeWindow),
                            firstDisplay + i, appWindows[i].second.c_str());
            }
        }
        if (ready && !displays.empty()) {
            const auto screens = submenu(L"显示器");
            for (UINT i = 0; i < displays.size(); ++i) {
                AppendMenuW(screens, checked(displays[i].first == activeDisplay), firstDisplay + i, displays[i].second.c_str());
            }
            AppendMenuW(menu, displays.size() > 1 ? MF_STRING : MF_GRAYED, nextDisplay, L"切换下一个屏幕");
            AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        }
        if (ready) {
            const auto picture = submenu(L"分辨率");
            if (decoder.hasFrame) {
                const auto current = L"当前  " + std::to_wstring(decoder.width) + L" × " + std::to_wstring(decoder.height);
                AppendMenuW(picture, MF_GRAYED, 0, current.c_str());
                AppendMenuW(picture, MF_SEPARATOR, 0, nullptr);
            }
            AppendMenuW(picture, checked(!fixedQuality), automaticResolution, L"自动（优先高分辨率）");
            for (UINT i = 0; i < resolutions.size(); ++i) {
                const auto flags = checked(fixedQuality == i) | (i == 0 && !supports4K ? MF_GRAYED : MF_ENABLED);
                AppendMenuW(picture, flags, firstResolution + i, resolutions[i].title);
            }
        }
        const auto size = submenu(L"画面缩放");
        AppendMenuW(size, checked(scale() == RemoteViewScale::adaptive), adaptive, L"自适应");
        AppendMenuW(size, checked(scale() == RemoteViewScale::actualSize), actual, L"实际大小 1:1");
        AppendMenuW(size, checked(scale() == RemoteViewScale::fit), fit, L"显示完整画面");
        if (scale() != RemoteViewScale::fit)
            AppendMenuW(size, MF_GRAYED, 0, L"按住 Alt 滚动可平移画面");
        if (ready) {
            const auto security = submenu(L"安全");
            AppendMenuW(security, checked(!canControl()) | (allowed ? 0 : MF_GRAYED), onlyView,
                        application() && canControl() ? L"暂停控制\tCtrl+Alt+Esc" : L"仅查看");
            AppendMenuW(security, canControl() ? MF_STRING : MF_GRAYED, lockScreen, L"锁定远端屏幕");
            AppendMenuW(submenu(L"工具"), MF_STRING, refresh, L"刷新画面");
        }
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, checked(pinned), pinControls, L"固定工具栏");
        AppendMenuW(menu, MF_STRING, enterFull, fullScreen ? L"退出全屏\tAlt+Enter" : L"进入全屏\tAlt+Enter");
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        if (!tracking) AppendMenuW(menu, MF_STRING, reconnect, L"重新连接");
        AppendMenuW(menu, MF_STRING, disconnect, application() ? L"关闭远程窗口\tAlt+F4" : L"退出远控");
        RECT client{};
        GetClientRect(window, &client);
        POINT anchor{client.right / 2, px(50)};
        ClientToScreen(window, &anchor);
        // Let Windows post WM_COMMAND after menu tracking ends, including on disconnect.
        TrackPopupMenu(menu, TPM_CENTERALIGN | TPM_RIGHTBUTTON, anchor.x, anchor.y, 0, window, nullptr);
        DestroyMenu(menu);
    }

    void handleMenu(UINT id) {
        if (id == disconnect) { PostMessageW(window, WM_CLOSE, 0, 0); return; }
        if (id == reconnect && !tracking) { begin(); return; }
        if (id == pinControls) { pinned = !pinned; KillTimer(window, hideControls); revealControls(); return; }
        if (id == enterFull) { toggleFullScreen(); revealControls(); return; }
        if (id >= adaptive && id <= fit) {
            auto& mode = fullScreen ? fullScale : windowScale;
            mode = id == adaptive ? RemoteViewScale::adaptive :
                   id == actual ? RemoteViewScale::actualSize : RemoteViewScale::fit;
            panX = panY = 0;
            InvalidateRect(window, nullptr, FALSE);
            return;
        }
        if (!tracking || !receivedSurface) return;
        if (id == onlyView && allowed) {
            viewOnly = !viewOnly;
            if (viewOnly) releaseControl();
            else if (application()) sessionCommand("focusWindow");
            updateTitle();
            KillTimer(window, hideControls);
            revealControls();
        } else if (id == lockScreen && canControl()) {
            send("systemShortcut", {{"sessionID", uuidString(session)}, {"shortcut", "lockScreen"}});
        } else if (id == refresh) {
            sessionCommand("requestKeyFrame");
        } else if (id == automaticResolution || (id >= firstResolution && id < firstDisplay)) {
            if (id == firstResolution && !supports4K) return;
            const auto previous = effectiveQuality();
            if (id == automaticResolution) fixedQuality.reset();
            else fixedQuality = id - firstResolution;
            updateQualityIfChanged(previous);
        } else if (application() && canControl()) {
            if (id == toggleMenuBar) send("setMenuBarVisible", {{"sessionID", uuidString(session)}, {"visible", !menuVisible}});
            if (id == activateApplication) sessionCommand("activateOrNewWindow");
            if (id >= firstDisplay && id - firstDisplay < appWindows.size()) {
                send("focusAppWindow", {{"sessionID", uuidString(session)}, {"windowID", appWindows[id - firstDisplay].first}});
            }
        } else if ((id == nextDisplay || id >= firstDisplay) && displays.size() > 1) {
            auto index = id - firstDisplay;
            if (id == nextDisplay) {
                const auto it = std::find_if(displays.begin(), displays.end(), [this](const auto& d) { return d.first == activeDisplay; });
                index = it == displays.end() ? 0 : static_cast<UINT>((it - displays.begin() + 1) % displays.size());
            }
            if (index < displays.size() && displays[index].first != activeDisplay) {
                sessionCommand("releaseInput");
                send("switchDisplay", {{"sessionID", uuidString(session)}, {"displayID", displays[index].first}});
            }
        }
    }

    Json::Object virtualGeometry(bool launchApp) const {
        RECT area{};
        if (launchApp) {
            MONITORINFO monitor{sizeof(MONITORINFO)};
            GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &monitor);
            area = monitor.rcWork;
        } else {
            GetClientRect(window, &area);
        }
        const double dpiScale = std::clamp(double(GetDpiForWindow(window)) / 96, 1., 2.);
        const int width = std::clamp(int((area.right - area.left) / dpiScale), 480, 3840);
        const int height = std::clamp(int((area.bottom - area.top) / dpiScale), 320, 3840);
        return {{"sessionID", uuidString(session)}, {"scaleFactor", dpiScale},
                {launchApp ? "clientMaxWidth" : "width", width}, {launchApp ? "clientMaxHeight" : "height", height}};
    }

    void begin() {
        displays.clear();
        surfaceTitle.clear();
        emptyWindows = false;
        decoder.reset(); session = {}; request = randomUuid();
        allowed = receivedSurface = false; heldButtons = 0; tracking = needKeyFrame = true;
        lastKeyFrameRequestMs = 0; lastMouseMoveSentMs = 0;
        paused = false;
        status = application() ? L"正在准备远程应用窗口…" : L"正在连接远程桌面…";
        updateTitle();
        revealControls();
        SetTimer(window, 1, application() ? 30000 : 15000, nullptr);
        InvalidateRect(window, nullptr, FALSE);
        if (!virtualSurface()) {
            send("listDisplays", {{"requestID", uuidString(request)}});
            return;
        }
        session = randomUuid();
        auto values = virtualGeometry(application());
        values["quality"] = resolutions[effectiveQuality()].wire;
        if (application()) {
            values["appID"] = target.appID;
            if (!target.bundleIdentifier.empty()) values["bundleIdentifier"] = target.bundleIdentifier;
            values["showsMenuBar"] = menuVisible;
            send("startApplication", std::move(values));
        } else {
            send("startVirtualDesktop", std::move(values));
        }
    }

    void end(std::wstring message, bool notify) {
        if (tracking && notify) {
            sessionCommand("releaseInput"); sessionCommand("stop");
        }
        tracking = allowed = receivedSurface = supports4K = emptyWindows = false; heldButtons = 0;
        if (GetCapture() == window) ReleaseCapture();
        decoder.reset(); session = {};
        status = std::move(message);
        if (window) {
            KillTimer(window, 1);
            KillTimer(window, 2);
            KillTimer(window, hideControls);
            if (!status.empty()) {
                updateTint(nullptr);
                updateTitle();
                revealControls();
                InvalidateRect(window, nullptr, FALSE);
            }
        }
    }

    void control(std::span<const std::uint8_t> body) {
        const auto json = Json::parse(std::string(body.begin(), body.end()));
        if (!json) throw WireError("无法读取桌面会话消息");
        if (const auto* list = json->find("displays"); list && session == Uuid{}) {
            if (parseUuid(field(*list, "requestID")) != request) return;
            const auto* items = list->find("items");
            const Json* selected = nullptr;
            if (items && items->isArray()) {
                for (const auto& display : items->asArray()) {
                    const auto* id = display.find("displayID");
                    if (!id || !id->isInteger() || flag(display, "isVirtual")) continue;
                    if (flag(display, "isMain")) mainDisplay = id->asU32();
                    if (target.display ? id->asU32() == *target.display : (!selected || flag(display, "isMain"))) selected = &display;
                    auto name = wide(field(display, "name"));
                    std::replace_if(name.begin(), name.end(), [](wchar_t c) { return c < 32 || c == L'&'; }, L' ');
                    displays.emplace_back(id->asU32(), L"显示器 " + std::to_wstring(displays.size() + 1) + L"  " + name);
                }
            }
            if (!selected) { end(L"所选显示器已不可用，请刷新屏幕列表。", true); return; }
            session = randomUuid();
            activeDisplay = selected->find("displayID")->asU32();
            send("startDesktop", {{"sessionID", uuidString(session)}, {"displayID", activeDisplay},
                                  {"quality", resolutions[effectiveQuality()].wire}});
        } else if (const auto* surface = json->find("surface")) {
            const auto* metadata = surface->find("_0");
            if (metadata && parseUuid(field(*metadata, "sessionID")) == session && field(*metadata, "kind") == (application() ? "application" : "desktop")) {
                if (application()) {
                    updateTint(metadata->find("titlebarTint"));
                    windowOnly = !flag(*metadata, "isVirtualDisplay") && !flag(*metadata, "hasMenuBar");
                    menuVisible = flag(*metadata, "showsMenuBar");
                    const bool empty = field(*metadata, "applicationState") == "emptyWindows";
                    if (empty != emptyWindows) {
                        emptyWindows = empty;
                        if (empty) {
                            releaseControl();
                            KillTimer(window, 1);
                            KillTimer(window, hideControls);
                        } else if (!decoder.hasFrame) {
                            SetTimer(window, 1, 30000, nullptr);
                        }
                        revealControls();
                        InvalidateRect(window, nullptr, FALSE);
                    }
                    if (const auto* id = metadata->find("windowID"); id && id->isInteger()) activeWindow = id->asU32();
                    if (const auto* windows = metadata->find("availableWindows"); windows && windows->isArray()) {
                        appWindows.clear();
                        for (const auto& item : windows->asArray()) {
                            const auto* id = item.find("windowID");
                            if (!id || !id->isInteger() || appWindows.size() >= 128) continue;
                            auto title = wide(field(item, "title").substr(0, 256));
                            std::replace_if(title.begin(), title.end(), [](wchar_t c) { return c < 32 || c == L'&'; }, L' ');
                            appWindows.emplace_back(id->asU32(), title.empty() ? L"未命名窗口" : title);
                        }
                    }
                }
                const bool firstSurface = !receivedSurface;
                surfaceTitle = caption(field(*metadata, "title"));
                if (application() || !virtualSurface()) {
                    const auto* width = metadata->find("logicalWidth");
                    const auto* height = metadata->find("logicalHeight");
                    if (width && height && width->isNumber() && height->isNumber()) {
                        // Follow a corrected host layout, but ignore quality-only updates.
                        const auto size = std::pair{width->asDouble(), height->asDouble()};
                        if (firstSurface || size != surfaceSize) fitWindow(size.first, size.second);
                        surfaceSize = size;
                    }
                }
                const auto previousQuality = effectiveQuality();
                supports4K = flag(*metadata, "supports4K");
                if (!supports4K && fixedQuality == 0u) fixedQuality.reset();
                updateQualityIfChanged(previousQuality);
                const bool wasAllowed = allowed;
                allowed = flag(*metadata, "inputPermitted"); receivedSurface = true;
                if (wasAllowed && !allowed) releaseControl();
                if (firstSurface) sessionCommand("requestKeyFrame");
                if (const auto* id = metadata->find("displayID"); id && id->isInteger()) activeDisplay = id->asU32();
                updateTitle();
            }
        } else if (const auto* dragged = json->find("appWindowDragged"); dragged && application() &&
                   parseUuid(field(*dragged, "sessionID")) == session && canControl() &&
                   !fullScreen && heldButtons == 1 && GetCapture() == window && (GetKeyState(VK_LBUTTON) < 0)) {
            // The host has restored the app's position. Continue this left drag on the local window.
            POINT pt{};
            if (GetCursorPos(&pt)) {
                ReleaseCapture();
                PostMessageW(window, WM_NCLBUTTONDOWN, HTCAPTION, MAKELPARAM(pt.x, pt.y));
            }
        } else if (const auto* failure = json->find("failure")) {
            const auto failed = parseUuid(field(*failure, "sessionID"));
            if (failed == request || failed == session) {
                auto message = wide(field(*failure, "message"));
                end(message.empty() ? L"对端无法开启远程窗口。" : std::move(message), true);
            }
        } else if (const auto* stopping = json->find("stop"); stopping && parseUuid(field(*stopping, "sessionID")) == session) {
            end(L"对端已结束会话。", true);
        }
    }

    void video(std::span<const std::uint8_t> body) {
        if (!receivedSurface || body.size() < 56 || !std::equal(session.begin(), session.end(), body.begin())) return;
        const auto* data = body.data();
        const bool key = (data[17] & 1) != 0;
        const auto sequence = loadLE64(data + 22);
        const auto width = loadLE16(data + 18), height = loadLE16(data + 20);
        const auto vps = loadLE16(data + 46), sps = loadLE16(data + 48), pps = loadLE16(data + 50);
        const auto length = loadLE32(data + 52);
        if (data[16] != 1 || !validRemoteFrameSize(width, height) || vps ||
            (key && (!sps || !pps)) || length > 3 * 1024 * 1024 || body.size() != 56u + sps + pps + length)
            throw WireError("Mac 桌面视频格式无效");
        if (!key && (needKeyFrame || sequence != lastSequence + 1)) {
            const auto now = GetTickCount64();
            if (!needKeyFrame || now - lastKeyFrameRequestMs >= 500) {
                lastKeyFrameRequestMs = now;
                sessionCommand("requestKeyFrame");
            }
            needKeyFrame = true;
            return;
        }
        if (needKeyFrame) decoder.reset();
        needKeyFrame = false;
        lastSequence = sequence;
        encodedBuffer.clear();
        encodedBuffer.reserve(length + sps + pps + 16);
        constexpr std::array<std::uint8_t, 4> start{0, 0, 0, 1};
        const auto nal = [&](std::span<const std::uint8_t> bytes) {
            append(encodedBuffer, start);
            append(encodedBuffer, bytes);
        };
        if (sps) nal(body.subspan(56, sps));
        if (pps) nal(body.subspan(56 + sps, pps));
        auto avcc = body.subspan(56 + sps + pps);
        while (!avcc.empty()) {
            if (avcc.size() < 4) throw WireError("视频数据不完整");
            const auto size = (std::uint32_t(avcc[0]) << 24) | (std::uint32_t(avcc[1]) << 16) |
                              (std::uint32_t(avcc[2]) << 8) | std::uint32_t(avcc[3]);
            if (size == 0 || size > avcc.size() - 4) throw WireError("视频数据长度无效");
            nal(avcc.subspan(4, size)); avcc = avcc.subspan(4 + size);
        }
        if (encodedBuffer.empty()) return;
        const auto nanos = static_cast<std::int64_t>(loadLE64(data + 30));
        if (width != decoder.width || height != decoder.height) panX = panY = 0;
        const bool waiting = !decoder.hasFrame;
        decoder.feed(encodedBuffer, width, height, key, std::max<std::int64_t>(nanos, 0) / 100);
        if (decoder.hasFrame) {
            if (waiting) {
                KillTimer(window, 1);
                revealControls();
                if (menuButton) InvalidateRect(menuButton, nullptr, FALSE);
            }
            if (!emptyWindows) InvalidateRect(window, nullptr, FALSE);
        }
    }

    RECT picture() const {
        RECT client{};
        GetClientRect(window, &client);
        const auto rect = remotePictureRect(client.right, client.bottom, decoder.width, decoder.height, scale(), panX, panY);
        return {rect.left, rect.top, rect.right, rect.bottom};
    }

    void mouse(UINT message, LPARAM param, WPARAM wheel = 0) {
        if (!tracking || !decoder.hasFrame || emptyWindows) {
            if (heldButtons) releaseControl();
            return;
        }
        // Wheel messages can be routed to the focused viewer even above a child button.
        const bool scroll = message == WM_MOUSEWHEEL || message == WM_MOUSEHWHEEL;
        POINT point{GET_X_LPARAM(param), GET_Y_LPARAM(param)};
        if (scroll) {
            if (IsChild(window, WindowFromPoint(point))) return;
            ScreenToClient(window, &point);
        }
        // Panning is local and is also available in view-only sessions.
        if (scale() != RemoteViewScale::fit && scroll && GetKeyState(VK_MENU) < 0) {
            RECT client{};
            GetClientRect(window, &client);
            const auto rect = picture();
            const int x = rect.right - rect.left - client.right, y = rect.bottom - rect.top - client.bottom;
            const bool horizontal = x > 0 && (y <= 0 || message == WM_MOUSEHWHEEL || GetKeyState(VK_SHIFT) < 0);
            const int overflow = horizontal ? x : y;
            int& picturePan = horizontal ? panX : panY;
            if (overflow > 0) {
                const int delta = GET_WHEEL_DELTA_WPARAM(wheel) * (message == WM_MOUSEHWHEEL ? -1 : 1);
                picturePan = std::clamp(picturePan + delta, overflow / 2 - overflow, overflow / 2);
                InvalidateRect(window, nullptr, FALSE);
                return;
            }
        }
        if (!canControl()) return;
        if (application() && !trackingLeave) {
            TRACKMOUSEEVENT leave{sizeof(leave), TME_LEAVE, window, 0};
            trackingLeave = TrackMouseEvent(&leave) != FALSE;
        }
        if (message == WM_MOUSEMOVE) {
            const auto now = GetTickCount64();
            if (now - lastMouseMoveSentMs < 8) return;
            lastMouseMoveSentMs = now;
        }
        const auto rect = picture();
        if (rect.right == rect.left || rect.bottom == rect.top) {
            if (heldButtons) releaseControl();
            return;
        }
        const bool outside = !PtInRect(&rect, point);
        if (!heldButtons && outside) return;
        const auto x = std::clamp(double(point.x - rect.left) / (rect.right - rect.left), 0.0, 1.0);
        const auto y = std::clamp(double(point.y - rect.top) / (rect.bottom - rect.top), 0.0, 1.0);
        Json::Object event{{"x", x}, {"y", y}, {"modifiers", modifiers()}};
        if (scroll) {
            const auto delta = double(GET_WHEEL_DELTA_WPARAM(wheel)) / WHEEL_DELTA;
            event.emplace("deltaX", message == WM_MOUSEHWHEEL ? -delta : 0.0);
            event.emplace("deltaY", message == WM_MOUSEWHEEL ? delta : 0.0);
            event.emplace("continuous", false); event.emplace("scrollPhase", 0); event.emplace("momentumPhase", 0);
        } else {
            const bool move = message == WM_MOUSEMOVE;
            const bool up = message == WM_LBUTTONUP || message == WM_RBUTTONUP || message == WM_MBUTTONUP;
            const bool twice = message == WM_LBUTTONDBLCLK || message == WM_RBUTTONDBLCLK || message == WM_MBUTTONDBLCLK;
            const int which = move ? (heldButtons ? std::countr_zero(heldButtons) : 0)
                                   : (message >= WM_MBUTTONDOWN ? 2 : message >= WM_RBUTTONDOWN ? 1 : 0);
            const unsigned mask = 1u << which;
            event.emplace("action", move ? (heldButtons ? 3 : 0) : (up ? 2 : 1));
            event.emplace("button", which); event.emplace("clickCount", twice ? 2 : 1);
            if (!move && !up) { SetFocus(window); heldButtons |= mask; SetCapture(window); }
            if (up) {
                if (!(heldButtons & mask)) return;
                heldButtons &= ~mask;
                if (!heldButtons && GetCapture() == window) ReleaseCapture();
            }
        }
        send(scroll ? "scroll" : "mouse", {{"sessionID", uuidString(session)}, {"event", std::move(event)}});
        if (application() && outside && !heldButtons) releaseControl();
    }

    LRESULT dispatch(UINT message, WPARAM key, LPARAM param) {
        switch (message) {
            case WM_SYSCOMMAND:
                if ((key & 0xfff0) == menuCommand) { showMenu(); return 0; }
                break;
            case WM_ENTERMENULOOP:
                releaseControl();
                return 0;
            case WM_EXITMENULOOP: revealControls(); return 0;
            case WM_COMMAND:
                if (param) {
                    if (HIWORD(key) != BN_CLICKED) return 0;
                    const auto control = reinterpret_cast<HWND>(param);
                    SetFocus(window);
                    if (control == menuButton) showMenu();
                    else if (control == fullButton) handleMenu(enterFull);
                    else if (control == controlButton) handleMenu(onlyView);
                    else if (control == closeButton) handleMenu(disconnect);
                    else if (control == statusButton) handleMenu(emptyWindows ? activateApplication : reconnect);
                } else handleMenu(LOWORD(key));
                return 0;
            case WM_DRAWITEM: {
                const auto& item = *reinterpret_cast<const DRAWITEMSTRUCT*>(param);
                if (item.CtlType != ODT_BUTTON) break;
                drawButton(item);
                return TRUE;
            }
            case WM_SETTINGCHANGE: case WM_THEMECHANGED: case WM_SYSCOLORCHANGE:
                applyTheme();
                break;
            case WM_DPICHANGED: {
                const auto& r = *reinterpret_cast<const RECT*>(param);
                if (fullScreen) coverMonitor();
                else SetWindowPos(window, nullptr, r.left, r.top, r.right - r.left, r.bottom - r.top,
                                  SWP_NOZORDER | SWP_NOACTIVATE);
                layoutControls();
                return 0;
            }
            case WM_GETMINMAXINFO: {
                auto& info = *reinterpret_cast<MINMAXINFO*>(param);
                if (!fullScreen) info.ptMinTrackSize = {px(360), px(320)};
                return 0;
            }
            case WM_ENTERSIZEMOVE: userSized = true; break;
            case WM_ERASEBKGND: return 1;
            case WM_SIZE:
                panX = panY = 0;
                if (key != SIZE_MINIMIZED) {
                    layoutControls();
                    if (fullButton) SetWindowTextW(fullButton, fullScreen ? L"退出全屏" : L"全屏");
                }
                if (tracking && receivedSurface) {
                    if (paused != (key == SIZE_MINIMIZED)) {
                        paused = !paused;
                        if (paused) releaseControl();
                        send("setStreamPaused", {{"sessionID", uuidString(session)}, {"paused", paused}});
                        if (!paused) sessionCommand("requestKeyFrame");
                    }
                    if (virtualSurface() && !paused && !fittingSurface) SetTimer(window, 2, 240, nullptr);
                }
                InvalidateRect(window, nullptr, FALSE);
                return 0;
            case WM_SETFOCUS:
                // Returning from a local toolbar button should not activate the app on the host.
                if (application() && canControl() && !IsChild(window, reinterpret_cast<HWND>(key)))
                    sessionCommand("focusWindow");
                break;
            case WM_DISPLAYCHANGE:
                if (fullScreen && !coverMonitor()) toggleFullScreen();
                break;
            case WM_TIMER:
                if (key == hideControls) {
                    POINT pt{};
                    GetCursorPos(&pt);
                    if (GetCapture() || IsChild(window, WindowFromPoint(pt))) return 0;
                    KillTimer(window, hideControls);
                    if (canHideControls()) {
                        if (IsChild(window, GetFocus())) SetFocus(window);
                        ShowWindow(menuButton, SW_HIDE);
                        ShowWindow(fullButton, SW_HIDE);
                        if (controlButton) ShowWindow(controlButton, SW_HIDE);
                        if (closeButton) ShowWindow(closeButton, SW_HIDE);
                    }
                } else if (key == 2) {
                    KillTimer(window, 2);
                    if (tracking && receivedSurface && !paused && virtualSurface())
                        send("resizeVirtualDisplay", virtualGeometry(false));
                } else if (key == 1 && tracking && !decoder.hasFrame && !emptyWindows) {
                    end(L"对端未返回画面，请检查连接及屏幕录制权限。", true);
                }
                return 0;
            case WM_CLOSE: end(L"", true); DestroyWindow(window); return 0;
            case WM_KILLFOCUS:
                handlingFullScreenKey = false;
                releaseControl();
                return 0;
            case WM_CANCELMODE:
                if (heldButtons) releaseControl();
                break;
            case WM_CAPTURECHANGED:
                if (heldButtons && tracking) sessionCommand("releaseInput");
                heldButtons = 0;
                return 0;
            case WM_PAINT: {
                PAINTSTRUCT paint{};
                auto dc = BeginPaint(window, &paint);
                RECT client{}; GetClientRect(window, &client);
                auto black = static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
                if (!decoder.hasFrame || !decoder.dibDc || emptyWindows) {
                    drawStatus(dc, client);
                } else {
                    const auto rect = picture();
                    // Fill only letterbox/pillarbox margins outside the video rect (no full-screen flash).
                    if (rect.top > client.top) {
                        RECT topBar{client.left, client.top, client.right, rect.top};
                        FillRect(dc, &topBar, black);
                    }
                    if (rect.bottom < client.bottom) {
                        RECT bottomBar{client.left, rect.bottom, client.right, client.bottom};
                        FillRect(dc, &bottomBar, black);
                    }
                    if (rect.left > client.left) {
                        RECT leftBar{client.left, rect.top, rect.left, rect.bottom};
                        FillRect(dc, &leftBar, black);
                    }
                    if (rect.right < client.right) {
                        RECT rightBar{rect.right, rect.top, client.right, rect.bottom};
                        FillRect(dc, &rightBar, black);
                    }
                    const int dstW = rect.right - rect.left;
                    const int dstH = rect.bottom - rect.top;
                    if (dstW == static_cast<int>(decoder.width) && dstH == static_cast<int>(decoder.height)) {
                        BitBlt(dc, rect.left, rect.top, dstW, dstH, decoder.dibDc, 0, 0, SRCCOPY);
                    } else if (dstW > 0 && dstH > 0) {
                        SetStretchBltMode(dc, COLORONCOLOR);
                        StretchBlt(dc, rect.left, rect.top, dstW, dstH, decoder.dibDc, 0, 0,
                                   static_cast<int>(decoder.width), static_cast<int>(decoder.height), SRCCOPY);
                    }
                }
                EndPaint(window, &paint); return 0;
            }
            case WM_MOUSELEAVE:
                trackingLeave = false;
                if (application() && !heldButtons && canControl()) releaseControl();
                return 0;
            case WM_MOUSEMOVE:
                if (!heldButtons && GET_Y_LPARAM(param) < px(application() ? 44 : 8) && !IsWindowVisible(menuButton))
                    revealControls();
                [[fallthrough]];
            case WM_LBUTTONDOWN: case WM_LBUTTONUP: case WM_LBUTTONDBLCLK:
            case WM_RBUTTONDOWN: case WM_RBUTTONUP: case WM_RBUTTONDBLCLK:
            case WM_MBUTTONDOWN: case WM_MBUTTONUP: case WM_MBUTTONDBLCLK:
            case WM_MOUSEWHEEL: case WM_MOUSEHWHEEL: mouse(message, param, key); return 0;
            case WM_KEYDOWN: case WM_KEYUP: case WM_SYSKEYDOWN: case WM_SYSKEYUP:
                if (application() && key == VK_ESCAPE && GetKeyState(VK_CONTROL) < 0 && GetKeyState(VK_MENU) < 0) {
                    if (canControl() && (message == WM_KEYDOWN || message == WM_SYSKEYDOWN)) handleMenu(onlyView);
                    return 0;
                }
                if (key == 'M' && message == WM_SYSKEYDOWN && (param & (1 << 29))) {
                    if (!(param & (1 << 30))) showMenu();
                    return 0;
                }
                if (key == VK_RETURN) {
                    if (message == WM_SYSKEYDOWN && (param & (1 << 29)) && !(param & (1 << 30))) {
                        handlingFullScreenKey = true;
                        handleMenu(enterFull);
                        return 0;
                    }
                    if (handlingFullScreenKey) {
                        if (message == WM_KEYUP || message == WM_SYSKEYUP) handlingFullScreenKey = false;
                        return 0;
                    }
                }
                if (key == VK_F4 && (param & (1 << 29))) break;
                if (canControl() && decoder.hasFrame && !emptyWindows) {
                    if (const auto code = macKey(key, param)) {
                        const bool up = message == WM_KEYUP || message == WM_SYSKEYUP;
                        const bool modifier = key == VK_SHIFT || key == VK_CONTROL || key == VK_MENU ||
                                              key == VK_LWIN || key == VK_RWIN || key == VK_CAPITAL;
                        send("key", {{"sessionID", uuidString(session)}, {"event", Json::Object{
                            {"keyCode", *code}, {"action", modifier ? 2 : (up ? 1 : 0)},
                            {"isRepeat", !modifier && !up && (param & (1 << 30)) != 0}, {"modifiers", modifiers()}}}});
                    }
                    return 0;
                }
                break;
        }
        return DefWindowProcW(window, message, key, param);
    }

    static LRESULT CALLBACK proc(HWND handle, UINT message, WPARAM key, LPARAM param) {
        auto* self = reinterpret_cast<Impl*>(GetWindowLongPtrW(handle, GWLP_USERDATA));
        if (message == WM_NCCREATE) {
            self = static_cast<Impl*>(reinterpret_cast<CREATESTRUCTW*>(param)->lpCreateParams);
            self->window = handle; SetWindowLongPtrW(handle, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
        }
        if (!self) return DefWindowProcW(handle, message, key, param);
        if (message == WM_NCDESTROY) {
            self->fullScreen = false;
            self->window = nullptr; SetWindowLongPtrW(handle, GWLP_USERDATA, 0);
            return DefWindowProcW(handle, message, key, param);
        }
        return self->dispatch(message, key, param);
    }
};

RemoteViewWindow::RemoteViewWindow(HWND owner, RemoteTarget target, std::function<void(Bytes)> send)
    : impl_(std::make_unique<Impl>(owner, std::move(target), std::move(send))) {}

RemoteViewWindow::~RemoteViewWindow() {
    if (impl_->window) { impl_->end(L"", true); DestroyWindow(impl_->window); }
}

void RemoteViewWindow::show(bool enterFullScreen) {
    auto& view = *impl_;
    if (!view.window) {
        const auto instance = GetModuleHandleW(nullptr);
        WNDCLASSW cls{};
        cls.style = CS_DBLCLKS; cls.lpfnWndProc = Impl::proc; cls.hInstance = instance;
        cls.hCursor = LoadCursorW(nullptr, IDC_ARROW); cls.lpszClassName = className;
        RegisterClassW(&cls);
        RECT owner{};
        GetWindowRect(view.owner, &owner);
        if (!CreateWindowExW(0, className, L"DeskFuse", WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN,
                             owner.left, owner.top, 640, 400, view.owner, nullptr, instance, &view)) {
            return;
        }
        for (const auto kind : {ICON_SMALL, ICON_BIG}) {
            if (auto icon = SendMessageW(view.owner, WM_GETICON, kind, 0))
                SendMessageW(view.window, WM_SETICON, kind, icon);
        }
        const auto button = [&](const wchar_t* title, UINT_PTR id) {
            return CreateWindowExW(0, L"BUTTON", title, WS_CHILD | BS_OWNERDRAW, 0, 0, 1, 1,
                                   view.window, reinterpret_cast<HMENU>(id), instance, nullptr);
        };
        view.menuButton = button(L"远控菜单 (Alt+M)", Impl::menuCommand);
        view.fullButton = button(L"全屏", Impl::enterFull);
        if (view.application()) {
            view.controlButton = button(L"暂停控制", Impl::onlyView);
            view.closeButton = button(L"关闭", Impl::disconnect);
        }
        view.statusButton = button(L"重新连接", Impl::reconnect);
        view.applyTheme();
        view.fitWindow(1088, 680);
        view.layoutControls();
        if (auto menu = GetSystemMenu(view.window, FALSE)) {
            InsertMenuW(menu, 0, MF_BYPOSITION | MF_STRING, Impl::menuCommand, L"远控菜单\tAlt+M");
            InsertMenuW(menu, 1, MF_BYPOSITION | MF_SEPARATOR, 0, nullptr);
        }
    }
    if (IsIconic(view.window)) ShowWindow(view.window, SW_RESTORE);
    if (enterFullScreen && !view.fullScreen) view.toggleFullScreen();
    ShowWindow(view.window, SW_SHOW);
    SetForegroundWindow(view.window);
    if (!view.tracking) view.begin();
    else view.revealControls();
}

bool RemoteViewWindow::alive() const { return impl_->window != nullptr; }

const std::string& RemoteViewWindow::appID() const { return impl_->target.appID; }

std::optional<std::uint32_t> RemoteViewWindow::displayID() const {
    if (impl_->virtualSurface()) return {};
    if (impl_->receivedSurface) return impl_->activeDisplay;
    return impl_->target.display;
}

bool RemoteViewWindow::matches(const RemoteTarget& target) const {
    if (target.kind == RemoteTarget::Kind::desktop && !impl_->virtualSurface() && impl_->receivedSurface) {
        if (target.display) return *target.display == impl_->activeDisplay;
        return impl_->activeDisplay == impl_->mainDisplay;
    }
    return impl_->target.matches(target);
}

// Engine::receiveLinkRemoteBytes emits one complete record. Check session before decoding
// so unrelated windows never allocate a second copy of a video frame.
void RemoteViewWindow::receive(const Bytes& framed) {
    auto& view = *impl_;
    if (!view.tracking || framed.size() < 6 || framed.size() > maxRecord + 4 || loadLE32(framed.data()) != framed.size() - 4) return;
    try {
        const auto body = std::span<const std::uint8_t>(framed).subspan(5);
        if (framed[4] == 1) view.control(body);
        else if (framed[4] == 2) view.video(body);
    } catch (const std::exception& error) { view.end(wide(error.what()), true); }
}

void RemoteViewWindow::disconnected() {
    if (impl_->tracking) impl_->end(L"远程桌面连接已关闭。请从主窗口重新打开。", false);
}
}  // namespace dfw
