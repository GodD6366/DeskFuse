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
#include <shobjidl.h>

#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>

#include "app/engine.hpp"
#include "app/remote_view.hpp"
#include "platform/platform.hpp"

using namespace dfw;

namespace {

constexpr wchar_t kClassName[] = L"DeskFuseWindowsMain";
constexpr UINT_PTR kTimerID = 1;
constexpr UINT_PTR kRemoteTimerID = 2;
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
    ID_REMOTE_VIEW,
    ID_SEND_FILE,
    ID_SAVE_FILE,
    ID_DECLINE_FILE,
};

std::unique_ptr<Engine> g_engine;
std::unique_ptr<RemoteViewWindow> g_remoteView;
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
HWND g_remote = nullptr;
HWND g_sendFile = nullptr;
HWND g_saveFile = nullptr;
HWND g_declineFile = nullptr;
HWND g_transferStatus = nullptr;
HFONT g_font = nullptr;
HFONT g_titleFont = nullptr;
std::string g_lastLog;
bool g_remoteOpen = false;
std::uint64_t g_remoteDisconnects = 0;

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

void post(EngineCommand::Kind kind) {
    if (g_engine) g_engine->post(EngineCommand{.kind = kind});
}

std::wstring transferStatus(const EngineSnapshot& snapshot) {
    const auto& transfer = snapshot.transfer;
    const auto filename = utf8ToWide(transfer.filename);
    switch (transfer.phase) {
        case FileTransferPhase::disconnected:
            return snapshot.connected ? L"对方的版本不支持文件传输" : L"连接后可收发文件";
        case FileTransferPhase::idle: return L"可收发单个文件";
        case FileTransferPhase::preparing: return L"正在准备：" + filename;
        case FileTransferPhase::waitingForPeer: return L"等待对方接收：" + filename;
        case FileTransferPhase::offered:
            return transfer.error.empty() ? L"收到文件：" + filename : utf8ToWide(transfer.error);
        case FileTransferPhase::sending:
        case FileTransferPhase::receiving: {
            const auto percent = transfer.totalBytes ? transfer.transferredBytes * 100 / transfer.totalBytes : 100;
            return (transfer.outgoing ? L"正在发送：" : L"正在接收：") + filename +
                   L" (" + std::to_wstring(percent) + L"%)";
        }
        case FileTransferPhase::completed: return (transfer.outgoing ? L"对方已收到：" : L"已保存：") + filename;
        case FileTransferPhase::declined: return L"传输已拒绝或取消：" + filename;
        case FileTransferPhase::failed: return L"文件传输失败：" + utf8ToWide(transfer.error);
    }
    return {};
}

void pumpRemote() {
    if (!g_engine || !g_remoteView) return;
    std::uint64_t disconnects = 0;
    auto data = g_engine->takeRemoteData(disconnects);
    if (disconnects != g_remoteDisconnects) {
        g_remoteDisconnects = disconnects;
        g_remoteOpen = false;
        g_remoteView->disconnected();
        return;
    }
    for (auto& chunk : data) g_remoteView->receive(std::move(chunk));
}

void showRemote() {
    if (!g_engine || !g_engine->snapshot().remoteViewAvailable) return;
    if (!g_remoteView) {
        g_remoteView = std::make_unique<RemoteViewWindow>(g_window, [](Bytes data) {
            if (g_engine) g_engine->post(EngineCommand{.kind = EngineCommand::Kind::sendRemote, .data = std::move(data)});
        }, [] {
            g_remoteOpen = false;
            post(EngineCommand::Kind::closeRemote);
        });
    }
    pumpRemote();
    if (!g_remoteOpen) {
        post(EngineCommand::Kind::openRemote);
        g_remoteOpen = true;
    }
    g_remoteView->show();
}

