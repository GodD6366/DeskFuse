// Win32 implementation of the platform boundary: eager clipboard snapshots,
// DIB/PNG conversion through WIC, and SendInput-based keyboard/mouse injection.
#include <winsock2.h>
#include <objbase.h>
#include <combaseapi.h>
#include <windows.h>
#include <physicalmonitorenumerationapi.h>
#include <highlevelmonitorconfigurationapi.h>
#include <wbemidl.h>
#include <shellapi.h>
#include <shlobj.h>
#include <wincodec.h>
#include <wlanapi.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <future>
#include <thread>
#include <chrono>
#include <condition_variable>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <limits>
#include <map>
#include <mutex>
#include <optional>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "app/clipboard_format.hpp"
#include "app/screen_layout.hpp"
#include "common/crypto.hpp"
#include "platform/platform.hpp"
#include "platform/file_drag_win.hpp"

namespace dfw {
namespace {

template <typename T>
class ComPtr {
  public:
    ComPtr() = default;
    ~ComPtr() { reset(); }
    ComPtr(const ComPtr&) = delete;
    ComPtr& operator=(const ComPtr&) = delete;
    ComPtr(ComPtr&& other) noexcept : ptr_(other.ptr_) { other.ptr_ = nullptr; }
    ComPtr& operator=(ComPtr&& other) noexcept {
        if (this != &other) {
            reset();
            ptr_ = other.ptr_;
            other.ptr_ = nullptr;
        }
        return *this;
    }
    T** put() {
        reset();
        return &ptr_;
    }
    T* get() const { return ptr_; }
    T* operator->() const { return ptr_; }
    explicit operator bool() const { return ptr_ != nullptr; }
    void reset() {
        if (ptr_) {
            ptr_->Release();
            ptr_ = nullptr;
        }
    }

  private:
    T* ptr_ = nullptr;
};

std::wstring utf8ToWide(const std::string& value) {
    if (value.empty()) return {};
    const int length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
                                           static_cast<int>(value.size()), nullptr, 0);
    if (length <= 0) return {};
    std::wstring out(static_cast<std::size_t>(length), L'\0');
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
                        static_cast<int>(value.size()), out.data(), length);
    return out;
}

std::string wideToUtf8(const std::wstring& value) {
    if (value.empty()) return {};
    const int length = WideCharToMultiByte(CP_UTF8, 0, value.data(),
                                           static_cast<int>(value.size()), nullptr, 0, nullptr, nullptr);
    if (length <= 0) return {};
    std::string out(static_cast<std::size_t>(length), '\0');
    WideCharToMultiByte(CP_UTF8, 0, value.data(), static_cast<int>(value.size()),
                        out.data(), length, nullptr, nullptr);
    return out;
}

void ensureCom() {
    thread_local bool initialized = false;
    if (!initialized) {
        const auto result = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
        initialized = result == S_OK || result == S_FALSE || result == RPC_E_CHANGED_MODE;
    }
}

ComPtr<IWICImagingFactory> wicFactory() {
    ensureCom();
    ComPtr<IWICImagingFactory> factory;
    CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
                     IID_PPV_ARGS(factory.put()));
    return factory;
}

Bytes encodePngFromBgra(IWICImagingFactory* factory, std::span<const std::uint8_t> bgra,
                        UINT width, UINT height) {
    if (!factory || width == 0 || height == 0 || width > kClipboardMaxImageDimension ||
        height > kClipboardMaxImageDimension ||
        static_cast<std::uint64_t>(width) * height > kClipboardMaxImagePixels)
        return {};
    const std::uint64_t expectedBytes = static_cast<std::uint64_t>(width) * height * 4ULL;
    if (bgra.size() < expectedBytes || expectedBytes > std::numeric_limits<UINT>::max()) return {};
    ComPtr<IWICBitmap> bitmap;
    const UINT stride = width * 4;
    if (FAILED(factory->CreateBitmapFromMemory(width, height, GUID_WICPixelFormat32bppBGRA,
                                               stride, static_cast<UINT>(expectedBytes),
                                               const_cast<BYTE*>(bgra.data()), bitmap.put())))
        return {};
    ComPtr<IStream> stream;
    if (FAILED(CreateStreamOnHGlobal(nullptr, TRUE, stream.put()))) return {};
    ComPtr<IWICBitmapEncoder> encoder;
    if (FAILED(factory->CreateEncoder(GUID_ContainerFormatPng, nullptr, encoder.put()))) return {};
    if (FAILED(encoder->Initialize(stream.get(), WICBitmapEncoderNoCache))) return {};
    ComPtr<IWICBitmapFrameEncode> frame;
    ComPtr<IPropertyBag2> properties;
    if (FAILED(encoder->CreateNewFrame(frame.put(), properties.put()))) return {};
    if (FAILED(frame->Initialize(properties.get()))) return {};
    if (FAILED(frame->SetSize(width, height))) return {};
    WICPixelFormatGUID format = GUID_WICPixelFormat32bppBGRA;
    if (FAILED(frame->SetPixelFormat(&format))) return {};
    if (FAILED(frame->WriteSource(bitmap.get(), nullptr))) return {};
    if (FAILED(frame->Commit())) return {};
    if (FAILED(encoder->Commit())) return {};
    HGLOBAL memory = nullptr;
    if (FAILED(GetHGlobalFromStream(stream.get(), &memory)) || !memory) return {};
    const SIZE_T size = GlobalSize(memory);
    auto* data = static_cast<const std::uint8_t*>(GlobalLock(memory));
    if (!data) return {};
    Bytes out(data, data + size);
    GlobalUnlock(memory);
    return out;
}

std::wstring resolveWallpaperPath() {
    wchar_t path[MAX_PATH * 2]{};
    if (SystemParametersInfoW(SPI_GETDESKWALLPAPER, static_cast<UINT>(std::size(path)), path, 0) &&
        path[0] != L'\0') {
        std::error_code ec;
        if (std::filesystem::is_regular_file(std::filesystem::path(path), ec)) {
            return std::wstring(path);
        }
    }
    wchar_t appData[MAX_PATH * 2]{};
    if (GetEnvironmentVariableW(L"APPDATA", appData, static_cast<DWORD>(std::size(appData))) > 0) {
        std::filesystem::path transcoded =
            std::filesystem::path(appData) / L"Microsoft" / L"Windows" / L"Themes" / L"TranscodedWallpaper";
        std::error_code ec;
        if (std::filesystem::is_regular_file(transcoded, ec)) {
            return transcoded.wstring();
        }
    }
    return {};
}

Bytes encodeWallpaperJpeg(const std::wstring& path) {
    if (path.empty()) return {};
    auto factory = wicFactory();
    if (!factory) return {};
    ComPtr<IWICBitmapDecoder> decoder;
    if (FAILED(factory->CreateDecoderFromFilename(path.c_str(), nullptr, GENERIC_READ,
                                                  WICDecodeMetadataCacheOnDemand, decoder.put()))) {
        return {};
    }
    ComPtr<IWICBitmapFrameDecode> sourceFrame;
    if (FAILED(decoder->GetFrame(0, sourceFrame.put()))) return {};
    UINT srcW = 0, srcH = 0;
    if (FAILED(sourceFrame->GetSize(&srcW, &srcH)) || srcW == 0 || srcH == 0) return {};

    constexpr double maxW = 480.0;
    constexpr double maxH = 300.0;
    const double ratio = std::min(1.0, std::min(maxW / static_cast<double>(srcW),
                                                maxH / static_cast<double>(srcH)));
    const UINT dstW = std::max<UINT>(1, static_cast<UINT>(std::lround(srcW * ratio)));
    const UINT dstH = std::max<UINT>(1, static_cast<UINT>(std::lround(srcH * ratio)));

    ComPtr<IWICBitmapScaler> scaler;
    if (FAILED(factory->CreateBitmapScaler(scaler.put()))) return {};
    if (FAILED(scaler->Initialize(sourceFrame.get(), dstW, dstH, WICBitmapInterpolationModeFant)))
        return {};

    ComPtr<IWICFormatConverter> converter;
    if (FAILED(factory->CreateFormatConverter(converter.put()))) return {};
    if (FAILED(converter->Initialize(scaler.get(), GUID_WICPixelFormat24bppBGR,
                                     WICBitmapDitherTypeNone, nullptr, 0.0,
                                     WICBitmapPaletteTypeCustom))) {
        return {};
    }

    auto encodeWithQuality = [&](float quality) -> Bytes {
        ComPtr<IStream> stream;
        if (FAILED(CreateStreamOnHGlobal(nullptr, TRUE, stream.put()))) return {};
        ComPtr<IWICBitmapEncoder> encoder;
        if (FAILED(factory->CreateEncoder(GUID_ContainerFormatJpeg, nullptr, encoder.put()))) return {};
        if (FAILED(encoder->Initialize(stream.get(), WICBitmapEncoderNoCache))) return {};
        ComPtr<IWICBitmapFrameEncode> frame;
        ComPtr<IPropertyBag2> props;
        if (FAILED(encoder->CreateNewFrame(frame.put(), props.put()))) return {};
        if (props) {
            PROPBAG2 option{};
            wchar_t optName[] = L"ImageQuality";
            option.pstrName = optName;
            VARIANT value{};
            value.vt = VT_R4;
            value.fltVal = quality;
            props->Write(1, &option, &value);
        }
        if (FAILED(frame->Initialize(props.get()))) return {};
        if (FAILED(frame->SetSize(dstW, dstH))) return {};
        WICPixelFormatGUID fmt = GUID_WICPixelFormat24bppBGR;
        if (FAILED(frame->SetPixelFormat(&fmt))) return {};
        if (FAILED(frame->WriteSource(converter.get(), nullptr))) return {};
        if (FAILED(frame->Commit())) return {};
        if (FAILED(encoder->Commit())) return {};
        HGLOBAL memory = nullptr;
        if (FAILED(GetHGlobalFromStream(stream.get(), &memory)) || !memory) return {};
        const SIZE_T size = GlobalSize(memory);
        auto* data = static_cast<const std::uint8_t*>(GlobalLock(memory));
        if (!data) return {};
        Bytes out(data, data + size);
        GlobalUnlock(memory);
        return out;
    };

    for (float q : {0.78f, 0.62f, 0.45f}) {
        auto bytes = encodeWithQuality(q);
        if (!bytes.empty() && bytes.size() <= inputWallpaperMaximum) return bytes;
    }
    return {};
}

Bytes dibToPng(std::span<const std::uint8_t> dib, std::string* error = nullptr) {
    return convertDibToPng(
        dib, error,
        [](std::span<const std::uint8_t> bgra, std::uint32_t width, std::uint32_t height) {
            auto factory = wicFactory();
            if (!factory) return Bytes{};
            return encodePngFromBgra(factory.get(), bgra, static_cast<UINT>(width),
                                     static_cast<UINT>(height));
        });
}

Bytes decodeImageToBgra(const Bytes& imageBytes, UINT& width, UINT& height) {
    width = 0;
    height = 0;
    auto factory = wicFactory();
    if (!factory || imageBytes.empty()) return {};
    ComPtr<IStream> stream;
    if (FAILED(CreateStreamOnHGlobal(nullptr, TRUE, stream.put()))) return {};
    ULONG written = 0;
    if (FAILED(stream->Write(imageBytes.data(), static_cast<ULONG>(imageBytes.size()), &written)) ||
        written != imageBytes.size())
        return {};
    LARGE_INTEGER zero{};
    stream->Seek(zero, STREAM_SEEK_SET, nullptr);
    ComPtr<IWICBitmapDecoder> decoder;
    if (FAILED(factory->CreateDecoderFromStream(stream.get(), nullptr, WICDecodeMetadataCacheOnLoad,
                                                decoder.put())))
        return {};
    ComPtr<IWICBitmapFrameDecode> frame;
    if (FAILED(decoder->GetFrame(0, frame.put()))) return {};
    if (FAILED(frame->GetSize(&width, &height)) || width == 0 || height == 0 ||
        width > kClipboardMaxImageDimension || height > kClipboardMaxImageDimension)
        return {};
    if (static_cast<std::uint64_t>(width) * height > kClipboardMaxImagePixels) return {};
    ComPtr<IWICFormatConverter> converter;
    if (FAILED(factory->CreateFormatConverter(converter.put()))) return {};
    if (FAILED(converter->Initialize(frame.get(), GUID_WICPixelFormat32bppBGRA,
                                     WICBitmapDitherTypeNone, nullptr, 0,
                                     WICBitmapPaletteTypeCustom)))
        return {};
    const UINT stride = width * 4;
    Bytes bgra(static_cast<std::size_t>(stride) * height);
    if (FAILED(converter->CopyPixels(nullptr, stride, static_cast<UINT>(bgra.size()), bgra.data())))
        return {};
    return bgra;
}

bool isTemporaryClipboardImage(const std::filesystem::path& path) {
    wchar_t temp[MAX_PATH + 1]{};
    const auto length = GetTempPathW(static_cast<DWORD>(std::size(temp)), temp);
    if (!length || length >= std::size(temp)) return false;
    // GetTempPathW includes the trailing backslash, so "Temp2" cannot match "Temp".
    const auto normalized = path.lexically_normal();
    if (_wcsnicmp(normalized.c_str(), temp, length) != 0) return false;
    const auto ext = normalized.extension();
    for (const auto* image : {L".png", L".jpg", L".jpeg", L".bmp", L".tif", L".tiff", L".webp"}) {
        if (_wcsicmp(ext.c_str(), image) == 0) return true;
    }
    return false;
}

