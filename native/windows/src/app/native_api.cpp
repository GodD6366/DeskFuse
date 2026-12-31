#ifndef DFW_NATIVE_EXPORTS
#define DFW_NATIVE_EXPORTS
#endif
#include "app/native_api.h"

#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif
#define _WIN32_WINNT 0x0A00

#include <winsock2.h>
#include <windows.h>
#include <shlobj.h>

#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <memory>
#include <string>
#include <vector>

#include "app/engine.hpp"
#include "app/remote_view.hpp"
#include "app/remote_host.hpp"
#include "common/json.hpp"
#include "platform/platform.hpp"

using namespace dfw;

namespace {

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

std::string defaultAppDataDir() {
    wchar_t overrideDir[MAX_PATH]{};
    if (GetEnvironmentVariableW(L"DESKFUSE_DATA_DIR", overrideDir, MAX_PATH) > 0) {
        return wideToUtf8(overrideDir);
    }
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

std::filesystem::path utf8ToPath(const char* utf8) {
    if (!utf8 || !*utf8) return {};
    const auto len = std::strlen(utf8);
    return std::filesystem::path(std::u8string(reinterpret_cast<const char8_t*>(utf8), len));
}

std::string pathToUtf8(const std::filesystem::path& path) {
    auto u8 = path.u8string();
    return std::string(reinterpret_cast<const char*>(u8.data()), u8.size());
}

char* dupString(const std::string& text) {
    auto* ptr = static_cast<char*>(std::malloc(text.size() + 1));
    if (!ptr) return nullptr;
    std::memcpy(ptr, text.data(), text.size());
    ptr[text.size()] = '\0';
    return ptr;
}

const char* phaseName(EnginePhase phase) {
    switch (phase) {
        case EnginePhase::stopped: return "stopped";
        case EnginePhase::idle: return "idle";
        case EnginePhase::pairing: return "pairing";
        case EnginePhase::connecting: return "connecting";
        case EnginePhase::active: return "active";
        case EnginePhase::error: return "error";
    }
    return "idle";
}

const char* transferPhaseName(FileTransferPhase phase) {
    switch (phase) {
        case FileTransferPhase::disconnected: return "disconnected";
        case FileTransferPhase::idle: return "idle";
        case FileTransferPhase::preparing: return "preparing";
        case FileTransferPhase::waitingForPeer: return "waitingForPeer";
        case FileTransferPhase::offered: return "offered";
        case FileTransferPhase::sending: return "sending";
        case FileTransferPhase::receiving: return "receiving";
        case FileTransferPhase::completed: return "completed";
        case FileTransferPhase::declined: return "declined";
        case FileTransferPhase::failed: return "failed";
    }
    return "idle";
}

Json displaysToJson(const std::vector<DisplayDescriptor>& displays) {
    Json::Array arr;
    for (const auto& d : displays) {
        Json::Object obj;
        obj["id"] = Json(d.id);
        obj["name"] = Json(d.name);
        obj["x"] = Json(d.x);
        obj["y"] = Json(d.y);
        obj["width"] = Json(d.width);
        obj["height"] = Json(d.height);
        arr.emplace_back(std::move(obj));
    }
    return Json(std::move(arr));
}

}  // namespace

// At most one in-flight catalog per viewer. A response is accepted only for the
// original request UUID, including the host's permission-denied failure response.
struct RemoteCatalogQuery {
    Uuid displays{}, apps{};
    std::uint64_t deadline = 0;
    Json::Object result;

    bool pending() const { return apps != Uuid{} || displays != Uuid{}; }

    bool consume(const Bytes& record) {
        if (!pending() || record.size() < 6 || record[4] != 1) return false;
        const auto packet = Json::parse(std::string(record.begin() + 5, record.end()));
        if (!packet) return false;
        for (const auto* key : {"displays", "applications", "failure"}) {
            const auto* entry = packet->find(key);
            if (!entry) continue;
            const auto* field = entry->find(key == std::string_view("failure") ? "sessionID" : "requestID");
            if (!field || !field->isString()) continue;
            const auto id = parseUuid(field->asString());
            if (!id || *id == Uuid{}) continue;
            const bool screen = *id == displays;
            if (!screen && *id != apps) continue;
            if (key != std::string_view("failure") && screen != (key == std::string_view("displays"))) continue;
            if (const auto* error = entry->find("message"); error && error->isString()) {
                result["error"] = error->asString().size() <= 1024 ? error->asString() : "远端拒绝了目录请求。";
            } else if (const auto* items = entry->find("items"); items && items->isArray()) {
                result[screen ? "displays" : "applications"] = *items;
            }
            (screen ? displays : apps) = {};
            return true;
        }
        return false;
    }
};

struct DfwHandle {
    std::unique_ptr<Platform> platform;
    std::unique_ptr<Engine> engine;
    std::vector<std::unique_ptr<RemoteViewWindow>> remoteViews;
    std::string remotePeer;
    RemoteCatalogQuery catalog;
    bool viewerActive = false;
    bool remoteOpen = false;
    std::uint64_t remoteRevision = 0;
    std::uint64_t remoteDisconnects = 0;
    std::mutex offerMutex;
    Uuid displayedOffer{};
};

extern "C" {

DFW_API void dfw_set_window_capture(DfwWindowCapture callback) {
    RemoteHost::windowCapture.store(callback);
}

DFW_API DfwHandle* dfw_create(const char* data_dir_utf8) {
    try {
        std::string dir = (data_dir_utf8 && *data_dir_utf8) ? std::string(data_dir_utf8) : defaultAppDataDir();
        auto handle = std::make_unique<DfwHandle>();
        handle->platform = makeWin32Platform(dir);
        handle->engine = std::make_unique<Engine>(*handle->platform, handle->platform->dataDirectory());
        handle->engine->start();
        return handle.release();
    } catch (...) {
        return nullptr;
    }
}

DFW_API void dfw_destroy(DfwHandle* handle) {
    if (!handle) return;
    try {
        handle->remoteViews.clear();
        handle->remoteOpen = false;
        if (handle->engine) {
            handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::quit});
            handle->engine->stop();
            handle->engine.reset();
        }
        handle->platform.reset();
    } catch (...) {
    }
    delete handle;
}