std::filesystem::path chooseFile(bool save, const std::wstring& filename = {}) {
    IFileDialog* dialog = nullptr;
    const auto clsid = save ? CLSID_FileSaveDialog : CLSID_FileOpenDialog;
    if (FAILED(CoCreateInstance(clsid, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog)))) return {};
    DWORD options = 0;
    dialog->GetOptions(&options);
    options |= FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST | FOS_NOCHANGEDIR;
    if (save) {
        options &= ~FOS_OVERWRITEPROMPT;
        dialog->SetFileName(filename.c_str());
        dialog->SetTitle(L"保存收到的文件（不会覆盖已有文件）");
    } else {
        options |= FOS_FILEMUSTEXIST;
        dialog->SetTitle(L"选择要发送的文件");
    }
    dialog->SetOptions(options);
    std::filesystem::path result;
    if (SUCCEEDED(dialog->Show(g_window))) {
        IShellItem* selected = nullptr;
        if (SUCCEEDED(dialog->GetResult(&selected))) {
            PWSTR path = nullptr;
            if (SUCCEEDED(selected->GetDisplayName(SIGDN_FILESYSPATH, &path))) {
                result = std::filesystem::path(path);
                CoTaskMemFree(path);
            }
            selected->Release();
        }
    }
    dialog->Release();
    return result;
}

