#pragma once

#include <cstdint>
#include <filesystem>
#include <map>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <set>
#include <vector>

#include <sqlite3.h>

#include "app/clipboard_format.hpp"
#include "common/bytes.hpp"
#include "common/json.hpp"
#include "protocol/clipboard_collections.hpp"

namespace dfw {

inline constexpr std::size_t kClipboardHistoryMaxBlobBytes =
    kClipboardMaxImageBytes;  // 160 MiB cap per local history blob (aligned with macOS)

struct ClipboardList {
    std::string id;
    std::string name;
    std::uint64_t createdAtMs = 0;
    std::int64_t position = 0;
    std::uint64_t updatedAtMs = 0;
};

struct ClipboardHistoryItem {
    std::string id;
    std::string kind;         // "text", "image", "rich", "link"
    std::string title;        // single-line summary
    std::string customTitle;  // user-authored custom title (synced across devices)
    std::string preview;      // card preview text
    std::string formatLabel;  // human-readable format label
    std::string source;       // "本机" or peer name
    bool isRemote = false;
    std::uint64_t byteCount = 0;
    std::uint64_t createdAtMs = 0;
    bool favorite = false;
    std::vector<std::string> listIds;
    std::string contentHashHex;
    std::string textBlobFile;
    std::string imageBlobFile;
    std::string rtfBlobFile;
    std::string htmlBlobFile;
    // In-memory visual identity (decoded pixel hash) used to collapse
    // cross-device PNG/DIB re-encodings within a short capture burst.
    std::string imageSemanticKey;
    std::uint32_t imageWidth = 0;
    std::uint32_t imageHeight = 0;
    std::vector<SyncedClipboardFormat> expectedFormats;
};

struct ClipboardCollectionSnapshot {
    std::string digest;
    std::vector<SyncedClipboardList> lists;
    std::vector<SyncedClipboardEntry> entries;
};

struct ClipboardCollectionMergeOutcome {
    bool changed = false;
    std::vector<CollectionBlobTarget> missingBlobs;
};

class ClipboardHistoryStore {
  public:
    explicit ClipboardHistoryStore(std::string dataDirectory);
    ~ClipboardHistoryStore();
    ClipboardHistoryStore(const ClipboardHistoryStore&) = delete;
    ClipboardHistoryStore& operator=(const ClipboardHistoryStore&) = delete;

    void setSyncActorId(std::string actorId);
    void load();

    // Prefer a saved card with the same full text across formatting variants.
    std::optional<std::string> record(const std::map<std::string, Bytes>& formats,
                                      const std::string& source, bool isRemote,
                                      std::uint64_t nowEpochMs,
                                      const std::string& imageSemanticKey = {},
                                      std::string_view currentHistoryId = {});

    std::optional<std::map<std::string, Bytes>> loadFormats(const std::string& itemId) const;
    std::string loadText(const std::string& itemId) const;
    void markListedItemUsed(const std::string& itemId, std::uint64_t nowEpochMs);

    bool toggleFavorite(const std::string& itemId, std::uint64_t nowEpochMs = 0);
    bool deleteItem(const std::string& itemId, std::uint64_t nowEpochMs = 0,
                    std::string_view currentHistoryId = {});
    std::size_t deleteItems(const std::vector<std::string>& itemIds, bool includeProtected,
                            std::uint64_t nowEpochMs = 0,
                            std::string_view currentHistoryId = {});
    std::size_t clearNonProtected(std::string_view currentHistoryId = {});
    // Applies local limits to ordinary entries only. Zero disables a limit.
    std::size_t applyRetention(std::uint64_t cutoffMs, std::uint64_t capacityBytes,
                               std::string_view currentHistoryId);
    // Counts and deletes unprotected history inside a recent window.
    // Automatic cleanup leaves collection-sync state intact.
    std::size_t countRecent(std::uint64_t sinceEpochMs,
                            std::string_view currentHistoryId = {}) const;
    std::size_t clearRecent(std::uint64_t sinceEpochMs, std::uint64_t nowEpochMs = 0,
                            std::string_view currentHistoryId = {});

    std::string createList(const std::string& name, std::uint64_t nowEpochMs);
    std::string createListWithItem(const std::string& name, const std::string& itemId,
                                   std::uint64_t nowEpochMs);
    bool renameList(const std::string& listId, const std::string& newName,
                    std::uint64_t nowEpochMs = 0);
    bool deleteList(const std::string& listId, std::uint64_t nowEpochMs = 0);
    bool toggleItemInList(const std::string& itemId, const std::string& listId,
                          std::uint64_t nowEpochMs = 0);

    // Cross-device collection replication (favorites + custom lists + payloads).
    std::string collectionSyncDigest();
    ClipboardCollectionSnapshot exportCollectionSyncSnapshot(bool includePayloads = true);
    static ClipboardCollectionSyncMessage buildCollectionSyncPage(
        const ClipboardCollectionSnapshot& snapshot, const std::string& round, std::int64_t cursor);
    ClipboardCollectionMergeOutcome mergeCollectionSync(
        const std::vector<SyncedClipboardList>& remoteLists,
        const std::vector<SyncedClipboardEntry>& remoteEntries,
        const std::string& peerName, std::uint64_t nowEpochMs);
    std::vector<CollectionBlobTarget> missingCollectionBlobs() const;
    std::optional<ClipboardCollectionSyncMessage> readCollectionBlobChunk(
        const std::string& contentHash, const std::string& type, std::uint32_t offset,
        std::size_t maxLength = kClipboardCollectionsMaxChunkBytes) const;
    bool commitCollectionBlob(const std::string& contentHash, const std::string& type,
                              const std::string& expectedSha256, const Bytes& bytes);

