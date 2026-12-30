#pragma once

#include <ole2.h>
#include <shellapi.h>
#include <shlobj.h>
#include <atomic>
#include <fstream>
#include <thread>

#include "platform/platform.hpp"

namespace dfw {

// OLE callbacks may block while the shell consults an application. Keep them
// off both the network thread and the low-level input hook.
class FileDragSTA {
    using ConvertImage = Bytes (*)(const Bytes&);
    struct Probe final : IDropTarget {
        Probe(std::shared_ptr<FileDragJob> value, ConvertImage convert) : toPng(convert), job(std::move(value)) {}
        ConvertImage toPng;
        std::shared_ptr<FileDragJob> job;
        std::atomic<ULONG> refs{1};
        bool seen = false;
        HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void** result) override {
            if (!result) return E_POINTER;
            *result = nullptr;
            if (id != IID_IUnknown && id != IID_IDropTarget) return E_NOINTERFACE;
            *result = static_cast<IDropTarget*>(this);
            AddRef();
            return S_OK;
        }
        ULONG STDMETHODCALLTYPE AddRef() override { return ++refs; }
        ULONG STDMETHODCALLTYPE Release() override {
            const auto count = --refs;
            if (!count) delete this;
            return count;
        }
        static Bytes readContent(IDataObject* data, CLIPFORMAT type, std::size_t limit) {
            FORMATETC format{type, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
            STGMEDIUM medium{};
            if (FAILED(data->GetData(&format, &medium))) return {};
            Bytes bytes;
            if (medium.tymed == TYMED_HGLOBAL && medium.hGlobal) {
                const auto size = GlobalSize(medium.hGlobal);
                if (size && size <= limit) {
                    if (auto* ptr = static_cast<const std::uint8_t*>(GlobalLock(medium.hGlobal))) {
                        try { bytes.assign(ptr, ptr + size); } catch (...) {}
                        GlobalUnlock(medium.hGlobal);
                    }
                }
            }
            ReleaseStgMedium(&medium);
            return bytes;
        }

        void contentDrag(IDataObject* data) {
            // Read this IDataObject only. A stale clipboard may contain
            // unrelated private data, and must never become a drag source.
            const auto png = static_cast<CLIPFORMAT>(RegisterClipboardFormatW(L"PNG"));
            auto bytes = png ? readContent(data, png, 16 * 1024 * 1024) : Bytes{};
            if (bytes.empty()) {
                auto dib = readContent(data, CF_DIBV5, 16 * 1024 * 1024);
                if (dib.empty()) dib = readContent(data, CF_DIB, 16 * 1024 * 1024);
                if (!dib.empty()) bytes = toPng(dib);
            }
            const bool image = !bytes.empty();
            if (image) {
                if (bytes.size() > 16 * 1024 * 1024 || bytes.size() < 8 ||
                    std::memcmp(bytes.data(), "\x89PNG\r\n\x1a\n", 8)) return;
            } else {
                const auto raw = readContent(data, CF_UNICODETEXT, 2 * 1024 * 1024);
                if (raw.empty() || raw.size() % sizeof(wchar_t)) return;
                std::wstring text(raw.size() / sizeof(wchar_t), L'\0');
                std::memcpy(text.data(), raw.data(), raw.size());
                auto end = text.find(L'\0');
                if (!end || end == std::wstring::npos) return;
                const auto count = static_cast<int>(end);
                const auto length = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text.data(), count,
                                                         nullptr, 0, nullptr, nullptr);
                if (length <= 0 || length > 1048576) return;
                bytes.resize(static_cast<std::size_t>(length));
                if (!WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text.data(), count,
                                         reinterpret_cast<char*>(bytes.data()), length, nullptr, nullptr)) return;
            }
            const auto directory = std::filesystem::temp_directory_path() / ("DeskFuse-Drag-" + uuidString(randomUuid()));
            if (!std::filesystem::create_directory(directory)) return;
            job->temporary = directory;
            const auto file = directory / (image ? L"拖入的图片.png" : L"拖入的文本.txt");
            std::ofstream output(file, std::ios::binary);
            output.write(reinterpret_cast<const char*>(bytes.data()), static_cast<std::streamsize>(bytes.size()));
            output.close();
            if (output) job->paths.push_back(file);
        }

        HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* data, DWORD keys, POINTL, DWORD* effect) override {
            // Never accept a local drop or negotiate MOVE with the originating app.
            const bool copy = (*effect & DROPEFFECT_COPY) != 0;
            *effect = DROPEFFECT_NONE;
            if (seen || !data || !copy || !(keys & MK_LBUTTON) || job->cancelled) return S_OK;
            seen = true;
            FORMATETC format{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
            STGMEDIUM medium{};
            if (FAILED(data->GetData(&format, &medium))) {
                try { contentDrag(data); } catch (...) {}
                return S_OK;
            }
            if (medium.tymed != TYMED_HGLOBAL || !medium.hGlobal) {
                ReleaseStgMedium(&medium);
                return S_OK;
            }
            try {
                const HDROP drop = reinterpret_cast<HDROP>(medium.hGlobal);
                const UINT count = DragQueryFileW(drop, 0xffffffff, nullptr, 0);
                std::vector<std::filesystem::path> paths;
                if (count && count <= 16) {
                    for (UINT index = 0; index < count; ++index) {
                        const UINT size = DragQueryFileW(drop, index, nullptr, 0);
                        if (!size || size > 32767) break;
                        std::wstring name(size + 1, L'\0');
                        if (DragQueryFileW(drop, index, name.data(), size + 1) != size) break;
                        name.resize(size);
                        std::filesystem::path path(name);
                        if (!path.is_absolute() || path.filename().empty()) break;
                        paths.push_back(std::move(path));
                    }
                    if (paths.size() == count) job->paths = std::move(paths);
                }
            } catch (...) {}
            ReleaseStgMedium(&medium);
            return S_OK;
        }
        HRESULT STDMETHODCALLTYPE DragOver(DWORD, POINTL, DWORD* effect) override {
            *effect = DROPEFFECT_NONE; return S_OK;
        }
        HRESULT STDMETHODCALLTYPE DragLeave() override { return S_OK; }
        HRESULT STDMETHODCALLTYPE Drop(IDataObject*, DWORD, POINTL, DWORD* effect) override {
            *effect = DROPEFFECT_NONE; return S_OK;
        }
    };

    struct Drop final : IDataObject, IDropSource {
        explicit Drop(std::shared_ptr<FileDragJob> value) : job(std::move(value)) {}
        std::shared_ptr<FileDragJob> job;
        std::atomic<ULONG> refs{1};
        HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void** result) override {
            if (!result) return E_POINTER;
            *result = nullptr;
            if (id == IID_IUnknown || id == IID_IDataObject) *result = static_cast<IDataObject*>(this);
            else if (id == IID_IDropSource) *result = static_cast<IDropSource*>(this);
            else return E_NOINTERFACE;
            AddRef();
            return S_OK;
        }
        ULONG STDMETHODCALLTYPE AddRef() override { return ++refs; }
        ULONG STDMETHODCALLTYPE Release() override {
            const auto count = --refs;
            if (!count) delete this;
            return count;
        }
        HRESULT STDMETHODCALLTYPE QueryContinueDrag(BOOL escape, DWORD) override {
            if (escape || job->cancelled) return DRAGDROP_S_CANCEL;
            return job->released ? DRAGDROP_S_DROP : S_OK;
        }
        HRESULT STDMETHODCALLTYPE GiveFeedback(DWORD) override { return DRAGDROP_S_USEDEFAULTCURSORS; }
        HRESULT STDMETHODCALLTYPE QueryGetData(FORMATETC* format) override {
            return format && format->cfFormat == CF_HDROP && (format->tymed & TYMED_HGLOBAL) &&
                format->dwAspect == DVASPECT_CONTENT && format->lindex == -1 ? S_OK : DV_E_FORMATETC;
        }
        HRESULT STDMETHODCALLTYPE GetData(FORMATETC* format, STGMEDIUM* result) override {
            if (!result) return E_POINTER;
            if (FAILED(QueryGetData(format))) return DV_E_FORMATETC;
            // Some shell targets inspect CF_HDROP during hover. Never publish
            // partial files or remote path strings. A committed drop may wait.
            const auto start = GetTickCount64();
            while (!job->ready && !job->cancelled) {
                if (!job->released && GetTickCount64() - start > 150) return E_PENDING;
                if (GetTickCount64() - start > 60000) return E_ABORT;
                Sleep(10);
            }
            if (job->cancelled || job->paths.empty()) return E_ABORT;
            try {
                std::wstring names;
                for (const auto& path : job->paths) {
                    names.append(path.native());
                    names.push_back(L'\0');
                }
                const auto size = (names.size() + 1) * sizeof(wchar_t);
                auto handle = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, sizeof(DROPFILES) + size);
                if (!handle) return E_OUTOFMEMORY;
                auto* header = static_cast<DROPFILES*>(GlobalLock(handle));
                if (!header) { GlobalFree(handle); return E_OUTOFMEMORY; }
                header->pFiles = sizeof(DROPFILES);
                header->fWide = TRUE;
                std::memcpy(header + 1, names.c_str(), size);
                GlobalUnlock(handle);
                result->tymed = TYMED_HGLOBAL;
                result->hGlobal = handle;
                result->pUnkForRelease = nullptr;
                return S_OK;
            } catch (...) { return E_OUTOFMEMORY; }
        }
        HRESULT STDMETHODCALLTYPE GetDataHere(FORMATETC*, STGMEDIUM*) override { return DATA_E_FORMATETC; }
        HRESULT STDMETHODCALLTYPE GetCanonicalFormatEtc(FORMATETC*, FORMATETC* out) override {
            if (out) out->ptd = nullptr;
            return E_NOTIMPL;
        }
        HRESULT STDMETHODCALLTYPE SetData(FORMATETC*, STGMEDIUM*, BOOL) override { return E_NOTIMPL; }
        HRESULT STDMETHODCALLTYPE EnumFormatEtc(DWORD direction, IEnumFORMATETC** enumerator) override {
            if (direction != DATADIR_GET) return E_NOTIMPL;
            FORMATETC format{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
            return SHCreateStdEnumFmtEtc(1, &format, enumerator);
        }
        HRESULT STDMETHODCALLTYPE DAdvise(FORMATETC*, DWORD, IAdviseSink*, DWORD*) override { return OLE_E_ADVISENOTSUPPORTED; }
        HRESULT STDMETHODCALLTYPE DUnadvise(DWORD) override { return OLE_E_ADVISENOTSUPPORTED; }
        HRESULT STDMETHODCALLTYPE EnumDAdvise(IEnumSTATDATA**) override { return OLE_E_ADVISENOTSUPPORTED; }
    };

    static void probeFiles(const std::shared_ptr<FileDragJob>& job, ConvertImage convert) {
        POINT cursor{};
        if (!GetCursorPos(&cursor) || !(GetAsyncKeyState(VK_LBUTTON) & 0x8000)) return;
        auto* probe = new Probe(job, convert);
        HWND window = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_LAYERED | WS_EX_TOOLWINDOW,
            L"STATIC", L"", WS_POPUP, cursor.x - 24, cursor.y - 24, 48, 48, nullptr, nullptr, nullptr, nullptr);
        if (window && SUCCEEDED(RegisterDragDrop(window, probe))) {
            SetLayeredWindowAttributes(window, 0, 1, LWA_ALPHA);
            SetWindowPos(window, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOACTIVATE | SWP_NOSIZE | SWP_NOMOVE | SWP_SHOWWINDOW);
            wake();
            const auto start = GetTickCount64();
            while (!probe->seen && !job->cancelled && GetTickCount64() - start < 350 &&
                   (GetAsyncKeyState(VK_LBUTTON) & 0x8000)) {
                MSG msg{};
                if (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) DispatchMessageW(&msg);
                else MsgWaitForMultipleObjects(0, nullptr, FALSE, 10, QS_ALLINPUT);
            }
            RevokeDragDrop(window);
        }
        if (window) DestroyWindow(window);
        probe->Release();
        if (job->paths.empty()) return;
        Bytes summary{static_cast<std::uint8_t>(job->paths.size())};
        for (const auto& path : job->paths) {
            const auto name = path.filename().u8string();
            const auto status = std::filesystem::symlink_status(path);
            const bool folder = std::filesystem::is_directory(status);
            if (name.empty() || name.size() > 255 || (!folder && !std::filesystem::is_regular_file(status)) ||
                (GetFileAttributesW(path.c_str()) & FILE_ATTRIBUTE_REPARSE_POINT)) return;
            summary.push_back(folder ? 1 : 0);
            storeLE64(summary, folder ? 0 : std::filesystem::file_size(path));
            summary.push_back(static_cast<std::uint8_t>(name.size()));
            summary.insert(summary.end(), name.begin(), name.end());
        }
        job->summary = std::move(summary);
    }

    std::thread thread_;
    std::weak_ptr<FileDragJob> current_;
  public:
    static void wake() {
        // OLE checks IDropSource on mouse events. A zero move carries no click.
        INPUT move{};
        move.type = INPUT_MOUSE;
        move.mi.dwFlags = MOUSEEVENTF_MOVE;
        SendInput(1, &move, sizeof(move));
    }
    bool start(const std::shared_ptr<FileDragJob>& job, bool probe, ConvertImage convert) {
        if (thread_.joinable()) {
            if (auto current = current_.lock(); current && !current->done) return false;
            thread_.join();
        }
        current_ = job;
        thread_ = std::thread([job, probe, convert] {
            if (SUCCEEDED(OleInitialize(nullptr))) {
                try {
                    if (probe) probeFiles(job, convert);
                    else if (!job->cancelled) {
                        auto* drop = new Drop(job);
                        DWORD effect = DROPEFFECT_NONE;
                        const auto result = DoDragDrop(drop, drop, DROPEFFECT_COPY, &effect);
                        job->dropped = result == DRAGDROP_S_DROP && (effect & DROPEFFECT_COPY);
                        drop->Release();
                    }
                } catch (...) {}
                OleUninitialize();
            }
            job->done = true;
        });
        return true;
    }
    ~FileDragSTA() {
        if (thread_.joinable()) {
            if (auto current = current_.lock()) {
                current->cancelled = true;
                if (!current->done) wake();
            }
            thread_.join();
        }
    }
};

}  // namespace dfw