DFW_API std::uint64_t dfw_get_state_revision(DfwHandle* handle) {
    if (!handle || !handle->engine) return 0;
    const auto rev = handle->engine->snapshotRevision();
    return rev + handle->remoteRevision;
}

DFW_API char* dfw_get_state_json(DfwHandle* handle) {
    if (!handle || !handle->engine) return dupString("{}");
    try {
        const auto s = handle->engine->snapshot();
        {
            std::lock_guard lock(handle->offerMutex);
            handle->displayedOffer = s.transfer.phase == FileTransferPhase::offered ? s.transfer.offerId : Uuid{};
        }
        Json::Object root;
        root["phase"] = Json(phaseName(s.phase));
        root["status"] = Json(s.status);
        root["localDeviceName"] = Json(s.localDeviceName);
        root["dataDirectory"] = Json(s.dataDirectory);
        root["peerName"] = Json(s.peerName);
        root["peerFingerprint"] = Json(s.peerFingerprint);
        root["localFingerprint"] = Json(s.localFingerprint);
        root["trusted"] = Json(s.trusted);
        root["connected"] = Json(s.connected);
        root["discoveryReady"] = Json(s.discoveryReady);
        root["pairingWindowOpen"] = Json(s.pairingWindowOpen);
        root["pairingListenPort"] = Json(static_cast<std::int64_t>(s.pairingListenPort));
        root["mainListenPort"] = Json(static_cast<std::int64_t>(s.mainListenPort));
        root["waitingForPeerConnection"] = Json(s.waitingForPeerConnection);
        if (s.pendingPairRequest) {
            Json::Object req;
            req["contextHex"] = Json(s.pendingPairRequest->contextHex);
            req["peerName"] = Json(s.pendingPairRequest->peerName);
            root["pendingPairRequest"] = Json(std::move(req));
        } else {
            root["pendingPairRequest"] = Json(nullptr);
        }
        {
            Json::Array nearby;
            for (const auto& d : s.nearbyDevices) {
                Json::Object item;
                item["id"] = Json(d.id);
                item["deviceKey"] = Json(d.fingerprint);
                item["name"] = Json(d.name);
                item["purpose"] = Json(discoveryPurposeName(d.purpose));
                item["host"] = Json(d.host);
                item["tcpPort"] = Json(static_cast<std::int64_t>(d.tcpPort));
                item["beaconPort"] = Json(static_cast<std::int64_t>(d.beaconPort));
                nearby.emplace_back(std::move(item));
            }
            root["nearbyDevices"] = Json(std::move(nearby));
        }
        {
            Json::Array addrs;
            for (const auto& iface : s.localAddresses) {
                Json::Object item;
                item["label"] = Json(iface.label);
                item["address"] = Json(iface.address);
                addrs.emplace_back(std::move(item));
            }
            root["localAddresses"] = Json(std::move(addrs));
        }
        root["clipboardFilesEnabled"] = Json(s.clipboardFilesEnabled);
        root["clipboardNoticeRevision"] = Json(static_cast<std::int64_t>(s.clipboardNoticeRevision));
        root["clipboardNotice"] = Json(s.clipboardNotice);
        root["newPairingPaused"] = Json(s.newPairingPaused);
        root["fileShelfEnabled"] = Json(s.fileShelfEnabled);
        root["clipboardEnabled"] = Json(s.clipboardEnabled);
        root["inputAllowed"] = Json(s.inputAllowed);
        root["canControl"] = Json(s.canControl);
        root["controlling"] = Json(s.controlling);
        root["gameActive"] = Json(s.gameActive);
        root["controlledByMac"] = Json(s.controlledByMac);
        root["inputRoleState"] = Json(roleStateName(s.inputRoleState));
        root["inputControllerName"] = Json(s.inputControllerName);
        root["freeHandoff"] = Json(s.freeHandoff);
        root["handoffReady"] = Json(s.handoffReady);
        root["fileDragAvailable"] = Json(s.fileDragAvailable);
        root["groupPauseEnabled"] = Json(s.groupPauseEnabled);
        root["inputEmergencyPaused"] = Json(s.inputEmergencyPaused);
        root["shareLocalKeyboard"] = Json(s.shareLocalKeyboard);
        root["shareLocalMouse"] = Json(s.shareLocalMouse);
        root["localControllerEnabled"] = Json(s.localControllerEnabled);
        root["pointerResistance"] = Json(s.pointer.resistance);
        root["pointerCorners"] = Json(s.pointer.corners);
        root["pointerGain"] = Json(s.pointer.gain);
        root["pointerPollLimit"] = Json(s.pointer.pollLimit);
        root["pointerFullScreenGuard"] = Json(s.pointer.fullScreenGuard);
        root["pointerShortcuts"] = Json(s.pointer.shortcuts);
        root["pointerSwapModifiers"] = Json(s.pointer.swapModifiers);
        root["canUndoLayout"] = Json(s.canUndoLayout);
        root["canRedoLayout"] = Json(s.canRedoLayout);
        root["pointerLocked"] = Json(s.pointerLocked);
        root["screenCrossingEnabled"] = Json(s.screenCrossingEnabled);
        root["peerIncludedInLayout"] = Json(s.peerIncludedInLayout);
        root["peerReceiverPaused"] = Json(s.peerReceiverPaused);
        root["activeRemoteDisplayId"] = Json(s.activeRemoteDisplayId);
        root["localWallpaperPath"] = Json(s.localWallpaperPath);
        Json::Object remoteWalls;
        for (const auto& [dispId, wallPath] : s.remoteWallpapers) {
            remoteWalls[dispId] = Json(wallPath);
        }
        root["remoteWallpapers"] = Json(std::move(remoteWalls));
        root["wallpaperRevision"] = Json(static_cast<std::int64_t>(s.wallpaperRevision));
        root["layoutRevision"] = Json(static_cast<std::int64_t>(s.layoutRevision));
        root["screenLayout"] = s.screenLayout;
        root["remoteViewAvailable"] = Json(s.remoteViewAvailable);
        root["remoteViewOpen"] = Json(handle->remoteOpen);
        Json::Array openApps, openDisplays;
        bool virtualOpen = false;
        if (handle->viewerActive && handle->remotePeer == s.activePeerKey) {
            RemoteTarget virtualDesktop;
            virtualDesktop.kind = RemoteTarget::Kind::virtualDesktop;
            for (const auto& view : handle->remoteViews) {
                if (!view->alive()) continue;
                if (view->matches(virtualDesktop)) virtualOpen = true;
                if (!view->appID().empty()) openApps.emplace_back(view->appID());
                if (auto id = view->displayID()) openDisplays.emplace_back(*id);
            }
        }
        root["remoteVirtualOpen"] = virtualOpen;
        root["remoteOpenAppIds"] = std::move(openApps);
        root["remoteOpenDisplayIds"] = std::move(openDisplays);
        root["shelf"] = s.shelf;
        root["transferAvailable"] = Json(s.transferAvailable);
        root["pingRttMs"] = Json(s.pingRttMs);
        root["mainCapabilities"] = Json(static_cast<std::int64_t>(s.mainCapabilities));
        root["historyRevision"] = Json(static_cast<std::int64_t>(s.historyRevision));
        if (!s.toggledFavoriteId.empty()) root["toggledFavoriteId"] = Json(s.toggledFavoriteId);
        root["host"] = Json(s.host);
        root["mainPort"] = Json(static_cast<std::int64_t>(s.mainPort));
        root["sentControl"] = Json(static_cast<std::int64_t>(s.sentControl));
        root["receivedControl"] = Json(static_cast<std::int64_t>(s.receivedControl));
        root["localDisplays"] = displaysToJson(s.localDisplays);
        root["peerDisplays"] = displaysToJson(s.peerDisplays);

        Json::Object transfer;
        transfer["phase"] = Json(transferPhaseName(s.transfer.phase));
        transfer["offerId"] = Json(uuidString(s.transfer.offerId));
        transfer["outgoing"] = Json(s.transfer.outgoing);
        transfer["senderName"] = Json(s.transfer.senderName);
        transfer["filename"] = Json(s.transfer.filename);
        transfer["totalBytes"] = Json(static_cast<std::int64_t>(s.transfer.totalBytes));
        transfer["transferredBytes"] = Json(static_cast<std::int64_t>(s.transfer.transferredBytes));
        transfer["savedPath"] = Json(pathToUtf8(s.transfer.savedPath));
        transfer["error"] = Json(s.transfer.error);
        root["transfer"] = Json(std::move(transfer));

        Json::Array tHistory;
        for (const auto& rec : s.transferHistory) {
            Json::Object item;
            item["id"] = Json(rec.id);
            item["filename"] = Json(rec.filename);
            item["outgoing"] = Json(rec.outgoing);
            item["phase"] = Json(transferPhaseName(rec.phase));
            item["totalBytes"] = Json(static_cast<std::int64_t>(rec.totalBytes));
            item["savedPath"] = Json(rec.savedPath);
            item["error"] = Json(rec.error);
            item["completedAtMs"] = Json(static_cast<std::int64_t>(rec.completedAtMs));
            item["canResend"] = Json(rec.sources && rec.recipient == s.activePeerKey);
            tHistory.emplace_back(std::move(item));
        }
        root["transferHistory"] = Json(std::move(tHistory));

        {
            Json::Array peersArr;
            for (const auto& p : s.peers) {
                Json::Object item;
                item["deviceKey"] = Json(p.deviceKey);
                item["transferAvailable"] = Json(p.transferAvailable);
                item["systemAudioAvailable"] = Json(p.systemAudioAvailable);
                item["playbackVolume"] = Json(static_cast<std::int64_t>(p.playbackVolume));
                item["systemAudioMode"] = Json(static_cast<std::int64_t>(p.systemAudioMode));
                item["systemAudioStatus"] = Json(p.systemAudioStatus);
                item["screenLinkAvailable"] = Json(p.screenLinkAvailable);
                item["trendAvailable"] = Json(p.trendAvailable);
                item["shareTrend"] = Json(p.shareTrend);
                item["shortTrend"] = Json(p.shortTrend);
                item["longTrend"] = Json(p.longTrend);
                item["screenLinkEnabled"] = Json(p.screenLinkEnabled);
                item["screenLinkStatus"] = Json(p.screenLinkStatus);
                item["name"] = Json(p.name);
                item["connected"] = Json(p.connected);
                item["connecting"] = Json(p.connecting);
                item["waitingForConnection"] = Json(p.waitingForConnection);
                item["isPrimary"] = Json(p.isPrimary);
                item["isNetworkIntroduced"] = Json(p.isNetworkIntroduced);
                item["introducedByKey"] = Json(p.introducedByKey);
                item["introducedByName"] = Json(p.introducedByName);
                item["trustedAtEpochSeconds"] = Json(p.trustedAtEpochSeconds);
                item["pingRttMs"] = Json(p.pingRttMs);
                item["mainCapabilities"] = Json(static_cast<std::int64_t>(p.mainCapabilities));
                item["host"] = Json(p.host);
                item["mainPort"] = Json(static_cast<std::int64_t>(p.mainPort));
                item["listenPort"] = Json(static_cast<std::int64_t>(p.listenPort));
                item["clipboardEnabled"] = Json(p.clipboardEnabled);
                item["clipboardSend"] = Json(p.clipboardSend);
                item["clipboardReceive"] = Json(p.clipboardReceive);
                item["inputAllowed"] = Json(p.inputAllowed);
                item["status"] = Json(p.status);
                peersArr.emplace_back(std::move(item));
            }
            root["peers"] = Json(std::move(peersArr));
            root["activePeerKey"] = Json(s.activePeerKey);
            root["onlinePeerCount"] = Json(static_cast<std::int64_t>(s.onlinePeerCount));
            root["totalPeerCount"] = Json(static_cast<std::int64_t>(s.totalPeerCount));
        }

        Json::Array logs;
        for (const auto& line : s.log) logs.emplace_back(line);
        root["log"] = Json(std::move(logs));

        return dupString(Json(std::move(root)).dump());
    } catch (...) {
        return dupString("{}");
    }
}

