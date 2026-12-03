#pragma once
#include <memory>
#include <string>
#include "platform/platform.hpp"
namespace dfw {
std::unique_ptr<Platform> makeDevPlatform(const std::string& directory, const std::string& clipboardPath);
void devSimulateCapture(Platform& platform, const CaptureEvent& event);
}