Bytes imageToDib(const Bytes& png) {
    UINT width = 0, height = 0;
    Bytes bgra = decodeImageToBgra(png, width, height);
    if (bgra.empty()) return {};
    const UINT stride = width * 4;
    const std::size_t headerSize = sizeof(BITMAPV5HEADER);
    Bytes out(headerSize + bgra.size());
    auto* header = reinterpret_cast<BITMAPV5HEADER*>(out.data());
    std::memset(header, 0, headerSize);
    header->bV5Size = sizeof(BITMAPV5HEADER);
    header->bV5Width = static_cast<LONG>(width);
    header->bV5Height = static_cast<LONG>(height);
    header->bV5Planes = 1;
    header->bV5BitCount = 32;
    header->bV5Compression = BI_BITFIELDS;
    header->bV5RedMask = 0x00FF0000;
    header->bV5GreenMask = 0x0000FF00;
    header->bV5BlueMask = 0x000000FF;
    header->bV5AlphaMask = 0xFF000000;
    header->bV5CSType = LCS_sRGB;
    header->bV5Intent = LCS_GM_IMAGES;
    for (UINT y = 0; y < height; ++y) {
        const UINT sourceRow = y;
        const UINT targetRow = height - 1 - y;
        std::memcpy(out.data() + headerSize + static_cast<std::size_t>(targetRow) * stride,
                    bgra.data() + static_cast<std::size_t>(sourceRow) * stride, stride);
    }
    return out;
}

struct KeyScan {
    std::uint8_t scan;
    bool extended;
};

const std::map<std::uint16_t, KeyScan>& hidScans() {
    static const std::map<std::uint16_t, KeyScan> table = {
        {4, {0x1E, false}}, {5, {0x30, false}}, {6, {0x2E, false}}, {7, {0x20, false}},
        {8, {0x12, false}}, {9, {0x21, false}}, {10, {0x22, false}}, {11, {0x23, false}},
        {12, {0x17, false}}, {13, {0x24, false}}, {14, {0x25, false}}, {15, {0x26, false}},
        {16, {0x32, false}}, {17, {0x31, false}}, {18, {0x18, false}}, {19, {0x19, false}},
        {20, {0x10, false}}, {21, {0x13, false}}, {22, {0x1F, false}}, {23, {0x14, false}},
        {24, {0x16, false}}, {25, {0x2F, false}}, {26, {0x11, false}}, {27, {0x2D, false}},
        {28, {0x15, false}}, {29, {0x2C, false}},
        {30, {0x02, false}}, {31, {0x03, false}}, {32, {0x04, false}}, {33, {0x05, false}},
        {34, {0x06, false}}, {35, {0x07, false}}, {36, {0x08, false}}, {37, {0x09, false}},
        {38, {0x0A, false}}, {39, {0x0B, false}},
        {40, {0x1C, false}}, {41, {0x01, false}}, {42, {0x0E, false}}, {43, {0x0F, false}},
        {44, {0x39, false}}, {45, {0x0C, false}}, {46, {0x0D, false}}, {47, {0x1A, false}},
        {48, {0x1B, false}}, {49, {0x2B, false}}, {50, {0x2B, false}}, {51, {0x27, false}},
        {52, {0x28, false}}, {53, {0x29, false}}, {54, {0x33, false}}, {55, {0x34, false}},
        {56, {0x35, false}},
        {57, {0x3A, false}},
        {58, {0x3B, false}}, {59, {0x3C, false}}, {60, {0x3D, false}}, {61, {0x3E, false}},
        {62, {0x3F, false}}, {63, {0x40, false}}, {64, {0x41, false}}, {65, {0x42, false}},
        {66, {0x43, false}}, {67, {0x44, false}}, {68, {0x57, false}}, {69, {0x58, false}},
        {70, {0x37, true}}, {71, {0x46, false}}, {72, {0x45, false}},
        {73, {0x52, true}}, {74, {0x47, true}}, {75, {0x49, true}}, {76, {0x53, true}},
        {77, {0x4F, true}}, {78, {0x51, true}}, {79, {0x4D, true}}, {80, {0x4B, true}},
        {81, {0x50, true}}, {82, {0x48, true}},
        {83, {0x45, false}},
        {84, {0x35, true}}, {85, {0x37, false}}, {86, {0x4A, false}}, {87, {0x4E, false}},
        {88, {0x1C, true}},
        {89, {0x4F, false}}, {90, {0x50, false}}, {91, {0x51, false}}, {92, {0x4B, false}},
        {93, {0x4C, false}}, {94, {0x4D, false}}, {95, {0x47, false}}, {96, {0x48, false}},
        {97, {0x49, false}}, {98, {0x52, false}}, {99, {0x53, false}},
        {100, {0x56, false}}, {101, {0x5D, true}},
        {224, {0x1D, false}}, {225, {0x2A, false}}, {226, {0x38, false}}, {227, {0x5B, true}},
        {228, {0x1D, true}}, {229, {0x36, false}}, {230, {0x38, true}}, {231, {0x5C, true}},
    };
    return table;
}

const std::map<std::uint16_t, InputControl>& scanToHid() {
    static const std::map<std::uint16_t, InputControl> table = [] {
        std::map<std::uint16_t, InputControl> result;
        for (const auto& [usage, scan] : hidScans()) {
            const std::uint16_t key = static_cast<std::uint16_t>((scan.extended ? 0x100 : 0) | scan.scan);
            if (!result.contains(key)) result[key] = InputControl::key(7, usage);
        }
        return result;
    }();
    return table;
}

std::optional<InputControl> hidControlFromKeyboard(const KBDLLHOOKSTRUCT& info) {
    std::uint16_t key = static_cast<std::uint16_t>(
        ((info.flags & LLKHF_EXTENDED) ? 0x100 : 0) | (info.scanCode & 0xFF));
    auto it = scanToHid().find(key);
    if (it == scanToHid().end() && info.vkCode != 0) {
        UINT scan = MapVirtualKeyW(info.vkCode, MAPVK_VK_TO_VSC);
        key = static_cast<std::uint16_t>(scan & 0xFF);
        it = scanToHid().find(key);
    }
    if (it == scanToHid().end()) return std::nullopt;
    return it->second;
}

std::string displayIdFor(const std::wstring& device) {
    std::wstring shortened = device;
    const auto slash = shortened.find_last_of(L"\\/");
    if (slash != std::wstring::npos) shortened = shortened.substr(slash + 1);
    return wideToUtf8(shortened.empty() ? device : shortened);
}

// Both backends use the display selected by the input lease, never a default panel.
DWORD steppedBrightness(DWORD low, DWORD current, DWORD high, int steps) {
    const double delta = std::max(1.0, (high - low) / 16.0) * steps;
    return static_cast<DWORD>(std::clamp(std::round(current + delta), double(low), double(high)));
}

auto bstr(const wchar_t* value) {
    return std::unique_ptr<OLECHAR, decltype(&SysFreeString)>(SysAllocString(value), SysFreeString);
}

struct WmiValue : VARIANT {
    WmiValue() { VariantInit(this); }
    ~WmiValue() { VariantClear(this); }
};

// Laptop panels typically expose WMI brightness instead of DDC/CI.
bool adjustPanel(const wchar_t* device, int steps, const std::atomic<unsigned>& epoch, unsigned request) {
    DISPLAY_DEVICEW panel{};
    panel.cb = sizeof(panel);
    if (!EnumDisplayDevicesW(device, 0, &panel, EDD_GET_DEVICE_INTERFACE_NAME)) return false;
    // \\?\DISPLAY#model#instance#{GUID} -> DISPLAY\model\instance_N (WMI).
    std::wstring prefix(panel.DeviceID);
    const auto suffix = prefix.rfind(L"#{");
    if (!prefix.starts_with(L"\\\\?\\") || suffix == std::wstring::npos || suffix <= 4) return false;
    prefix = prefix.substr(4, suffix - 4) + L"_";
    std::replace(prefix.begin(), prefix.end(), L'#', L'\\');

    ComPtr<IWbemLocator> locator;
    ComPtr<IWbemServices> services;
    if (FAILED(CoCreateInstance(CLSID_WbemLocator, nullptr, CLSCTX_INPROC_SERVER,
                                IID_IWbemLocator, reinterpret_cast<void**>(locator.put()))) ||
        FAILED(locator->ConnectServer(bstr(L"ROOT\\WMI").get(), nullptr, nullptr, nullptr,
                                      WBEM_FLAG_CONNECT_USE_MAX_WAIT, nullptr, nullptr, services.put())) ||
        FAILED(CoSetProxyBlanket(services.get(), RPC_C_AUTHN_WINNT, RPC_C_AUTHZ_NONE, nullptr,
                                 RPC_C_AUTHN_LEVEL_CALL, RPC_C_IMP_LEVEL_IMPERSONATE, nullptr, EOAC_NONE))) return false;
    ComPtr<IEnumWbemClassObject> rows;
    if (FAILED(services->ExecQuery(bstr(L"WQL").get(),
            bstr(L"SELECT * FROM WmiMonitorBrightness WHERE Active = TRUE").get(),
            WBEM_FLAG_FORWARD_ONLY | WBEM_FLAG_RETURN_IMMEDIATELY, nullptr, rows.put()))) return false;
    while (epoch == request) {
        ComPtr<IWbemClassObject> row;
        ULONG count = 0;
        if (rows->Next(1000, 1, row.put(), &count) != S_OK || count != 1) break;
        WmiValue name, current, path;
        if (FAILED(row->Get(L"InstanceName", 0, &name, nullptr, nullptr)) || name.vt != VT_BSTR || !name.bstrVal ||
            _wcsnicmp(name.bstrVal, prefix.c_str(), prefix.size()) != 0 ||
            FAILED(row->Get(L"CurrentBrightness", 0, &current, nullptr, nullptr)) || current.vt != VT_UI1 ||
            FAILED(row->Get(L"__RELPATH", 0, &path, nullptr, nullptr)) || path.vt != VT_BSTR || !path.bstrVal) continue;
        // Reuse WMI's escaped instance key for the corresponding methods object.
        const std::wstring instance(path.bstrVal);
        const auto dot = instance.find(L'.');
        if (dot == std::wstring::npos) return false;
        const auto target = L"WmiMonitorBrightnessMethods" + instance.substr(dot);
        const auto method = bstr(L"WmiSetBrightness");
        ComPtr<IWbemClassObject> type, signature, args, result;
        WmiValue timeout, value, status;
        timeout.vt = VT_I4;
        timeout.lVal = 0;
        value.vt = VT_UI1;
        value.bVal = static_cast<BYTE>(steppedBrightness(0, current.bVal, 100, steps));
        return SUCCEEDED(services->GetObject(bstr(L"WmiMonitorBrightnessMethods").get(), 0, nullptr, type.put(), nullptr)) &&
               SUCCEEDED(type->GetMethod(method.get(), 0, signature.put(), nullptr)) &&
               SUCCEEDED(signature->SpawnInstance(0, args.put())) &&
               SUCCEEDED(args->Put(L"Timeout", 0, &timeout, 0)) &&
               SUCCEEDED(args->Put(L"Brightness", 0, &value, 0)) && epoch == request &&
               SUCCEEDED(services->ExecMethod(bstr(target.c_str()).get(), method.get(), 0, nullptr,
                                              args.get(), result.put(), nullptr)) && result &&
               SUCCEEDED(result->Get(L"ReturnValue", 0, &status, nullptr, nullptr)) &&
               status.vt == VT_I4 && status.lVal == 0;
    }
    return false;
}

// Monitor calls can take longer than an input tick. Coalesce held-key repeats
// on one worker and discard pending changes when the lease is released.
class BrightnessWorker {
  public:
    ~BrightnessWorker() {
        {
            std::lock_guard lock(mutex_);
            ++epoch_;
            stopping_ = true;
        }
        ready_.notify_one();
        if (worker_.joinable()) worker_.join();
    }

    void cancel() {
        std::lock_guard lock(mutex_);
        ++epoch_;
        steps_ = 0;
    }

    void enqueue(const std::string& display, const RECT& bounds, int step) {
        std::lock_guard lock(mutex_);
        if (!worker_.joinable()) worker_ = std::thread([this] { run(); });
        display_ = display;
        point_ = {bounds.left, bounds.top};
        steps_ = std::clamp(steps_ + step, -16, 16);
        ready_.notify_one();
    }

  private:
    void run() {
        const auto com = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        for (;;) {
            std::unique_lock lock(mutex_);
            ready_.wait(lock, [&] { return stopping_ || steps_ != 0; });
            if (stopping_) break;
            const auto display = display_;
            const auto point = point_;
            const auto steps = std::exchange(steps_, 0);
            const auto request = epoch_.load();
            lock.unlock();
            try {
                const auto monitor = MonitorFromPoint(point, MONITOR_DEFAULTTONULL);
                MONITORINFOEXW info{};
                info.cbSize = sizeof(info);
                if (!monitor || !GetMonitorInfoW(monitor, &info) || displayIdFor(info.szDevice) != display) continue;
                PHYSICAL_MONITOR physical{};
                DWORD count = 0;
                bool adjusted = false;
                if (GetNumberOfPhysicalMonitorsFromHMONITOR(monitor, &count) && count == 1 &&
                    GetPhysicalMonitorsFromHMONITOR(monitor, 1, &physical)) {
                    DWORD low = 0, current = 0, high = 0;
                    const auto handle = physical.hPhysicalMonitor;
                    if (GetMonitorBrightness(handle, &low, &current, &high) && low < high && epoch_ == request)
                        adjusted = SetMonitorBrightness(handle, steppedBrightness(low, current, high, steps)) != FALSE;
                    DestroyPhysicalMonitor(handle);
                }
                if (!adjusted && SUCCEEDED(com) && epoch_ == request)
                    adjustPanel(info.szDevice, steps, epoch_, request);
            } catch (...) {
                // A monitor disappearing must not interrupt keyboard and mouse input.
            }
        }
        if (SUCCEEDED(com)) CoUninitialize();
    }

