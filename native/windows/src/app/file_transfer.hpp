#pragma once

#include <cstddef>
#include <filesystem>
#include <functional>
#include <memory>

#include "protocol/wire.hpp"

namespace dfw {

struct FileTransferCallbacks {
    std::function<bool(const Bytes&)> sendControl;
    std::function<std::optional<std::uint32_t>(const Bytes&)> openData;
    std::function<bool(std::uint32_t, const Bytes&)> sendData;
    std::function<void(std::uint32_t)> finishData;
    std::function<void(std::uint32_t)> resetData;
    std::function<bool(std::uint32_t, std::size_t)> canWrite;
    std::function<bool(const Bytes&)> sendBulkSignal;
};

enum class FileTransferPhase {
    disconnected, idle, preparing, waitingForPeer, offered, sending, receiving,
    completed, declined, failed,
};

struct FileTransferSnapshot {
    FileTransferPhase phase = FileTransferPhase::disconnected;
    bool outgoing = false;
    Uuid offerId{};
    std::string filename;
    std::uint64_t totalBytes = 0;
    std::uint64_t transferredBytes = 0;
    std::filesystem::path savedPath;
    std::string error;
};

class FileTransfer {
  public:
    explicit FileTransfer(FileTransferCallbacks callbacks);
    ~FileTransfer();
    void connect(Binding binding);
    void disconnect();
    bool send(std::filesystem::path source);
    bool accept(std::filesystem::path destination);
    bool decline();
    void onControl(Bytes payload);
    void onBulk(const Bytes& payload);
    void onData(std::uint32_t stream, Bytes bytes);
    void onWritable(std::uint32_t stream);
    void onClosed(std::uint32_t stream);
    void tick(std::uint64_t now);
    bool isActiveTransfer() const;
    FileTransferSnapshot snapshot() const;

  private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

}  // namespace dfw