DFW_API char* dfw_get_history_json(DfwHandle* handle) {
    if (!handle || !handle->engine) return dupString("{}");
    try {
        return dupString(handle->engine->historyJson());
    } catch (...) {
        return dupString("{}");
    }
}

DFW_API char* dfw_get_history_text(DfwHandle* handle, const char* item_id) {
    if (!handle || !handle->engine || !item_id) return dupString("");
    try {
        return dupString(handle->engine->historyItemText(item_id));
    } catch (...) {
        return dupString("");
    }
}

DFW_API void dfw_free_string(char* str) {
    std::free(str);
}

DFW_API void dfw_pair(DfwHandle* handle, const char* host_utf8, std::uint16_t port) {
    if (!handle || !handle->engine || !host_utf8 || port == 0) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::pair,
        .host = host_utf8,
        .port = port,
    });
}

DFW_API void dfw_connect(DfwHandle* handle, const char* host_utf8, std::uint16_t main_port) {
    if (!handle || !handle->engine) return;
    if ((host_utf8 && *host_utf8) || main_port > 0) {
        handle->engine->post(EngineCommand{
            .kind = EngineCommand::Kind::setAddress,
            .host = host_utf8 ? std::string(host_utf8) : std::string(),
            .port = main_port,
        });
    }
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::connect});
}