    std::mutex mutex_;
    std::condition_variable ready_;
    std::thread worker_;
    std::atomic<unsigned> epoch_{0};
    bool stopping_ = false;
    std::string display_;
    POINT point_{};
    int steps_ = 0;
};

double monitorDpiScale(HMONITOR monitor) {
    using GetDpiForMonitorFn = HRESULT(WINAPI*)(HMONITOR, int, UINT*, UINT*);
    static const GetDpiForMonitorFn getDpiForMonitor = []() -> GetDpiForMonitorFn {
        HMODULE shcore = LoadLibraryW(L"shcore.dll");
        return shcore ? reinterpret_cast<GetDpiForMonitorFn>(
                            GetProcAddress(shcore, "GetDpiForMonitor"))
                      : nullptr;
    }();
    if (monitor && getDpiForMonitor) {
        UINT dpiX = 0;
        UINT dpiY = 0;
        if (SUCCEEDED(getDpiForMonitor(monitor, /*MDT_EFFECTIVE_DPI=*/0, &dpiX, &dpiY)) &&
            dpiX >= 48 && dpiX <= 576) {
            return static_cast<double>(dpiX) / 96.0;
        }
    }
    using GetDpiForSystemFn = UINT(WINAPI*)();
    static const GetDpiForSystemFn getDpiForSystem = []() -> GetDpiForSystemFn {
        HMODULE user32 = GetModuleHandleW(L"user32.dll");
        return user32 ? reinterpret_cast<GetDpiForSystemFn>(
                            GetProcAddress(user32, "GetDpiForSystem"))
                      : nullptr;
    }();
    if (getDpiForSystem) {
        const UINT dpi = getDpiForSystem();
        if (dpi >= 48 && dpi <= 576) return static_cast<double>(dpi) / 96.0;
    }
    if (HDC dc = GetDC(nullptr)) {
        const int dpi = GetDeviceCaps(dc, LOGPIXELSX);
        ReleaseDC(nullptr, dc);
        if (dpi >= 48 && dpi <= 576) return static_cast<double>(dpi) / 96.0;
    }
    return 1.0;
}

struct MonitorSearch {
    std::vector<DisplayDescriptor> displays;
};

BOOL CALLBACK monitorCallback(HMONITOR monitor, HDC, LPRECT, LPARAM data) {
    auto* search = reinterpret_cast<MonitorSearch*>(data);
    MONITORINFOEXW info{};
    info.cbSize = sizeof(info);
    if (!GetMonitorInfoW(monitor, &info)) return TRUE;
    DisplayDescriptor display;
    display.id = displayIdFor(info.szDevice);
    if (display.id.empty()) display.id = "display-" + std::to_string(search->displays.size() + 1);
    display.name = display.id;
    display.x = info.rcMonitor.left;
    display.y = info.rcMonitor.top;
    display.width = info.rcMonitor.right - info.rcMonitor.left;
    display.height = info.rcMonitor.bottom - info.rcMonitor.top;
    display.scale = monitorDpiScale(monitor);
    search->displays.push_back(std::move(display));
    return TRUE;
}

#ifdef _WIN32
struct WlanApiFns {
    using OpenHandleFn = DWORD(WINAPI*)(DWORD, PVOID, PDWORD, PHANDLE);
    using CloseHandleFn = DWORD(WINAPI*)(HANDLE, PVOID);
    using EnumInterfacesFn = DWORD(WINAPI*)(HANDLE, PVOID, PWLAN_INTERFACE_INFO_LIST*);
    using QueryInterfaceFn = DWORD(WINAPI*)(HANDLE, const GUID*, WLAN_INTF_OPCODE, PVOID, PDWORD,
                                            PVOID*, PWLAN_OPCODE_VALUE_TYPE);
    using FreeMemoryFn = VOID(WINAPI*)(PVOID);

    HMODULE module = nullptr;
    OpenHandleFn openHandle = nullptr;
    CloseHandleFn closeHandle = nullptr;
    EnumInterfacesFn enumInterfaces = nullptr;
    QueryInterfaceFn queryInterface = nullptr;
    FreeMemoryFn freeMemory = nullptr;

    bool loaded() const {
        return module && openHandle && closeHandle && enumInterfaces && queryInterface &&
               freeMemory;
    }
};

const WlanApiFns& wlanApi() {
    static const WlanApiFns api = []() -> WlanApiFns {
        WlanApiFns out;
        out.module = LoadLibraryW(L"wlanapi.dll");
        if (!out.module) return out;
        out.openHandle = reinterpret_cast<WlanApiFns::OpenHandleFn>(
            GetProcAddress(out.module, "WlanOpenHandle"));
        out.closeHandle = reinterpret_cast<WlanApiFns::CloseHandleFn>(
            GetProcAddress(out.module, "WlanCloseHandle"));
        out.enumInterfaces = reinterpret_cast<WlanApiFns::EnumInterfacesFn>(
            GetProcAddress(out.module, "WlanEnumInterfaces"));
        out.queryInterface = reinterpret_cast<WlanApiFns::QueryInterfaceFn>(
            GetProcAddress(out.module, "WlanQueryInterface"));
        out.freeMemory = reinterpret_cast<WlanApiFns::FreeMemoryFn>(
            GetProcAddress(out.module, "WlanFreeMemory"));
        if (!out.loaded()) {
            FreeLibrary(out.module);
            out = {};
        }
        return out;
    }();
    return api;
}

std::optional<std::string> queryWin32WifiSsid() {
    const auto& api = wlanApi();
    if (!api.loaded()) return std::nullopt;

    DWORD negotiatedVersion = 0;
    HANDLE client = nullptr;
    if (api.openHandle(2, nullptr, &negotiatedVersion, &client) != ERROR_SUCCESS || !client) {
        return std::nullopt;
    }
    struct HandleGuard {
        const WlanApiFns& api;
        HANDLE handle = nullptr;
        ~HandleGuard() {
            if (handle) api.closeHandle(handle, nullptr);
        }
    } clientGuard{api, client};

    PWLAN_INTERFACE_INFO_LIST ifList = nullptr;
    if (api.enumInterfaces(client, nullptr, &ifList) != ERROR_SUCCESS || !ifList) {
        return std::nullopt;
    }
    struct MemGuard {
        const WlanApiFns& api;
        PVOID ptr = nullptr;
        ~MemGuard() {
            if (ptr) api.freeMemory(ptr);
        }
    } listGuard{api, ifList};

    for (DWORD i = 0; i < ifList->dwNumberOfItems; ++i) {
        const auto& info = ifList->InterfaceInfo[i];
        if (info.isState != wlan_interface_state_connected) continue;
        DWORD dataSize = 0;
        PVOID data = nullptr;
        if (api.queryInterface(client, &info.InterfaceGuid, wlan_intf_opcode_current_connection,
                               nullptr, &dataSize, &data, nullptr) != ERROR_SUCCESS ||
            !data) {
            continue;
        }
        MemGuard dataGuard{api, data};
        if (dataSize < sizeof(WLAN_CONNECTION_ATTRIBUTES)) continue;
        const auto* conn = static_cast<const WLAN_CONNECTION_ATTRIBUTES*>(data);
        if (conn->isState != wlan_interface_state_connected) continue;
        const auto& dot11 = conn->wlanAssociationAttributes.dot11Ssid;
        if (dot11.uSSIDLength == 0 || dot11.uSSIDLength > inputSsidMaximum) continue;
        std::string candidate(reinterpret_cast<const char*>(dot11.ucSSID), dot11.uSSIDLength);
        if (isValidWifiSsid(candidate)) return candidate;
    }
    return std::nullopt;
}
#endif

// Sample on the engine thread, never in a low-level input hook.
bool foregroundGame(HWND window, bool wasPlaying) {
    if (!window || window == GetDesktopWindow() || window == GetShellWindow()) return false;
    DWORD pid = 0;
    GetWindowThreadProcessId(window, &pid);
    if (pid == GetCurrentProcessId()) return false;
    WINDOWINFO info{};
    info.cbSize = sizeof(info);
    if (!GetWindowInfo(window, &info) || !(info.dwStyle & WS_VISIBLE) || (info.dwStyle & WS_MINIMIZE)) return false;
    wchar_t name[128]{};
    GetClassNameW(window, name, static_cast<int>(std::size(name)));
    const std::wstring_view type(name);
    if (type == L"WorkerW" || type == L"Progman" || type == L"Shell_TrayWnd" || type == L"Shell_SecondaryTrayWnd") return false;

    const auto cursorHidden = [window] {
        CURSORINFO cursor{};
        cursor.cbSize = sizeof(cursor);
        return GetCursorInfo(&cursor) && cursor.flags == 0 &&
               GetAncestor(WindowFromPoint(cursor.ptScreenPos), GA_ROOT) == window;
    };
    // ClipCursor also covers windowed games. The default rectangle spans the
    // virtual desktop. Ignore visible slider and drag constraints within a window.
    const auto& client = info.rcClient;
    RECT clip{};
    if (GetClipCursor(&clip) &&
        (clip.right - clip.left < GetSystemMetrics(SM_CXVIRTUALSCREEN) ||
         clip.bottom - clip.top < GetSystemMetrics(SM_CYVIRTUALSCREEN)) &&
        clip.left >= client.left && clip.top >= client.top &&
        clip.right <= client.right && clip.bottom <= client.bottom) {
        const bool centerLock = clip.right - clip.left <= 2 && clip.bottom - clip.top <= 2 &&
            std::abs(clip.left + clip.right - client.left - client.right) <= 4 &&
            std::abs(clip.top + clip.bottom - client.top - client.bottom) <= 4;
        if (EqualRect(&clip, &client) || centerLock || cursorHidden()) return true;
    }

    MONITORINFO display{};
    display.cbSize = sizeof(display);
    if (!GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &display)) return false;
    const auto& screen = display.rcMonitor;
    if (client.left > screen.left || client.top > screen.top ||
        client.right < screen.right || client.bottom < screen.bottom) return false;
    // Borderless games can show a cursor in their menus. For unknown windows,
    // require an actively hidden cursor, not just F11 or an idle video player.
    if (type.starts_with(L"Chrome_WidgetWin_") || type == L"MozillaWindowClass") return false;
    const bool borderless = !(info.dwStyle & (WS_CAPTION | WS_THICKFRAME | WS_MAXIMIZE));
    if (borderless && (type == L"UnityWndClass" || type == L"UnrealWindow" || type == L"Valve001" ||
                       type == L"GLFW30" || type == L"SDL_app" || type == L"SDL_Window")) return true;
    QUERY_USER_NOTIFICATION_STATE state{};
    if (SUCCEEDED(SHQueryUserNotificationState(&state)) && state == QUNS_RUNNING_D3D_FULL_SCREEN) return true;
    if (!borderless || !cursorHidden()) return false;
    LASTINPUTINFO input{};
    input.cbSize = sizeof(input);
    return wasPlaying || (GetLastInputInfo(&input) && GetTickCount() - input.dwTime < 500);
}

}  // namespace

class Win32Platform final : public Platform {
  public:
    explicit Win32Platform(std::string dataDirectory) : dataDirectory_(std::move(dataDirectory)) {
        ensureCom();
        htmlFormat_ = RegisterClipboardFormatW(L"HTML Format");
        rtfFormat_ = RegisterClipboardFormatW(L"Rich Text Format");
        pngFormat_ = RegisterClipboardFormatW(L"PNG");
        deskfuseOriginFormat_ = RegisterClipboardFormatW(L"cc.godd.deskfuse.origin");
        canIncludeHistoryFormat_ = RegisterClipboardFormatW(L"CanIncludeInClipboardHistory");
        canUploadCloudFormat_ = RegisterClipboardFormatW(L"CanUploadToCloudClipboard");
        excludeMonitorFormat_ =
            RegisterClipboardFormatW(L"ExcludeClipboardContentFromMonitorProcessing");
        clipboardViewerIgnoreFormat_ = RegisterClipboardFormatW(L"Clipboard Viewer Ignore");
        std::error_code ec;
        std::filesystem::create_directories(std::filesystem::path(utf8ToWide(dataDirectory_)), ec);
        logPath_ = dataDirectory_ + "/deskfuse.log";
        logFilePath_ = std::filesystem::path(utf8ToWide(logPath_));
        pruneExpiredLogs();
        const auto existingSize = std::filesystem::file_size(logFilePath_, ec);
        if (!ec) logBytes_ = static_cast<std::uint64_t>(existingSize);
        logPruneTimer_ = CreateThreadpoolTimer(pruneTimerCallback, this, nullptr);
        if (logPruneTimer_) {
            constexpr DWORD intervalMs = 15 * 60 * 1000;
            LARGE_INTEGER delay{};
            delay.QuadPart = -10'000LL * intervalMs;
            FILETIME due{delay.LowPart, static_cast<DWORD>(delay.HighPart)};
            SetThreadpoolTimer(logPruneTimer_, &due, intervalMs, 0);
        }
    }

    ~Win32Platform() override {
        if (logPruneTimer_) {
            SetThreadpoolTimer(logPruneTimer_, nullptr, 0, 0);
            WaitForThreadpoolTimerCallbacks(logPruneTimer_, TRUE);
            CloseThreadpoolTimer(logPruneTimer_);
        }
        stopCapture();
        stopEdgeMonitor();
        std::lock_guard lock(logMutex_);
        if (logStream_.is_open()) {
            logStream_.flush();
            logStream_.close();
        }
    }

