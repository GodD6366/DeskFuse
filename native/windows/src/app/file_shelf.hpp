#pragma once

#include <map>
#include <set>
#include "app/file_transfer.hpp"
#include "common/json.hpp"

namespace dfw {

class FileShelf {
  public:
    FileShelf(FileTransferCallbacks callbacks, std::filesystem::path cache);
    ~FileShelf();
    void configure(std::optional<Binding> binding, bool participant, bool supportsSync = false);
    bool peerParticipates() const { return peer_; }
    bool hasActiveTransfers() const;
    void setPeerParticipation(bool enabled);
    void reveal(std::optional<std::pair<double, double>> anchor = {});
    void hide();
    void add(const std::vector<std::string>& paths);
    void remove(const std::vector<std::string>& ids);
    std::optional<std::filesystem::path> path(const std::string& id) const;
    void error(std::string value);
    Json snapshot() const;
    std::uint64_t revision() const { return revision_; }
    bool onControl(const Bytes& payload);
    bool onBulk(const Bytes& payload);
    bool onData(std::uint32_t stream, Bytes& payload);
    void onWritable(std::uint32_t stream);
    void onClosed(std::uint32_t stream);
    void onBulkClosed();
    void onBulkWritable();
    void tick(std::uint64_t now);
  private:
    struct Entry { Uuid id; std::filesystem::path path; bool local; bool folder; };
    FileTransferCallbacks callbacks_;
    std::filesystem::path cache_;
    std::optional<Binding> binding_;
    bool local_ = false, peer_ = false, revealed_ = false, syncSupported_ = false, hasAnchor_ = false;
    double anchorX_ = 0.5, anchorY_ = 0.5;
    std::optional<std::pair<double, double>> pendingAnchor_;
    std::uint64_t revision_ = 0, revealSerial_ = 0, hideSerial_ = 0, cacheBytes_ = 0;
    std::string error_;
    std::vector<Entry> entries_;
    std::map<Uuid, std::unique_ptr<FileTransfer>> jobs_;
    std::set<Uuid> advertised_;
    std::map<Uuid, std::uint64_t> reservations_;
    bool participating() const { return binding_ && local_ && peer_; }
    void stopSharing();
    void erase(const Uuid& id);
    void announce(const Entry& entry);
    void beginSharing();
    void signal(std::uint8_t kind, std::optional<Uuid> id = {}, bool enabled = false,
                std::optional<std::pair<double, double>> anchor = {});
};
}
