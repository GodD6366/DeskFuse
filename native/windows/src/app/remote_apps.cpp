#include "app/remote_apps.hpp"
#include "common/crypto.hpp"

#include <windows.h>
#include <dwmapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <algorithm>
#include <filesystem>

namespace dfw {
namespace {

std::string label(std::wstring_view text) {
    if (text.size() > 200) text = text.substr(0, 200);
    char result[804];
    const int size = WideCharToMultiByte(CP_UTF8, 0, text.data(), static_cast<int>(text.size()),
                                         result, sizeof(result), nullptr, nullptr);
    return std::string(result, size);
}

std::wstring imagePath(DWORD pid) {
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!process) return {};
    wchar_t path[32768];
    DWORD size = static_cast<DWORD>(std::size(path));
    const bool ok = QueryFullProcessImageNameW(process, 0, path, &size);
    CloseHandle(process);
    return ok ? std::wstring(path, size) : std::wstring{};
}

std::string appKey(std::wstring path) {
    CharLowerBuffW(path.data(), static_cast<DWORD>(path.size()));
    const auto hash = sha256({reinterpret_cast<const std::uint8_t*>(path.data()), path.size() * sizeof(wchar_t)});
    Uuid id{};
    std::copy_n(hash.begin(), id.size(), id.begin());
    return uuidString(id);
}

bool eligible(HWND hwnd, DWORD pid) {
    if (!pid || pid == GetCurrentProcessId() || !IsWindowVisible(hwnd) ||
        hwnd == GetShellWindow() || (GetWindowLongPtrW(hwnd, GWL_EXSTYLE) & WS_EX_TOOLWINDOW)) return false;
    DWORD cloaked = 0, affinity = 0;
    if (SUCCEEDED(DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, &cloaked, sizeof(cloaked))) && cloaked) return false;
    return !GetWindowDisplayAffinity(hwnd, &affinity) || affinity == WDA_NONE;
}

struct WindowList {
    const WindowsApp* filter;
    std::vector<std::pair<std::wstring, AppWindow>> items;
};

BOOL CALLBACK collectWindow(HWND hwnd, LPARAM data) {
    auto& list = *reinterpret_cast<WindowList*>(data);
    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd, &pid);
    if (!eligible(hwnd, pid)) return TRUE;
    wchar_t title[201]{};
    if (GetWindowTextW(hwnd, title, static_cast<int>(std::size(title))) <= 0) return TRUE;
    auto path = imagePath(pid);
    if (path.empty() || (list.filter && _wcsicmp(path.c_str(), list.filter->executable.c_str()))) return TRUE;
    AppWindow window{static_cast<std::uint32_t>(reinterpret_cast<std::uintptr_t>(hwnd)), pid, label(title)};
    if (!refreshAppWindow(window) && !IsIconic(hwnd)) return TRUE;
    list.items.emplace_back(std::move(path), std::move(window));
    return list.items.size() < (list.filter ? 32u : 256u);
}

void addShortcut(const std::filesystem::path& linkPath, WindowsCatalog& catalog) {
    IShellLinkW* link = nullptr;
    if (FAILED(CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&link)))) return;
    IPersistFile* file = nullptr;
    wchar_t target[MAX_PATH]{}, args[2048]{};
    const bool ok = SUCCEEDED(link->QueryInterface(IID_PPV_ARGS(&file))) &&
                    SUCCEEDED(file->Load(linkPath.c_str(), STGM_READ)) &&
                    link->GetPath(target, MAX_PATH, nullptr, SLGP_RAWPATH) == S_OK &&
                    SUCCEEDED(link->GetArguments(args, static_cast<int>(std::size(args)))) && !args[0];
    if (file) file->Release();
    link->Release();
    // Never run a shortcut, shell verb, URI, command line or network target.
    if (!ok || !target[0] || target[1] != L':' || target[2] != L'\\') return;
    const wchar_t root[]{target[0], L':', L'\\', 0};
    if (GetDriveTypeW(root) != DRIVE_FIXED) return;
    std::filesystem::path path(target);
    if (_wcsicmp(path.extension().c_str(), L".exe")) return;
    std::wstring stem = path.stem().wstring();
    CharLowerBuffW(stem.data(), static_cast<DWORD>(stem.size()));
    if (stem.starts_with(L"unins") || stem == L"setup" || stem == L"deskfusewin") return;
    const auto attr = GetFileAttributesW(target);
    if (attr == INVALID_FILE_ATTRIBUTES || (attr & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT))) return;
    const auto name = label(linkPath.stem().wstring());
    if (name.empty()) return;
    const auto id = appKey(target);
    catalog.try_emplace(id, WindowsApp{id, name, target, true});
}

}  // namespace

