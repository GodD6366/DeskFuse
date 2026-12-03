// Native Windows shell for the DeskFuse v2 endpoint. The window only collects a
// pairing address and local permissions; all protocol work stays on the engine
// thread.
#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif
#define _WIN32_WINNT 0x0A00
#include <winsock2.h>
#include <windows.h>
#include <commctrl.h>
#include <shlobj.h>

#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>

#include "app/engine.hpp"
#include "platform/platform.hpp"

using namespace dfw;

namespace {

constexpr wchar_t kClassName[] = L"DeskFuseWindowsMain";
constexpr UINT_PTR kTimerID = 1;
constexpr int kControlHotkey = 2;
enum : int {
    ID_HOST = 1001,
    ID_PORT,
    ID_MAINPORT,
    ID_PAIR,
    ID_CONNECT,
    ID_DISCONNECT,
    ID_CLIPBOARD,
    ID_INPUT,
    ID_CONTROL,
    ID_LOG,
    ID_STATUS,
    ID_PEER,
    ID_COPY_LOG,
};

std::unique_ptr<Engine> g_engine;
HWND g_window = nullptr;
HWND g_host = nullptr;
HWND g_port = nullptr;
HWND g_mainPort = nullptr;
HWND g_pair = nullptr;
HWND g_connect = nullptr;
HWND g_disconnect = nullptr;
HWND g_clipboard = nullptr;
HWND g_input = nullptr;
HWND g_control = nullptr;
HWND g_log = nullptr;
HWND g_status = nullptr;
HWND g_peer = nullptr;
HFONT g_font = nullptr;
HFONT g_titleFont = nullptr;
std::string g_lastLog;
bool g_wasConnected = false;

std::string wideToUtf8(const std::wstring& value) {
    if (value.empty()) return {};
    const int length = WideCharToMultiByte(CP_UTF8, 0, value.data(),
                                           static_cast<int>(value.size()), nullptr, 0, nullptr, nullptr);
    if (length <= 0) return {};
    std::string out(static_cast<std::size_t>(length), '\0');
    WideCharToMultiByte(CP_UTF8, 0, value.data(), static_cast<int>(value.size()), out.data(),
                        length, nullptr, nullptr);
    return out;
}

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

std::wstring getText(HWND control) {
    const int length = GetWindowTextLengthW(control);
    std::wstring out(static_cast<std::size_t>(length) + 1, L'\0');
    GetWindowTextW(control, out.data(), length + 1);
    out.resize(static_cast<std::size_t>(length));
    return out;
}

HWND addControl(const wchar_t* cls, const wchar_t* text, DWORD style, int id, int x, int y,
                int width, int height) {
    HWND control = CreateWindowExW(0, cls, text, WS_CHILD | WS_VISIBLE | style, x, y, width,
                                   height, g_window, reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)),
                                   GetModuleHandleW(nullptr), nullptr);
    if (control) SendMessageW(control, WM_SETFONT, reinterpret_cast<WPARAM>(g_font), TRUE);
    return control;
}