void chooseTransferFile(bool save) {
    if (!g_engine) return;
    const auto snapshot = g_engine->snapshot();
    if (!snapshot.transferAvailable || (save && snapshot.transfer.phase != FileTransferPhase::offered)) return;
    auto path = chooseFile(save, save ? utf8ToWide(snapshot.transfer.filename) : std::wstring{});
    if (path.empty() || !g_engine) return;
    g_engine->post(EngineCommand{.kind = save ? EngineCommand::Kind::acceptFile : EngineCommand::Kind::sendFile,
                                .path = std::move(path), .offerId = snapshot.transfer.offerId});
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
    SetWindowTextW(g_control, snapshot.controlling ? L"停止共享" : L"共享到 Mac");
    EnableWindow(g_connect, snapshot.trusted && snapshot.phase != EnginePhase::pairing);
    EnableWindow(g_disconnect, snapshot.connected || snapshot.phase == EnginePhase::connecting ||
                                   snapshot.phase == EnginePhase::pairing);
    EnableWindow(g_remote, snapshot.remoteViewAvailable);
    const auto transferPhase = snapshot.transfer.phase;
    const bool canSend = transferPhase == FileTransferPhase::idle || transferPhase == FileTransferPhase::completed ||
                         transferPhase == FileTransferPhase::declined || transferPhase == FileTransferPhase::failed;
    EnableWindow(g_sendFile, snapshot.transferAvailable && canSend);
    EnableWindow(g_saveFile, transferPhase == FileTransferPhase::offered);
    EnableWindow(g_declineFile, transferPhase == FileTransferPhase::offered);
    SetWindowTextW(g_transferStatus, transferStatus(snapshot).c_str());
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
    addControl(L"STATIC", L"Windows", SS_LEFT, -1, 26, 52, 500, 22);
    addControl(L"STATIC", L"Mac 配对地址", SS_LEFT, -1, 26, 92, 120, 20);
    g_host = addControl(L"EDIT", L"", WS_BORDER | ES_AUTOHSCROLL, ID_HOST, 144, 88, 300, 26);
    g_port = addControl(L"EDIT", L"", WS_BORDER | ES_NUMBER, ID_PORT, 454, 88, 90, 26);
    g_pair = addControl(L"BUTTON", L"配对", BS_PUSHBUTTON, ID_PAIR, 554, 87, 80, 28);
    g_connect = addControl(L"BUTTON", L"连接上次会话", BS_PUSHBUTTON, ID_CONNECT, 26, 126, 128, 30);
    g_disconnect = addControl(L"BUTTON", L"断开", BS_PUSHBUTTON, ID_DISCONNECT, 164, 126, 80, 30);
    addControl(L"STATIC", L"主端口", SS_LEFT, -1, 262, 132, 54, 20);
    g_mainPort = addControl(L"EDIT", L"", WS_BORDER | ES_NUMBER, ID_MAINPORT, 318, 126, 84, 28);
    g_status = addControl(L"STATIC", L"正在启动…", SS_LEFT, ID_STATUS, 26, 173, 620, 24);
    g_peer = addControl(L"STATIC", L"", SS_LEFT, ID_PEER, 26, 201, 620, 24);
    addControl(L"STATIC", L"剪贴板", SS_LEFT, -1, 26, 253, 105, 24);
    g_clipboard = addControl(L"BUTTON", L"同步文本与图片", BS_AUTOCHECKBOX | WS_TABSTOP, ID_CLIPBOARD, 144, 247, 190, 34);
    addControl(L"STATIC", L"键鼠共享", SS_LEFT, -1, 26, 299, 105, 24);
    g_control = addControl(L"BUTTON", L"共享到 Mac", BS_PUSHBUTTON | WS_TABSTOP | WS_DISABLED, ID_CONTROL, 144, 293, 128, 34);
    g_input = addControl(L"BUTTON", L"允许 Mac 使用本机键鼠", BS_AUTOCHECKBOX | WS_TABSTOP, ID_INPUT, 286, 293, 250, 34);
    addControl(L"STATIC", L"远程控制", SS_LEFT, -1, 26, 345, 105, 24);
    g_remote = addControl(L"BUTTON", L"打开 Mac 桌面", BS_PUSHBUTTON | WS_TABSTOP | WS_DISABLED, ID_REMOTE_VIEW, 144, 339, 128, 34);
    addControl(L"STATIC", L"局域网传输", SS_LEFT, -1, 26, 391, 105, 24);
    g_sendFile = addControl(L"BUTTON", L"发送文件…", BS_PUSHBUTTON | WS_TABSTOP | WS_DISABLED, ID_SEND_FILE, 144, 385, 128, 34);
    g_saveFile = addControl(L"BUTTON", L"接收并保存…", BS_PUSHBUTTON | WS_TABSTOP | WS_DISABLED, ID_SAVE_FILE, 282, 385, 128, 34);
    g_declineFile = addControl(L"BUTTON", L"拒绝接收", BS_PUSHBUTTON | WS_TABSTOP | WS_DISABLED, ID_DECLINE_FILE, 420, 385, 100, 34);
    g_transferStatus = addControl(L"STATIC", L"连接后可收发文件", SS_LEFT | SS_ENDELLIPSIS, -1, 144, 427, 502, 24);
    addControl(L"STATIC", L"运行日志", SS_LEFT, -1, 26, 475, 200, 20);
    g_log = addControl(L"EDIT", L"", WS_BORDER | ES_MULTILINE | ES_READONLY | WS_VSCROLL |
                                      ES_AUTOVSCROLL, ID_LOG, 26, 499, 620, 136);
    addControl(L"BUTTON", L"复制日志", BS_PUSHBUTTON | WS_TABSTOP, ID_COPY_LOG, 26, 645, 100, 30);
}

LRESULT CALLBACK windowProc(HWND window, UINT message, WPARAM wParam, LPARAM lParam) {
    switch (message) {
        case WM_CREATE:
            g_window = window;
            createControls(window);
            RegisterHotKey(window, kControlHotkey, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, VK_F11);
            SetTimer(window, kTimerID, 200, nullptr);
            SetTimer(window, kRemoteTimerID, 16, nullptr);
            return 0;
        case WM_HOTKEY:
            if (wParam == kControlHotkey && g_engine)
                g_engine->post({EngineCommand::Kind::controlMac, "", 0, false});
            return 0;
        case WM_TIMER:
            if (wParam == kTimerID) applySnapshot();
            if (wParam == kRemoteTimerID) pumpRemote();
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
                case ID_REMOTE_VIEW:
                    showRemote();
                    return 0;
                case ID_SEND_FILE:
                    chooseTransferFile(false);
                    return 0;
                case ID_SAVE_FILE:
                    chooseTransferFile(true);
                    return 0;
                case ID_DECLINE_FILE:
                    post(EngineCommand::Kind::declineFile);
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
            KillTimer(window, kRemoteTimerID);
            g_remoteView.reset();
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
    RECT rect{0, 0, 680, 699};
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
