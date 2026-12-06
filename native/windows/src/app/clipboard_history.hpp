#pragma once

#include <cstdint>
#include <filesystem>
#include <map>
#include <optional>
#include <string>
#include <vector>

#include "common/bytes.hpp"
#include "common/json.hpp"

namespace dfw {

struct ClipboardList {
    std::string id;
    std::string name;
    std::uint64_t createdAtMs = 0;
};

struct ClipboardHistoryItem {
    std::string id;
    std::string kind;         // "text", "image", "rich", "link"
    std::string title;        // single-line summary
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
    std::uint32_t imageWidth = 0;
    std::uint32_t imageHeight = 0;
};

class ClipboardHistoryStore {
  public:
    explicit ClipboardHistoryStore(std::string dataDirectory);

    void load();
    void save() const;

    // Records a clipboard snapshot (local or remote). Deduplicates by content hash
    // by updating timestamp and bumping to top. Returns item id if recorded.
    std::optional<std::string> record(const std::map<std::string, Bytes>& formats,
                                      const std::string& source, bool isRemote,
                                      std::uint64_t nowEpochMs);

    std::optional<std::map<std::string, Bytes>> loadFormats(const std::string& itemId) const;
    std::string loadText(const std::string& itemId) const;

    bool toggleFavorite(const std::string& itemId);
    bool deleteItem(const std::string& itemId);
    std::size_t clearNonProtected();

    std::string createList(const std::string& name, std::uint64_t nowEpochMs);
    std::string createListWithItem(const std::string& name, const std::string& itemId,
                                   std::uint64_t nowEpochMs);
    bool deleteList(const std::string& listId);
    bool toggleItemInList(const std::string& itemId, const std::string& listId);

    const std::vector<ClipboardHistoryItem>& items() const { return items_; }
    const std::vector<ClipboardList>& lists() const { return lists_; }
    std::uint64_t revision() const { return revision_; }

    Json toJson() const;

  private:
    std::filesystem::path historyDir() const;
    std::filesystem::path blobsDir() const;
    std::filesystem::path indexPath() const;
    void removeBlobsFor(const ClipboardHistoryItem& item) const;
    void pruneIfNeeded();

    std::string directory_;
    std::vector<ClipboardHistoryItem> items_;
    std::vector<ClipboardList> lists_;
    std::uint64_t revision_ = 0;
};

}  // namespace dfw