    bool leftButtonHeld() const override { return (GetAsyncKeyState(VK_LBUTTON) & 0x8000) != 0; }
    bool cancelLocalFileDrag() override {
        if (!leftButtonHeld()) return false;
        // Capture now consumes the physical up. Cancel the local shell operation
        // before balancing its original down. Injected events bypass our hook.
        INPUT events[3]{};
        events[0].type = events[1].type = INPUT_KEYBOARD;
        events[0].ki.wVk = events[1].ki.wVk = VK_ESCAPE;
        events[1].ki.dwFlags = KEYEVENTF_KEYUP;
        events[2].type = INPUT_MOUSE;
        events[2].mi.dwFlags = MOUSEEVENTF_LEFTUP;
        return SendInput(3, events, sizeof(INPUT)) == 3;
    }
    bool startFileDrag(const std::shared_ptr<FileDragJob>& job, bool probe) override {
        return fileDrag_.start(job, probe, [](const Bytes& bytes) { return dibToPng(bytes); });
    }
    void wakeFileDrag() override { FileDragSTA::wake(); }

    double displayScale() override {
        HMONITOR primary = MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
        const double scale = monitorDpiScale(primary);
        cachedDisplayScale_ = scale;
        return scale;
    }

    Bytes localWallpaperJpeg() override {
        return encodeWallpaperJpeg(resolveWallpaperPath());
    }

    bool foregroundWindowChanged() const override {
        const HWND window = GetForegroundWindow();
        return window && window != sampledWindow_;
    }

    bool pollForegroundGame() override {
        const HWND window = GetForegroundWindow();
        // Activation can briefly clear the foreground between two windows.
        if (!window && IsWindow(gameWindow_.load())) return true;
        sampledWindow_ = window;
        const bool active = foregroundGame(window, window == gameWindow_.load());
        gameWindow_ = active ? window : nullptr;
        return active;
    }

