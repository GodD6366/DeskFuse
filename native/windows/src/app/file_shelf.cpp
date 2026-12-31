#include "app/file_shelf.hpp"

#include <algorithm>
#include <cmath>
#include "common/crypto.hpp"

namespace dfw {
namespace {
constexpr std::size_t entryLimit = 128;
constexpr std::uint64_t cacheLimit = 1024ULL * 1024 * 1024;
std::string utf8(const std::filesystem::path& path) {
    const auto bytes = path.u8string();
    return {bytes.begin(), bytes.end()};
}
std::filesystem::path fromUtf8(const std::string& path) {
    return std::filesystem::path(std::u8string(path.begin(), path.end()));
}
}

FileShelf::FileShelf(FileTransferCallbacks callbacks, std::filesystem::path cache)
    : callbacks_(std::move(callbacks)), cache_(std::move(cache) / uuidString(randomUuid())) {}
FileShelf::~FileShelf() {
    jobs_.clear();
    std::error_code ignored;
    std::filesystem::remove_all(cache_, ignored);
}
void FileShelf::signal(std::uint8_t kind, std::optional<Uuid> id, bool enabled,
                       std::optional<std::pair<double, double>> anchor) {
    Bytes message;
    append(message, std::string_view("DF2XFER1")); message.push_back(kind);
    if (id) append(message, *id);
    if (kind == 10) message.push_back(enabled);
    if (kind == 6 && syncSupported_ && anchor &&
        std::isfinite(anchor->first) && std::isfinite(anchor->second)) {
        storeDouble(message, std::clamp(anchor->first, 0.0, 1.0));
        storeDouble(message, std::clamp(anchor->second, 0.0, 1.0));
    }
    callbacks_.sendControl(message);
}
void FileShelf::configure(std::optional<Binding> binding, bool participant, bool supportsSync) {
    if (binding == binding_ && local_ == participant && syncSupported_ == supportsSync) return;
    const bool changed = binding != binding_;
    if (changed || !participant) {
        if (binding_ && local_) signal(10, {}, false);
        stopSharing();
    }
    if (changed) peer_ = false;
    binding_ = binding;
    local_ = participant && binding_.has_value();
    syncSupported_ = supportsSync && binding_.has_value();
    if (binding_ && (changed || local_)) signal(10, {}, local_);
    if (participating()) beginSharing();
}
void FileShelf::stopSharing() {
    for (auto& [id, job] : jobs_) job->cancel();
    revealed_ = false;
    pendingAnchor_.reset();
    jobs_.clear(); advertised_.clear(); reservations_.clear(); cacheBytes_ = 0;
    std::erase_if(entries_, [](const Entry& entry) { return !entry.local; });
    std::error_code ignored;
    std::filesystem::remove_all(cache_, ignored);
    ++revision_;
}
void FileShelf::setPeerParticipation(bool enabled) {
    if (!binding_ || peer_ == enabled) return;
    if (callbacks_.log) callbacks_.log(enabled ? "对端已开启共享" : "对端已关闭共享", "INFO", "shelf");
    peer_ = enabled;
    if (!peer_) stopSharing(); else if (participating()) beginSharing();
}
void FileShelf::beginSharing() {
    if (revealed_) { signal(6, {}, false, pendingAnchor_); revealed_ = false; pendingAnchor_.reset(); }
    for (const auto& entry : entries_) if (entry.local) announce(entry);
}
void FileShelf::reveal(std::optional<std::pair<double, double>> anchor) {
    if (anchor && std::isfinite(anchor->first) && std::isfinite(anchor->second)) {
        anchorX_ = std::clamp(anchor->first, 0.0, 1.0);
        anchorY_ = std::clamp(anchor->second, 0.0, 1.0);
        hasAnchor_ = true;
        anchor = std::make_pair(anchorX_, anchorY_);
    }
    if (participating()) signal(6, {}, false, anchor);
    else if (binding_ && local_) { revealed_ = true; pendingAnchor_ = anchor; }
}
void FileShelf::hide() {
    revealed_ = false;
    pendingAnchor_.reset();
    if (participating() && syncSupported_) signal(11);
}
void FileShelf::announce(const Entry& entry) {
    if (!participating() || advertised_.contains(entry.id)) return;
    auto job = std::make_unique<FileTransfer>(callbacks_);
    job->connect(*binding_);
    if (!job->send(entry.path, entry.id)) { error(job->snapshot().error); return; }
    advertised_.insert(entry.id);
    jobs_[entry.id] = std::move(job);
}
void FileShelf::add(const std::vector<std::string>& paths) {
    const auto before = entries_.size();
    for (const auto& raw : paths) {
        auto path = fromUtf8(raw).lexically_normal();
        std::error_code ec;
        const auto type = std::filesystem::symlink_status(path, ec);
        if (!path.is_absolute() || ec || !(is_regular_file(type) || is_directory(type))) {
            error("只能暂存本机文件或文件夹"); continue;
        }
        if (std::ranges::any_of(entries_, [&](const auto& entry) { return entry.path == path; })) continue;
        if (entries_.size() >= entryLimit) { error("暂存区已满，请先取出部分文件"); break; }
        entries_.push_back({randomUuid(), path, true, is_directory(type)});
        ++revision_; error_.clear(); announce(entries_.back());
    }
    if (callbacks_.log) callbacks_.log("添加 requested=" + std::to_string(paths.size()) + " before=" + std::to_string(before) +
                                       " after=" + std::to_string(entries_.size()), "INFO", "shelf");
}
void FileShelf::erase(const Uuid& id) {
    if (auto it = jobs_.find(id); it != jobs_.end()) { it->second->cancel(); jobs_.erase(it); }
    if (auto it = reservations_.find(id); it != reservations_.end()) {
        std::error_code ignored;
        std::filesystem::remove_all(cache_ / uuidString(id), ignored);
        cacheBytes_ -= it->second; reservations_.erase(it); ++revision_;
    }
    advertised_.erase(id);
    if (std::erase_if(entries_, [&](const auto& entry) { return entry.id == id; })) ++revision_;
}
void FileShelf::remove(const std::vector<std::string>& ids) {
    const auto before = entries_.size();
    for (const auto& raw : ids) if (auto id = parseUuid(raw)) {
        const auto it = std::ranges::find(entries_, *id, &Entry::id);
        if (it == entries_.end()) continue;
        if (participating() && (!it->local || advertised_.contains(*id))) signal(it->local ? 9 : 8, *id);
        erase(*id);
    }
    if (callbacks_.log) callbacks_.log("移除 requested=" + std::to_string(ids.size()) + " before=" + std::to_string(before) +
                                       " after=" + std::to_string(entries_.size()), "INFO", "shelf");
}
std::optional<std::filesystem::path> FileShelf::path(const std::string& raw) const {
    const auto id = parseUuid(raw);
    if (id) for (const auto& entry : entries_) if (entry.id == *id) return entry.path;
    return {};
}
void FileShelf::error(std::string value) {
    if (callbacks_.log && !value.empty() && value != error_) callbacks_.log("暂存操作失败", "WARN", "shelf");
    error_ = std::move(value); ++revision_;
}
Json FileShelf::snapshot() const {
    Json::Array entries;
    for (const auto& entry : entries_) entries.emplace_back(Json::Object{{"id", uuidString(entry.id)},
        {"name", utf8(entry.path.filename())}, {"path", utf8(entry.path)}, {"isDirectory", entry.folder}});
    return Json::Object{{"revision", static_cast<std::int64_t>(revision_)},
        {"revealSerial", static_cast<std::int64_t>(revealSerial_)},
        {"hideSerial", static_cast<std::int64_t>(hideSerial_)},
        {"hasAnchor", hasAnchor_},
        {"anchorX", anchorX_},
        {"anchorY", anchorY_},
        {"receivingCount", static_cast<std::int64_t>(std::ranges::count_if(jobs_, [this](const auto& job) { return reservations_.contains(job.first); }))},
        {"entries", std::move(entries)}, {"error", error_}};
}
bool FileShelf::hasActiveTransfers() const {
    for (const auto& item : jobs_) if (item.second->isActiveTransfer()) return true;
    return false;
}

bool FileShelf::onControl(const Bytes& payload) {
    if (payload.size() < 9 || std::memcmp(payload.data(), "DF2XFER1", 8)) return false;
    const auto kind = payload[8];
    if ((kind == 2 || kind == 3) && payload.size() >= 25) {
        for (auto& [id, job] : jobs_) {
            const auto transferId = job->snapshot().offerId;
            if (std::equal(transferId.begin(), transferId.end(), payload.begin() + 9)) {
                job->onControl(payload); return true;
            }
        }
    }
    if (kind < 6 || kind > 11) return false;
    if (!binding_) return true;
    if (kind == 10) {
        if (payload.size() == 10 && payload[9] <= 1) setPeerParticipation(payload[9] != 0);
        return true;
    }
    if (!participating()) return true;
    if (kind == 6 && (payload.size() == 9 || payload.size() == 25)) {
        if (payload.size() == 25) {
            try {
                Reader r(std::span<const std::uint8_t>(payload).subspan(9));
                const double x = r.f64();
                const double y = r.f64();
                if (!std::isfinite(x) || !std::isfinite(y) || x < 0.0 || x > 1.0 || y < 0.0 || y > 1.0)
                    return true;
                anchorX_ = x; anchorY_ = y; hasAnchor_ = true;
            } catch (...) {
                return true;
            }
        }
        ++revealSerial_; ++revision_; return true;
    }
    if (kind == 11 && payload.size() == 9) {
        ++hideSerial_; ++revision_; return true;
    }
    if (payload.size() < 25) return true;
    Uuid id; std::copy_n(payload.begin() + 9, id.size(), id.begin());
    if (kind == 8 && payload.size() == 25 && advertised_.contains(id)) erase(id);
    if (kind == 9 && payload.size() == 25 && reservations_.contains(id)) erase(id);
    if (kind != 7 || payload.size() <= 25 || payload.size() > transferMaximumBody || jobs_.contains(id) ||
        std::ranges::find(entries_, id, &Entry::id) != entries_.end()) return true;
    auto job = std::make_unique<FileTransfer>(callbacks_);
    job->connect(*binding_);
    Bytes offer(payload); offer.erase(offer.begin()+9, offer.begin()+25); offer[8] = 1;
    job->onControl(std::move(offer), true);
    const auto state = job->snapshot();
    if (state.phase != FileTransferPhase::offered) return true;
    if (state.totalBytes > cacheLimit - cacheBytes_ || reservations_.size() + entries_.size() >= entryLimit) {
        job->decline(); error("暂存缓存已满，请先取出部分文件"); return true;
    }
    auto directory = cache_ / uuidString(id);
    std::error_code ec;
    std::filesystem::create_directories(directory, ec);
    if (ec || !job->accept(directory / fromUtf8(state.filename))) {
        job->decline(); error("无法写入暂存缓存，请检查磁盘空间"); return true;
    }
    cacheBytes_ += state.totalBytes; reservations_[id] = state.totalBytes;
    jobs_[id] = std::move(job); ++revision_; return true;
}
bool FileShelf::onBulk(const Bytes& payload) {
    for (auto& [id, job] : jobs_) if (job->ownsBulk(payload)) { job->onBulk(payload); return true; }
    return false;
}
bool FileShelf::onData(std::uint32_t stream, Bytes& payload) {
    for (auto& [id, job] : jobs_) if (job->ownsStream(stream)) { job->onData(stream, std::move(payload)); return true; }
    return false;
}
void FileShelf::onWritable(std::uint32_t stream) { for (auto& [id, job] : jobs_) job->onWritable(stream); }
void FileShelf::onClosed(std::uint32_t stream) { for (auto& [id, job] : jobs_) job->onClosed(stream); }
void FileShelf::onBulkClosed() { for (auto& [id, job] : jobs_) job->onBulkClosed(); }
void FileShelf::onBulkWritable() { for (auto& [id, job] : jobs_) job->onBulkWritable(); }
void FileShelf::tick(std::uint64_t now) {
    for (auto it = jobs_.begin(); it != jobs_.end();) {
        auto& job = *it->second;
        job.tick(now);
        const auto state = job.snapshot();
        if (state.phase == FileTransferPhase::completed) {
            if (!state.outgoing) { entries_.push_back({it->first, state.savedPath, false, std::filesystem::is_directory(state.savedPath)}); ++revision_; }
            it = jobs_.erase(it);
        } else if (state.phase == FileTransferPhase::failed || state.phase == FileTransferPhase::declined) {
            const auto id = it->first;
            error(state.error.empty() ? "对方未接收暂存文件" : state.error);
            it = jobs_.erase(it);
            if (!state.outgoing) erase(id);
            else advertised_.erase(id);
        } else ++it;
    }
}
}
