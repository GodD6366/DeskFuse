// Portable development backend used by the macOS interop harness. It replaces
// Win32 clipboard/input with files so the wire protocol and state machines can
// be validated without a Windows machine.
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>

#include "platform/platform.hpp"

namespace dfw {
namespace {
std::string envOr(const char* key, const std::string& fallback) {
    const char* value = std::getenv(key);
    return value && *value ? value : fallback;
}
}  // namespace

class DevPlatform final : public Platform {
  public:
    DevPlatform(std::string directory, std::string clipboardPath, std::string downloads)
        : directory_(std::move(directory)), clipboardPath_(std::move(clipboardPath)), downloads_(std::move(downloads)) {
        std::error_code ec;
        std::filesystem::create_directories(directory_, ec);
        logPath_ = directory_ + "/input.log";
        remoteClipboardPath_ = directory_ + "/remote-clipboard.txt";
        serial_ = 0;
        refreshSerial();
    }

    std::vector<DisplayDescriptor> displays() override {
        DisplayDescriptor display;
        display.id = "dev-display-1";
        display.name = "Development Display";
        display.x = 0;
        display.y = 0;
        display.width = 1920;
        display.height = 1080;
        return {display};
    }

    std::uint64_t clipboardSerial() override {
        refreshSerial();
        return serial_;
    }

    ClipboardReadResult readClipboard() override {
        ClipboardReadResult result;
        std::error_code ec;
        if (!std::filesystem::exists(clipboardPath_, ec)) {
            result.status = ClipboardReadStatus::empty;
            return result;
        }
        std::ifstream in(clipboardPath_, std::ios::binary);
        if (!in) {
            result.status = ClipboardReadStatus::openFailed;
            result.diagnostic = "dev clipboard file unavailable";
            return result;
        }
        std::string text((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
        if (text.empty()) {
            result.status = ClipboardReadStatus::empty;
            return result;
        }
        result.status = ClipboardReadStatus::ok;
        result.snapshot.serial = serial_;
        result.snapshot.formats["public.utf8-plain-text"] = Bytes(text.begin(), text.end());
        result.captureSummary =
            "格式=public.utf8-plain-text (" + std::to_string(text.size()) + " bytes)";
        return result;
    }

    bool writeClipboard(const std::map<std::string, Bytes>& formats) override {
        auto it = formats.find("public.utf8-plain-text");
        if (it == formats.end()) {
            log("dev clipboard: no text representation to write");
            return false;
        }
        std::ofstream out(remoteClipboardPath_, std::ios::binary | std::ios::trunc);
        if (!out) return false;
        out.write(reinterpret_cast<const char*>(it->second.data()),
                  static_cast<std::streamsize>(it->second.size()));
        out.flush();
        if (!out) return false;
        serial_ = std::filesystem::file_time_type::clock::now().time_since_epoch().count();
        return true;
    }

    void applyInput(const InjectionBatch& batch) override {
        std::ofstream out(logPath_, std::ios::app);
        if (!out) return;
        for (const auto& event : batch.events) {
            out << "display=" << batch.displayId << " kind=";
            switch (event.kind) {
                case InjectionEvent::Kind::anchor: out << "anchor"; break;
                case InjectionEvent::Kind::move: out << "move"; break;
                case InjectionEvent::Kind::keyDown: out << "keyDown"; break;
                case InjectionEvent::Kind::keyUp: out << "keyUp"; break;
                case InjectionEvent::Kind::keyRepeat: out << "keyRepeat"; break;
                case InjectionEvent::Kind::buttonDown: out << "buttonDown"; break;
                case InjectionEvent::Kind::buttonUp: out << "buttonUp"; break;
                case InjectionEvent::Kind::scrollContinuous: out << "scrollContinuous"; break;
                case InjectionEvent::Kind::scrollDiscrete: out << "scrollDiscrete"; break;
            }
            out << " x=" << event.x << " y=" << event.y;
            if (event.control.type == InputControl::Type::key)
                out << " page=" << event.control.page << " usage=" << event.control.usage;
            else
                out << " button=" << static_cast<int>(event.control.button);
            out << "\n";
        }
        out.flush();
    }

    void releaseInput() override {
        std::ofstream out(logPath_, std::ios::app);
        if (out) out << "releaseAll\n";
    }

    bool startCapture(std::function<void(const CaptureEvent&)> callback) override {
        captureCallback_ = std::move(callback);
        captureActive_ = true;
        return true;
    }

    void stopCapture() override {
        captureActive_ = false;
        captureCallback_ = {};
    }

    void simulateCapture(const CaptureEvent& event) {
        if (captureActive_ && captureCallback_) captureCallback_(event);
    }

    std::filesystem::path downloadsDirectory() override { return downloads_; }
    std::string dataDirectory() override { return directory_; }

    void log(const std::string& line) override {
        std::cerr << "[dev] " << line << "\n";
    }

  private:
    void refreshSerial() {
        std::error_code ec;
        const auto time = std::filesystem::last_write_time(clipboardPath_, ec);
        if (ec) return;
        serial_ = static_cast<std::uint64_t>(
            std::chrono::duration_cast<std::chrono::nanoseconds>(time.time_since_epoch()).count());
    }

    std::string directory_, downloads_;
    std::string clipboardPath_;
    std::string logPath_;
    std::string remoteClipboardPath_;
    std::uint64_t serial_ = 0;
    bool captureActive_ = false;
    std::function<void(const CaptureEvent&)> captureCallback_;
};

std::unique_ptr<Platform> makeDevPlatform(const std::string& directory, const std::string& clipboardPath, const std::string& downloads) {
    return std::make_unique<DevPlatform>(directory, clipboardPath, downloads);
}

void devSimulateCapture(Platform& platform, const CaptureEvent& event) {
    static_cast<DevPlatform&>(platform).simulateCapture(event);
}

}  // namespace dfw