    bool foregroundFullscreen() override {
        const HWND window = GetForegroundWindow();
        if (!window || window == GetDesktopWindow() || window == GetShellWindow()) return false;
        RECT bounds{};
        MONITORINFO info{};
        info.cbSize = sizeof(info);
        if (!GetClientRect(window, &bounds) ||
            !GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &info)) return false;
        return bounds.right - bounds.left >= info.rcMonitor.right - info.rcMonitor.left &&
               bounds.bottom - bounds.top >= info.rcMonitor.bottom - info.rcMonitor.top;
    }

    void setCursorPosition(double x, double y) override {
        const int ix = static_cast<int>(std::lround(x));
        const int iy = static_cast<int>(std::lround(y));
        SetCursorPos(ix, iy);
        std::lock_guard lock(edgeMutex_);
        lastEdgePoint_.x = ix;
        lastEdgePoint_.y = iy;
        edgePointInitialized_ = true;
    }

    void setGroupPauseMonitor(bool enabled) override {
        monitorGroupPause_ = enabled;
        if (!enabled) escapeDownAt_ = 0;
    }
    bool consumeGroupPauseHold() override {
        auto start = escapeDownAt_.load();
        if (!monitorGroupPause_ || !start || GetTickCount64() < start + 5000) return false;
        return escapeDownAt_.compare_exchange_strong(start, 0);
    }
    void observeEscape(bool down) {
        if (!monitorGroupPause_) return;
        if (!down) { escapeDownAt_ = 0; return; }
        std::uint64_t idle = 0;
        escapeDownAt_.compare_exchange_strong(idle, GetTickCount64());
    }
    void setSharedDevices(bool keyboard, bool mouse) override {
        shareKeyboard_ = keyboard;
        shareMouse_ = mouse;
    }
    void setHandoffOnly(bool enabled) override {
        if (handoffOnly_.exchange(enabled) == enabled) return;
        std::lock_guard lock(edgeMutex_);
        edgePointInitialized_ = false;
    }
    bool startEdgeMonitor(std::function<void(const EdgeSample&)> callback) override {
        if (edgeActive_.exchange(true)) return true;
        if (edgeThread_.joinable()) edgeThread_.join();
        edgeCallback_ = std::move(callback);
        {
            std::lock_guard lock(edgeMutex_);
            POINT pt{};
            if (GetCursorPos(&pt)) {
                lastEdgePoint_ = pt;
                edgePointInitialized_ = true;
            } else {
                edgePointInitialized_ = false;
            }
        }
        auto started = std::make_shared<std::promise<bool>>();
        auto future = started->get_future();
        edgeThread_ = std::thread([this, started] { edgeLoop(started); });
        const bool ok = future.get();
        if (!ok) {
            edgeActive_ = false;
            if (edgeThread_.joinable()) edgeThread_.join();
            edgeCallback_ = {};
            return false;
        }
        return true;
    }

    void stopEdgeMonitor() override {
        if (!edgeActive_.exchange(false)) {
            if (edgeThread_.joinable()) edgeThread_.join();
            edgeCallback_ = {};
            return;
        }
        if (edgeThreadId_ != 0) PostThreadMessageW(edgeThreadId_, WM_QUIT, 0, 0);
        if (edgeThread_.joinable()) edgeThread_.join();
        edgeCallback_ = {};
        edgeThreadId_ = 0;
    }

    std::vector<DisplayDescriptor> displays() override {
        auto fresh = currentDisplays();
        if (fresh.empty()) {
            DisplayDescriptor display;
            display.id = "display-1";
            display.name = "Display";
            display.x = GetSystemMetrics(SM_XVIRTUALSCREEN);
            display.y = GetSystemMetrics(SM_YVIRTUALSCREEN);
            display.width = std::max(1, GetSystemMetrics(SM_CXVIRTUALSCREEN));
            display.height = std::max(1, GetSystemMetrics(SM_CYVIRTUALSCREEN));
            fresh.push_back(std::move(display));
        }
        std::sort(fresh.begin(), fresh.end(),
                  [](const auto& a, const auto& b) { return a.id < b.id; });
        cachedDisplays_ = fresh;
        HMONITOR primary = MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
        cachedDisplayScale_ = monitorDpiScale(primary);
        cachedVirtualLeft_ = GetSystemMetrics(SM_XVIRTUALSCREEN);
        cachedVirtualTop_ = GetSystemMetrics(SM_YVIRTUALSCREEN);
        cachedVirtualWidth_ = std::max(1, GetSystemMetrics(SM_CXVIRTUALSCREEN));
        cachedVirtualHeight_ = std::max(1, GetSystemMetrics(SM_CYVIRTUALSCREEN));
        cachedDisplaysAtMs_ = GetTickCount64();
        return fresh;
    }

    bool startClipboardNotifications() override {
        if (clipboardWindow_) return true;
        // The engine thread owns this message-only window and consumes its notifications.
        clipboardWindow_ = CreateWindowExW(0, L"STATIC", nullptr, 0, 0, 0, 0, 0,
                                           HWND_MESSAGE, nullptr, GetModuleHandleW(nullptr), nullptr);
        if (!clipboardWindow_) return false;
        if (AddClipboardFormatListener(clipboardWindow_)) return true;
        DestroyWindow(clipboardWindow_);
        clipboardWindow_ = nullptr;
        return false;
    }

    void stopClipboardNotifications() override {
        if (!clipboardWindow_) return;
        RemoveClipboardFormatListener(clipboardWindow_);
        DestroyWindow(clipboardWindow_);
        clipboardWindow_ = nullptr;
    }

    bool clipboardMayHaveChanged() override {
        if (!clipboardWindow_) return true;
        MSG message{};
        bool changed = false;
        while (PeekMessageW(&message, clipboardWindow_, WM_CLIPBOARDUPDATE, WM_CLIPBOARDUPDATE,
                            PM_REMOVE)) {
            if (message.message == WM_CLIPBOARDUPDATE) changed = true;
        }
        return changed;
    }

    std::uint64_t clipboardSerial() override { return GetClipboardSequenceNumber(); }

    ClipboardReadResult readClipboard() override { return readClipboardSnapshot(false); }
    ClipboardReadResult readClipboardWithFiles() override { return readClipboardSnapshot(true); }

    ClipboardReadResult readClipboardSnapshot(bool includeFiles) {
        ClipboardReadResult result;
        DWORD openError = 0;
        if (!openClipboard(&openError)) {
            result.status = ClipboardReadStatus::openFailed;
            result.diagnostic = "OpenClipboard 失败 (err=" + std::to_string(openError) + ")";
            return result;
        }
        struct ClipboardLockGuard {
            bool locked = true;
            void release() {
                if (locked) {
                    CloseClipboard();
                    locked = false;
                }
            }
            ~ClipboardLockGuard() { release(); }
        } clipGuard;

        ClipboardSnapshot& snapshot = result.snapshot;
        snapshot.serial = clipboardSerial();
        snapshot.isOwnPublication =
            deskfuseOriginFormat_ != 0 && IsClipboardFormatAvailable(deskfuseOriginFormat_) != FALSE;

        std::vector<std::string> diagnostics;
        struct HandleRead {
            Bytes bytes;
            SIZE_T rawSize = 0;
            bool oversized = false;
            bool getDataFailed = false;
            bool lockFailed = false;
        };
        auto readHandle = [&](UINT format, SIZE_T limit) -> HandleRead {
            HandleRead out;
            HANDLE handle = GetClipboardData(format);
            if (!handle) {
                out.getDataFailed = true;
                return out;
            }
            out.rawSize = GlobalSize(handle);
            if (out.rawSize == 0) return out;
            if (out.rawSize > limit) {
                out.oversized = true;
                return out;
            }
            auto* data = static_cast<const std::uint8_t*>(GlobalLock(handle));
            if (!data) {
                out.lockFailed = true;
                return out;
            }
            out.bytes.assign(data, data + out.rawSize);
            GlobalUnlock(handle);
            return out;
        };
        // Detect password manager / concealed clipboard markers before reading payloads.
        auto isZeroDwordFormat = [&](UINT format) -> bool {
            if (format == 0 || !IsClipboardFormatAvailable(format)) return false;
            const auto data = readHandle(format, 64);
            if (data.getDataFailed || data.lockFailed) return true;
            if (data.bytes.size() >= sizeof(std::uint32_t)) {
                return loadLE32(data.bytes.data()) == 0;
            }
            return true;
        };
        const bool excludedByHistory = isZeroDwordFormat(canIncludeHistoryFormat_);
        const bool excludedByMonitor =
            !snapshot.isOwnPublication && excludeMonitorFormat_ != 0 &&
            IsClipboardFormatAvailable(excludeMonitorFormat_) != FALSE;
        const bool excludedByViewerIgnore =
            clipboardViewerIgnoreFormat_ != 0 &&
            IsClipboardFormatAvailable(clipboardViewerIgnoreFormat_) != FALSE;
        snapshot.isConcealed = excludedByHistory || excludedByMonitor || excludedByViewerIgnore;
        // A file copy can also expose text or a preview bitmap. Never broadcast those
        // instead of the original files when file sync is active.
        if (includeFiles && !snapshot.isConcealed && IsClipboardFormatAvailable(CF_HDROP)) {
            if (snapshot.isOwnPublication) return result;
            const auto effect = readHandle(RegisterClipboardFormatW(L"Preferred DropEffect"), 64);
            if (effect.bytes.size() >= sizeof(DWORD) && (loadLE32(effect.bytes.data()) & DROPEFFECT_MOVE)) return result;
            auto drop = static_cast<HDROP>(GetClipboardData(CF_HDROP));
            if (!drop) return result;
            const auto count = DragQueryFileW(drop, 0xffffffff, nullptr, 0);
            if (!count || count > 4096) return result;
            std::vector<std::filesystem::path> paths;
            for (UINT i = 0; i < count; ++i) {
                const auto length = DragQueryFileW(drop, i, nullptr, 0);
                if (!length || length > 32767) return result;
                std::wstring text(length + 1, L'\0');
                if (DragQueryFileW(drop, i, text.data(), length + 1) != length) return result;
                text.resize(length);
                std::filesystem::path path(text);
                if (!path.is_absolute() || path.root_name().native().size() != 2 ||
                    GetDriveTypeW(path.root_path().c_str()) != DRIVE_FIXED) return result;
                paths.push_back(std::move(path));
            }
            snapshot.files = std::move(paths);
            result.status = ClipboardReadStatus::ok;
            // Screenshot tools may recycle a temporary file on the next capture.
            // Keep the file as a fallback until we have the current bitmap.
            if (count != 1 || !isTemporaryClipboardImage(snapshot.files.front()) ||
                IsClipboardFormatAvailable(RegisterClipboardFormatW(L"Shell IDList Array"))) return result;
        }
        const bool stagedImage = !snapshot.files.empty();
        auto readText = [&](UINT format) -> std::string {
            if (!IsClipboardFormatAvailable(format)) return {};
            HANDLE handle = GetClipboardData(format);
            if (!handle) {
                diagnostics.push_back("CF_UNICODETEXT 读取失败 (GetClipboardData 返回空)");
                return {};
            }
            const SIZE_T byteSize = GlobalSize(handle);
            if (byteSize == 0) return {};
            constexpr SIZE_T kMaxUnicodeTextBytes = 16 * 1024 * 1024;
            if (byteSize > kMaxUnicodeTextBytes) {
                diagnostics.push_back("CF_UNICODETEXT 超过读取上限 (" + std::to_string(byteSize) +
                                      " bytes / " + formatByteSizeMiB(byteSize) + " > " +
                                      formatByteSizeMiB(kMaxUnicodeTextBytes) + ")");
                return {};
            }
            auto* data = static_cast<const wchar_t*>(GlobalLock(handle));
            if (!data) {
                diagnostics.push_back("CF_UNICODETEXT 读取失败 (GlobalLock 失败, " +
                                      std::to_string(byteSize) + " bytes)");
                return {};
            }
            const SIZE_T size = byteSize / sizeof(wchar_t);
            std::size_t length = 0;
            while (length < size && data[length] != L'\0') ++length;
            std::wstring text(data, length);
            GlobalUnlock(handle);
            return wideToUtf8(text);
        };

        const std::string text = stagedImage ? std::string{} : readText(CF_UNICODETEXT);
        if (!text.empty()) {
            snapshot.formats["public.utf8-plain-text"] = Bytes(text.begin(), text.end());
        }
        Bytes rawRtf;
        if (!stagedImage && rtfFormat_ && IsClipboardFormatAvailable(rtfFormat_)) {
            auto rtf = readHandle(rtfFormat_, kClipboardMaxMarkupFormatBytes);
            if (rtf.oversized) {
                diagnostics.push_back("RTF 超过读取上限 (" + std::to_string(rtf.rawSize) +
                                      " bytes / " + formatByteSizeMiB(rtf.rawSize) + " > " +
                                      formatByteSizeMiB(kClipboardMaxMarkupFormatBytes) + ")");
            } else if (rtf.getDataFailed || rtf.lockFailed) {
                diagnostics.push_back(std::string("RTF 读取失败 (") +
                                      (rtf.getDataFailed ? "GetClipboardData 返回空)" : "GlobalLock 失败)"));
            } else {
                rawRtf = std::move(rtf.bytes);
            }
        }
        Bytes rawHtml;
        if (!stagedImage && htmlFormat_ && IsClipboardFormatAvailable(htmlFormat_)) {
            auto html = readHandle(htmlFormat_, kClipboardMaxMarkupFormatBytes);
            if (html.oversized) {
                diagnostics.push_back("HTML 超过读取上限 (" + std::to_string(html.rawSize) +
                                      " bytes / " + formatByteSizeMiB(html.rawSize) + " > " +
                                      formatByteSizeMiB(kClipboardMaxMarkupFormatBytes) + ")");
            } else if (html.getDataFailed || html.lockFailed) {
                diagnostics.push_back(std::string("HTML 读取失败 (") +
                                      (html.getDataFailed ? "GetClipboardData 返回空)" : "GlobalLock 失败)"));
            } else {
                rawHtml = std::move(html.bytes);
            }
        }
        std::string imageCaptureSummary;
        if (pngFormat_ && IsClipboardFormatAvailable(pngFormat_)) {
            HANDLE handle = GetClipboardData(pngFormat_);
            if (!handle) {
                diagnostics.push_back("PNG 读取失败 (GetClipboardData 返回空)");
            } else {
                const SIZE_T rawSize = GlobalSize(handle);
                if (rawSize == 0) {
                    diagnostics.push_back("PNG 数据为空 (0 bytes)");
                } else if (rawSize > kClipboardMaxRawPngBytes) {
                    diagnostics.push_back("PNG 超过读取上限 (" + std::to_string(rawSize) +
                                          " bytes / " + formatByteSizeMiB(rawSize) + " > " +
                                          formatByteSizeMiB(kClipboardMaxRawPngBytes) + ")");
                } else {
                    auto* data = static_cast<const std::uint8_t*>(GlobalLock(handle));
                    if (!data) {
                        diagnostics.push_back("PNG 读取失败 (GlobalLock 失败, " +
                                              std::to_string(rawSize) + " bytes)");
                    } else {
                        std::string pngErr;
                        const std::size_t probeLen = std::min<std::size_t>(rawSize, 33u);
                        if (!isValidPngHeader(std::span<const std::uint8_t>(data, probeLen),
                                              rawSize, nullptr, nullptr, &pngErr)) {
                            GlobalUnlock(handle);
                            diagnostics.push_back("PNG 校验失败 (" + std::to_string(rawSize) +
                                                  " bytes / " + formatByteSizeMiB(rawSize) +
                                                  "): " + pngErr);
                        } else {
                            snapshot.formats["public.png"].assign(data, data + rawSize);
                            GlobalUnlock(handle);
                            imageCaptureSummary = "PNG (" + std::to_string(rawSize) + " bytes / " +
                                                  formatByteSizeMiB(rawSize) + ")";
                        }
                    }
                }
            }
        }

        Bytes rawDib;
        std::string rawDibFormatName;
        if (!snapshot.formats.contains("public.png")) {
            const std::pair<UINT, const char*> dibCandidates[] = {
                {CF_DIBV5, "CF_DIBV5"},
                {CF_DIB, "CF_DIB"},
            };
            for (const auto& [fmt, fmtName] : dibCandidates) {
                if (!IsClipboardFormatAvailable(fmt)) continue;
                HANDLE handle = GetClipboardData(fmt);
                if (!handle) {
                    diagnostics.push_back(std::string(fmtName) +
                                          " 读取失败 (GetClipboardData 返回空)");
                    continue;
                }
                const SIZE_T rawSize = GlobalSize(handle);
                if (rawSize == 0) {
                    diagnostics.push_back(std::string(fmtName) + " 数据为空 (0 bytes)");
                    continue;
                }
                if (rawSize > kClipboardMaxRawDibBytes) {
                    diagnostics.push_back(std::string(fmtName) + " 超过读取上限 (" +
                                          std::to_string(rawSize) + " bytes / " +
                                          formatByteSizeMiB(rawSize) + " > " +
                                          formatByteSizeMiB(kClipboardMaxRawDibBytes) + ")");
                    continue;
                }
                auto* data = static_cast<const std::uint8_t*>(GlobalLock(handle));
                if (!data) {
                    diagnostics.push_back(std::string(fmtName) + " 读取失败 (GlobalLock 失败, " +
                                          std::to_string(rawSize) + " bytes)");
                    continue;
                }
                std::string headerErr;
                const std::size_t probeLen = std::min<std::size_t>(rawSize, 128u);
                if (!isSupportedDibHeader(std::span<const std::uint8_t>(data, probeLen), rawSize,
                                          &headerErr)) {
                    GlobalUnlock(handle);
                    diagnostics.push_back(std::string(fmtName) + " 解码不支持 (" +
                                          std::to_string(rawSize) + " bytes / " +
                                          formatByteSizeMiB(rawSize) + "): " + headerErr);
                    continue;
                }
                rawDib.assign(data, data + rawSize);
                GlobalUnlock(handle);
                rawDibFormatName = fmtName;
                break;
            }
        }

        // Release the OS clipboard lock before CPU-heavy HTML stripping or DIB->PNG encoding
        // so large 4K/8K screenshots never stall other apps' clipboard operations.
        clipGuard.release();

        if (!rawRtf.empty()) {
            auto cleaned = trimTrailingNuls(rawRtf);
            if (!cleaned.empty()) snapshot.formats["public.rtf"] = std::move(cleaned);
        }
        if (!rawHtml.empty()) {
            std::string html = stripCfHtmlHeader(std::string_view(
                reinterpret_cast<const char*>(rawHtml.data()), rawHtml.size()));
            if (!html.empty()) {
                snapshot.formats["public.html"] = Bytes(html.begin(), html.end());
            }
        }
        if (!rawDib.empty()) {
            std::string dibErr;
            auto png = dibToPng(rawDib, &dibErr);
            if (!png.empty()) {
                const std::size_t pngBytes = png.size();
                snapshot.formats["public.png"] = std::move(png);
                imageCaptureSummary = rawDibFormatName + "->PNG (原始 " +
                                      std::to_string(rawDib.size()) + " bytes / " +
                                      formatByteSizeMiB(rawDib.size()) + " -> PNG " +
                                      std::to_string(pngBytes) + " bytes / " +
                                      formatByteSizeMiB(pngBytes) + ")";
                if (!diagnostics.empty()) {
                    diagnostics.push_back("已回退使用 " + rawDibFormatName + " 转 PNG 成功");
                }
            } else {
                diagnostics.push_back(rawDibFormatName + " 转 PNG 失败 (" +
                                      std::to_string(rawDib.size()) + " bytes / " +
                                      formatByteSizeMiB(rawDib.size()) +
                                      (dibErr.empty() ? ")" : "): " + dibErr));
            }
        }

        if (stagedImage) {
            if (!snapshot.formats.contains("public.png")) return result;
            snapshot.files.clear();
        }
        if (!snapshot.formats.empty()) {
            std::vector<std::string> parts;
            if (!imageCaptureSummary.empty()) {
                parts.push_back(imageCaptureSummary);
            }
            for (const auto& [type, bytes] : snapshot.formats) {
                if (type == "public.png" && !imageCaptureSummary.empty()) continue;
                parts.push_back(type + " (" + std::to_string(bytes.size()) + " bytes)");
            }
            std::string summary = "格式=";
            for (std::size_t i = 0; i < parts.size(); ++i) {
                if (i > 0) summary += ", ";
                summary += parts[i];
            }
            result.captureSummary = std::move(summary);
        }

        if (!diagnostics.empty()) {
            std::string joined;
            for (std::size_t i = 0; i < diagnostics.size(); ++i) {
                if (i > 0) joined += "; ";
                joined += diagnostics[i];
            }
            result.diagnostic = std::move(joined);
        }
        result.status =
            snapshot.formats.empty() ? ClipboardReadStatus::empty : ClipboardReadStatus::ok;
        return result;
    }

    bool clipboardContainsFiles() override { return IsClipboardFormatAvailable(CF_HDROP) != FALSE; }

    bool writeClipboardFiles(const std::vector<std::filesystem::path>& paths, std::uint64_t serial) override {
        if (paths.empty() || !deskfuseOriginFormat_) return false;
        DROPFILES header{};
        header.pFiles = sizeof(header);
        header.fWide = TRUE;
        Bytes drop(sizeof(header));
        std::memcpy(drop.data(), &header, sizeof(header));
        for (const auto& path : paths) {
            if (!path.is_absolute()) return false;
            const auto* bytes = reinterpret_cast<const std::uint8_t*>(path.c_str());
            drop.insert(drop.end(), bytes, bytes + (path.native().size() + 1) * sizeof(wchar_t));
        }
        drop.resize(drop.size() + sizeof(wchar_t));
        return publishClipboard({}, &drop, serial, false);
    }

    bool writeClipboard(const std::map<std::string, Bytes>& formats) override {
        return publishClipboard(formats, nullptr, 0, false);
    }

    bool writeClipboard(const std::map<std::string, Bytes>& formats, bool concealed) override {
        return publishClipboard(formats, nullptr, 0, concealed);
    }

    bool publishClipboard(const std::map<std::string, Bytes>& formats, const Bytes* drop,
                          std::uint64_t serial, bool concealed) {
        if (!openClipboard()) return false;
        if (drop && clipboardSerial() != serial) { CloseClipboard(); return false; }
        if (!EmptyClipboard()) {
            CloseClipboard();
            return false;
        }
        bool wrote = false;
        auto setBytes = [&](UINT format, const Bytes& bytes) -> bool {
            if (bytes.empty()) return false;
            HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE, bytes.size());
            if (!memory) return false;
            void* target = GlobalLock(memory);
            if (!target) {
                GlobalFree(memory);
                return false;
            }
            std::memcpy(target, bytes.data(), bytes.size());
            GlobalUnlock(memory);
            if (!SetClipboardData(format, memory)) {
                GlobalFree(memory);
                return false;
            }
            return true;
        };
        if (drop) {
            if (!setBytes(deskfuseOriginFormat_, Bytes{'1'})) { CloseClipboard(); return false; }
            wrote = setBytes(CF_HDROP, *drop);
        }
        if (auto it = formats.find("public.utf8-plain-text"); it != formats.end()) {
            const auto wide = utf8ToWide(std::string(it->second.begin(), it->second.end()));
            Bytes bytes((wide.size() + 1) * sizeof(wchar_t));
            std::memcpy(bytes.data(), wide.c_str(), (wide.size() + 1) * sizeof(wchar_t));
            wrote |= setBytes(CF_UNICODETEXT, bytes);
        }
        auto image = formats.end();
        if (auto png = formats.find("public.png"); png != formats.end()) image = png;
        else if (auto tiff = formats.find("public.tiff"); tiff != formats.end()) image = tiff;
        if (image != formats.end()) {
            auto dib = imageToDib(image->second);
            if (!dib.empty()) {
                wrote |= setBytes(CF_DIBV5, dib);
                if (dib.size() >= sizeof(BITMAPV5HEADER)) {
                    // Some older applications prefer a plain BITMAPINFOHEADER.
                    Bytes plain;
                    const auto* v5 = reinterpret_cast<const BITMAPV5HEADER*>(dib.data());
                    BITMAPINFOHEADER header{};
                    header.biSize = sizeof(BITMAPINFOHEADER);
                    header.biWidth = v5->bV5Width;
                    header.biHeight = v5->bV5Height;
                    header.biPlanes = 1;
                    header.biBitCount = 32;
                    header.biCompression = BI_RGB;
                    header.biSizeImage = static_cast<DWORD>(dib.size() - sizeof(BITMAPV5HEADER));
                    plain.resize(sizeof(BITMAPINFOHEADER) + header.biSizeImage);
                    std::memcpy(plain.data(), &header, sizeof(header));
                    std::memcpy(plain.data() + sizeof(header),
                                dib.data() + sizeof(BITMAPV5HEADER), header.biSizeImage);
                    wrote |= setBytes(CF_DIB, plain);
                }
                if (image->first == "public.png") setBytes(pngFormat_, image->second);
            }
        }
        if (auto it = formats.find("public.html"); it != formats.end()) {
            const auto wrapped = wrapCfHtml(std::string_view(
                reinterpret_cast<const char*>(it->second.data()), it->second.size()));
            Bytes htmlBytes(wrapped.begin(), wrapped.end());
            htmlBytes.push_back(0);
            wrote |= setBytes(htmlFormat_, htmlBytes);
        }
        if (auto it = formats.find("public.rtf"); it != formats.end()) {
            Bytes rtfBytes = trimTrailingNuls(it->second);
            if (!rtfBytes.empty()) {
                rtfBytes.push_back(0);
                wrote |= setBytes(rtfFormat_, rtfBytes);
            }
        }
        if (wrote) {
            if (!drop && deskfuseOriginFormat_) setBytes(deskfuseOriginFormat_, Bytes{'1'});
            if (concealed && canIncludeHistoryFormat_) {
                const std::uint32_t zero = 0;
                Bytes flag(sizeof(zero));
                std::memcpy(flag.data(), &zero, sizeof(zero));
                setBytes(canIncludeHistoryFormat_, flag);
            }
            if (canUploadCloudFormat_) {
                const std::uint32_t zero = 0;
                Bytes flag(sizeof(zero));
                std::memcpy(flag.data(), &zero, sizeof(zero));
                setBytes(canUploadCloudFormat_, flag);
            }
            if (excludeMonitorFormat_) {
                const std::uint32_t one = 1;
                Bytes flag(sizeof(one));
                std::memcpy(flag.data(), &one, sizeof(one));
                setBytes(excludeMonitorFormat_, flag);
            }
        }
        CloseClipboard();
        return wrote;
    }

    Bytes imagePixelHash(const Bytes& imageBytes, ImageShiftSignature* shift) override {
        UINT width = 0, height = 0;
        Bytes bgra = decodeImageToBgra(imageBytes, width, height);
        if (bgra.empty()) return {};
        const Bytes pixelDigest = sha256(bgra);
        if (shift) *shift = dibShiftSignature(std::move(bgra), width, height);
        Bytes combined;
        combined.reserve(8 + pixelDigest.size());
        storeLE32(combined, static_cast<std::uint32_t>(width));
        storeLE32(combined, static_cast<std::uint32_t>(height));
        append(combined, pixelDigest);
        return sha256(combined);
    }

    void requestDisplayWake() override {
        SetThreadExecutionState(ES_DISPLAY_REQUIRED);
    }

    bool inputDesktopAvailable() override {
        // GetCursorPos requires the calling thread to be on the input desktop.
        POINT cursor{};
        return GetCursorPos(&cursor) != FALSE;
    }

    void applyInput(const InjectionBatch& batch) override {
        ensureFreshDisplayCache();
        RECT bounds{};
        double scale = cachedDisplayScale_;
        double logicalOriginX = 0.0;
        double logicalOriginY = 0.0;
        bool haveBounds = false;
        for (const auto& display : cachedDisplays_) {
            if (display.id == batch.displayId) {
                bounds.left = static_cast<LONG>(display.x);
                bounds.top = static_cast<LONG>(display.y);
                bounds.right = static_cast<LONG>(display.x + display.width);
                bounds.bottom = static_cast<LONG>(display.y + display.height);
                if (std::isfinite(display.scale) && display.scale >= 0.5 && display.scale <= 6.0) {
                    scale = display.scale;
                }
                logicalOriginX = std::round(display.x / scale);
                logicalOriginY = std::round(display.y / scale);
                haveBounds = true;
                break;
            }
        }
        if (!haveBounds) {
            bounds.left = cachedVirtualLeft_;
            bounds.top = cachedVirtualTop_;
            bounds.right = bounds.left + cachedVirtualWidth_;
            bounds.bottom = bounds.top + cachedVirtualHeight_;
            logicalOriginX = std::round(bounds.left / scale);
            logicalOriginY = std::round(bounds.top / scale);
        }
        std::vector<INPUT> inputs;
        inputs.reserve(batch.events.size() * 2);
        auto flush = [&]() {
            if (inputs.empty()) return;
            if (SendInput(static_cast<UINT>(inputs.size()), inputs.data(), sizeof(INPUT)) != inputs.size())
                throw std::runtime_error("SendInput incomplete, Win32=" + std::to_string(GetLastError()));
            inputs.clear();
        };
        for (const auto& event : batch.events) {
            switch (event.kind) {
                case InjectionEvent::Kind::anchor: {
                    pointerX_.position = event.x;
                    pointerY_.position = event.y;
                    inputs.push_back(absoluteInput(bounds, logicalOriginX, logicalOriginY, scale));
                    break;
                }
                case InjectionEvent::Kind::move: {
                    pointerX_.position += event.x;
                    pointerY_.position += event.y;
                    inputs.push_back(absoluteInput(bounds, logicalOriginX, logicalOriginY, scale));
                    break;
                }
                case InjectionEvent::Kind::scrollContinuous: {
                    INPUT input{};
                    input.type = INPUT_MOUSE;
                    input.mi.mouseData = static_cast<DWORD>(static_cast<LONG>(
                        std::lround(event.y * scrollScale + scrollRemainderY_)));
                    scrollRemainderY_ += event.y * scrollScale - static_cast<LONG>(input.mi.mouseData);
                    input.mi.dwFlags = MOUSEEVENTF_WHEEL;
                    inputs.push_back(input);
                    if (event.x != 0) {
                        INPUT horizontal{};
                        horizontal.type = INPUT_MOUSE;
                        horizontal.mi.mouseData = static_cast<DWORD>(static_cast<LONG>(
                            std::lround(event.x * scrollScale + scrollRemainderX_)));
                        scrollRemainderX_ +=
                            event.x * scrollScale - static_cast<LONG>(horizontal.mi.mouseData);
                        horizontal.mi.dwFlags = MOUSEEVENTF_HWHEEL;
                        inputs.push_back(horizontal);
                    }
                    break;
                }
                case InjectionEvent::Kind::scrollDiscrete: {
                    INPUT vertical{};
                    vertical.type = INPUT_MOUSE;
                    vertical.mi.mouseData = static_cast<DWORD>(
                        static_cast<LONG>(std::lround(event.y)) * WHEEL_DELTA);
                    vertical.mi.dwFlags = MOUSEEVENTF_WHEEL;
                    if (vertical.mi.mouseData != 0) inputs.push_back(vertical);
                    if (event.x != 0) {
                        INPUT horizontal{};
                        horizontal.type = INPUT_MOUSE;
                        horizontal.mi.mouseData = static_cast<DWORD>(
                            static_cast<LONG>(std::lround(event.x)) * WHEEL_DELTA);
                        horizontal.mi.dwFlags = MOUSEEVENTF_HWHEEL;
                        inputs.push_back(horizontal);
                    }
                    break;
                }
                case InjectionEvent::Kind::keyDown:
                case InjectionEvent::Kind::keyUp:
                case InjectionEvent::Kind::keyRepeat: {
                    if (event.control.type != InputControl::Type::key) break;
                    if (event.control.page == macAuxPage) {
                        // NX_KEYTYPE_BRIGHTNESS_UP / DOWN. Other auxiliary usages
                        // must never alias ordinary page-7 keys (e.g. Caps -> A).
                        const auto key = event.control.usage;
                        if (haveBounds && event.kind != InjectionEvent::Kind::keyUp && (key == 2 || key == 3))
                            brightness_.enqueue(batch.displayId, bounds, key == 2 ? 1 : -1);
                        break;
                    }
                    if (event.control.page != 7) break;
                    const auto it = hidScans().find(event.control.usage);
                    if (it == hidScans().end()) break;
                    INPUT input{};
                    input.type = INPUT_KEYBOARD;
                    input.ki.wScan = it->second.scan;
                    input.ki.dwFlags = KEYEVENTF_SCANCODE;
                    if (it->second.extended) input.ki.dwFlags |= KEYEVENTF_EXTENDEDKEY;
                    if (event.kind == InjectionEvent::Kind::keyUp) {
                        input.ki.dwFlags |= KEYEVENTF_KEYUP;
                        pressedKeys_.erase((it->second.extended ? 0x100 : 0) | it->second.scan);
                    } else {
                        if (event.kind == InjectionEvent::Kind::keyDown)
                            pressedKeys_.insert((it->second.extended ? 0x100 : 0) | it->second.scan);
                    }
                    inputs.push_back(input);
                    break;
                }
                case InjectionEvent::Kind::buttonDown:
                case InjectionEvent::Kind::buttonUp: {
                    if (event.control.type != InputControl::Type::button) break;
                    INPUT input{};
                    input.type = INPUT_MOUSE;
                    const bool down = event.kind == InjectionEvent::Kind::buttonDown;
                    switch (event.control.button) {
                        case 0: input.mi.dwFlags = down ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP; break;
                        case 1: input.mi.dwFlags = down ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP; break;
                        case 2: input.mi.dwFlags = down ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP; break;
                        case 3:
                        case 4:
                            input.mi.dwFlags = down ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP;
                            input.mi.mouseData = event.control.button == 3 ? XBUTTON1 : XBUTTON2;
                            break;
                        default: break;
                    }
                    if (input.mi.dwFlags == 0) break;
                    if (down) pressedButtons_.insert(event.control.button);
                    else pressedButtons_.erase(event.control.button);
                    inputs.push_back(input);
                    break;
                }
            }
        }
        flush();
    }

    void releaseInput() override {
        brightness_.cancel();
        std::vector<INPUT> inputs;
        for (auto key : pressedKeys_) {
            INPUT input{};
            input.type = INPUT_KEYBOARD;
            input.ki.wScan = static_cast<WORD>(key & 0xFF);
            input.ki.dwFlags = KEYEVENTF_SCANCODE | KEYEVENTF_KEYUP;
            if (key & 0x100) input.ki.dwFlags |= KEYEVENTF_EXTENDEDKEY;
            inputs.push_back(input);
        }
        for (auto button : pressedButtons_) {
            INPUT input{};
            input.type = INPUT_MOUSE;
            switch (button) {
                case 0: input.mi.dwFlags = MOUSEEVENTF_LEFTUP; break;
                case 1: input.mi.dwFlags = MOUSEEVENTF_RIGHTUP; break;
                case 2: input.mi.dwFlags = MOUSEEVENTF_MIDDLEUP; break;
                case 3:
                case 4:
                    input.mi.dwFlags = MOUSEEVENTF_XUP;
                    input.mi.mouseData = button == 3 ? XBUTTON1 : XBUTTON2;
                    break;
                default: break;
            }
            if (input.mi.dwFlags != 0) inputs.push_back(input);
        }
        if (!inputs.empty()) SendInput(static_cast<UINT>(inputs.size()), inputs.data(), sizeof(INPUT));
        pressedKeys_.clear();
        pressedButtons_.clear();
        pointerX_ = {}; pointerY_ = {};
        scrollRemainderX_ = scrollRemainderY_ = 0;
    }

    bool startCapture(std::function<void(const CaptureEvent&)> callback) override {
        if (captureActive_.exchange(true)) return false;
        if (captureThread_.joinable()) captureThread_.join();
        escapeDownAt_ = 0;
        captureCallback_ = std::move(callback);
        emergencyEscape_ = false;
        controlDown_ = false;
        altDown_ = false;
        auto started = std::make_shared<std::promise<bool>>();
        auto future = started->get_future();
        captureThread_ = std::thread([this, started] { captureLoop(started); });
        const bool ok = future.get();
        if (!ok) {
            captureActive_ = false;
            if (captureThread_.joinable()) captureThread_.join();
            captureCallback_ = {};
            return false;
        }
        return true;
    }

    void stopCapture() override {
        escapeDownAt_ = 0;
        if (!captureActive_.exchange(false)) {
            if (captureThread_.joinable()) captureThread_.join();
            captureCallback_ = {};
            return;
        }
        if (captureThreadId_ != 0) PostThreadMessageW(captureThreadId_, WM_QUIT, 0, 0);
        if (captureThread_.joinable()) captureThread_.join();
        captureCallback_ = {};
        captureThreadId_ = 0;
    }

    std::string deviceName() override {
        wchar_t name[256]{};
        DWORD size = static_cast<DWORD>(std::size(name));
        if (GetComputerNameExW(ComputerNameDnsHostname, name, &size) && size > 0) {
            return wideToUtf8(std::wstring(name, size));
        }
        size = static_cast<DWORD>(std::size(name));
        if (GetComputerNameW(name, &size) && size > 0) {
            return wideToUtf8(std::wstring(name, size));
        }
        return "Windows PC";
    }

    std::optional<std::string> currentWifiSsid() override {
#ifdef _WIN32
        return queryWin32WifiSsid();
#else
        return std::nullopt;
#endif
    }

    std::filesystem::path downloadsDirectory() override {
        PWSTR value = nullptr;
        if (FAILED(SHGetKnownFolderPath(FOLDERID_Downloads, KF_FLAG_CREATE, nullptr, &value))) return {};
        std::filesystem::path directory(value); CoTaskMemFree(value); return directory;
    }
    std::optional<std::uint16_t> windowsRdpPort() override {
        auto read = [](const wchar_t* key, const wchar_t* field) -> std::optional<DWORD> {
            DWORD value = 0, size = sizeof(value);
            if (RegGetValueW(HKEY_LOCAL_MACHINE, key, field, RRF_RT_REG_DWORD, nullptr, &value, &size) != ERROR_SUCCESS)
                return std::nullopt;
            return value;
        };
        auto denied = read(L"SOFTWARE\\Policies\\Microsoft\\Windows NT\\Terminal Services", L"fDenyTSConnections");
        if (!denied) denied = read(L"SYSTEM\\CurrentControlSet\\Control\\Terminal Server", L"fDenyTSConnections");
        auto port = read(L"SYSTEM\\CurrentControlSet\\Control\\Terminal Server\\WinStations\\RDP-Tcp", L"PortNumber");
        if (denied.value_or(1) || !port || !*port || *port > 65535) return 0;
        return static_cast<std::uint16_t>(*port);
    }
    std::string dataDirectory() override { return dataDirectory_; }

    void log(const std::string& line) override {
        OutputDebugStringW((L"[DeskFuse] " + utf8ToWide(line) + L"\n").c_str());
        if (logFilePath_.empty()) return;
        std::lock_guard lock(logMutex_);
        if (logBytes_ + line.size() + 1 > 4 * 1024 * 1024) {
            if (logStream_.is_open()) {
                logStream_.flush();
                logStream_.close();
            }
            std::error_code ec;
            std::filesystem::remove(logPath(logFileCount - 1), ec);
            for (int index = logFileCount - 2; index >= 0; --index) {
                if (!std::filesystem::exists(logPath(index), ec)) continue;
                std::filesystem::rename(logPath(index), logPath(index + 1), ec);
                if (!ec) oldestLogStamp_[index + 1] = std::exchange(oldestLogStamp_[index], {});
            }
            if (!std::filesystem::exists(logFilePath_, ec)) logBytes_ = 0;
        }
        if (!logStream_.is_open()) {
            logStream_.open(logFilePath_, std::ios::binary | std::ios::app);
        }
        if (logStream_) {
            logStream_.write(line.data(), static_cast<std::streamsize>(line.size()));
            logStream_.put('\n');
            logStream_.flush();
            if (line.size() >= stampSize && (logBytes_ == 0 || line.compare(0, stampSize, oldestLogStamp_[0]) < 0))
                oldestLogStamp_[0] = line.substr(0, stampSize);
            logBytes_ += static_cast<std::uint64_t>(line.size() + 1);
        }
    }

  private:
    bool openClipboard(DWORD* outError = nullptr) {
        DWORD lastError = 0;
        for (int attempt = 0; attempt < 8; ++attempt) {
            if (OpenClipboard(clipboardWindow_)) return true;
            lastError = GetLastError();
            if (attempt + 1 < 8) Sleep(8);
        }
        if (outError) *outError = lastError;
        return false;
    }

    void ensureFreshDisplayCache() {
        const auto now = GetTickCount64();
        if (!cachedDisplays_.empty() && cachedDisplaysAtMs_ != 0 && now >= cachedDisplaysAtMs_ &&
            now - cachedDisplaysAtMs_ < 2000) {
            return;
        }
        cachedDisplays_ = currentDisplays();
        HMONITOR primary = MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
        cachedDisplayScale_ = monitorDpiScale(primary);
        cachedVirtualLeft_ = GetSystemMetrics(SM_XVIRTUALSCREEN);
        cachedVirtualTop_ = GetSystemMetrics(SM_YVIRTUALSCREEN);
        cachedVirtualWidth_ = std::max(1, GetSystemMetrics(SM_CXVIRTUALSCREEN));
        cachedVirtualHeight_ = std::max(1, GetSystemMetrics(SM_CYVIRTUALSCREEN));
        cachedDisplaysAtMs_ = now;
    }

    std::vector<DisplayDescriptor> currentDisplays() {
        MonitorSearch search;
        EnumDisplayMonitors(nullptr, nullptr, monitorCallback, reinterpret_cast<LPARAM>(&search));
        return search.displays;
    }

    INPUT absoluteInput(const RECT& bounds, double originX, double originY, double scale) const {
        INPUT input{};
        input.type = INPUT_MOUSE;
        input.mi.dx = pointerX_.absolute(originX, scale, bounds.left, bounds.right, cachedVirtualLeft_, cachedVirtualWidth_);
        input.mi.dy = pointerY_.absolute(originY, scale, bounds.top, bounds.bottom, cachedVirtualTop_, cachedVirtualHeight_);
        input.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
        return input;
    }

    static Win32Platform* captureOwner_;
    static Win32Platform* edgeOwner_;
    static LRESULT CALLBACK keyboardHook(int code, WPARAM wParam, LPARAM lParam);
    static LRESULT CALLBACK mouseHook(int code, WPARAM wParam, LPARAM lParam);
    static LRESULT CALLBACK edgeMouseHook(int code, WPARAM wParam, LPARAM lParam);
    static LRESULT CALLBACK activationKeyHook(int code, WPARAM wParam, LPARAM lParam);
    void signalLocalActivation(HWND target, bool keyboard = false);
    LRESULT handleKeyboard(WPARAM wParam, LPARAM lParam);
    LRESULT handleMouse(WPARAM wParam, LPARAM lParam);
    LRESULT handleEdgeMouse(WPARAM wParam, LPARAM lParam);
    void captureLoop(const std::shared_ptr<std::promise<bool>>& started);
    void edgeLoop(const std::shared_ptr<std::promise<bool>>& started);
    void emitCapture(CaptureEvent event) {
        if (!captureActive_) return;
        if (captureCallback_) captureCallback_(event);
    }

    BrightnessWorker brightness_;
    FileDragSTA fileDrag_;
    std::thread captureThread_;
    std::atomic<bool> captureActive_{false};
    HWND sampledWindow_ = nullptr;
    std::atomic<HWND> gameWindow_{nullptr};
    std::function<void(const CaptureEvent&)> captureCallback_;
    DWORD captureThreadId_ = 0;
    HHOOK keyboardHandle_ = nullptr;
    HHOOK mouseHandle_ = nullptr;
    POINT freezePoint_{};
    std::atomic<bool> controlDown_{false};
    std::atomic<bool> altDown_{false};
    bool emergencyEscape_ = false;

    std::thread edgeThread_;
    std::atomic<bool> edgeActive_{false};
    std::atomic<bool> monitorGroupPause_{false};
    std::atomic<std::uint64_t> escapeDownAt_{0};
    std::atomic<bool> handoffOnly_{false};
    std::atomic<bool> shareKeyboard_{true}, shareMouse_{true};
    std::function<void(const EdgeSample&)> edgeCallback_;
    DWORD edgeThreadId_ = 0;
    HHOOK edgeMouseHandle_ = nullptr;
    std::mutex edgeMutex_;
    POINT lastEdgePoint_{};
    bool edgePointInitialized_ = false;

    std::string dataDirectory_;
    std::string logPath_;
    std::mutex logMutex_;
    std::filesystem::path logFilePath_;
    std::filesystem::path logPath(int index) const {
        auto path = logFilePath_;
        if (index) path += "." + std::to_string(index);
        return path;
    }
    static constexpr int logFileCount = 12;
    static constexpr std::size_t stampSize = 24;
    std::array<std::string, logFileCount> oldestLogStamp_;
    PTP_TIMER logPruneTimer_ = nullptr;

    static void CALLBACK pruneTimerCallback(PTP_CALLBACK_INSTANCE, void* context, PTP_TIMER) {
        try {
            static_cast<Win32Platform*>(context)->pruneExpiredLogs();
        } catch (...) {
            // A failed cleanup must not terminate the native host.
        }
    }

    static bool replaceLog(const std::filesystem::path& path, const std::string& contents) {
        if (contents.empty()) return DeleteFileW(path.c_str()) != FALSE;
        auto temporary = path;
        temporary += L".prune-" + std::to_wstring(GetCurrentProcessId()) + L"-" + std::to_wstring(GetTickCount64());
        HANDLE output = CreateFileW(temporary.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (output == INVALID_HANDLE_VALUE) return false;
        DWORD written = 0;
        const bool ok = WriteFile(output, contents.data(), static_cast<DWORD>(contents.size()), &written, nullptr) &&
                        written == contents.size() && FlushFileBuffers(output);
        CloseHandle(output);
        if (ok && MoveFileExW(temporary.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING)) return true;
        DeleteFileW(temporary.c_str());
        return false;
    }

    void pruneExpiredLogs() {
        using namespace std::chrono;
        const auto cutoff = floor<milliseconds>(system_clock::now() - days(7));
        const auto whole = floor<seconds>(cutoff);
        const auto value = system_clock::to_time_t(whole);
        std::tm utc{};
        char stamp[stampSize + 1]{};
        if (gmtime_s(&utc, &value) != 0 || !std::strftime(stamp, sizeof(stamp), "%Y-%m-%dT%H:%M:%S", &utc)) return;
        std::snprintf(stamp + 19, 6, ".%03dZ", static_cast<int>((cutoff - whole).count()));

        for (int index = 0; index < logFileCount; ++index) {
            // Release between files. Recent logs need no disk I/O until their oldest
            // entry expires, including files moved to another slot by rotation.
            std::lock_guard lock(logMutex_);
            auto& oldest = oldestLogStamp_[index];
            if (oldest >= stamp) continue;
            const auto path = logPath(index);
            std::error_code ec;
            if (!std::filesystem::is_regular_file(std::filesystem::symlink_status(path, ec))) continue;
            std::ifstream input(path, std::ios::binary);
            if (!input) continue;

            // Engine records start with fixed-width UTC timestamps. A continuation
            // line inherits the decision for the preceding record.
            bool keep = true, expired = false;
            std::string retained, line, earliest;
            while (std::getline(input, line)) {
                if (line.size() > stampSize && line[4] == '-' && line[7] == '-' && line[10] == 'T' &&
                    line[13] == ':' && line[16] == ':' && line[19] == '.' && line[23] == 'Z' && line[24] == ' ') {
                    const std::string_view date(line.data(), stampSize);
                    keep = date >= stamp;
                    if (!keep) expired = true;
                    else if (earliest.empty() || date < earliest) earliest = date;
                }
                if (keep) {
                    retained += line;
                    if (!input.eof()) retained += '\n';
                }
            }
            if (input.bad() || !input.eof()) continue;
            input.close();
            // Legacy files without recognizable records still age out by file time.
            if (earliest.empty() && !expired) {
                const auto modified = std::filesystem::last_write_time(path, ec);
                if (ec || modified >= std::filesystem::file_time_type::clock::now() - days(7)) continue;
                expired = true;
                retained.clear();
            }
            if (expired) {
                if (index == 0 && logStream_.is_open()) logStream_.close();
                if (!replaceLog(path, retained)) continue;
                if (index == 0) logBytes_ = retained.size();
            }
            oldest = std::move(earliest);
        }
    }
    std::ofstream logStream_;
    std::uint64_t logBytes_ = 0;
    std::vector<DisplayDescriptor> cachedDisplays_;
    double cachedDisplayScale_ = 1.0;
    int cachedVirtualLeft_ = 0;
    int cachedVirtualTop_ = 0;
    int cachedVirtualWidth_ = 1920;
    int cachedVirtualHeight_ = 1080;
    std::uint64_t cachedDisplaysAtMs_ = 0;
    HWND clipboardWindow_ = nullptr;
    UINT htmlFormat_ = 0;
    UINT rtfFormat_ = 0;
    UINT pngFormat_ = 0;
    UINT deskfuseOriginFormat_ = 0;
    UINT canIncludeHistoryFormat_ = 0;
    UINT canUploadCloudFormat_ = 0;
    UINT excludeMonitorFormat_ = 0;
    UINT clipboardViewerIgnoreFormat_ = 0;
    std::set<std::uint16_t> pressedKeys_;
    std::set<std::uint8_t> pressedButtons_;
    RemotePointerAxis pointerX_;
    RemotePointerAxis pointerY_;
    double scrollRemainderX_ = 0;
    double scrollRemainderY_ = 0;
    double scrollScale = 12.0;
};