DFW_API void dfw_disconnect(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::disconnect});
}

DFW_API void dfw_forget_pairing(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::forgetPairing});
}

DFW_API void dfw_refresh_discovery(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::refreshDiscovery});
}

DFW_API void dfw_pair_discovered(DfwHandle* handle, const char* device_key_utf8) {
    if (!handle || !handle->engine || !device_key_utf8 || !*device_key_utf8) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::pairDiscovered,
        .auxText = device_key_utf8,
    });
}

DFW_API void dfw_start_pairing_window(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::startPairingWindow});
}

DFW_API void dfw_stop_pairing_window(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::stopPairingWindow});
}

DFW_API void dfw_approve_pairing(DfwHandle* handle, const char* context_hex) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::approvePairing,
        .auxText = context_hex ? std::string(context_hex) : std::string(),
    });
}

DFW_API void dfw_reject_pairing(DfwHandle* handle, const char* context_hex) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::rejectPairing,
        .auxText = context_hex ? std::string(context_hex) : std::string(),
    });
}

DFW_API void dfw_wait_for_connection(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::waitForConnection});
}

DFW_API void dfw_select_peer(DfwHandle* handle, const char* device_key_utf8) {
    if (!handle || !handle->engine || !device_key_utf8 || !*device_key_utf8) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::selectPeer,
        .itemId = device_key_utf8,
    });
}

DFW_API void dfw_connect_peer(DfwHandle* handle, const char* device_key_utf8,
                              const char* host_utf8, std::uint16_t main_port) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::connectPeer,
        .host = host_utf8 ? std::string(host_utf8) : std::string(),
        .port = main_port,
        .itemId = device_key_utf8 ? std::string(device_key_utf8) : std::string(),
    });
}

DFW_API void dfw_disconnect_peer(DfwHandle* handle, const char* device_key_utf8) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::disconnectPeer,
        .itemId = device_key_utf8 ? std::string(device_key_utf8) : std::string(),
    });
}

DFW_API void dfw_set_share_trend(DfwHandle* handle, const char* device_key_utf8, int enabled) {
    if (!handle || !handle->engine || !device_key_utf8 || !*device_key_utf8) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::setShareTrend,
        .enabled = enabled != 0, .itemId = device_key_utf8});
}

DFW_API void dfw_set_playback_volume(DfwHandle* handle, const char* device_key_utf8, int volume) {
    if (!handle || !handle->engine || !device_key_utf8 || !*device_key_utf8 || volume < 0 || volume > 100) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::setPlaybackVolume,
        .playbackVolume = volume, .itemId = device_key_utf8});
}

DFW_API void dfw_set_system_audio(DfwHandle* handle, const char* device_key_utf8, int mode) {
    if (!handle || !handle->engine || !device_key_utf8 || !*device_key_utf8 || mode < 0 || mode > 2) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::setSystemAudio,
        .systemAudioMode = mode, .itemId = device_key_utf8});
}

DFW_API void dfw_set_screen_link(DfwHandle* handle, const char* device_key_utf8, int enabled) {
    if (!handle || !handle->engine || !device_key_utf8 || !*device_key_utf8) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::setScreenLink,
        .enabled = enabled != 0, .itemId = device_key_utf8});
}

DFW_API void dfw_request_screen_action(DfwHandle* handle, const char* device_key_utf8, int lock) {
    if (!handle || !handle->engine || !device_key_utf8 || !*device_key_utf8) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::requestScreenAction,
        .enabled = lock != 0, .itemId = device_key_utf8});
}

DFW_API void dfw_screen_session_changed(DfwHandle* handle, int locked) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::screenSessionChanged,
        .enabled = locked != 0});
}

DFW_API void dfw_forget_peer(DfwHandle* handle, const char* device_key_utf8) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::forgetPeer,
        .itemId = device_key_utf8 ? std::string(device_key_utf8) : std::string(),
    });
}

