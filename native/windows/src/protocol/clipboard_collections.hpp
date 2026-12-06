#pragma once

#include <cstdint>
#include <map>
#include <span>
#include <string>
#include <vector>

#include "common/bytes.hpp"
#include "protocol/wire.hpp"

namespace dfw {

constexpr std::size_t kClipboardCollectionsMaxBodyBytes = 512 * 1024;
constexpr std::size_t kClipboardCollectionsMaxPageEncodedBytes = 384 * 1024;
constexpr std::size_t kClipboardCollectionsMaxEntriesPerPage = 16;
constexpr std::size_t kClipboardCollectionsMaxInlineEntryBytes = 64 * 1024;
constexpr std::size_t kClipboardCollectionsMaxChunkBytes = 64 * 1024;
constexpr std::size_t kClipboardCollectionsMaxBlobBytes = 16 * 1024 * 1024;
constexpr std::size_t kClipboardCollectionsMaxLists = 256;
constexpr std::size_t kClipboardCollectionsMaxEntries = 4096;

struct SyncedClipboardList {
    std::string id;
    std::string name;
    std::int64_t position = 0;
    std::int64_t createdAtMs = 0;
    std::int64_t updatedAtMs = 0;
    std::string updatedBy;
    bool deleted = false;

    bool operator==(const SyncedClipboardList&) const = default;
};

struct SyncedClipboardMembership {
    std::string listID;
    bool present = false;
    std::int64_t position = 0;
    std::int64_t updatedAtMs = 0;
    std::string updatedBy;

    bool operator==(const SyncedClipboardMembership&) const = default;
};

struct SyncedClipboardFormat {
    std::string type;
    std::int64_t byteCount = 0;
    std::string sha256;

    bool operator==(const SyncedClipboardFormat&) const = default;
};

struct SyncedClipboardEntry {
    std::string contentHash;
    std::string title;
    std::int64_t titleUpdatedAtMs = 0;
    std::string titleUpdatedBy;
    bool favorite = false;
    std::int64_t favoriteUpdatedAtMs = 0;
    std::string favoriteUpdatedBy;
    std::int64_t deletedAtMs = 0;
    std::string deletedBy;
    std::int64_t lastUsedMs = 0;
    std::string sourceAppID;
    std::vector<SyncedClipboardMembership> memberships;
    std::vector<SyncedClipboardFormat> formats;
    std::map<std::string, std::string> inlinePayloads;  // type -> base64

    bool operator==(const SyncedClipboardEntry&) const = default;
};

struct CollectionBlobTarget {
    std::string contentHash;
    std::string type;
    std::int64_t byteCount = 0;
    std::string sha256;

    bool operator==(const CollectionBlobTarget&) const = default;
};

enum class ClipboardCollectionMessageKind {
    summary,
    ack,
    request,
    page,
    unavailable,
    blobRequest,
    blobChunk,
    blobUnavailable,
};

struct ClipboardCollectionSyncMessage {
    ClipboardCollectionMessageKind kind = ClipboardCollectionMessageKind::summary;
    std::string digest;
    std::string round;
    std::int64_t cursor = 0;
    std::int64_t nextCursor = 0;
    bool more = false;
    std::vector<SyncedClipboardList> lists;
    std::vector<SyncedClipboardEntry> entries;

    std::string contentHash;
    std::string type;
    std::uint32_t offset = 0;
    std::int64_t totalBytes = 0;
    std::string sha256;
    Bytes data;
    bool finalChunk = false;

    bool operator==(const ClipboardCollectionSyncMessage&) const = default;
};

bool isSyncableCollectionFormat(const std::string& type);
std::string clipboardCollectionActorId(const DeviceId& deviceId);
bool isClipboardCollectionNewer(std::int64_t candidateMs, const std::string& candidateBy,
                                std::int64_t existingMs, const std::string& existingBy);

// Matches Swift ClipboardCollectionSyncCodec.digest byte-for-byte.
std::string computeClipboardCollectionsDigest(const std::vector<SyncedClipboardList>& lists,
                                              const std::vector<SyncedClipboardEntry>& entries);

Bytes encodeClipboardCollectionSyncMessage(const ClipboardCollectionSyncMessage& message);
ClipboardCollectionSyncMessage decodeClipboardCollectionSyncMessage(
    std::span<const std::uint8_t> data);

}  // namespace dfw