Win32Platform* Win32Platform::captureOwner_ = nullptr;
Win32Platform* Win32Platform::edgeOwner_ = nullptr;

// ShowCursor is tied to an input queue. Own only the parked pixel so another
// application's WM_SETCURSOR cannot expose the local pointer during capture.
class CaptureCursor {
  public:
    void relinquish() { moved_ = false; }

    bool park(POINT& frozen) {
        if (!GetCursorPos(&origin_)) return false;
        WNDCLASSW cls{};
        cls.hInstance = instance_;
        cls.lpszClassName = className_;
        cls.lpfnWndProc = windowProc;
        cls.hbrBackground = static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
        registered_ = RegisterClassW(&cls) != 0;
        if (!registered_) return false;

        const int x = GetSystemMetrics(SM_CXSCREEN) / 2;
        const int y = GetSystemMetrics(SM_CYSCREEN) / 2;
        window_ = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_LAYERED | WS_EX_TOPMOST,
                                  className_, L"", WS_POPUP, x, y, 1, 1, nullptr, nullptr, instance_, nullptr);
        // Alpha zero would let hit testing through to the window underneath.
        if (!window_ || !SetLayeredWindowAttributes(window_, 0, 1, LWA_ALPHA)) return false;
        if (!SetCursorPos(x, y)) return false;
        moved_ = true;
        // Clipping and DPI conversion can change the actual parking point.
        if (!GetCursorPos(&frozen) ||
            !SetWindowPos(window_, HWND_TOPMOST, frozen.x, frozen.y, 1, 1, SWP_NOACTIVATE | SWP_SHOWWINDOW))
            return false;
        SetCursor(nullptr);
        return true;
    }

    ~CaptureCursor() {
        if (window_) DestroyWindow(window_);
        if (registered_) UnregisterClassW(className_, instance_);
        if (moved_) SetCursorPos(origin_.x, origin_.y);
    }

  private:
    static LRESULT CALLBACK windowProc(HWND window, UINT message, WPARAM wParam, LPARAM lParam) {
        if (message == WM_SETCURSOR) {
            SetCursor(nullptr);
            return TRUE;
        }
        return DefWindowProcW(window, message, wParam, lParam);
    }

    static constexpr auto className_ = L"DeskFuse.CaptureCursor";
    HINSTANCE instance_ = GetModuleHandleW(nullptr);
    HWND window_ = nullptr;
    POINT origin_{};
    bool registered_ = false;
    bool moved_ = false;
};

