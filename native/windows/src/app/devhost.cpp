// Console harness for the portable core. On macOS it pairs with the
// deskfuse-windows-interop peer to prove the real DeskFuse v2 wire protocol.
#include <chrono>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <iostream>
#include <sstream>
#include <memory>
#include <string>
#include <thread>

#include "app/engine.hpp"
#include "platform/dev_platform.hpp"
#include "platform/platform.hpp"

int main(int argc, char** argv) {
    using namespace dfw;
    std::string directory = "/tmp/deskfuse-win-devhost";
    std::string clipboardPath = "/tmp/deskfuse-win-devhost/clipboard.txt";
    std::string pairTarget;
    std::string connectHost;
    std::uint16_t connectPort = 0;
    bool allowInput = false;
    bool control = false;
    bool shelf = false;
    bool seedCollection = false;
    int seconds = 60;
    std::string sendFile;     // 主会话就绪且协商了文件传输后发送一次
    std::string receiveDir;   // 收到文件请求后自动接收到该目录
    for (int i = 1; i < argc; ++i) {
        std::string arg = argv[i];
        auto next = [&]() -> std::string { return i + 1 < argc ? argv[++i] : std::string(); };
        if (arg == "--dir") directory = next();
        else if (arg == "--clipboard") clipboardPath = next();
        else if (arg == "--pair") pairTarget = next();
        else if (arg == "--allow-input") allowInput = true;
        else if (arg == "--shelf") shelf = true;
        else if (arg == "--control") control = true;
        else if (arg == "--seed-collection") seedCollection = true;
        else if (arg == "--seconds") seconds = std::atoi(next().c_str());
        else if (arg == "--send-file") sendFile = next();
        else if (arg == "--receive-dir") receiveDir = next();
        else if (arg == "--connect") {
            auto value = next();
            auto colon = value.find(':');
            if (colon != std::string::npos) {
                connectHost = value.substr(0, colon);
                connectPort = static_cast<std::uint16_t>(std::atoi(value.c_str() + colon + 1));
            }
        }
    }
    if (seedCollection) {
        ClipboardHistoryStore seed(directory);
        seed.load();
        const auto nowEpoch = static_cast<std::uint64_t>(
            std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::system_clock::now().time_since_epoch())
                .count());
        auto toBytes = [](const std::string& s) { return Bytes(s.begin(), s.end()); };
        seed.record({{"public.utf8-plain-text", toBytes("win-local-only")}}, "本机", false, nowEpoch - 3000);
        if (auto favId = seed.record({{"public.utf8-plain-text", toBytes("win-fav-text")}}, "本机", false, nowEpoch - 2000)) {
            seed.toggleFavorite(*favId, nowEpoch - 1900);
        }
        if (auto listItemId = seed.record({{"public.utf8-plain-text", toBytes("win-list-item")}}, "本机", false, nowEpoch - 1000)) {
            seed.createListWithItem("Win列表", *listItemId, nowEpoch - 900);
        }
    }
    auto platform = makeDevPlatform(directory, clipboardPath, receiveDir.empty() ? (std::filesystem::path(directory) / "Downloads").string() : receiveDir);
    Engine engine(*platform, directory);
    engine.start();
    if (allowInput) {
        EngineCommand command;
        command.kind = EngineCommand::Kind::setInput;
        command.enabled = true;
        engine.post(command);
    }
    if (!pairTarget.empty()) {
        auto colon = pairTarget.find(':');
        EngineCommand command;
        command.kind = EngineCommand::Kind::pair;
        command.host = pairTarget.substr(0, colon);
        command.port = static_cast<std::uint16_t>(std::atoi(pairTarget.c_str() + colon + 1));
        engine.post(command);
    } else if (!connectHost.empty()) {
        EngineCommand address;
        address.kind = EngineCommand::Kind::setAddress;
        address.host = connectHost;
        address.port = connectPort;
        engine.post(address);
        EngineCommand command;
        command.kind = EngineCommand::Kind::connect;
        engine.post(command);
    }
    std::thread inputThread([&] {
        std::string line;
        while (std::getline(std::cin, line)) {
            std::cerr << "[dev] stdin " << line << "\n";
            std::istringstream stream(line);
            std::string command;
            stream >> command;
            if (command == "pair") {
                EngineCommand action;
                action.kind = EngineCommand::Kind::pair;
                action.host = "127.0.0.1";
                stream >> action.port;
                engine.post(action);
            } else if (command == "allow-input") {
                engine.post(EngineCommand{.kind = EngineCommand::Kind::setInput, .enabled = true});
            } else if (command == "select-peer") {
                std::string name;
                std::getline(stream >> std::ws, name);
                for (const auto& peer : engine.snapshot().peers) {
                    if (peer.name != name) continue;
                    engine.post(EngineCommand{.kind = EngineCommand::Kind::selectPeer,
                                              .itemId = peer.deviceKey});
                    break;
                }
            } else if (command == "move") {
                CaptureEvent event;
                event.kind = CaptureEvent::Kind::move;
                stream >> event.dx >> event.dy;
                devSimulateCapture(*platform, event);
            } else if (command == "key") {
                int usage = 0;
                std::string direction;
                stream >> usage >> direction;
                CaptureEvent event;
                event.kind = direction == "up" ? CaptureEvent::Kind::keyUp
                                               : CaptureEvent::Kind::keyDown;
                event.control = InputControl::key(7, static_cast<std::uint16_t>(usage));
                devSimulateCapture(*platform, event);
            } else if (command == "button") {
                int button = 0;
                std::string direction;
                stream >> button >> direction;
                CaptureEvent event;
                event.kind = direction == "up" ? CaptureEvent::Kind::buttonUp
                                               : CaptureEvent::Kind::buttonDown;
                event.control = InputControl::mouseButton(static_cast<std::uint8_t>(button));
                devSimulateCapture(*platform, event);
            } else if (command == "scroll") {
                CaptureEvent event;
                event.kind = CaptureEvent::Kind::scroll;
                stream >> event.scrollX >> event.scrollY;
                devSimulateCapture(*platform, event);
            } else if (command == "emergency") {
                CaptureEvent event;
                event.kind = CaptureEvent::Kind::emergency;
                devSimulateCapture(*platform, event);
            } else if (command == "accept-downloads") {
                const auto transfer = engine.snapshot().transfer;
                if (transfer.phase == FileTransferPhase::offered)
                    engine.post(EngineCommand{.kind = EngineCommand::Kind::acceptToDownloads, .offerId = transfer.offerId});
            } else if (shelf && command.starts_with("shelf")) {
                EngineCommand action;
                std::string value;
                std::getline(stream >> std::ws, value);
                if (command == "shelfstatus") {
                    std::printf("SHELF_STATUS %s\n", engine.snapshot().shelf.dump().c_str());
                    std::fflush(stdout);
                    continue;
                }
                if (command == "shelfcontroller") action.kind = EngineCommand::Kind::enableLocalController;
                else if (command == "shelflayout" || command == "shelfenabled") {
                    action.kind = command == "shelfenabled" ? EngineCommand::Kind::setFileShelf : EngineCommand::Kind::setPeerInLayout;
                    action.enabled = value == "on";
                } else if (command == "shelfshow") {
                    action.kind = EngineCommand::Kind::shelfReveal;
                    if (!value.empty()) {
                        std::istringstream coords(value);
                        double x = 0, y = 0;
                        if (coords >> x >> y) { action.enabled = true; action.dx = x; action.dy = y; }
                    }
                } else if (command == "shelfhide") action.kind = EngineCommand::Kind::shelfHide;
                else if (command == "shelfadd") action.kind = EngineCommand::Kind::shelfAdd;
                else if (command == "shelfremove") action.kind = EngineCommand::Kind::shelfRemove;
                else if (command == "shelfsend") {
                    action.kind = EngineCommand::Kind::shelfSend;
                    action.itemId = engine.snapshot().peerFingerprint;
                } else continue;
                if (!value.empty()) action.itemIds = {value};
                engine.post(action);
            } else if (command == "control") {
                EngineCommand commandMessage;
                commandMessage.kind = EngineCommand::Kind::controlMac;
                engine.post(commandMessage);
            }
        }
    });
    inputThread.detach();
    if (control) {
        EngineCommand enableCmd;
        enableCmd.kind = EngineCommand::Kind::enableLocalController;
        engine.post(enableCmd);
        std::this_thread::sleep_for(std::chrono::seconds(3));
        EngineCommand commandMessage;
        commandMessage.kind = EngineCommand::Kind::controlMac;
        engine.post(commandMessage);
    }
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
    std::uint64_t lastHistoryRev = 0;
    std::uint64_t lastShelfRevision = ~0ULL;
    std::optional<bool> lastShelfEnabled;
    bool fileSent = false;
    Uuid acceptedOffer{};
    int lastTransferPhase = -1;
    std::uint64_t lastTransferBytes = ~0ULL;
    while (std::chrono::steady_clock::now() < deadline) {
        std::this_thread::sleep_for(std::chrono::milliseconds(250));
        auto snapshot = engine.snapshot();
        std::printf("STATE phase=%d connected=%d trusted=%d input=%d clip=%d online=%zu status=%s\n",
                    static_cast<int>(snapshot.phase), snapshot.connected, snapshot.trusted,
                    snapshot.inputAllowed, snapshot.clipboardEnabled, snapshot.onlinePeerCount,
                    snapshot.status.c_str());
        if (shelf && lastShelfEnabled != snapshot.fileShelfEnabled) {
            lastShelfEnabled = snapshot.fileShelfEnabled;
            std::printf("SHELF_ENABLED %d\n", snapshot.fileShelfEnabled);
        }
        if (shelf && snapshot.shelfRevision != lastShelfRevision) {
            lastShelfRevision = snapshot.shelfRevision;
            std::printf("SHELF_JSON %s\n", snapshot.shelf.dump().c_str());
        }
        if (seedCollection && snapshot.historyRevision != lastHistoryRev) {
            lastHistoryRev = snapshot.historyRevision;
            std::printf("HISTORY_JSON %s\n", engine.historyJson().c_str());
        }
        if (snapshot.transferAvailable && !sendFile.empty() && !fileSent) {
            fileSent = true;
            EngineCommand command;
            command.kind = EngineCommand::Kind::sendFile;
            command.path = sendFile;
            engine.post(command);
        }
        if (!receiveDir.empty() && snapshot.transfer.phase == FileTransferPhase::offered && snapshot.transfer.offerId != acceptedOffer) {
            acceptedOffer = snapshot.transfer.offerId;
            engine.post(EngineCommand{.kind = EngineCommand::Kind::acceptToDownloads, .offerId = acceptedOffer});
        }
        if (static_cast<int>(snapshot.transfer.phase) != lastTransferPhase ||
            snapshot.transfer.transferredBytes != lastTransferBytes) {
            lastTransferPhase = static_cast<int>(snapshot.transfer.phase);
            lastTransferBytes = snapshot.transfer.transferredBytes;
            std::printf("TRANSFER phase=%d outgoing=%d bytes=%llu total=%llu saved=%s error=%s\n",
                        lastTransferPhase, snapshot.transfer.outgoing,
                        static_cast<unsigned long long>(snapshot.transfer.transferredBytes),
                        static_cast<unsigned long long>(snapshot.transfer.totalBytes),
                        snapshot.transfer.savedPath.string().c_str(), snapshot.transfer.error.c_str());
        }
        std::fflush(stdout);
        if (snapshot.phase == EnginePhase::error) {
            // Keep running so the caller can inspect repeated failures.
        }
    }
    engine.post({EngineCommand::Kind::quit, "", 0, false});
    engine.stop();
    return 0;
}
