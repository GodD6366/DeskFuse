#pragma once

#include "common/json.hpp"

#include <map>

namespace dfw {

// Only the local catalog holds executable paths. The wire carries opaque IDs.
struct WindowsApp {
    std::string id;
    std::string name;
    std::wstring executable;
    bool launchable = false;
};

struct AppWindow {
    std::uint32_t id = 0;
    std::uint32_t pid = 0;
    std::string title;
    int x = 0, y = 0, width = 0, height = 0;
    double scale = 1;
};

using WindowsCatalog = std::map<std::string, WindowsApp>;
Json::Array listWindowsApps(WindowsCatalog& catalog);
std::vector<AppWindow> windowsForApp(const WindowsApp& app);
bool launchWindowsApp(const WindowsApp& app);
bool activateAppWindow(const AppWindow& window);
bool refreshAppWindow(AppWindow& window);
bool appOwnsInput(const AppWindow& window, int x, int y, bool pointer, bool mouseDown);

}  // namespace dfw