void Win32Platform::captureLoop(const std::shared_ptr<std::promise<bool>>& started) {
    captureThreadId_ = GetCurrentThreadId();
    // Park before installing WH_MOUSE_LL. A game owns the current position
    // when it takes over, so never warp back to the old seam on that exit.
    CaptureCursor cursor;
    if (shareMouse_ && !cursor.park(freezePoint_)) {
        started->set_value(false);
        return;
    }
    captureOwner_ = this;

    HINSTANCE instance = GetModuleHandleW(nullptr);
    keyboardHandle_ = SetWindowsHookExW(WH_KEYBOARD_LL, keyboardHook, instance, 0);
    if (shareMouse_) mouseHandle_ = SetWindowsHookExW(WH_MOUSE_LL, mouseHook, instance, 0);
    if (!keyboardHandle_ || (shareMouse_ && !mouseHandle_)) {
        if (keyboardHandle_) UnhookWindowsHookEx(keyboardHandle_);
        if (mouseHandle_) UnhookWindowsHookEx(mouseHandle_);
        keyboardHandle_ = mouseHandle_ = nullptr;
        captureOwner_ = nullptr;
        started->set_value(false);
        return;
    }
    started->set_value(true);
    MSG message{};
    while (GetMessageW(&message, nullptr, 0, 0) > 0) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
    if (captureActive_.exchange(false)) {
        CaptureEvent event;
        event.kind = CaptureEvent::Kind::emergency;
        if (captureCallback_) captureCallback_(event);
    }
    if (keyboardHandle_) UnhookWindowsHookEx(keyboardHandle_);
    if (mouseHandle_) UnhookWindowsHookEx(mouseHandle_);
    keyboardHandle_ = mouseHandle_ = nullptr;
    if (captureOwner_ == this) captureOwner_ = nullptr;
    if (gameWindow_.load()) cursor.relinquish();
}

