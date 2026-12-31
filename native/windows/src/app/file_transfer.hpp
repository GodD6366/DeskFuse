#pragma once

#include <cstddef>
#include <filesystem>
#include <functional>
#include <map>
#include <memory>
#include <vector>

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
    // 协商 transferLink 后文件 Pull/Chunk/Done 走独立 Bulk 连接（TLS over TCP），不再占用主连接数据流。
    std::function<bool()> linkNegotiated;    // 双方已协商 transferLink
    std::function<bool()> largeChunks;       // 双方已协商 largeTransferChunks（清单 v2，1 MiB 分块）
    std::function<bool()> bulkReady;         // Bulk 连接已建立并通过握手
    std::function<void()> ensureBulk;        // 请求建立 Bulk 连接（本机监听并通知对端，或拨向对端）
    std::function<bool(const Bytes&)> sendBulk;       // 入队一条 Bulk 文件消息；队列满返回 false
    std::function<bool(std::size_t)> reserveBulk;     // 为一条分块消息预留队列空间与限速额度（成功即扣费）
    std::function<void(const std::string&, const char*, const char*)> log;
    // Final local roots only, once the entire accepted download has been published.
    std::function<void(const Binding&, std::vector<std::filesystem::path>)> revealDownloads{};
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
    std::string senderName{};
};

// Inactive peers can offer files, but the primary data stream must not switch
// until the user accepts. Keep the validated manifest and its bound responses.
struct PendingFileOffer {
    FileTransferSnapshot display;
    Bytes payload, withdraw, decline;
};

class FileTransfer {
  public:
    explicit FileTransfer(FileTransferCallbacks callbacks);
    ~FileTransfer();
    void connect(Binding binding, bool revealNegotiated = false);
    void disconnect();
    // 成功表示已接受准备任务，文件枚举或校验失败由后续 tick 更新到快照。
    bool send(std::filesystem::path source, std::optional<Uuid> shelfItem = {});
    bool sendMany(const std::vector<std::filesystem::path>& paths, bool clipboard = false,
                  std::optional<Uuid> shelfItem = {}, bool fromExplorer = false);
    static constexpr std::uint8_t revealOfferTag = 16;
    static bool isOfferTag(std::uint8_t tag, bool revealNegotiated) {
        return tag == 1 || (tag == revealOfferTag && revealNegotiated);
    }
    static std::optional<PendingFileOffer> inspectOffer(Bytes data, bool revealNegotiated = false);
    bool ownsBulk(const Bytes& payload) const;
    bool ownsStream(std::uint32_t stream) const;
    void cancel();
    bool accept(std::filesystem::path destination);
    bool acceptToDownloads(std::filesystem::path directory);
    bool decline();
    void onControl(Bytes payload, bool singleRootOnly = false,
                   const std::map<std::string, bool>* expectedRoots = nullptr);
    void onBulk(const Bytes& payload);
    // Bulk 连接已断开：接收端按已落盘进度自动续传，发送端等待对端重新拉取。
    void onBulkClosed();
    // Bulk 发送队列腾出空间：继续泵出等待中的分块。
    void onBulkWritable();
    void onData(std::uint32_t stream, Bytes bytes);
    void onWritable(std::uint32_t stream);
    void onClosed(std::uint32_t stream);
    void tick(std::uint64_t now);
    FileTransferPhase phase() const;
    bool isActiveTransfer() const;
    FileTransferSnapshot snapshot() const;

  private:
    bool receive(std::filesystem::path destination, bool downloads);
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

}  // namespace dfw