    const std::vector<ClipboardHistoryItem>& items() const { return items_; }
    const std::vector<ClipboardList>& lists() const { return lists_; }
    std::uint64_t revision() const { return revision_; }
    std::string toggledFavoriteId() const {
        return favoriteRevision_ == revision_ ? favoriteId_ : std::string{};
    }
    std::uint64_t collectionRevision() const { return collectionRevision_; }

    Json toJson() const;

  private:
    struct BlobMeta {
        std::uint64_t byteCount = 0;
        std::string sha256Hex;
        bool mergeableText = false;
    };

    std::filesystem::path historyDir() const;
    std::filesystem::path blobsDir() const;
    std::filesystem::path databasePath() const;
    bool openDatabase();
    bool initializeDatabase();
    bool loadDatabase();
    struct CollectionChanges {
        std::set<std::string> listIds;
        std::set<std::string> hashes;
    };
    bool saveDatabase(const ClipboardHistoryItem* changed = nullptr,
                      std::span<const std::string> evicted = {},
                      const CollectionChanges* changes = nullptr) const;
    bool save(const ClipboardHistoryItem* changed = nullptr, std::span<const std::string> evicted = {},
              const CollectionChanges* changes = nullptr);
    void restoreCommittedState();
    bool bumpHistoryItem(std::vector<ClipboardHistoryItem>::iterator item, std::uint64_t nowEpochMs);
    // The first row supplies the visible card ID. All original formats stay on disk.
    using CardRows = std::vector<std::size_t>;
    std::optional<BlobMeta> textBody(const ClipboardHistoryItem& item) const;
    const std::vector<CardRows>& historyCards() const;
    CardRows cardRows(const std::string& itemId) const;
    bool saveCardChanges(const CardRows& rows);
    std::size_t eraseItems(const std::set<std::string>& targets, bool includeProtected,
                           std::uint64_t nowEpochMs, std::string_view currentHistoryId);
    void retireItemBlobs(const ClipboardHistoryItem& item);
    void collectUnreferencedBlobs();
    bool isProtectedFromCleanup(const ClipboardHistoryItem& item, std::string_view currentHistoryId) const;
    std::size_t clearUnprotectedSince(std::uint64_t sinceEpochMs, std::string_view currentHistoryId);
    std::vector<std::string> pruneIfNeeded(std::string_view currentHistoryId);

    std::int64_t nextSyncTs(std::uint64_t nowEpochMs, std::int64_t previous) const;
    void ensureBackfilledSyncMetadata();
    void recordListUpsertLocked(const ClipboardList& list, std::uint64_t nowEpochMs);
    void recordListDeleteLocked(const std::string& listId, std::uint64_t nowEpochMs);
    void recordFavoriteLocked(const ClipboardHistoryItem& item, bool favorite,
                              std::uint64_t nowEpochMs);
    void recordMembershipLocked(const ClipboardHistoryItem& item, const std::string& listId,
                                bool present, std::int64_t position, std::uint64_t nowEpochMs);
    void recordEntryDeletionLocked(const ClipboardHistoryItem& item, std::uint64_t nowEpochMs);
    void populateItemMetadataFromFormats(ClipboardHistoryItem& item,
                                         const std::map<std::string, Bytes>& usable) const;
    bool persistItemFormats(ClipboardHistoryItem& item,
                            const std::map<std::string, Bytes>& usable);
    bool persistSingleItemFormat(ClipboardHistoryItem& item, const std::string& type,
                                 const Bytes& bytes,
                                 const std::optional<std::string>& knownSha256Hex = std::nullopt);
    std::string itemFormatBlobFilename(const ClipboardHistoryItem& item,
                                       const std::string& type) const;
    std::optional<BlobMeta> getBlobMeta(const std::string& filename) const;
    bool itemHasLocalFormat(const ClipboardHistoryItem& item, const std::string& type) const;
    std::optional<Bytes> loadItemFormatBytes(const ClipboardHistoryItem& item,
                                             const std::string& type) const;

    std::string directory_;
    std::string syncActorId_ = "local";
    sqlite3* database_ = nullptr;
    bool storageUnavailable_ = false;
    std::set<std::string> blobCollectionCandidates_;
    std::vector<ClipboardHistoryItem> items_;
    std::vector<ClipboardList> lists_;
    std::map<std::string, SyncedClipboardList> listSyncs_;
    std::map<std::string, SyncedClipboardEntry> entrySyncs_;
    std::uint64_t revision_ = 0;
    std::uint64_t favoriteRevision_ = 0;
    std::string favoriteId_;
    std::uint64_t collectionRevision_ = 0;
    bool syncMetadataBackfilled_ = false;
    std::string cachedCollectionDigest_;
    std::uint64_t cachedDigestCollectionRevision_ = UINT64_MAX;
    mutable std::vector<CollectionBlobTarget> cachedMissingBlobs_;
    mutable std::uint64_t cachedMissingBlobsRevision_ = UINT64_MAX;
    mutable std::vector<CardRows> cachedCards_;
    mutable std::uint64_t cachedCardsRevision_ = UINT64_MAX;
    mutable std::map<std::string, BlobMeta> blobMetaCache_;
};

}  // namespace dfw