void Win32Platform::edgeLoop(const std::shared_ptr<std::promise<bool>>& started) {
    edgeThreadId_ = GetCurrentThreadId();
    edgeOwner_ = this;
    HINSTANCE instance = GetModuleHandleW(nullptr);
    const bool watchMouse = !gameWindow_.load();
    if (watchMouse) edgeMouseHandle_ = SetWindowsHookExW(WH_MOUSE_LL, edgeMouseHook, instance, 0);
    const HHOOK activationKeys = SetWindowsHookExW(WH_KEYBOARD_LL, activationKeyHook, instance, 0);
    if (watchMouse ? !edgeMouseHandle_ : !activationKeys) {
        if (activationKeys) UnhookWindowsHookEx(activationKeys);
        edgeOwner_ = nullptr;
        started->set_value(false);
        return;
    }
    started->set_value(true);
    MSG message{};
    while (GetMessageW(&message, nullptr, 0, 0) > 0) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
    if (activationKeys) UnhookWindowsHookEx(activationKeys);
    if (edgeMouseHandle_) UnhookWindowsHookEx(edgeMouseHandle_);
    edgeMouseHandle_ = nullptr;
    if (edgeOwner_ == this) edgeOwner_ = nullptr;
}

void Win32Platform::signalLocalActivation(HWND target, bool keyboard) {
    DWORD pid = 0;
    if (target) GetWindowThreadProcessId(target, &pid);
    if (pid == GetCurrentProcessId() || !edgeCallback_) return;
    EdgeSample sample{};
    sample.localActivation = true;
    sample.keyboardActivation = keyboard;
    edgeCallback_(sample);
}

LRESULT CALLBACK Win32Platform::activationKeyHook(int code, WPARAM wParam, LPARAM lParam) {
    auto* owner = edgeOwner_;
    if (code == HC_ACTION && owner && owner->edgeActive_ && !owner->captureActive_) {
        const auto* info = reinterpret_cast<const KBDLLHOOKSTRUCT*>(lParam);
        const bool down = wParam == WM_KEYDOWN || wParam == WM_SYSKEYDOWN;
        if (!(info->flags & LLKHF_INJECTED)) {
            if (owner->monitorGroupPause_ && info->vkCode == VK_ESCAPE) {
                owner->observeEscape(down);
            } else if (owner->shareKeyboard_ && owner->handoffOnly_ && down &&
                       !(GetAsyncKeyState(static_cast<int>(info->vkCode)) & 0x8000)) {
                // The low-level hook runs before the async key state is updated.
                // Ignore injected input and repeats. Only an activation bit is queued.
                owner->signalLocalActivation(GetForegroundWindow(), true);
            }
        }
    }
    return CallNextHookEx(nullptr, code, wParam, lParam);
}

LRESULT CALLBACK Win32Platform::edgeMouseHook(int code, WPARAM wParam, LPARAM lParam) {
    auto* owner = edgeOwner_;
    if (code >= 0 && owner && owner->shareMouse_ && owner->edgeActive_ && !owner->captureActive_) {
        owner->handleEdgeMouse(wParam, lParam);
    }
    return CallNextHookEx(nullptr, code, wParam, lParam);
}

LRESULT Win32Platform::handleEdgeMouse(WPARAM wParam, LPARAM lParam) {
    const auto* info = reinterpret_cast<const MSLLHOOKSTRUCT*>(lParam);
    if (info->flags & LLMHF_INJECTED) {
        // Do not join the last physical position to a move made by a different mouse.
        if (handoffOnly_) {
            std::lock_guard lock(edgeMutex_);
            edgePointInitialized_ = false;
        }
        return 0;
    }
    if (handoffOnly_ && wParam != WM_MOUSEMOVE) {
        if (wParam == WM_LBUTTONDOWN || wParam == WM_RBUTTONDOWN || wParam == WM_MBUTTONDOWN ||
            wParam == WM_XBUTTONDOWN || wParam == WM_MOUSEWHEEL || wParam == WM_MOUSEHWHEEL) {
            signalLocalActivation(WindowFromPoint(info->pt));
        }
        return 0;
    }
    if (wParam != WM_MOUSEMOVE) return 0;

    EdgeSample sample{};
    sample.leftButtonHeld = leftButtonHeld();
    bool emit = false;
    {
        std::lock_guard lock(edgeMutex_);
        if (!edgePointInitialized_) {
            lastEdgePoint_ = info->pt;
            edgePointInitialized_ = true;
        } else {
            sample.prevX = static_cast<double>(lastEdgePoint_.x);
            sample.prevY = static_cast<double>(lastEdgePoint_.y);
            sample.curX = static_cast<double>(info->pt.x);
            sample.curY = static_cast<double>(info->pt.y);
            emit = (sample.curX != sample.prevX || sample.curY != sample.prevY);
        }
        // Clamp lastEdgePoint_ to the monitor bounds so pushing against an outer border
        // continues to produce positive outward motion on subsequent moves.
        POINT clamped = info->pt;
        if (HMONITOR monitor = MonitorFromPoint(info->pt, MONITOR_DEFAULTTONEAREST)) {
            MONITORINFO mi{};
            mi.cbSize = sizeof(mi);
            if (GetMonitorInfoW(monitor, &mi)) {
                clamped.x = std::clamp(clamped.x, mi.rcMonitor.left, mi.rcMonitor.right - 1);
                clamped.y = std::clamp(clamped.y, mi.rcMonitor.top, mi.rcMonitor.bottom - 1);
            }
        }
        lastEdgePoint_ = clamped;
    }
    if (emit && edgeActive_ && edgeCallback_) {
        edgeCallback_(sample);
    }
    return 0;
}

LRESULT CALLBACK Win32Platform::keyboardHook(int code, WPARAM wParam, LPARAM lParam) {
    auto* owner = captureOwner_;
    if (code < 0 || !owner || !owner->captureActive_ || owner->gameWindow_.load()) return CallNextHookEx(nullptr, code, wParam, lParam);
    return owner->handleKeyboard(wParam, lParam);
}

LRESULT CALLBACK Win32Platform::mouseHook(int code, WPARAM wParam, LPARAM lParam) {
    auto* owner = captureOwner_;
    if (code < 0 || !owner || !owner->captureActive_ || owner->gameWindow_.load()) return CallNextHookEx(nullptr, code, wParam, lParam);
    return owner->handleMouse(wParam, lParam);
}

LRESULT Win32Platform::handleKeyboard(WPARAM wParam, LPARAM lParam) {
    const auto* info = reinterpret_cast<const KBDLLHOOKSTRUCT*>(lParam);
    if (info->flags & LLKHF_INJECTED) return CallNextHookEx(nullptr, HC_ACTION, wParam, lParam);
    const bool down = wParam == WM_KEYDOWN || wParam == WM_SYSKEYDOWN;
    if (info->vkCode == VK_ESCAPE) observeEscape(down);
    if (info->vkCode == VK_CONTROL || info->vkCode == VK_LCONTROL || info->vkCode == VK_RCONTROL) {
        controlDown_ = down;
    } else if (info->vkCode == VK_MENU || info->vkCode == VK_LMENU || info->vkCode == VK_RMENU) {
        altDown_ = down;
    } else if (down && info->vkCode == VK_ESCAPE && controlDown_ && altDown_) {
        emergencyEscape_ = true;
        emitCapture({CaptureEvent::Kind::emergency});
        return 1;
    } else if (!down && info->vkCode == VK_ESCAPE && emergencyEscape_) {
        emergencyEscape_ = false;
        return 1;
    }
    // Keep Ctrl+Alt+Esc above, but leave all other keystrokes on this PC in mouse-only mode.
    if (!shareKeyboard_) return CallNextHookEx(nullptr, HC_ACTION, wParam, lParam);
    auto control = hidControlFromKeyboard(*info);
    if (!control) return 1;
    CaptureEvent event;
    event.kind = down ? CaptureEvent::Kind::keyDown : CaptureEvent::Kind::keyUp;
    event.control = *control;
    emitCapture(event);
    return 1;
}

LRESULT Win32Platform::handleMouse(WPARAM wParam, LPARAM lParam) {
    const auto* info = reinterpret_cast<const MSLLHOOKSTRUCT*>(lParam);
    if (info->flags & LLMHF_INJECTED) {
        // A peer can operate an app hosted here with our shared mouse. Its SendInput
        // moves the OS cursor, so the next physical delta starts at that new point.
        const auto result = CallNextHookEx(nullptr, HC_ACTION, wParam, lParam);
        if (!result && wParam == WM_MOUSEMOVE) freezePoint_ = info->pt;
        return result;
    }
    CaptureEvent event;
    switch (wParam) {
        case WM_MOUSEMOVE: {
            // Suppressed physical moves never advance the OS cursor or the baseline.
            const int dx = info->pt.x - freezePoint_.x;
            const int dy = info->pt.y - freezePoint_.y;
            if (dx == 0 && dy == 0) return 1;
            event.kind = CaptureEvent::Kind::move;
            event.dx = dx;
            event.dy = dy;
            emitCapture(event);
            return 1;
        }
        case WM_LBUTTONDOWN:
        case WM_LBUTTONUP:
            event.control = InputControl::mouseButton(0);
            event.kind = wParam == WM_LBUTTONDOWN ? CaptureEvent::Kind::buttonDown
                                                  : CaptureEvent::Kind::buttonUp;
            break;
        case WM_RBUTTONDOWN:
        case WM_RBUTTONUP:
            event.control = InputControl::mouseButton(1);
            event.kind = wParam == WM_RBUTTONDOWN ? CaptureEvent::Kind::buttonDown
                                                  : CaptureEvent::Kind::buttonUp;
            break;
        case WM_MBUTTONDOWN:
        case WM_MBUTTONUP:
            event.control = InputControl::mouseButton(2);
            event.kind = wParam == WM_MBUTTONDOWN ? CaptureEvent::Kind::buttonDown
                                                  : CaptureEvent::Kind::buttonUp;
            break;
        case WM_XBUTTONDOWN:
        case WM_XBUTTONUP: {
            const WORD button = HIWORD(info->mouseData);
            event.control = InputControl::mouseButton(button == XBUTTON1 ? 3 : 4);
            event.kind = wParam == WM_XBUTTONDOWN ? CaptureEvent::Kind::buttonDown
                                                  : CaptureEvent::Kind::buttonUp;
            break;
        }
        case WM_MOUSEWHEEL: {
            const SHORT delta = GET_WHEEL_DELTA_WPARAM(info->mouseData);
            event.kind = CaptureEvent::Kind::scroll;
            event.scrollY = static_cast<double>(delta) / WHEEL_DELTA;
            break;
        }
        case WM_MOUSEHWHEEL: {
            const SHORT delta = GET_WHEEL_DELTA_WPARAM(info->mouseData);
            event.kind = CaptureEvent::Kind::scroll;
            event.scrollX = static_cast<double>(delta) / WHEEL_DELTA;
            break;
        }
        default:
            return 1;
    }
    emitCapture(event);
    return 1;
}

std::unique_ptr<Platform> makeWin32Platform(const std::string& directory) {
    return std::make_unique<Win32Platform>(directory);
}

}  // namespace dfw