void applySnapshot() {
    if (!g_engine) return;
    auto snapshot = g_engine->snapshot();
    SetWindowTextW(g_status, utf8ToWide(snapshot.status).c_str());
    std::wstring peer = L"本机 ";
    peer += utf8ToWide(snapshot.localFingerprint.substr(0, 16));
    if (!snapshot.peerFingerprint.empty()) {
        peer += L"   ·   对端 ";
        peer += utf8ToWide(snapshot.peerName.empty() ? "Mac" : snapshot.peerName);
        peer += L" ";
        peer += utf8ToWide(snapshot.peerFingerprint.substr(0, 16));
    }
    SetWindowTextW(g_peer, peer.c_str());
    SendMessageW(g_clipboard, BM_SETCHECK, snapshot.clipboardEnabled ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(g_input, BM_SETCHECK, snapshot.inputAllowed ? BST_CHECKED : BST_UNCHECKED, 0);
    EnableWindow(g_pair, snapshot.phase != EnginePhase::pairing);
    EnableWindow(g_control, snapshot.canControl || snapshot.controlling);
    SetWindowTextW(g_control, snapshot.controlling ? L"停止控制 Mac" : L"控制 Mac");
    EnableWindow(g_connect, snapshot.trusted && snapshot.phase != EnginePhase::pairing);
    EnableWindow(g_disconnect, snapshot.connected || snapshot.phase == EnginePhase::connecting ||
                                   snapshot.phase == EnginePhase::pairing);
    if (g_wasConnected != snapshot.connected) {
        g_wasConnected = snapshot.connected;
        EnableWindow(g_clipboard, snapshot.connected);
    }
    if (snapshot.host != wideToUtf8(getText(g_host)) && GetFocus() != g_host)
        SetWindowTextW(g_host, utf8ToWide(snapshot.host).c_str());
    if (snapshot.mainPort != 0 && GetFocus() != g_mainPort && getText(g_mainPort).empty())
        SetWindowTextW(g_mainPort, std::to_wstring(snapshot.mainPort).c_str());
    std::string log;
    for (const auto& line : snapshot.log) {
        log += line;
        log += "\r\n";
    }
    if (log != g_lastLog) {
        g_lastLog = log;
        const auto wideLog = utf8ToWide(log);
        SetWindowTextW(g_log, wideLog.c_str());
        SendMessageW(g_log, EM_SETSEL, static_cast<WPARAM>(wideLog.size()),
                     static_cast<LPARAM>(wideLog.size()));
        SendMessageW(g_log, EM_SCROLLCARET, 0, 0);
    }
}

void pairNow() {
    if (!g_engine) return;
    const auto host = wideToUtf8(getText(g_host));
    const auto portText = wideToUtf8(getText(g_port));
    const int port = std::atoi(portText.c_str());
    if (host.empty() || port <= 0 || port > 65535) {
        MessageBoxW(g_window, L"请输入 Mac 上显示的 IPv4 地址和配对端口。", L"DeskFuse",
                    MB_OK | MB_ICONINFORMATION);
        return;
    }
    EngineCommand command;
    command.kind = EngineCommand::Kind::pair;
    command.host = host;
    command.port = static_cast<std::uint16_t>(port);
    g_engine->post(command);
    SetWindowTextW(g_mainPort, L"");
}

void connectNow() {
    if (!g_engine) return;
    EngineCommand address;
    address.kind = EngineCommand::Kind::setAddress;
    address.host = wideToUtf8(getText(g_host));
    const int typedPort = std::atoi(wideToUtf8(getText(g_mainPort)).c_str());
    if (typedPort > 0 && typedPort <= 65535) address.port = static_cast<std::uint16_t>(typedPort);
    g_engine->post(address);
    EngineCommand command;
    command.kind = EngineCommand::Kind::connect;
    g_engine->post(command);
}

void createControls(HWND window) {
    g_font = CreateFontW(-16, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET,
                         OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                         DEFAULT_PITCH | FF_DONTCARE, L"Microsoft YaHei UI");
    g_titleFont = CreateFontW(-24, 0, 0, 0, FW_SEMIBOLD, FALSE, FALSE, FALSE, DEFAULT_CHARSET,
                              OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                              DEFAULT_PITCH | FF_DONTCARE, L"Microsoft YaHei UI");
    (void)window;
    HWND title = addControl(L"STATIC", L"DeskFuse", SS_LEFT, -1, 24, 18, 300, 34);
    SendMessageW(title, WM_SETFONT, reinterpret_cast<WPARAM>(g_titleFont), TRUE);
    addControl(L"STATIC", L"Windows 端预览 · 剪贴板与键鼠共享", SS_LEFT, -1, 26, 52, 500, 22);
    addControl(L"STATIC", L"Mac 配对地址", SS_LEFT, -1, 26, 92, 120, 20);
    g_host = addControl(L"EDIT", L"", WS_BORDER | ES_AUTOHSCROLL, ID_HOST, 144, 88, 300, 26);
    g_port = addControl(L"EDIT", L"", WS_BORDER | ES_NUMBER, ID_PORT, 454, 88, 90, 26);
    g_pair = addControl(L"BUTTON", L"配对", BS_PUSHBUTTON, ID_PAIR, 554, 87, 80, 28);
    g_connect = addControl(L"BUTTON", L"连接上次会话", BS_PUSHBUTTON, ID_CONNECT, 26, 126, 128, 30);
    g_disconnect = addControl(L"BUTTON", L"断开", BS_PUSHBUTTON, ID_DISCONNECT, 164, 126, 80, 30);
    addControl(L"STATIC", L"主端口", SS_LEFT, -1, 262, 132, 54, 20);
    g_mainPort = addControl(L"EDIT", L"", WS_BORDER | ES_NUMBER, ID_MAINPORT, 318, 126, 84, 28);
    g_clipboard = addControl(L"BUTTON", L"同步剪贴板", BS_AUTOCHECKBOX, ID_CLIPBOARD, 420, 130, 100, 24);
    g_input = addControl(L"BUTTON", L"允许远程键鼠控制", BS_AUTOCHECKBOX, ID_INPUT, 526, 130, 130, 24);
    g_control = addControl(L"BUTTON", L"控制 Mac", BS_PUSHBUTTON, ID_CONTROL, 26, 166, 128, 30);
    EnableWindow(g_control, FALSE);
    g_status = addControl(L"STATIC", L"正在启动…", SS_LEFT, ID_STATUS, 26, 208, 620, 24);
    g_peer = addControl(L"STATIC", L"", SS_LEFT, ID_PEER, 26, 234, 620, 24);
    addControl(L"STATIC", L"运行日志", SS_LEFT, -1, 26, 270, 200, 20);
    g_log = addControl(L"EDIT", L"", WS_BORDER | ES_MULTILINE | ES_READONLY | WS_VSCROLL |
                                      ES_AUTOVSCROLL, ID_LOG, 26, 294, 620, 228);
    addControl(L"BUTTON", L"复制日志", BS_PUSHBUTTON, ID_COPY_LOG, 26, 534, 100, 28);
}

LRESULT CALLBACK windowProc(HWND window, UINT message, WPARAM wParam, LPARAM lParam) {
    switch (message) {
        case WM_CREATE:
            g_window = window;
            createControls(window);
            RegisterHotKey(window, kControlHotkey, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, VK_F11);
            SetTimer(window, kTimerID, 200, nullptr);
            return 0;
        case WM_HOTKEY:
            if (wParam == kControlHotkey && g_engine)
                g_engine->post({EngineCommand::Kind::controlMac, "", 0, false});
            return 0;
        case WM_TIMER:
            if (wParam == kTimerID) applySnapshot();
            return 0;
        case WM_COMMAND:
            switch (LOWORD(wParam)) {
                case ID_PAIR:
                    pairNow();
                    return 0;
                case ID_CONNECT:
                    connectNow();
                    return 0;
                case ID_DISCONNECT:
                    if (g_engine) g_engine->post({EngineCommand::Kind::disconnect, "", 0, false});
                    return 0;
                case ID_CLIPBOARD:
                    if (g_engine)
                        g_engine->post({EngineCommand::Kind::setClipboard, "", 0,
                                        SendMessageW(g_clipboard, BM_GETCHECK, 0, 0) == BST_CHECKED});
                    return 0;
                case ID_INPUT:
                    if (g_engine)
                        g_engine->post({EngineCommand::Kind::setInput, "", 0,
                                        SendMessageW(g_input, BM_GETCHECK, 0, 0) == BST_CHECKED});
                    return 0;
                case ID_CONTROL:
                    if (g_engine) g_engine->post({EngineCommand::Kind::controlMac, "", 0, false});
                    return 0;
                case ID_COPY_LOG:
                    if (OpenClipboard(window)) {
                        EmptyClipboard();
                        const auto text = g_lastLog;
                        const auto wide = utf8ToWide(text);
                        HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE, (wide.size() + 1) * sizeof(wchar_t));
                        if (memory) {
                            auto* target = static_cast<wchar_t*>(GlobalLock(memory));
                            if (target) {
                                std::memcpy(target, wide.c_str(), (wide.size() + 1) * sizeof(wchar_t));
                                GlobalUnlock(memory);
                                SetClipboardData(CF_UNICODETEXT, memory);
                            }
                        }
                        CloseClipboard();
                    }
                    return 0;
                default:
                    break;
            }
            break;
        case WM_CLOSE:
            UnregisterHotKey(window, kControlHotkey);
            KillTimer(window, kTimerID);
            if (g_engine) {
                g_engine->post({EngineCommand::Kind::quit, "", 0, false});
                g_engine->stop();
                g_engine.reset();
            }
            DestroyWindow(window);
            return 0;
        case WM_DESTROY:
            PostQuitMessage(0);
            return 0;
        default:
            break;
    }
    return DefWindowProcW(window, message, wParam, lParam);
}