DFW_API void dfw_forget_all_peers(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::forgetAllPeers});
}

DFW_API void dfw_wait_for_peer_connection(DfwHandle* handle, const char* device_key_utf8) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::waitForPeerConnection,
        .itemId = device_key_utf8 ? std::string(device_key_utf8) : std::string(),
    });
}

DFW_API void dfw_set_new_pairing_paused(DfwHandle* handle, int paused) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::setNewPairingPaused, .enabled = paused != 0});
}

DFW_API void dfw_set_file_shelf_enabled(DfwHandle* handle, int enabled) {
    if (handle && handle->engine)
        handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::setFileShelf, .enabled = enabled != 0});
}

DFW_API void dfw_log_event(DfwHandle* handle, const char* category, const char* event_name, int failed) {
    if (!handle || !handle->engine) return;
    const auto code = [](const char* value) {
        if (!value || !*value) return false;
        const auto length = std::strspn(value, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-");
        return length <= 48 && value[length] == 0;
    };
    if (!code(category) || !code(event_name)) return;
    try { handle->engine->postDiagnostic(category, event_name, failed ? "ERROR" : "INFO"); }
    catch (...) { /* Logging must not interrupt the UI action. */ }
}

DFW_API void dfw_set_clipboard_direction(DfwHandle* handle, const char* peer, int sending, int receiving) {
    if (!handle || !handle->engine || !peer || !*peer) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::setClipboardDirection,
        .clipboardSend = sending != 0,
        .clipboardReceive = receiving != 0,
        .itemId = peer,
    });
}
DFW_API void dfw_set_clipboard_sync(DfwHandle* handle, int enabled) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::setClipboard,
        .enabled = enabled != 0,
    });
}

DFW_API void dfw_set_input_allowed(DfwHandle* handle, int enabled) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::setInput,
        .enabled = enabled != 0,
    });
}

DFW_API void dfw_toggle_control_mac(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::controlMac});
}

DFW_API void dfw_set_local_input_sharing(DfwHandle* handle, int keyboard, int enabled) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{
        .kind = keyboard ? EngineCommand::Kind::setShareLocalKeyboard : EngineCommand::Kind::setShareLocalMouse,
        .enabled = enabled != 0,
    });
}
DFW_API void dfw_set_group_pause_enabled(DfwHandle* handle, int enabled) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::setGroupPauseEnabled, .enabled = enabled != 0});
}

DFW_API void dfw_resume_input_locally(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::resumeInputLocally});
}

DFW_API void dfw_set_free_handoff(DfwHandle* handle, int enabled) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::setFreeHandoff, .enabled = enabled != 0});
}

DFW_API void dfw_enable_local_controller(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::enableLocalController});
}

DFW_API void dfw_stop_local_controller(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::stopLocalController});
}

DFW_API void dfw_close_incoming_control(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::closeIncomingControl});
}

DFW_API void dfw_resume_incoming_control(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::resumeIncomingControl});
}

DFW_API void dfw_set_pointer_option(DfwHandle* handle, int option, int value) {
    if (!handle || !handle->engine || option < 0 || option > 9 || value < 0 || value > 500) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::setPointerOption,
        .pointerOption = option, .pointerValue = value});
}

DFW_API void dfw_set_screen_crossing(DfwHandle* handle, int enabled) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::setScreenCrossing,
        .enabled = enabled != 0,
    });
}

DFW_API void dfw_return_to_local(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::returnToLocal});
}

DFW_API void dfw_set_peer_in_layout(DfwHandle* handle, int included) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::setPeerInLayout,
        .enabled = included != 0,
    });
}

DFW_API char* dfw_preview_move_peer_json(DfwHandle* handle, double dx, double dy,
                                         double snap_distance) {
    if (!handle || !handle->engine) return dupString("{}");
    try {
        std::optional<double> snap;
        if (snap_distance >= 0.0) snap = snap_distance;
        const auto res = handle->engine->previewMovePeer(dx, dy, snap);
        Json::Object obj;
        obj["dx"] = Json(res.dx);
        obj["dy"] = Json(res.dy);
        obj["snapped"] = Json(res.snapped);
        if (res.guideX) obj["guideX"] = Json(*res.guideX);
        else obj["guideX"] = Json(nullptr);
        if (res.guideY) obj["guideY"] = Json(*res.guideY);
        else obj["guideY"] = Json(nullptr);
        if (res.attachedEdge) obj["edge"] = Json(edgeName(*res.attachedEdge));
        else obj["edge"] = Json(nullptr);
        return dupString(Json(std::move(obj)).dump());
    } catch (...) {
        return dupString("{}");
    }
}

DFW_API void dfw_move_peer_layout(DfwHandle* handle, double dx, double dy) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::movePeerLayout,
        .dx = dx,
        .dy = dy,
    });
}

DFW_API char* dfw_preview_scale_layout(DfwHandle* handle, int is_local, double scale, int corner) {
    if (!handle || !handle->engine) return dupString("{}");
    try {
        return dupString(handle->engine->previewScaleLayout({is_local != 0, scale, corner}).dump());
    } catch (...) {
        return dupString("{}");
    }
}

DFW_API void dfw_scale_layout(DfwHandle* handle, int is_local, double scale, int corner, std::uint64_t revision) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::scaleLayout,
        .layoutScale = {is_local != 0, scale, corner},
        .layoutRevision = revision,
    });
}

DFW_API void dfw_project_layout(DfwHandle* handle, int kind, int is_local, double x, double y, int corner, std::uint64_t revision) {
    if (!handle || !handle->engine || kind < 0 || kind > 3) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::projectLayout,
        .dx = x,
        .dy = y,
        .layoutScale = {is_local != 0, x, corner},
        .layoutRevision = revision,
        .projectionKind = kind,
    });
}

