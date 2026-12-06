// Windows-only smoke test for the parts that cannot be exercised on macOS:
// OpenSSL identity/certificate handling, WIC clipboard conversion, display
// enumeration and low-level hook installation. It does not connect to a peer.
#define _WIN32_WINNT 0x0A00
#include <winsock2.h>
#include <windows.h>

#include <objbase.h>

#include <cstdio>
#include <map>
#include <string>

#include "common/crypto.hpp"
#include "common/tls.hpp"
#include "platform/platform.hpp"

using namespace dfw;

namespace {
const unsigned char kPng1x1[] = {
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
    0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
    0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0xF8, 0xCF, 0xC0, 0xF0,
    0x1F, 0x00, 0x05, 0x00, 0x01, 0xFF, 0x89, 0x99, 0x3D, 0x1D, 0x00, 0x00,
    0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82};

int failures = 0;
void check(bool condition, const char* name, const std::string& detail = {}) {
    std::printf("%s %s%s%s\n", condition ? "PASS" : "FAIL", name,
                detail.empty() ? "" : "  ", detail.c_str());
    if (!condition) ++failures;
}
}  // namespace

int main() {
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    platformNetworkInit();
    char tempPath[MAX_PATH]{};
    GetTempPathA(MAX_PATH, tempPath);
    const std::string directory = std::string(tempPath) + "deskfuse-selftest";
    auto platform = makeWin32Platform(directory);

    std::printf("DeskFuse Windows self-test\n");
    const auto displays = platform->displays();
    for (const auto& display : displays) {
        std::printf("DISPLAY %s %s %.0fx%.0f at %.0f,%.0f\n", display.id.c_str(),
                    display.name.c_str(), display.width, display.height, display.x, display.y);
    }
    check(!displays.empty(), "display enumeration");

    std::string identityError;
    auto identity = Identity::loadOrCreate(directory + "/identity", &identityError);
    check(identity.has_value(), "identity load/create", identityError);
    if (identity) {
        std::string certError;
        auto cert = verifyDeskFuseCertificate(identity->certificateDer, identity->deviceId,
                                               &certError);
        check(cert.has_value(), "certificate pin validation", certError);
        std::printf("DEVICE %s\n", deviceIdFingerprint(identity->deviceId).c_str());
    }

    auto previous = platform->readClipboard();
    const bool clipboardNotifications = platform->startClipboardNotifications();
    check(clipboardNotifications, "clipboard notification registration");
    if (clipboardNotifications) platform->clipboardMayHaveChanged();
    const std::string marker = "DeskFuse Windows self-test";
    std::map<std::string, Bytes> text;
    text["public.utf8-plain-text"] = Bytes(marker.begin(), marker.end());
    check(platform->writeClipboard(text), "clipboard text write");
    bool clipboardUpdate = false;
    for (int attempt = 0; clipboardNotifications && attempt < 20 && !clipboardUpdate; ++attempt) {
        clipboardUpdate = platform->clipboardMayHaveChanged();
        if (!clipboardUpdate) Sleep(10);
    }
    check(clipboardUpdate, "WM_CLIPBOARDUPDATE delivery");
    platform->stopClipboardNotifications();
    auto readBack = platform->readClipboard();
    const bool textOk =
        readBack.hasSnapshot() && readBack.snapshot.formats.contains("public.utf8-plain-text") &&
        std::string(readBack.snapshot.formats.at("public.utf8-plain-text").begin(),
                    readBack.snapshot.formats.at("public.utf8-plain-text").end()) == marker;
    check(textOk, "clipboard text readback");

    std::map<std::string, Bytes> htmlFormats;
    const std::string htmlFragment = "<code>bash -n scripts/build.sh</code>";
    htmlFormats["public.utf8-plain-text"] = Bytes(marker.begin(), marker.end());
    htmlFormats["public.html"] = Bytes(htmlFragment.begin(), htmlFragment.end());
    check(platform->writeClipboard(htmlFormats), "clipboard HTML write");
    Sleep(80);
    auto htmlBack = platform->readClipboard();
    const bool htmlOk =
        htmlBack.hasSnapshot() && htmlBack.snapshot.isOwnPublication &&
        htmlBack.snapshot.formats.contains("public.html") &&
        std::string(htmlBack.snapshot.formats.at("public.html").begin(),
                    htmlBack.snapshot.formats.at("public.html").end()) == htmlFragment;
    check(htmlOk, "clipboard HTML roundtrip + origin marker");

    std::map<std::string, Bytes> image;
    image["public.png"] = Bytes(kPng1x1, kPng1x1 + sizeof(kPng1x1));
    check(platform->writeClipboard(image), "clipboard PNG write");
    Sleep(80);
    auto imageBack = platform->readClipboard();
    check(imageBack.hasSnapshot() && imageBack.snapshot.formats.contains("public.png") &&
              !imageBack.snapshot.formats.at("public.png").empty() &&
              platform->imagePixelHash(image["public.png"]) ==
                  platform->imagePixelHash(imageBack.snapshot.formats.at("public.png")),
          "clipboard PNG/DIB roundtrip + pixel hash");

    if (previous.hasSnapshot()) {
        platform->writeClipboard(previous.snapshot.formats);
    } else {
        std::map<std::string, Bytes> empty;
        (void)empty;
    }

    const bool capture = platform->startCapture([](const CaptureEvent&) {});
    platform->stopCapture();
    check(capture, "low-level input hook installation");

    platformNetworkShutdown();
    std::printf("%s\n", failures == 0 ? "SELFTEST PASS" : "SELFTEST FAIL");
    return failures == 0 ? 0 : 1;
}
