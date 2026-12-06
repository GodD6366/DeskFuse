#include "app/clipboard_history.hpp"

#include <algorithm>
#include <array>
#include <cctype>
#include <cstring>
#include <fstream>
#include <set>

#include "common/crypto.hpp"

namespace dfw {
namespace {

constexpr std::size_t kMaxUnprotectedItems = 500;
constexpr std::size_t kMaxBlobBytes = 16 * 1024 * 1024;  // 16 MiB cap per local history blob

std::filesystem::path utf8Path(const std::string& value) {
#ifdef _WIN32
    return std::filesystem::path(std::u8string(value.begin(), value.end()));
#else
    return std::filesystem::path(value);
#endif
}

std::string pathToUtf8(const std::filesystem::path& path) {
#ifdef _WIN32
    auto u8 = path.u8string();
    return std::string(reinterpret_cast<const char*>(u8.data()), u8.size());
#else
    return path.string();
#endif
}

std::string toHex(std::span<const std::uint8_t> bytes) {
    static constexpr char digits[] = "0123456789abcdef";
    std::string out;
    out.reserve(bytes.size() * 2);
    for (auto b : bytes) {
        out.push_back(digits[(b >> 4) & 0x0F]);
        out.push_back(digits[b & 0x0F]);
    }
    return out;
}

std::string truncateUtf8(const std::string& text, std::size_t maxBytes) {
    if (text.size() <= maxBytes) return text;
    std::size_t cut = maxBytes;
    // Step back past any UTF-8 continuation bytes (10xxxxxx).
    while (cut > 0 && (static_cast<unsigned char>(text[cut]) & 0xC0) == 0x80) --cut;
    return text.substr(0, cut) + "…";
}

std::string trimAscii(std::string_view input) {
    std::size_t start = 0;
    while (start < input.size() && std::isspace(static_cast<unsigned char>(input[start]))) ++start;
    std::size_t end = input.size();
    while (end > start && std::isspace(static_cast<unsigned char>(input[end - 1]))) --end;
    return std::string(input.substr(start, end - start));
}

bool looksLikeLink(const std::string& text) {
    auto trimmed = trimAscii(text);
    if (trimmed.size() < 8 || trimmed.size() > 2048) return false;
    for (unsigned char ch : trimmed) {
        if (std::isspace(ch) || ch < 0x20) return false;
    }
    auto starts = [&](std::string_view prefix) {
        if (trimmed.size() < prefix.size()) return false;
        for (std::size_t i = 0; i < prefix.size(); ++i) {
            if (std::tolower(static_cast<unsigned char>(trimmed[i])) != prefix[i]) return false;
        }
        return true;
    };
    return starts("http://") || starts("https://") || starts("mailto:") || starts("ftp://");
}

std::string makeSingleLineTitle(const std::string& text) {
    std::string out;
    out.reserve(std::min<std::size_t>(text.size(), 120));
    bool lastSpace = true;
    for (char ch : text) {
        if (ch == '\r' || ch == '\n' || ch == '\t') {
            if (!lastSpace) {
                out.push_back(' ');
                lastSpace = true;
            }
        } else {
            out.push_back(ch);
            lastSpace = (ch == ' ');
        }
        if (out.size() >= 110) break;
    }
    auto trimmed = trimAscii(out);
    return truncateUtf8(trimmed, 88);
}

std::string makePreviewText(const std::string& text) {
    // Normalize CRLF -> LF and keep up to ~280 UTF-8 bytes.
    std::string normalized;
    normalized.reserve(std::min<std::size_t>(text.size(), 340));
    for (std::size_t i = 0; i < text.size() && normalized.size() < 320; ++i) {
        if (text[i] == '\r') {
            if (i + 1 < text.size() && text[i + 1] == '\n') continue;
            normalized.push_back('\n');
        } else {
            normalized.push_back(text[i]);
        }
    }
    auto trimmed = trimAscii(normalized);
    return truncateUtf8(trimmed, 260);
}

bool parsePngSize(const Bytes& png, std::uint32_t& width, std::uint32_t& height) {
    static constexpr std::array<std::uint8_t, 8> sig = {0x89, 0x50, 0x4E, 0x47,
                                                        0x0D, 0x0A, 0x1A, 0x0A};
    if (png.size() < 24) return false;
    if (std::memcmp(png.data(), sig.data(), sig.size()) != 0) return false;
    if (std::memcmp(png.data() + 12, "IHDR", 4) != 0) return false;
    auto be32 = [&](std::size_t offset) -> std::uint32_t {
        return (static_cast<std::uint32_t>(png[offset]) << 24) |
               (static_cast<std::uint32_t>(png[offset + 1]) << 16) |
               (static_cast<std::uint32_t>(png[offset + 2]) << 8) |
               static_cast<std::uint32_t>(png[offset + 3]);
    };
    width = be32(16);
    height = be32(20);
    return width > 0 && height > 0 && width <= 32768 && height <= 32768;
}

Bytes canonicalHash(const std::map<std::string, Bytes>& formats) {
    Bytes canonical;
    for (const auto& [type, bytes] : formats) {
        storeLE32(canonical, static_cast<std::uint32_t>(type.size()));
        append(canonical, type);
        storeLE32(canonical, static_cast<std::uint32_t>(bytes.size()));
        auto digest = sha256(bytes);
        append(canonical, digest);
    }
    return sha256(canonical);
}

bool writeBlobFile(const std::filesystem::path& path, const Bytes& bytes) {
    std::error_code ec;
    std::filesystem::create_directories(path.parent_path(), ec);
    auto temp = path;
    temp += ".tmp";
    {
        std::ofstream out(temp, std::ios::binary | std::ios::trunc);
        if (!out) return false;
        if (!bytes.empty()) {
            out.write(reinterpret_cast<const char*>(bytes.data()),
                      static_cast<std::streamsize>(bytes.size()));
        }
        out.flush();
        if (!out) return false;
    }
    std::filesystem::rename(temp, path, ec);
    if (ec) {
        std::filesystem::remove(path, ec);
        std::filesystem::rename(temp, path, ec);
    }
    return !ec;
}

std::optional<Bytes> readBlobFile(const std::filesystem::path& path, std::size_t limit) {
    std::error_code ec;
    if (!std::filesystem::exists(path, ec)) return std::nullopt;
    const auto sz = std::filesystem::file_size(path, ec);
    if (ec || sz > limit) return std::nullopt;
    std::ifstream in(path, std::ios::binary);
    if (!in) return std::nullopt;
    Bytes out(static_cast<std::size_t>(sz));
    if (sz > 0) {
        in.read(reinterpret_cast<char*>(out.data()), static_cast<std::streamsize>(sz));
        if (!in) return std::nullopt;
    }
    return out;
}

}  // namespace

ClipboardHistoryStore::ClipboardHistoryStore(std::string dataDirectory)
    : directory_(std::move(dataDirectory)) {}

std::filesystem::path ClipboardHistoryStore::historyDir() const {
    return utf8Path(directory_) / "history";
}

std::filesystem::path ClipboardHistoryStore::blobsDir() const {
    return historyDir() / "blobs";
}

std::filesystem::path ClipboardHistoryStore::indexPath() const {
    return historyDir() / "index.json";
}

void ClipboardHistoryStore::load() {
    items_.clear();
    lists_.clear();
    std::error_code ec;
    const auto path = indexPath();
    if (!std::filesystem::exists(path, ec)) {
        ++revision_;
        return;
    }
    std::ifstream in(path, std::ios::binary);
    if (!in) return;
    std::string raw((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    auto parsed = Json::parse(raw);
    if (!parsed || !parsed->isObject()) return;

    if (const auto* lists = parsed->find("lists"); lists && lists->isArray()) {
        for (const auto& entry : lists->asArray()) {
            if (!entry.isObject()) continue;
            const auto* id = entry.find("id");
            const auto* name = entry.find("name");
            if (!id || !id->isString() || !name || !name->isString()) continue;
            ClipboardList list;
            list.id = id->asString();
            list.name = name->asString();
            if (const auto* created = entry.find("createdAtMs"); created && created->isNumber()) {
                list.createdAtMs = static_cast<std::uint64_t>(std::max<std::int64_t>(0, created->asInt()));
            }
            lists_.push_back(std::move(list));
        }
    }

    if (const auto* items = parsed->find("items"); items && items->isArray()) {
        for (const auto& entry : items->asArray()) {
            if (!entry.isObject()) continue;
            const auto* id = entry.find("id");
            const auto* kind = entry.find("kind");
            if (!id || !id->isString() || !kind || !kind->isString()) continue;
            ClipboardHistoryItem item;
            item.id = id->asString();
            item.kind = kind->asString();
            if (const auto* v = entry.find("title"); v && v->isString()) item.title = v->asString();
            if (const auto* v = entry.find("preview"); v && v->isString()) item.preview = v->asString();
            if (const auto* v = entry.find("formatLabel"); v && v->isString()) item.formatLabel = v->asString();
            if (const auto* v = entry.find("source"); v && v->isString()) item.source = v->asString();
            if (const auto* v = entry.find("isRemote"); v && v->isBool()) item.isRemote = v->asBool();
            if (const auto* v = entry.find("byteCount"); v && v->isNumber())
                item.byteCount = static_cast<std::uint64_t>(std::max<std::int64_t>(0, v->asInt()));
            if (const auto* v = entry.find("createdAtMs"); v && v->isNumber())
                item.createdAtMs = static_cast<std::uint64_t>(std::max<std::int64_t>(0, v->asInt()));
            if (const auto* v = entry.find("favorite"); v && v->isBool()) item.favorite = v->asBool();
            if (const auto* v = entry.find("contentHashHex"); v && v->isString())
                item.contentHashHex = v->asString();
            if (const auto* v = entry.find("textBlobFile"); v && v->isString())
                item.textBlobFile = v->asString();
            if (const auto* v = entry.find("imageBlobFile"); v && v->isString())
                item.imageBlobFile = v->asString();
            if (const auto* v = entry.find("rtfBlobFile"); v && v->isString())
                item.rtfBlobFile = v->asString();
            if (const auto* v = entry.find("htmlBlobFile"); v && v->isString())
                item.htmlBlobFile = v->asString();
            if (const auto* v = entry.find("imageWidth"); v && v->isNumber())
                item.imageWidth = static_cast<std::uint32_t>(std::max<std::int64_t>(0, v->asInt()));
            if (const auto* v = entry.find("imageHeight"); v && v->isNumber())
                item.imageHeight = static_cast<std::uint32_t>(std::max<std::int64_t>(0, v->asInt()));
            if (const auto* listIds = entry.find("listIds"); listIds && listIds->isArray()) {
                for (const auto& lid : listIds->asArray()) {
                    if (lid.isString()) item.listIds.push_back(lid.asString());
                }
            }
            items_.push_back(std::move(item));
        }
    }
    ++revision_;
}

void ClipboardHistoryStore::save() const {
    try {
        std::error_code ec;
        std::filesystem::create_directories(historyDir(), ec);

        Json::Array listsJson;
        for (const auto& list : lists_) {
            Json::Object obj;
            obj["id"] = Json(list.id);
            obj["name"] = Json(list.name);
            obj["createdAtMs"] = Json(static_cast<std::int64_t>(list.createdAtMs));
            listsJson.emplace_back(std::move(obj));
        }

        Json::Array itemsJson;
        for (const auto& item : items_) {
            Json::Object obj;
            obj["id"] = Json(item.id);
            obj["kind"] = Json(item.kind);
            obj["title"] = Json(item.title);
            obj["preview"] = Json(item.preview);
            obj["formatLabel"] = Json(item.formatLabel);
            obj["source"] = Json(item.source);
            obj["isRemote"] = Json(item.isRemote);
            obj["byteCount"] = Json(static_cast<std::int64_t>(item.byteCount));
            obj["createdAtMs"] = Json(static_cast<std::int64_t>(item.createdAtMs));
            obj["favorite"] = Json(item.favorite);
            obj["contentHashHex"] = Json(item.contentHashHex);
            obj["textBlobFile"] = Json(item.textBlobFile);
            obj["imageBlobFile"] = Json(item.imageBlobFile);
            obj["rtfBlobFile"] = Json(item.rtfBlobFile);
            obj["htmlBlobFile"] = Json(item.htmlBlobFile);
            obj["imageWidth"] = Json(static_cast<std::int64_t>(item.imageWidth));
            obj["imageHeight"] = Json(static_cast<std::int64_t>(item.imageHeight));
            Json::Array lids;
            for (const auto& lid : item.listIds) lids.emplace_back(lid);
            obj["listIds"] = Json(std::move(lids));
            itemsJson.emplace_back(std::move(obj));
        }

        Json::Object root;
        root["schema"] = Json(1);
        root["lists"] = Json(std::move(listsJson));
        root["items"] = Json(std::move(itemsJson));

        const auto serialized = Json(std::move(root)).dump();
        const auto target = indexPath();
        auto temp = target;
        temp += ".tmp";
        {
            std::ofstream out(temp, std::ios::binary | std::ios::trunc);
            if (!out) return;
            out.write(serialized.data(), static_cast<std::streamsize>(serialized.size()));
            out.flush();
        }
        std::filesystem::rename(temp, target, ec);
        if (ec) {
            std::filesystem::remove(target, ec);
            std::filesystem::rename(temp, target, ec);
        }
    } catch (...) {
    }
}

std::optional<std::string> ClipboardHistoryStore::record(const std::map<std::string, Bytes>& formats,
                                                         const std::string& source, bool isRemote,
                                                         std::uint64_t nowEpochMs) {
    // Keep only recognized clipboard formats within reasonable local budget.
    std::map<std::string, Bytes> usable;
    std::uint64_t totalBytes = 0;
    for (const auto& key : {"public.utf8-plain-text", "public.png", "public.rtf", "public.html"}) {
        auto it = formats.find(key);
        if (it == formats.end() || it->second.empty()) continue;
        if (it->second.size() > kMaxBlobBytes) continue;
        usable[key] = it->second;
        totalBytes += it->second.size();
    }
    if (usable.empty()) return std::nullopt;

    // Ignore whitespace-only plain text when there is no image or rich payload.
    const bool hasImage = usable.contains("public.png");
    const bool hasRtf = usable.contains("public.rtf");
    const bool hasHtml = usable.contains("public.html");
    std::string plainText;
    if (auto it = usable.find("public.utf8-plain-text"); it != usable.end()) {
        plainText.assign(reinterpret_cast<const char*>(it->second.data()), it->second.size());
    }
    if (!hasImage && !hasRtf && !hasHtml && trimAscii(plainText).empty()) return std::nullopt;

    const auto hashHex = toHex(canonicalHash(usable));
    for (auto it = items_.begin(); it != items_.end(); ++it) {
        if (it->contentHashHex == hashHex) {
            ClipboardHistoryItem existing = std::move(*it);
            items_.erase(it);
            existing.createdAtMs = nowEpochMs;
            existing.source = source.empty() ? "本机" : source;
            existing.isRemote = isRemote;
            const auto id = existing.id;
            items_.insert(items_.begin(), std::move(existing));
            ++revision_;
            save();
            return id;
        }
    }

    ClipboardHistoryItem item;
    item.id = toHex(randomUuid());
    item.contentHashHex = hashHex;
    item.source = source.empty() ? "本机" : source;
    item.isRemote = isRemote;
    item.byteCount = totalBytes;
    item.createdAtMs = nowEpochMs;

    if (hasImage) {
        item.kind = "image";
        item.formatLabel = "PNG 图片";
        parsePngSize(usable["public.png"], item.imageWidth, item.imageHeight);
        if (item.imageWidth > 0 && item.imageHeight > 0) {
            item.title = "图片 · " + std::to_string(item.imageWidth) + " × " +
                         std::to_string(item.imageHeight);
        } else {
            item.title = "PNG 图片";
        }
        item.preview = item.title;
    } else if (!plainText.empty() && looksLikeLink(plainText)) {
        item.kind = "link";
        item.formatLabel = "链接";
        item.title = makeSingleLineTitle(plainText);
        item.preview = makePreviewText(plainText);
    } else if (hasRtf || hasHtml) {
        item.kind = "rich";
        item.formatLabel = hasHtml ? "富文本 (HTML)" : "富文本 (RTF)";
        item.title = plainText.empty() ? item.formatLabel : makeSingleLineTitle(plainText);
        item.preview = plainText.empty() ? item.formatLabel : makePreviewText(plainText);
    } else {
        item.kind = "text";
        item.formatLabel = "纯文本";
        item.title = makeSingleLineTitle(plainText);
        item.preview = makePreviewText(plainText);
    }

    const auto blobs = blobsDir();
    if (auto it = usable.find("public.utf8-plain-text"); it != usable.end()) {
        item.textBlobFile = item.id + ".txt";
        if (!writeBlobFile(blobs / item.textBlobFile, it->second)) item.textBlobFile.clear();
    }
    if (auto it = usable.find("public.png"); it != usable.end()) {
        item.imageBlobFile = item.id + ".png";
        if (!writeBlobFile(blobs / item.imageBlobFile, it->second)) item.imageBlobFile.clear();
    }
    if (auto it = usable.find("public.rtf"); it != usable.end()) {
        item.rtfBlobFile = item.id + ".rtf";
        if (!writeBlobFile(blobs / item.rtfBlobFile, it->second)) item.rtfBlobFile.clear();
    }
    if (auto it = usable.find("public.html"); it != usable.end()) {
        item.htmlBlobFile = item.id + ".html";
        if (!writeBlobFile(blobs / item.htmlBlobFile, it->second)) item.htmlBlobFile.clear();
    }

    const auto id = item.id;
    items_.insert(items_.begin(), std::move(item));
    pruneIfNeeded();
    ++revision_;
    save();
    return id;
}

std::optional<std::map<std::string, Bytes>> ClipboardHistoryStore::loadFormats(
    const std::string& itemId) const {
    auto it = std::find_if(items_.begin(), items_.end(),
                           [&](const ClipboardHistoryItem& entry) { return entry.id == itemId; });
    if (it == items_.end()) return std::nullopt;
    std::map<std::string, Bytes> formats;
    const auto blobs = blobsDir();
    if (!it->textBlobFile.empty()) {
        if (auto bytes = readBlobFile(blobs / it->textBlobFile, kMaxBlobBytes))
            formats["public.utf8-plain-text"] = std::move(*bytes);
    }
    if (!it->imageBlobFile.empty()) {
        if (auto bytes = readBlobFile(blobs / it->imageBlobFile, kMaxBlobBytes))
            formats["public.png"] = std::move(*bytes);
    }
    if (!it->rtfBlobFile.empty()) {
        if (auto bytes = readBlobFile(blobs / it->rtfBlobFile, kMaxBlobBytes))
            formats["public.rtf"] = std::move(*bytes);
    }
    if (!it->htmlBlobFile.empty()) {
        if (auto bytes = readBlobFile(blobs / it->htmlBlobFile, kMaxBlobBytes))
            formats["public.html"] = std::move(*bytes);
    }
    if (formats.empty()) return std::nullopt;
    return formats;
}

std::string ClipboardHistoryStore::loadText(const std::string& itemId) const {
    auto it = std::find_if(items_.begin(), items_.end(),
                           [&](const ClipboardHistoryItem& entry) { return entry.id == itemId; });
    if (it == items_.end()) return {};
    if (!it->textBlobFile.empty()) {
        if (auto bytes = readBlobFile(blobsDir() / it->textBlobFile, 512 * 1024)) {
            return std::string(reinterpret_cast<const char*>(bytes->data()), bytes->size());
        }
    }
    return it->preview;
}

bool ClipboardHistoryStore::toggleFavorite(const std::string& itemId) {
    auto it = std::find_if(items_.begin(), items_.end(),
                           [&](const ClipboardHistoryItem& entry) { return entry.id == itemId; });
    if (it == items_.end()) return false;
    it->favorite = !it->favorite;
    ++revision_;
    save();
    return true;
}

bool ClipboardHistoryStore::deleteItem(const std::string& itemId) {
    auto it = std::find_if(items_.begin(), items_.end(),
                           [&](const ClipboardHistoryItem& entry) { return entry.id == itemId; });
    if (it == items_.end()) return false;
    removeBlobsFor(*it);
    items_.erase(it);
    ++revision_;
    save();
    return true;
}

std::size_t ClipboardHistoryStore::clearNonProtected() {
    std::size_t removed = 0;
    for (auto it = items_.begin(); it != items_.end();) {
        if (!it->favorite && it->listIds.empty()) {
            removeBlobsFor(*it);
            it = items_.erase(it);
            ++removed;
        } else {
            ++it;
        }
    }
    if (removed > 0) {
        ++revision_;
        save();
    }
    return removed;
}

std::string ClipboardHistoryStore::createList(const std::string& name, std::uint64_t nowEpochMs) {
    auto trimmed = trimAscii(name);
    if (trimmed.empty()) return {};
    ClipboardList list;
    list.id = toHex(randomUuid());
    list.name = truncateUtf8(trimmed, 48);
    list.createdAtMs = nowEpochMs;
    const auto id = list.id;
    lists_.push_back(std::move(list));
    ++revision_;
    save();
    return id;
}

std::string ClipboardHistoryStore::createListWithItem(const std::string& name,
                                                      const std::string& itemId,
                                                      std::uint64_t nowEpochMs) {
    auto trimmed = trimAscii(name);
    if (trimmed.empty()) return {};
    ClipboardList list;
    list.id = toHex(randomUuid());
    list.name = truncateUtf8(trimmed, 48);
    list.createdAtMs = nowEpochMs;
    const auto id = list.id;
    lists_.push_back(std::move(list));
    if (!itemId.empty()) {
        auto it = std::find_if(items_.begin(), items_.end(),
                               [&](const ClipboardHistoryItem& entry) { return entry.id == itemId; });
        if (it != items_.end() &&
            std::find(it->listIds.begin(), it->listIds.end(), id) == it->listIds.end()) {
            it->listIds.push_back(id);
        }
    }
    ++revision_;
    save();
    return id;
}

bool ClipboardHistoryStore::deleteList(const std::string& listId) {
    auto it = std::find_if(lists_.begin(), lists_.end(),
                           [&](const ClipboardList& l) { return l.id == listId; });
    if (it == lists_.end()) return false;
    lists_.erase(it);
    for (auto& item : items_) {
        item.listIds.erase(std::remove(item.listIds.begin(), item.listIds.end(), listId),
                           item.listIds.end());
    }
    ++revision_;
    save();
    return true;
}

bool ClipboardHistoryStore::toggleItemInList(const std::string& itemId, const std::string& listId) {
    auto lit = std::find_if(lists_.begin(), lists_.end(),
                            [&](const ClipboardList& l) { return l.id == listId; });
    if (lit == lists_.end()) return false;
    auto it = std::find_if(items_.begin(), items_.end(),
                           [&](const ClipboardHistoryItem& entry) { return entry.id == itemId; });
    if (it == items_.end()) return false;
    auto found = std::find(it->listIds.begin(), it->listIds.end(), listId);
    if (found != it->listIds.end()) {
        it->listIds.erase(found);
    } else {
        it->listIds.push_back(listId);
    }
    ++revision_;
    save();
    return true;
}

void ClipboardHistoryStore::removeBlobsFor(const ClipboardHistoryItem& item) const {
    std::error_code ec;
    const auto blobs = blobsDir();
    if (!item.textBlobFile.empty()) std::filesystem::remove(blobs / item.textBlobFile, ec);
    if (!item.imageBlobFile.empty()) std::filesystem::remove(blobs / item.imageBlobFile, ec);
    if (!item.rtfBlobFile.empty()) std::filesystem::remove(blobs / item.rtfBlobFile, ec);
    if (!item.htmlBlobFile.empty()) std::filesystem::remove(blobs / item.htmlBlobFile, ec);
}

void ClipboardHistoryStore::pruneIfNeeded() {
    std::size_t unprotected = 0;
    for (const auto& item : items_) {
        if (!item.favorite && item.listIds.empty()) ++unprotected;
    }
    while (unprotected > kMaxUnprotectedItems) {
        auto it = items_.end();
        while (it != items_.begin()) {
            --it;
            if (!it->favorite && it->listIds.empty()) {
                removeBlobsFor(*it);
                items_.erase(it);
                --unprotected;
                break;
            }
        }
        if (it == items_.begin()) break;
    }
}

Json ClipboardHistoryStore::toJson() const {
    const auto blobs = blobsDir();
    std::int64_t totalCount = static_cast<std::int64_t>(items_.size());
    std::int64_t textCount = 0;
    std::int64_t imageCount = 0;
    std::int64_t richCount = 0;
    std::int64_t linkCount = 0;
    std::int64_t favoriteCount = 0;
    std::map<std::string, std::int64_t> listCounts;

    Json::Array itemsJson;
    itemsJson.reserve(items_.size());
    for (const auto& item : items_) {
        if (item.kind == "text") ++textCount;
        else if (item.kind == "image") ++imageCount;
        else if (item.kind == "rich") ++richCount;
        else if (item.kind == "link") ++linkCount;
        if (item.favorite) ++favoriteCount;
        for (const auto& lid : item.listIds) ++listCounts[lid];

        Json::Object obj;
        obj["id"] = Json(item.id);
        obj["kind"] = Json(item.kind);
        obj["title"] = Json(item.title);
        obj["preview"] = Json(item.preview);
        obj["formatLabel"] = Json(item.formatLabel);
        obj["source"] = Json(item.source);
        obj["isRemote"] = Json(item.isRemote);
        obj["byteCount"] = Json(static_cast<std::int64_t>(item.byteCount));
        obj["createdAtMs"] = Json(static_cast<std::int64_t>(item.createdAtMs));
        obj["favorite"] = Json(item.favorite);
        obj["imageWidth"] = Json(static_cast<std::int64_t>(item.imageWidth));
        obj["imageHeight"] = Json(static_cast<std::int64_t>(item.imageHeight));
        if (!item.imageBlobFile.empty()) {
            obj["imagePath"] = Json(pathToUtf8(blobs / item.imageBlobFile));
        } else {
            obj["imagePath"] = Json("");
        }
        Json::Array lids;
        for (const auto& lid : item.listIds) lids.emplace_back(lid);
        obj["listIds"] = Json(std::move(lids));
        itemsJson.emplace_back(std::move(obj));
    }

    Json::Array listsJson;
    for (const auto& list : lists_) {
        Json::Object obj;
        obj["id"] = Json(list.id);
        obj["name"] = Json(list.name);
        obj["count"] = Json(listCounts[list.id]);
        listsJson.emplace_back(std::move(obj));
    }

    Json::Object counts;
    counts["total"] = Json(totalCount);
    counts["text"] = Json(textCount);
    counts["image"] = Json(imageCount);
    counts["rich"] = Json(richCount);
    counts["link"] = Json(linkCount);
    counts["favorite"] = Json(favoriteCount);

    Json::Object root;
    root["revision"] = Json(static_cast<std::int64_t>(revision_));
    root["counts"] = Json(std::move(counts));
    root["lists"] = Json(std::move(listsJson));
    root["items"] = Json(std::move(itemsJson));
    return Json(std::move(root));
}

}  // namespace dfw