DFW_API char* dfw_layout_projection_json(DfwHandle* handle) {
    if (!handle || !handle->engine) return dupString("{}");
    try {
        return dupString(handle->engine->layoutProjectionJson());
    } catch (...) {
        return dupString("{}");
    }
}

DFW_API std::uint64_t dfw_layout_projection_revision(DfwHandle* handle) {
    return handle && handle->engine ? handle->engine->layoutProjectionRevision() : 0;
}

DFW_API void dfw_request_wallpapers(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::requestWallpapers});
}

static bool ensureRemoteViewer(DfwHandle* handle, const char* requestedPeer, RemoteTarget* target = nullptr) {
    const auto snapshot = handle->engine->snapshot();
    if (!snapshot.remoteViewAvailable || snapshot.activePeerKey.empty() ||
        (requestedPeer && requestedPeer != snapshot.activePeerKey)) return false;
    if (target) target->peerName = snapshot.peerName;
    if (handle->viewerActive) return handle->remotePeer == snapshot.activePeerKey;
    if (handle->remotePeer != snapshot.activePeerKey) handle->catalog = {};
    handle->remotePeer = snapshot.activePeerKey;
    (void)handle->engine->takeRemoteData(handle->remoteDisconnects);
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::openRemote, .itemId = handle->remotePeer});
    handle->viewerActive = true;
    return true;
}

static void releaseIdleViewer(DfwHandle* handle) {
    handle->remoteOpen = !handle->remoteViews.empty();
    if (handle->viewerActive && !handle->remoteOpen && !handle->catalog.pending()) {
        handle->viewerActive = false;
        handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::closeRemote});
    }
}

DFW_API int dfw_request_remote_catalog(DfwHandle* handle, const char* peer) {
    if (!handle || !handle->engine || !peer) return 0;
    try {
        if (!ensureRemoteViewer(handle, peer)) return 0;
        handle->catalog = {randomUuid(), randomUuid(), GetTickCount64() + 15000, {}};
        const auto query = [handle](const char* command, const Uuid& id) {
            handle->engine->post(EngineCommand{
                .kind = EngineCommand::Kind::sendRemote,
                .data = makeRemoteControlPacket(command, {{"requestID", uuidString(id)}}),
                .itemId = handle->remotePeer});
        };
        query("listDisplays", handle->catalog.displays);
        query("listApplications", handle->catalog.apps);
        return 1;
    } catch (...) {
        handle->catalog = {};
        releaseIdleViewer(handle);
        return 0;
    }
}

DFW_API void dfw_cancel_remote_catalog(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    try {
        handle->catalog = {};
        releaseIdleViewer(handle);
    } catch (...) {}
}

DFW_API char* dfw_take_remote_catalog(DfwHandle* handle, const char* peer) {
    if (!handle || !peer || handle->remotePeer != peer || handle->catalog.pending()) return nullptr;
    try {
        auto& result = handle->catalog.result;
        if (result.empty()) return nullptr;
        auto* json = dupString(Json(std::move(result)).dump());
        handle->catalog = {};
        return json;
    } catch (...) { return nullptr; }
}

DFW_API int dfw_open_remote_desktop(DfwHandle* handle, std::intptr_t owner_hwnd) {
    return dfw_open_remote_target(handle, owner_hwnd, nullptr, 0, 0, nullptr, nullptr, nullptr);
}

DFW_API int dfw_open_remote_target(DfwHandle* handle, std::intptr_t owner_hwnd, const char* peer,
                                   int kind, std::uint32_t display, const char* app_id,
                                   const char* bundle, const char* name) {
    if (!handle || !handle->engine || kind < 0 || kind > 4) return 0;
    try {
        RemoteTarget target;
        const bool fullScreen = kind == 4;
        if (kind == 1 || fullScreen) target.display = display;
        if (kind == 2) target.kind = RemoteTarget::Kind::virtualDesktop;
        if (kind == 3) {
            if (!app_id || !parseUuid(app_id) || !name || !*name || std::strlen(name) > 1024 ||
                (bundle && std::strlen(bundle) > 1024)) return 0;
            target.kind = RemoteTarget::Kind::application;
            target.appID = app_id;
            target.name = name;
            if (bundle) target.bundleIdentifier = bundle;
        }
        if (!ensureRemoteViewer(handle, peer, &target)) return 0;
        for (const auto& view : handle->remoteViews) {
            if (view->alive() && view->matches(target)) {
                view->show(fullScreen);
                return 1;
            }
        }
        if (handle->remoteViews.size() >= 4) return 0;
        auto view = std::make_unique<RemoteViewWindow>(
            reinterpret_cast<HWND>(owner_hwnd), std::move(target),
            [handle, key = handle->remotePeer](Bytes bytes) {
                if (handle->engine) handle->engine->post(EngineCommand{
                    .kind = EngineCommand::Kind::sendRemote, .data = std::move(bytes), .itemId = key});
            });
        view->show(fullScreen);
        if (view->alive()) handle->remoteViews.push_back(std::move(view));
        else { releaseIdleViewer(handle); return 0; }
        ++handle->remoteRevision;
        handle->remoteOpen = true;
        return 1;
    } catch (...) {
        releaseIdleViewer(handle);
        return 0;
    }
}

DFW_API void dfw_close_remote_desktop(DfwHandle* handle) {
    if (!handle) return;
    try {
        if (!handle->remoteViews.empty()) ++handle->remoteRevision;
        handle->remoteViews.clear();
        handle->catalog = {};
        releaseIdleViewer(handle);
    } catch (...) {}
}