Json::Array listWindowsApps(WindowsCatalog& catalog) {
    namespace fs = std::filesystem;
    for (int folder : {CSIDL_PROGRAMS, CSIDL_COMMON_PROGRAMS}) {
        wchar_t dir[MAX_PATH]{};
        if (FAILED(SHGetFolderPathW(nullptr, folder, nullptr, SHGFP_TYPE_CURRENT, dir))) continue;
        std::error_code ec;
        fs::recursive_directory_iterator it(dir, fs::directory_options::skip_permission_denied, ec), end;
        for (int n = 0; !ec && it != end && n < 1024 && catalog.size() < 384; ++n, it.increment(ec)) {
            if (it.depth() >= 5 || (GetFileAttributesW(it->path().c_str()) & FILE_ATTRIBUTE_REPARSE_POINT)) {
                it.disable_recursion_pending();
                continue;
            }
            if (!_wcsicmp(it->path().extension().c_str(), L".lnk")) addShortcut(it->path(), catalog);
        }
    }
    WindowList list{};
    EnumWindows(collectWindow, reinterpret_cast<LPARAM>(&list));
    std::map<std::string, std::vector<AppWindow>> running;
    for (auto& [path, window] : list.items) {
        const auto id = appKey(path);
        catalog.try_emplace(id, WindowsApp{id, label(fs::path(path).stem().wstring()), path});
        running[id].push_back(window);
    }
    Json::Array result;
    for (const auto& [id, app] : catalog) {
        const auto& windows = running[id];
        Json::Object item{{"id", id}, {"name", app.name}, {"bundleIdentifier", "windows." + id},
                          {"windowCount", static_cast<int>(windows.size())}};
        if (!windows.empty()) {
            const auto& w = windows.front();
            item["processID"] = w.pid;
            item["primaryWindowWidth"] = w.width / w.scale;
            item["primaryWindowHeight"] = w.height / w.scale;
        }
        result.emplace_back(std::move(item));
    }
    return result;
}

std::vector<AppWindow> windowsForApp(const WindowsApp& app) {
    WindowList list{&app, {}};
    EnumWindows(collectWindow, reinterpret_cast<LPARAM>(&list));
    std::vector<AppWindow> windows;
    for (auto& item : list.items) windows.push_back(std::move(item.second));
    return windows;
}

bool launchWindowsApp(const WindowsApp& app) {
    if (!app.launchable) return false;
    STARTUPINFOW startup{sizeof(STARTUPINFOW)};
    PROCESS_INFORMATION process{};
    const auto directory = std::filesystem::path(app.executable).parent_path();
    if (!CreateProcessW(app.executable.c_str(), nullptr, nullptr, nullptr, FALSE, 0,
                        nullptr, directory.c_str(), &startup, &process)) return false;
    CloseHandle(process.hThread);
    CloseHandle(process.hProcess);
    return true;
}

bool activateAppWindow(const AppWindow& window) {
    HWND hwnd = reinterpret_cast<HWND>(static_cast<std::uintptr_t>(window.id));
    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd, &pid);
    if (pid != window.pid || !eligible(hwnd, pid)) return false;
    if (IsIconic(hwnd)) ShowWindowAsync(hwnd, SW_RESTORE);
    return GetForegroundWindow() == hwnd || SetForegroundWindow(hwnd);
}

bool refreshAppWindow(AppWindow& window) {
    HWND hwnd = reinterpret_cast<HWND>(static_cast<std::uintptr_t>(window.id));
    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd, &pid);
    if (pid != window.pid || !eligible(hwnd, pid) || IsIconic(hwnd)) return false;
    RECT rect{};
    if (FAILED(DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, &rect, sizeof(rect))) &&
        !GetWindowRect(hwnd, &rect)) return false;
    window.x = rect.left;
    window.y = rect.top;
    window.width = rect.right - rect.left;
    window.height = rect.bottom - rect.top;
    window.scale = std::max(1.0, GetDpiForWindow(hwnd) / 96.0);
    return window.width > 0 && window.height > 0;
}

bool appOwnsInput(const AppWindow& window, int x, int y, bool pointer, bool mouseDown) {
    const HWND hwnd = reinterpret_cast<HWND>(static_cast<std::uintptr_t>(window.id));
    // Windows can deny SetForegroundWindow. A real button press on an exposed
    // part of this window can still activate it. Never bypass the hit test.
    if (!IsWindowEnabled(hwnd) || (GetForegroundWindow() != hwnd && !(pointer && mouseDown))) return false;
    return !pointer || GetAncestor(WindowFromPoint(POINT{x, y}), GA_ROOT) == hwnd;
}
}  // namespace dfw