std::string appDataDirectory() {
    PWSTR path = nullptr;
    std::wstring result;
    if (SUCCEEDED(SHGetKnownFolderPath(FOLDERID_RoamingAppData, 0, nullptr, &path))) {
        result = path;
        CoTaskMemFree(path);
    }
    if (result.empty()) {
        wchar_t fallback[MAX_PATH]{};
        if (GetEnvironmentVariableW(L"APPDATA", fallback, MAX_PATH) > 0) result = fallback;
    }
    if (result.empty()) result = L".";
    result += L"\\DeskFuse";
    return wideToUtf8(result);
}

}  // namespace

int WINAPI wWinMain(HINSTANCE instance, HINSTANCE, PWSTR, int show) {
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    HANDLE mutex = CreateMutexW(nullptr, TRUE, L"DeskFuse.Windows.Native.Main");
    if (mutex && GetLastError() == ERROR_ALREADY_EXISTS) {
        if (HWND existing = FindWindowW(kClassName, nullptr)) {
            ShowWindow(existing, SW_RESTORE);
            SetForegroundWindow(existing);
        }
        return 0;
    }
    WNDCLASSW windowClass{};
    windowClass.lpfnWndProc = windowProc;
    windowClass.hInstance = instance;
    windowClass.lpszClassName = kClassName;
    windowClass.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    windowClass.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
    RegisterClassW(&windowClass);
    RECT rect{0, 0, 680, 610};
    AdjustWindowRectEx(&rect, WS_OVERLAPPEDWINDOW & ~WS_MAXIMIZEBOX, FALSE, 0);
    HWND window = CreateWindowExW(0, kClassName, L"DeskFuse for Windows",
                                  WS_OVERLAPPEDWINDOW & ~WS_MAXIMIZEBOX, CW_USEDEFAULT,
                                  CW_USEDEFAULT, rect.right - rect.left, rect.bottom - rect.top,
                                  nullptr, nullptr, instance, nullptr);
    if (!window) return 1;
    ShowWindow(window, show);
    UpdateWindow(window);
    auto platform = makeWin32Platform(appDataDirectory());
    g_engine = std::make_unique<Engine>(*platform, platform->dataDirectory());
    g_engine->start();
    try {
        auto stored = g_engine->snapshot();
        if (!stored.host.empty()) SetWindowTextW(g_host, utf8ToWide(stored.host).c_str());
    } catch (...) {
    }
    MSG message{};
    while (GetMessageW(&message, nullptr, 0, 0)) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
    if (g_engine) {
        g_engine->stop();
        g_engine.reset();
    }
    if (mutex) CloseHandle(mutex);
    return 0;
}