DFW_API int dfw_pump_remote_desktop(DfwHandle* handle) {
    if (!handle || !handle->engine || !handle->viewerActive) return 0;
    try {
        std::uint64_t disconnects = 0;
        auto chunks = handle->engine->takeRemoteData(disconnects);
        if (disconnects != handle->remoteDisconnects) {
            for (const auto& view : handle->remoteViews) view->disconnected();
            dfw_close_remote_desktop(handle);
            return 0;
        }
        for (const auto& chunk : chunks) {
            if (handle->catalog.consume(chunk)) continue;
            for (const auto& view : handle->remoteViews) {
                const auto previous = view->displayID();
                view->receive(chunk);
                if (previous != view->displayID()) ++handle->remoteRevision;
            }
        }
        auto& query = handle->catalog;
        if (query.pending() && GetTickCount64() >= query.deadline) {
            query.apps = query.displays = {};
            query.result["error"] = "部分内容未返回，请刷新重试。";
        }
        if (std::erase_if(handle->remoteViews, [](const auto& view) { return !view->alive(); }))
            ++handle->remoteRevision;
        releaseIdleViewer(handle);
        return handle->viewerActive ? 1 : 0;
    } catch (...) {
        dfw_close_remote_desktop(handle);
        return 0;
    }
}

static void fileCommand(DfwHandle* handle, EngineCommand::Kind kind, const char* array, const char* peer = nullptr) {
    if (!handle || !handle->engine) return;
    EngineCommand command{.kind = kind};
    if (peer) command.itemId = peer;
    if (array) {
        auto json = Json::parse(array);
        const bool sending = kind == EngineCommand::Kind::sendFile || kind == EngineCommand::Kind::sendExplorerFiles;
        if (!json || !json->isArray() || json->asArray().size() > (sending ? 4096u : 128u)) return;
        for (const auto& value : json->asArray()) {
            if (!value.isString() || value.asString().empty()) return;
            command.itemIds.push_back(value.asString());
        }
    }
    handle->engine->post(std::move(command));
}
DFW_API void dfw_shelf_reveal(DfwHandle* handle) { fileCommand(handle, EngineCommand::Kind::shelfReveal, nullptr); }
DFW_API void dfw_shelf_reveal_at(DfwHandle* handle, double anchor_x, double anchor_y) {
    if (!handle || !handle->engine) return;
    EngineCommand command;
    command.kind = EngineCommand::Kind::shelfReveal;
    command.enabled = true;
    command.dx = anchor_x;
    command.dy = anchor_y;
    handle->engine->post(std::move(command));
}
DFW_API void dfw_shelf_hide(DfwHandle* handle) { fileCommand(handle, EngineCommand::Kind::shelfHide, nullptr); }
DFW_API void dfw_shelf_add(DfwHandle* handle, const char* paths_json) { fileCommand(handle, EngineCommand::Kind::shelfAdd, paths_json); }
DFW_API void dfw_shelf_remove(DfwHandle* handle, const char* ids_json) { fileCommand(handle, EngineCommand::Kind::shelfRemove, ids_json); }
DFW_API void dfw_shelf_send(DfwHandle* handle, const char* peer_key, const char* ids_json) {
    if (peer_key && *peer_key) fileCommand(handle, EngineCommand::Kind::shelfSend, ids_json, peer_key);
}
DFW_API void dfw_send_files(DfwHandle* handle, const char* paths_json) {
    if (paths_json) fileCommand(handle, EngineCommand::Kind::sendFile, paths_json);
}
DFW_API void dfw_send_files_to(DfwHandle* handle, const char* paths_json, const char* peer_key) {
    if (paths_json && peer_key && *peer_key)
        fileCommand(handle, EngineCommand::Kind::sendFile, paths_json, peer_key);
}
DFW_API void dfw_send_explorer_files(DfwHandle* handle, const char* paths_json, const char* peer_key) {
    if (paths_json && peer_key && *peer_key)
        fileCommand(handle, EngineCommand::Kind::sendExplorerFiles, paths_json, peer_key);
}
DFW_API char* dfw_take_download_reveal(DfwHandle* handle) {
    if (!handle || !handle->engine) return nullptr;
    try {
        const auto paths = handle->engine->takeDownloadReveal();
        if (paths.empty()) return nullptr;
        Json::Array roots;
        roots.reserve(paths.size());
        for (const auto& path : paths) roots.emplace_back(pathToUtf8(path));
        return dupString(Json(std::move(roots)).dump());
    } catch (...) {
        return nullptr;
    }
}
DFW_API void dfw_set_clipboard_files_enabled(DfwHandle* handle, const char* peer, int enabled) {
    if (handle && handle->engine && peer && *peer)
        handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::setClipboardFiles, .enabled = enabled != 0, .itemId = peer});
}
DFW_API void dfw_send_file(DfwHandle* handle, const char* source_path_utf8) {
    if (!handle || !handle->engine || !source_path_utf8 || !*source_path_utf8) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::sendFile,
        .path = utf8ToPath(source_path_utf8),
    });
}

DFW_API void dfw_resend_transfer(DfwHandle* handle, const char* record_id, const char* peer_key) {
    if (!handle || !handle->engine || !record_id || !peer_key || !*peer_key) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::resendTransfer,
        .itemId = peer_key, .auxText = record_id});
}

DFW_API void dfw_remove_transfer_record(DfwHandle* handle, const char* record_id) {
    if (!handle || !handle->engine || !record_id) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::removeTransferRecord, .itemId = record_id});
}

DFW_API void dfw_cancel_transfer(DfwHandle* handle, const char* offer_id) {
    if (!handle || !handle->engine || !offer_id) return;
    if (const auto id = parseUuid(offer_id); id && *id != Uuid{})
        handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::cancelTransfer, .offerId = *id});
}

DFW_API void dfw_respond_to_file_offer(DfwHandle* handle, const char* offer_id, int accept) {
    if (!handle || !handle->engine || !offer_id) return;
    if (const auto id = parseUuid(offer_id); id && *id != Uuid{}) {
        handle->engine->post(EngineCommand{
            .kind = accept ? EngineCommand::Kind::acceptToDownloads : EngineCommand::Kind::declineFile,
            .offerId = *id});
    }
}

DFW_API void dfw_accept_file_to_downloads(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    std::lock_guard lock(handle->offerMutex);
    if (handle->displayedOffer == Uuid{}) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::acceptToDownloads, .offerId = handle->displayedOffer});
}
DFW_API void dfw_accept_file(DfwHandle* handle, const char* dest_path_utf8) {
    if (!handle || !handle->engine || !dest_path_utf8 || !*dest_path_utf8) return;
    const auto offerId = handle->engine->snapshot().transfer.offerId;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::acceptFile,
        .path = utf8ToPath(dest_path_utf8),
        .offerId = offerId,
    });
}

DFW_API void dfw_decline_file(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    std::lock_guard lock(handle->offerMutex);
    if (handle->displayedOffer != Uuid{})
        handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::declineFile, .offerId = handle->displayedOffer});
}

DFW_API void dfw_copy_history_item(DfwHandle* handle, const char* item_id) {
    if (!handle || !handle->engine || !item_id) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::copyHistoryItem,
        .itemId = item_id,
    });
}

DFW_API void dfw_copy_history_item_with_result(DfwHandle* handle, const char* item_id,
                                               void (*completion)(std::uint32_t)) {
    if (!completion) return;
    if (!handle || !handle->engine || !item_id) {
        completion(0);
        return;
    }
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::copyHistoryItem,
        .itemId = item_id,
        .clipboardCopyResult = completion,
    });
}

DFW_API void dfw_mark_history_item_used(DfwHandle* handle, const char* item_id) {
    if (!handle || !handle->engine || !item_id) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::markHistoryItemUsed,
        .itemId = item_id,
    });
}

DFW_API void dfw_toggle_favorite(DfwHandle* handle, const char* item_id) {
    if (!handle || !handle->engine || !item_id) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::toggleFavorite,
        .itemId = item_id,
    });
}

DFW_API void dfw_delete_history_item(DfwHandle* handle, const char* item_id) {
    if (!handle || !handle->engine || !item_id) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::deleteHistoryItem,
        .itemId = item_id,
    });
}

DFW_API void dfw_delete_history_items(DfwHandle* handle, const char* item_ids_json_utf8,
                                      int include_protected) {
    if (!handle || !handle->engine || !item_ids_json_utf8) return;
    std::vector<std::string> ids;
    try {
        const auto parsed = Json::parse(item_ids_json_utf8);
        if (parsed && parsed->isArray()) {
            ids.reserve(parsed->asArray().size());
            for (const auto& entry : parsed->asArray()) {
                if (entry.isString() && !entry.asString().empty()) {
                    ids.push_back(entry.asString());
                }
            }
        }
    } catch (...) {
        return;
    }
    if (ids.empty()) return;
    EngineCommand cmd;
    cmd.kind = EngineCommand::Kind::deleteHistoryItems;
    cmd.itemIds = std::move(ids);
    cmd.enabled = include_protected != 0;
    handle->engine->post(std::move(cmd));
}

DFW_API void dfw_clear_history(DfwHandle* handle) {
    if (!handle || !handle->engine) return;
    handle->engine->post(EngineCommand{.kind = EngineCommand::Kind::cleanupHistory, .enabled = true});
}

DFW_API void dfw_apply_history_retention(DfwHandle* handle, std::uint32_t days, std::uint64_t capacity_bytes) {
    if (!handle || !handle->engine || (!days && !capacity_bytes)) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::applyHistoryRetention,
        .historyCapacityBytes = capacity_bytes,
        .days = days,
    });
}

DFW_API void dfw_clear_history_recent(DfwHandle* handle, int days) {
    if (!handle || !handle->engine || days <= 0) return;
    EngineCommand cmd;
    cmd.kind = EngineCommand::Kind::cleanupHistory;
    cmd.enabled = true;
    cmd.days = static_cast<std::uint32_t>(days);
    handle->engine->post(std::move(cmd));
}

DFW_API void dfw_request_history_cleanup(DfwHandle* handle, std::uint64_t cutoff_ms,
                                         int execute, std::uint64_t revision,
                                         std::uint64_t clipboard_serial,
                                         void (*completion)(int, std::uint64_t, std::uint64_t)) {
    if (!completion) return;
    if (!handle || !handle->engine) {
        completion(-1, 0, 0);
        return;
    }
    try {
        handle->engine->post(EngineCommand{
            .kind = EngineCommand::Kind::cleanupHistory,
            .enabled = execute != 0,
            .historyCutoffMs = cutoff_ms,
            .historyRevision = revision,
            .clipboardSerial = clipboard_serial,
            .historyCleanupResult = completion,
        });
    } catch (...) {
        completion(-1, 0, 0);
    }
}

DFW_API void dfw_create_list(DfwHandle* handle, const char* name_utf8) {
    if (!handle || !handle->engine || !name_utf8) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::createList,
        .auxText = name_utf8,
    });
}

DFW_API void dfw_create_list_with_item(DfwHandle* handle, const char* name_utf8, const char* item_id) {
    if (!handle || !handle->engine || !name_utf8) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::createListWithItem,
        .itemId = item_id ? std::string(item_id) : std::string(),
        .auxText = name_utf8,
    });
}

DFW_API void dfw_rename_list(DfwHandle* handle, const char* list_id, const char* name_utf8) {
    if (!handle || !handle->engine || !list_id || !name_utf8) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::renameList,
        .itemId = list_id,
        .auxText = name_utf8,
    });
}

DFW_API void dfw_delete_list(DfwHandle* handle, const char* list_id) {
    if (!handle || !handle->engine || !list_id) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::deleteList,
        .itemId = list_id,
    });
}

DFW_API void dfw_toggle_item_list(DfwHandle* handle, const char* item_id, const char* list_id) {
    if (!handle || !handle->engine || !item_id || !list_id) return;
    handle->engine->post(EngineCommand{
        .kind = EngineCommand::Kind::toggleItemInList,
        .itemId = item_id,
        .auxText = list_id,
    });
}

}  // extern "C"
