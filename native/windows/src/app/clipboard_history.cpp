#include "app/clipboard_history.hpp"

#include <algorithm>
#include <array>
#include <cctype>
#include <chrono>
#include <cstring>
#include <fstream>
#include <set>

#include "common/crypto.hpp"

namespace dfw {
namespace {

constexpr std::size_t kMaxUnprotectedItems = 500;
constexpr std::size_t kMaxBlobBytes = 16 * 1024 * 1024;  // 16 MiB cap per local history blob

std::uint64_t fallbackEpochMs() {
    return static_cast<std::uint64_t>(
        std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::system_clock::now().time_since_epoch())
            .count());
}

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

bool isHex64(const std::string& value) {
    if (value.size() != 64) return false;
    for (unsigned char c : value) {
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
    }
    return true;
}

std::string truncateUtf8(const std::string& text, std::size_t maxBytes) {
    if (text.size() <= maxBytes) return text;
    std::size_t cut = maxBytes;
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

// Matches macOS ClipboardOffer.contentHash ("DeskFuse/v2/clipboard-content\0" + sorted representations).
Bytes canonicalHash(const std::map<std::string, Bytes>& formats) {
    Bytes canonical;
    constexpr std::string_view domain = "DeskFuse/v2/clipboard-content";
    append(canonical, domain);
    canonical.push_back(0);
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

void ClipboardHistoryStore::setSyncActorId(std::string actorId) {
    if (!actorId.empty()) syncActorId_ = std::move(actorId);
}

std::filesystem::path ClipboardHistoryStore::historyDir() const {
    return utf8Path(directory_) / "history";
}

std::filesystem::path ClipboardHistoryStore::blobsDir() const {
    return historyDir() / "blobs";
}

std::filesystem::path ClipboardHistoryStore::indexPath() const {
    return historyDir() / "index.json";
}

std::int64_t ClipboardHistoryStore::nextSyncTs(std::uint64_t nowEpochMs,
                                               std::int64_t previous) const {
    const std::int64_t base = static_cast<std::int64_t>(nowEpochMs > 0 ? nowEpochMs : fallbackEpochMs());
    return std::max<std::int64_t>(std::max<std::int64_t>(1, base), previous + 1);
}

void ClipboardHistoryStore::load() {
    items_.clear();
    lists_.clear();
    listSyncs_.clear();
    entrySyncs_.clear();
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

    int schema = 1;
    if (const auto* s = parsed->find("schema"); s && s->isNumber()) {
        schema = static_cast<int>(s->asInt());
    }

    if (const auto* lists = parsed->find("lists"); lists && lists->isArray()) {
        std::int64_t pos = 0;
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
            if (const auto* position = entry.find("position"); position && position->isNumber()) {
                list.position = std::max<std::int64_t>(0, position->asInt());
            } else {
                list.position = pos;
            }
            if (const auto* updated = entry.find("updatedAtMs"); updated && updated->isNumber()) {
                list.updatedAtMs = static_cast<std::uint64_t>(std::max<std::int64_t>(0, updated->asInt()));
            } else {
                list.updatedAtMs = list.createdAtMs;
            }
            ++pos;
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
            if (const auto* v = entry.find("customTitle"); v && v->isString()) item.customTitle = v->asString();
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
            if (const auto* expected = entry.find("expectedFormats"); expected && expected->isArray()) {
                for (const auto& fe : expected->asArray()) {
                    if (!fe.isObject()) continue;
                    const auto* ft = fe.find("type");
                    const auto* fs = fe.find("byteCount");
                    const auto* fh = fe.find("sha256");
                    if (ft && ft->isString() && fs && fs->isNumber() && fh && fh->isString()) {
                        item.expectedFormats.push_back(
                            SyncedClipboardFormat{ft->asString(), fs->asInt(), fh->asString()});
                    }
                }
            }
            items_.push_back(std::move(item));
        }
    }

    if (const auto* ls = parsed->find("listSyncs"); ls && ls->isArray()) {
        for (const auto& entry : ls->asArray()) {
            if (!entry.isObject()) continue;
            const auto* id = entry.find("id");
            if (!id || !id->isString()) continue;
            SyncedClipboardList s;
            s.id = id->asString();
            if (const auto* v = entry.find("name"); v && v->isString()) s.name = v->asString();
            if (const auto* v = entry.find("position"); v && v->isNumber()) s.position = v->asInt();
            if (const auto* v = entry.find("createdAtMs"); v && v->isNumber()) s.createdAtMs = v->asInt();
            if (const auto* v = entry.find("updatedAtMs"); v && v->isNumber()) s.updatedAtMs = v->asInt();
            if (const auto* v = entry.find("updatedBy"); v && v->isString()) s.updatedBy = v->asString();
            if (const auto* v = entry.find("deleted"); v && v->isBool()) s.deleted = v->asBool();
            listSyncs_[s.id] = std::move(s);
        }
    }

    if (const auto* es = parsed->find("entrySyncs"); es && es->isArray()) {
        for (const auto& entry : es->asArray()) {
            if (!entry.isObject()) continue;
            const auto* hash = entry.find("contentHash");
            if (!hash || !hash->isString() || !isHex64(hash->asString())) continue;
            SyncedClipboardEntry s;
            s.contentHash = hash->asString();
            if (const auto* v = entry.find("title"); v && v->isString()) s.title = v->asString();
            if (const auto* v = entry.find("titleUpdatedAtMs"); v && v->isNumber()) s.titleUpdatedAtMs = v->asInt();
            if (const auto* v = entry.find("titleUpdatedBy"); v && v->isString()) s.titleUpdatedBy = v->asString();
            if (const auto* v = entry.find("favorite"); v && v->isBool()) s.favorite = v->asBool();
            if (const auto* v = entry.find("favoriteUpdatedAtMs"); v && v->isNumber()) s.favoriteUpdatedAtMs = v->asInt();
            if (const auto* v = entry.find("favoriteUpdatedBy"); v && v->isString()) s.favoriteUpdatedBy = v->asString();
            if (const auto* v = entry.find("deletedAtMs"); v && v->isNumber()) s.deletedAtMs = v->asInt();
            if (const auto* v = entry.find("deletedBy"); v && v->isString()) s.deletedBy = v->asString();
            if (const auto* v = entry.find("lastUsedMs"); v && v->isNumber()) s.lastUsedMs = v->asInt();
            if (const auto* ms = entry.find("memberships"); ms && ms->isArray()) {
                for (const auto& m : ms->asArray()) {
                    if (!m.isObject()) continue;
                    const auto* lid = m.find("listID");
                    if (!lid || !lid->isString()) continue;
                    SyncedClipboardMembership mem;
                    mem.listID = lid->asString();
                    if (const auto* v = m.find("present"); v && v->isBool()) mem.present = v->asBool();
                    if (const auto* v = m.find("position"); v && v->isNumber()) mem.position = v->asInt();
                    if (const auto* v = m.find("updatedAtMs"); v && v->isNumber()) mem.updatedAtMs = v->asInt();
                    if (const auto* v = m.find("updatedBy"); v && v->isString()) mem.updatedBy = v->asString();
                    s.memberships.push_back(std::move(mem));
                }
            }
            entrySyncs_[s.contentHash] = std::move(s);
        }
    }

    // Migrate schema 1 hashes (which lacked the domain prefix) to match macOS canonical contentHash.
    bool migrated = false;
    if (schema < 2) {
        for (auto& item : items_) {
            if (auto formats = loadFormats(item.id); formats && !formats->empty()) {
                const auto updatedHash = toHex(canonicalHash(*formats));
                if (updatedHash != item.contentHashHex) {
                    item.contentHashHex = updatedHash;
                    migrated = true;
                }
            }
        }
    }
    ensureBackfilledSyncMetadata();
    if (migrated) save();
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
            obj["position"] = Json(list.position);
            obj["updatedAtMs"] = Json(static_cast<std::int64_t>(list.updatedAtMs));
            listsJson.emplace_back(std::move(obj));
        }

        Json::Array itemsJson;
        for (const auto& item : items_) {
            Json::Object obj;
            obj["id"] = Json(item.id);
            obj["kind"] = Json(item.kind);
            obj["title"] = Json(item.title);
            obj["customTitle"] = Json(item.customTitle);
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
            if (!item.expectedFormats.empty()) {
                Json::Array exp;
                for (const auto& f : item.expectedFormats) {
                    Json::Object fo;
                    fo["type"] = Json(f.type);
                    fo["byteCount"] = Json(f.byteCount);
                    fo["sha256"] = Json(f.sha256);
                    exp.emplace_back(std::move(fo));
                }
                obj["expectedFormats"] = Json(std::move(exp));
            }
            itemsJson.emplace_back(std::move(obj));
        }

        Json::Array listSyncsJson;
        for (const auto& [_, s] : listSyncs_) {
            Json::Object obj;
            obj["id"] = Json(s.id);
            obj["name"] = Json(s.name);
            obj["position"] = Json(s.position);
            obj["createdAtMs"] = Json(s.createdAtMs);
            obj["updatedAtMs"] = Json(s.updatedAtMs);
            obj["updatedBy"] = Json(s.updatedBy);
            obj["deleted"] = Json(s.deleted);
            listSyncsJson.emplace_back(std::move(obj));
        }

        Json::Array entrySyncsJson;
        for (const auto& [_, s] : entrySyncs_) {
            Json::Object obj;
            obj["contentHash"] = Json(s.contentHash);
            obj["title"] = Json(s.title);
            obj["titleUpdatedAtMs"] = Json(s.titleUpdatedAtMs);
            obj["titleUpdatedBy"] = Json(s.titleUpdatedBy);
            obj["favorite"] = Json(s.favorite);
            obj["favoriteUpdatedAtMs"] = Json(s.favoriteUpdatedAtMs);
            obj["favoriteUpdatedBy"] = Json(s.favoriteUpdatedBy);
            obj["deletedAtMs"] = Json(s.deletedAtMs);
            obj["deletedBy"] = Json(s.deletedBy);
            obj["lastUsedMs"] = Json(s.lastUsedMs);
            Json::Array ms;
            for (const auto& m : s.memberships) {
                Json::Object mo;
                mo["listID"] = Json(m.listID);
                mo["present"] = Json(m.present);
                mo["position"] = Json(m.position);
                mo["updatedAtMs"] = Json(m.updatedAtMs);
                mo["updatedBy"] = Json(m.updatedBy);
                ms.emplace_back(std::move(mo));
            }
            obj["memberships"] = Json(std::move(ms));
            entrySyncsJson.emplace_back(std::move(obj));
        }

        Json::Object root;
        root["schema"] = Json(2);
        root["lists"] = Json(std::move(listsJson));
        root["items"] = Json(std::move(itemsJson));
        root["listSyncs"] = Json(std::move(listSyncsJson));
        root["entrySyncs"] = Json(std::move(entrySyncsJson));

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

void ClipboardHistoryStore::populateItemMetadataFromFormats(
    ClipboardHistoryItem& item, const std::map<std::string, Bytes>& usable) const {
    const bool hasImage = usable.contains("public.png");
    const bool hasRtf = usable.contains("public.rtf");
    const bool hasHtml = usable.contains("public.html");
    std::string plainText;
    if (auto it = usable.find("public.utf8-plain-text"); it != usable.end()) {
        plainText.assign(reinterpret_cast<const char*>(it->second.data()), it->second.size());
    }
    std::uint64_t totalBytes = 0;
    for (const auto& [_, bytes] : usable) totalBytes += bytes.size();
    item.byteCount = totalBytes;

    if (hasImage) {
        item.kind = "image";
        item.formatLabel = "PNG 图片";
        parsePngSize(usable.at("public.png"), item.imageWidth, item.imageHeight);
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
}

void ClipboardHistoryStore::persistItemFormats(ClipboardHistoryItem& item,
                                               const std::map<std::string, Bytes>& usable) const {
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
}

bool ClipboardHistoryStore::itemHasLocalFormat(const ClipboardHistoryItem& item,
                                               const std::string& type) const {
    std::error_code ec;
    const auto blobs = blobsDir();
    if (type == "public.utf8-plain-text")
        return !item.textBlobFile.empty() && std::filesystem::exists(blobs / item.textBlobFile, ec);
    if (type == "public.png")
        return !item.imageBlobFile.empty() && std::filesystem::exists(blobs / item.imageBlobFile, ec);
    if (type == "public.rtf")
        return !item.rtfBlobFile.empty() && std::filesystem::exists(blobs / item.rtfBlobFile, ec);
    if (type == "public.html")
        return !item.htmlBlobFile.empty() && std::filesystem::exists(blobs / item.htmlBlobFile, ec);
    return false;
}

std::optional<Bytes> ClipboardHistoryStore::loadItemFormatBytes(const ClipboardHistoryItem& item,
                                                                const std::string& type) const {
    const auto blobs = blobsDir();
    if (type == "public.utf8-plain-text" && !item.textBlobFile.empty())
        return readBlobFile(blobs / item.textBlobFile, kMaxBlobBytes);
    if (type == "public.png" && !item.imageBlobFile.empty())
        return readBlobFile(blobs / item.imageBlobFile, kMaxBlobBytes);
    if (type == "public.rtf" && !item.rtfBlobFile.empty())
        return readBlobFile(blobs / item.rtfBlobFile, kMaxBlobBytes);
    if (type == "public.html" && !item.htmlBlobFile.empty())
        return readBlobFile(blobs / item.htmlBlobFile, kMaxBlobBytes);
    return std::nullopt;
}

std::optional<std::string> ClipboardHistoryStore::record(const std::map<std::string, Bytes>& formats,
                                                         const std::string& source, bool isRemote,
                                                         std::uint64_t nowEpochMs) {
    std::map<std::string, Bytes> usable;
    for (const auto& key : {"public.utf8-plain-text", "public.png", "public.rtf", "public.html"}) {
        auto it = formats.find(key);
        if (it == formats.end() || it->second.empty()) continue;
        if (it->second.size() > kMaxBlobBytes) continue;
        usable[key] = it->second;
    }
    if (usable.empty()) return std::nullopt;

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
            if (existing.textBlobFile.empty() && existing.imageBlobFile.empty() &&
                existing.rtfBlobFile.empty() && existing.htmlBlobFile.empty()) {
                populateItemMetadataFromFormats(existing, usable);
                persistItemFormats(existing, usable);
                existing.expectedFormats.clear();
            }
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
    item.createdAtMs = nowEpochMs;
    populateItemMetadataFromFormats(item, usable);
    persistItemFormats(item, usable);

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
    for (const auto& type : {"public.utf8-plain-text", "public.png", "public.rtf", "public.html"}) {
        if (auto bytes = loadItemFormatBytes(*it, type)) {
            formats[type] = std::move(*bytes);
        }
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

void ClipboardHistoryStore::recordListUpsertLocked(const ClipboardList& list,
                                                   std::uint64_t nowEpochMs) {
    auto& sync = listSyncs_[list.id];
    const auto ts = nextSyncTs(nowEpochMs, sync.updatedAtMs);
    sync.id = list.id;
    sync.name = list.name;
    sync.position = std::max<std::int64_t>(0, list.position);
    sync.createdAtMs = sync.createdAtMs > 0
                           ? std::min<std::int64_t>(sync.createdAtMs, static_cast<std::int64_t>(list.createdAtMs))
                           : static_cast<std::int64_t>(list.createdAtMs > 0 ? list.createdAtMs : static_cast<std::uint64_t>(ts));
    sync.updatedAtMs = ts;
    sync.updatedBy = syncActorId_;
    sync.deleted = false;
    ++collectionRevision_;
}

void ClipboardHistoryStore::recordListDeleteLocked(const std::string& listId,
                                                   std::uint64_t nowEpochMs) {
    auto& sync = listSyncs_[listId];
    const auto ts = nextSyncTs(nowEpochMs, sync.updatedAtMs);
    sync.id = listId;
    if (sync.createdAtMs <= 0) sync.createdAtMs = ts;
    sync.updatedAtMs = ts;
    sync.updatedBy = syncActorId_;
    sync.deleted = true;
    for (const auto& item : items_) {
        if (std::find(item.listIds.begin(), item.listIds.end(), listId) != item.listIds.end()) {
            recordMembershipLocked(item, listId, false, 0, static_cast<std::uint64_t>(ts));
        }
    }
    ++collectionRevision_;
}

void ClipboardHistoryStore::recordFavoriteLocked(const ClipboardHistoryItem& item, bool favorite,
                                                 std::uint64_t nowEpochMs) {
    if (!isHex64(item.contentHashHex)) return;
    auto& sync = entrySyncs_[item.contentHashHex];
    const auto ts = nextSyncTs(nowEpochMs, sync.favoriteUpdatedAtMs);
    sync.contentHash = item.contentHashHex;
    sync.favorite = favorite;
    sync.favoriteUpdatedAtMs = ts;
    sync.favoriteUpdatedBy = syncActorId_;
    if (sync.titleUpdatedAtMs == 0 && !item.customTitle.empty()) {
        sync.title = item.customTitle;
        sync.titleUpdatedAtMs = ts;
        sync.titleUpdatedBy = syncActorId_;
    }
    sync.lastUsedMs = std::max<std::int64_t>(sync.lastUsedMs, static_cast<std::int64_t>(item.createdAtMs));
    ++collectionRevision_;
}

void ClipboardHistoryStore::recordMembershipLocked(const ClipboardHistoryItem& item,
                                                   const std::string& listId, bool present,
                                                   std::int64_t position,
                                                   std::uint64_t nowEpochMs) {
    if (!isHex64(item.contentHashHex) || listId.empty()) return;
    auto& sync = entrySyncs_[item.contentHashHex];
    sync.contentHash = item.contentHashHex;
    sync.lastUsedMs = std::max<std::int64_t>(sync.lastUsedMs, static_cast<std::int64_t>(item.createdAtMs));
    auto it = std::find_if(sync.memberships.begin(), sync.memberships.end(),
                           [&](const SyncedClipboardMembership& m) { return m.listID == listId; });
    const auto prev = it == sync.memberships.end() ? 0 : it->updatedAtMs;
    const auto ts = nextSyncTs(nowEpochMs, prev);
    if (it == sync.memberships.end()) {
        sync.memberships.push_back(SyncedClipboardMembership{
            listId, present, std::max<std::int64_t>(0, position), ts, syncActorId_});
    } else {
        it->present = present;
        it->position = std::max<std::int64_t>(0, position);
        it->updatedAtMs = ts;
        it->updatedBy = syncActorId_;
    }
    std::sort(sync.memberships.begin(), sync.memberships.end(),
              [](const SyncedClipboardMembership& a, const SyncedClipboardMembership& b) {
                  return a.listID < b.listID;
              });
    ++collectionRevision_;
}

void ClipboardHistoryStore::recordEntryDeletionLocked(const ClipboardHistoryItem& item,
                                                      std::uint64_t nowEpochMs) {
    if (!isHex64(item.contentHashHex)) return;
    const bool tracked = item.favorite || !item.listIds.empty() || entrySyncs_.contains(item.contentHashHex);
    if (!tracked) return;
    auto& sync = entrySyncs_[item.contentHashHex];
    const auto prev = std::max(sync.favoriteUpdatedAtMs, sync.deletedAtMs);
    const auto ts = nextSyncTs(nowEpochMs, prev);
    sync.contentHash = item.contentHashHex;
    sync.favorite = false;
    sync.favoriteUpdatedAtMs = ts;
    sync.favoriteUpdatedBy = syncActorId_;
    sync.deletedAtMs = ts;
    sync.deletedBy = syncActorId_;
    for (const auto& lid : item.listIds) {
        recordMembershipLocked(item, lid, false, 0, static_cast<std::uint64_t>(ts));
    }
    ++collectionRevision_;
}

void ClipboardHistoryStore::ensureBackfilledSyncMetadata() {
    for (std::size_t i = 0; i < lists_.size(); ++i) {
        auto& l = lists_[i];
        if (!listSyncs_.contains(l.id)) {
            SyncedClipboardList s;
            s.id = l.id;
            s.name = l.name;
            s.position = static_cast<std::int64_t>(i);
            s.createdAtMs = static_cast<std::int64_t>(l.createdAtMs > 0 ? l.createdAtMs : 1);
            s.updatedAtMs = static_cast<std::int64_t>(l.updatedAtMs > 0 ? l.updatedAtMs : s.createdAtMs);
            s.updatedBy = syncActorId_;
            s.deleted = false;
            listSyncs_[l.id] = std::move(s);
        }
    }
    for (const auto& item : items_) {
        if (!isHex64(item.contentHashHex)) continue;
        if (!item.favorite && item.listIds.empty()) continue;
        const std::int64_t baseTs = static_cast<std::int64_t>(item.createdAtMs > 0 ? item.createdAtMs : 1);
        auto& s = entrySyncs_[item.contentHashHex];
        if (s.contentHash.empty()) {
            s.contentHash = item.contentHashHex;
            s.favorite = item.favorite;
            s.favoriteUpdatedAtMs = item.favorite ? baseTs : 0;
            s.favoriteUpdatedBy = item.favorite ? syncActorId_ : "";
            s.title = item.customTitle;
            s.titleUpdatedAtMs = item.customTitle.empty() ? 0 : baseTs;
            s.titleUpdatedBy = item.customTitle.empty() ? "" : syncActorId_;
            s.lastUsedMs = baseTs;
        }
        for (const auto& lid : item.listIds) {
            auto it = std::find_if(s.memberships.begin(), s.memberships.end(),
                                   [&](const SyncedClipboardMembership& m) { return m.listID == lid; });
            if (it == s.memberships.end()) {
                s.memberships.push_back(SyncedClipboardMembership{lid, true, 0, baseTs, syncActorId_});
            }
        }
        std::sort(s.memberships.begin(), s.memberships.end(),
                  [](const SyncedClipboardMembership& a, const SyncedClipboardMembership& b) {
                      return a.listID < b.listID;
                  });
    }
}

bool ClipboardHistoryStore::toggleFavorite(const std::string& itemId, std::uint64_t nowEpochMs) {
    auto it = std::find_if(items_.begin(), items_.end(),
                           [&](const ClipboardHistoryItem& entry) { return entry.id == itemId; });
    if (it == items_.end()) return false;
    it->favorite = !it->favorite;
    recordFavoriteLocked(*it, it->favorite, nowEpochMs);
    ++revision_;
    save();
    return true;
}

bool ClipboardHistoryStore::deleteItem(const std::string& itemId, std::uint64_t nowEpochMs) {
    return deleteItems({itemId}, true, nowEpochMs) > 0;
}

std::size_t ClipboardHistoryStore::deleteItems(const std::vector<std::string>& itemIds,
                                               bool includeProtected, std::uint64_t nowEpochMs) {
    if (itemIds.empty()) return 0;
    std::set<std::string> targets(itemIds.begin(), itemIds.end());
    std::size_t removed = 0;
    for (auto it = items_.begin(); it != items_.end();) {
        if (!targets.contains(it->id)) {
            ++it;
            continue;
        }
        const bool isProtected = it->favorite || !it->listIds.empty();
        if (isProtected && !includeProtected) {
            ++it;
            continue;
        }
        if (isProtected || entrySyncs_.contains(it->contentHashHex)) {
            recordEntryDeletionLocked(*it, nowEpochMs);
        }
        removeBlobsFor(*it);
        it = items_.erase(it);
        ++removed;
    }
    if (removed > 0) {
        ++revision_;
        save();
    }
    return removed;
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
    const auto ts = nowEpochMs > 0 ? nowEpochMs : fallbackEpochMs();
    ClipboardList list;
    list.id = toHex(randomUuid());
    list.name = truncateUtf8(trimmed, 48);
    list.createdAtMs = ts;
    list.updatedAtMs = ts;
    list.position = static_cast<std::int64_t>(lists_.size());
    const auto id = list.id;
    lists_.push_back(list);
    recordListUpsertLocked(list, ts);
    ++revision_;
    save();
    return id;
}

std::string ClipboardHistoryStore::createListWithItem(const std::string& name,
                                                      const std::string& itemId,
                                                      std::uint64_t nowEpochMs) {
    auto trimmed = trimAscii(name);
    if (trimmed.empty()) return {};
    const auto ts = nowEpochMs > 0 ? nowEpochMs : fallbackEpochMs();
    ClipboardList list;
    list.id = toHex(randomUuid());
    list.name = truncateUtf8(trimmed, 48);
    list.createdAtMs = ts;
    list.updatedAtMs = ts;
    list.position = static_cast<std::int64_t>(lists_.size());
    const auto id = list.id;
    lists_.push_back(list);
    recordListUpsertLocked(list, ts);
    if (!itemId.empty()) {
        auto it = std::find_if(items_.begin(), items_.end(),
                               [&](const ClipboardHistoryItem& entry) { return entry.id == itemId; });
        if (it != items_.end() &&
            std::find(it->listIds.begin(), it->listIds.end(), id) == it->listIds.end()) {
            it->listIds.push_back(id);
            recordMembershipLocked(*it, id, true, 0, ts);
        }
    }
    ++revision_;
    save();
    return id;
}

bool ClipboardHistoryStore::renameList(const std::string& listId, const std::string& newName,
                                       std::uint64_t nowEpochMs) {
    auto trimmed = trimAscii(newName);
    if (trimmed.empty()) return false;
    auto it = std::find_if(lists_.begin(), lists_.end(),
                           [&](const ClipboardList& l) { return l.id == listId; });
    if (it == lists_.end()) return false;
    const auto ts = nowEpochMs > 0 ? nowEpochMs : fallbackEpochMs();
    it->name = truncateUtf8(trimmed, 48);
    it->updatedAtMs = ts;
    recordListUpsertLocked(*it, ts);
    ++revision_;
    save();
    return true;
}

bool ClipboardHistoryStore::deleteList(const std::string& listId, std::uint64_t nowEpochMs) {
    auto it = std::find_if(lists_.begin(), lists_.end(),
                           [&](const ClipboardList& l) { return l.id == listId; });
    if (it == lists_.end()) return false;
    recordListDeleteLocked(listId, nowEpochMs);
    lists_.erase(it);
    for (auto& item : items_) {
        item.listIds.erase(std::remove(item.listIds.begin(), item.listIds.end(), listId),
                           item.listIds.end());
    }
    ++revision_;
    save();
    return true;
}

bool ClipboardHistoryStore::toggleItemInList(const std::string& itemId, const std::string& listId,
                                             std::uint64_t nowEpochMs) {
    auto lit = std::find_if(lists_.begin(), lists_.end(),
                            [&](const ClipboardList& l) { return l.id == listId; });
    if (lit == lists_.end()) return false;
    auto it = std::find_if(items_.begin(), items_.end(),
                           [&](const ClipboardHistoryItem& entry) { return entry.id == itemId; });
    if (it == items_.end()) return false;
    auto found = std::find(it->listIds.begin(), it->listIds.end(), listId);
    bool present = false;
    std::int64_t pos = 0;
    if (found != it->listIds.end()) {
        it->listIds.erase(found);
        present = false;
    } else {
        for (const auto& other : items_) {
            if (std::find(other.listIds.begin(), other.listIds.end(), listId) != other.listIds.end()) {
                ++pos;
            }
        }
        it->listIds.push_back(listId);
        present = true;
    }
    recordMembershipLocked(*it, listId, present, pos, nowEpochMs);
    ++revision_;
    save();
    return true;
}

std::string ClipboardHistoryStore::collectionSyncDigest() {
    auto snapshot = exportCollectionSyncSnapshot(false);
    return snapshot.digest;
}

ClipboardCollectionSnapshot ClipboardHistoryStore::exportCollectionSyncSnapshot(bool includePayloads) {
    ensureBackfilledSyncMetadata();

    ClipboardCollectionSnapshot snapshot;
    std::set<std::string> activeListIds;
    for (const auto& [_, list] : listSyncs_) {
        snapshot.lists.push_back(list);
        if (!list.deleted) activeListIds.insert(list.id);
    }
    std::sort(snapshot.lists.begin(), snapshot.lists.end(),
              [](const SyncedClipboardList& a, const SyncedClipboardList& b) { return a.id < b.id; });

    std::map<std::string, const ClipboardHistoryItem*> itemsByHash;
    for (const auto& item : items_) {
        if (isHex64(item.contentHashHex)) itemsByHash[item.contentHashHex] = &item;
    }

    for (const auto& [hash, meta] : entrySyncs_) {
        SyncedClipboardEntry entry = meta;
        std::sort(entry.memberships.begin(), entry.memberships.end(),
                  [](const SyncedClipboardMembership& a, const SyncedClipboardMembership& b) {
                      return a.listID < b.listID;
                  });
        entry.formats.clear();
        entry.inlinePayloads.clear();

        bool isActive = entry.favorite;
        if (!isActive) {
            for (const auto& m : entry.memberships) {
                if (m.present && activeListIds.contains(m.listID)) {
                    isActive = true;
                    break;
                }
            }
        }
        if (isActive) {
            if (auto it = itemsByHash.find(hash); it != itemsByHash.end()) {
                const auto& item = *it->second;
                entry.lastUsedMs = std::max<std::int64_t>(entry.lastUsedMs,
                                                          static_cast<std::int64_t>(item.createdAtMs));
                if (auto formats = loadFormats(item.id); formats && !formats->empty()) {
                    std::size_t totalBytes = 0;
                    for (const auto& [type, bytes] : *formats) {
                        if (!isSyncableCollectionFormat(type)) continue;
                        if (bytes.size() > kClipboardCollectionsMaxBlobBytes) continue;
                        entry.formats.push_back(SyncedClipboardFormat{
                            type, static_cast<std::int64_t>(bytes.size()), toHex(sha256(bytes))});
                        totalBytes += bytes.size();
                    }
                    if (includePayloads && !entry.formats.empty() &&
                        totalBytes <= kClipboardCollectionsMaxInlineEntryBytes) {
                        for (const auto& f : entry.formats) {
                            entry.inlinePayloads[f.type] = base64Encode(formats->at(f.type));
                        }
                    }
                } else if (!item.expectedFormats.empty()) {
                    entry.formats = item.expectedFormats;
                }
            }
        }
        snapshot.entries.push_back(std::move(entry));
    }

    std::sort(snapshot.entries.begin(), snapshot.entries.end(),
              [](const SyncedClipboardEntry& a, const SyncedClipboardEntry& b) {
                  return a.contentHash < b.contentHash;
              });
    snapshot.digest = computeClipboardCollectionsDigest(snapshot.lists, snapshot.entries);
    return snapshot;
}

ClipboardCollectionSyncMessage ClipboardHistoryStore::buildCollectionSyncPage(
    const ClipboardCollectionSnapshot& snapshot, const std::string& round, std::int64_t cursor) {
    ClipboardCollectionSyncMessage msg;
    msg.kind = ClipboardCollectionMessageKind::page;
    msg.round = round;
    msg.cursor = cursor;
    msg.digest = snapshot.digest;
    if (cursor < 0 || static_cast<std::size_t>(cursor) > snapshot.entries.size()) {
        throw WireError("collection cursor out of range");
    }
    if (cursor == 0) {
        msg.lists = snapshot.lists;
    }
    const std::size_t start = static_cast<std::size_t>(cursor);
    if (start >= snapshot.entries.size()) {
        msg.nextCursor = cursor;
        msg.more = false;
        return msg;
    }
    const std::size_t remaining = snapshot.entries.size() - start;
    const std::size_t limit = std::min(remaining, kClipboardCollectionsMaxEntriesPerPage);
    std::vector<SyncedClipboardEntry> batch;
    for (std::size_t i = 0; i < limit; ++i) {
        auto candidateEntry = snapshot.entries[start + i];
        auto candidate = msg;
        candidate.entries = batch;
        candidate.entries.push_back(candidateEntry);
        candidate.nextCursor = static_cast<std::int64_t>(start + candidate.entries.size());
        candidate.more = (start + candidate.entries.size()) < snapshot.entries.size();
        try {
            auto encoded = encodeClipboardCollectionSyncMessage(candidate);
            if (encoded.size() <= kClipboardCollectionsMaxPageEncodedBytes) {
                batch.push_back(std::move(candidateEntry));
                continue;
            }
        } catch (...) {
        }
        if (batch.empty()) {
            candidateEntry.inlinePayloads.clear();
            batch.push_back(std::move(candidateEntry));
        }
        break;
    }
    msg.entries = std::move(batch);
    msg.nextCursor = static_cast<std::int64_t>(start + msg.entries.size());
    msg.more = static_cast<std::size_t>(msg.nextCursor) < snapshot.entries.size();
    return msg;
}

ClipboardCollectionMergeOutcome ClipboardHistoryStore::mergeCollectionSync(
    const std::vector<SyncedClipboardList>& remoteLists,
    const std::vector<SyncedClipboardEntry>& remoteEntries,
    const std::string& peerName, std::uint64_t nowEpochMs) {
    ensureBackfilledSyncMetadata();
    const auto now = nowEpochMs > 0 ? nowEpochMs : fallbackEpochMs();
    bool changed = false;

    // 1. Merge lists LWW
    for (const auto& remote : remoteLists) {
        auto it = listSyncs_.find(remote.id);
        if (it == listSyncs_.end()) {
            listSyncs_[remote.id] = remote;
            changed = true;
        } else if (isClipboardCollectionNewer(remote.updatedAtMs, remote.updatedBy,
                                              it->second.updatedAtMs, it->second.updatedBy)) {
            const auto created = (it->second.createdAtMs > 0 && remote.createdAtMs > 0)
                                     ? std::min(it->second.createdAtMs, remote.createdAtMs)
                                     : std::max(it->second.createdAtMs, remote.createdAtMs);
            it->second = remote;
            it->second.createdAtMs = created;
            changed = true;
        }
    }

    // Rebuild active lists_ vector deterministically from listSyncs_.
    std::set<std::string> activeLists;
    std::vector<ClipboardList> nextLists;
    for (const auto& [_, s] : listSyncs_) {
        if (s.deleted || s.name.empty()) continue;
        activeLists.insert(s.id);
        ClipboardList l;
        l.id = s.id;
        l.name = s.name;
        l.position = s.position;
        l.createdAtMs = static_cast<std::uint64_t>(std::max<std::int64_t>(0, s.createdAtMs));
        l.updatedAtMs = static_cast<std::uint64_t>(std::max<std::int64_t>(0, s.updatedAtMs));
        nextLists.push_back(std::move(l));
    }
    std::sort(nextLists.begin(), nextLists.end(), [](const ClipboardList& a, const ClipboardList& b) {
        if (a.position != b.position) return a.position < b.position;
        return a.id < b.id;
    });
    lists_ = std::move(nextLists);

    // 2. Merge entry sync metadata & inline payloads
    for (const auto& remote : remoteEntries) {
        if (!isHex64(remote.contentHash)) continue;
        auto [it, inserted] = entrySyncs_.try_emplace(remote.contentHash);
        auto& local = it->second;
        if (inserted) {
            local.contentHash = remote.contentHash;
            changed = true;
        }
        if (isClipboardCollectionNewer(remote.favoriteUpdatedAtMs, remote.favoriteUpdatedBy,
                                       local.favoriteUpdatedAtMs, local.favoriteUpdatedBy)) {
            local.favorite = remote.favorite;
            local.favoriteUpdatedAtMs = remote.favoriteUpdatedAtMs;
            local.favoriteUpdatedBy = remote.favoriteUpdatedBy;
            changed = true;
        }
        if (isClipboardCollectionNewer(remote.titleUpdatedAtMs, remote.titleUpdatedBy,
                                       local.titleUpdatedAtMs, local.titleUpdatedBy)) {
            local.title = remote.title;
            local.titleUpdatedAtMs = remote.titleUpdatedAtMs;
            local.titleUpdatedBy = remote.titleUpdatedBy;
            changed = true;
        }
        if (isClipboardCollectionNewer(remote.deletedAtMs, remote.deletedBy,
                                       local.deletedAtMs, local.deletedBy)) {
            local.deletedAtMs = remote.deletedAtMs;
            local.deletedBy = remote.deletedBy;
            changed = true;
        }
        local.lastUsedMs = std::max(local.lastUsedMs, remote.lastUsedMs);

        for (const auto& rm : remote.memberships) {
            auto mit = std::find_if(local.memberships.begin(), local.memberships.end(),
                                    [&](const SyncedClipboardMembership& m) { return m.listID == rm.listID; });
            if (mit == local.memberships.end()) {
                local.memberships.push_back(rm);
                changed = true;
            } else if (isClipboardCollectionNewer(rm.updatedAtMs, rm.updatedBy,
                                                  mit->updatedAtMs, mit->updatedBy)) {
                *mit = rm;
                changed = true;
            }
        }
        std::sort(local.memberships.begin(), local.memberships.end(),
                  [](const SyncedClipboardMembership& a, const SyncedClipboardMembership& b) {
                      return a.listID < b.listID;
                  });

        // Compute active memberships for this entry.
        std::vector<std::string> activeMemberListIds;
        for (const auto& m : local.memberships) {
            if (m.present && activeLists.contains(m.listID)) {
                activeMemberListIds.push_back(m.listID);
            }
        }
        const bool isActive = local.favorite || !activeMemberListIds.empty();

        auto itemIt = std::find_if(items_.begin(), items_.end(), [&](const ClipboardHistoryItem& item) {
            return item.contentHashHex == remote.contentHash;
        });

        if (isActive) {
            std::map<std::string, Bytes> decodedInline;
            for (const auto& f : remote.formats) {
                auto pit = remote.inlinePayloads.find(f.type);
                if (pit == remote.inlinePayloads.end()) continue;
                auto decoded = base64Decode(pit->second);
                if (!decoded) continue;
                if (static_cast<std::int64_t>(decoded->size()) != f.byteCount) continue;
                if (toHex(sha256(*decoded)) != f.sha256) continue;
                decodedInline[f.type] = std::move(*decoded);
            }

            if (itemIt == items_.end() && !remote.formats.empty()) {
                ClipboardHistoryItem item;
                item.id = toHex(randomUuid());
                item.contentHashHex = remote.contentHash;
                item.source = peerName.empty() ? "已配对设备" : peerName;
                item.isRemote = true;
                item.createdAtMs = remote.lastUsedMs > 0
                                       ? static_cast<std::uint64_t>(remote.lastUsedMs)
                                       : now;
                item.favorite = local.favorite;
                item.customTitle = local.title;
                item.listIds = activeMemberListIds;
                item.expectedFormats = remote.formats;

                if (!decodedInline.empty()) {
                    populateItemMetadataFromFormats(item, decodedInline);
                    persistItemFormats(item, decodedInline);
                } else {
                    std::uint64_t total = 0;
                    bool hasPng = false;
                    bool hasRich = false;
                    for (const auto& f : remote.formats) {
                        total += static_cast<std::uint64_t>(std::max<std::int64_t>(0, f.byteCount));
                        if (f.type == "public.png") hasPng = true;
                        if (f.type == "public.rtf" || f.type == "public.html") hasRich = true;
                    }
                    item.byteCount = total;
                    item.kind = hasPng ? "image" : (hasRich ? "rich" : "text");
                    item.formatLabel = hasPng ? "PNG 图片" : (hasRich ? "富文本" : "纯文本");
                    item.title = !local.title.empty() ? local.title : (hasPng ? "同步图片…" : "正在同步内容…");
                    item.preview = item.title;
                }
                items_.insert(items_.begin(), std::move(item));
                changed = true;
            } else if (itemIt != items_.end()) {
                if (!remote.formats.empty() && itemIt->expectedFormats.empty()) {
                    itemIt->expectedFormats = remote.formats;
                }
                if (!decodedInline.empty()) {
                    bool missingAny = false;
                    for (const auto& [type, _] : decodedInline) {
                        if (!itemHasLocalFormat(*itemIt, type)) {
                            missingAny = true;
                            break;
                        }
                    }
                    if (missingAny) {
                        persistItemFormats(*itemIt, decodedInline);
                        populateItemMetadataFromFormats(*itemIt, decodedInline);
                        changed = true;
                    }
                }
                if (itemIt->favorite != local.favorite) {
                    itemIt->favorite = local.favorite;
                    changed = true;
                }
                if (itemIt->customTitle != local.title) {
                    itemIt->customTitle = local.title;
                    changed = true;
                }
                if (itemIt->listIds != activeMemberListIds) {
                    itemIt->listIds = activeMemberListIds;
                    changed = true;
                }
            }
        } else if (itemIt != items_.end()) {
            const auto localCreated = static_cast<std::int64_t>(itemIt->createdAtMs);
            if (local.deletedAtMs > 0 && local.deletedAtMs >= localCreated) {
                removeBlobsFor(*itemIt);
                items_.erase(itemIt);
                changed = true;
            } else {
                if (itemIt->favorite) {
                    itemIt->favorite = false;
                    changed = true;
                }
                if (!itemIt->listIds.empty()) {
                    itemIt->listIds.clear();
                    changed = true;
                }
                if (itemIt->customTitle != local.title) {
                    itemIt->customTitle = local.title;
                    changed = true;
                }
            }
        }
    }

    // Re-sync every item's listIds against activeLists in case a list was newly added or deleted.
    for (auto& item : items_) {
        if (!isHex64(item.contentHashHex)) continue;
        auto sit = entrySyncs_.find(item.contentHashHex);
        if (sit == entrySyncs_.end()) {
            item.listIds.erase(
                std::remove_if(item.listIds.begin(), item.listIds.end(),
                               [&](const std::string& lid) { return !activeLists.contains(lid); }),
                item.listIds.end());
            continue;
        }
        std::vector<std::string> rebuilt;
        for (const auto& m : sit->second.memberships) {
            if (m.present && activeLists.contains(m.listID)) rebuilt.push_back(m.listID);
        }
        if (item.listIds != rebuilt) {
            item.listIds = std::move(rebuilt);
            changed = true;
        }
    }

    if (changed) {
        ++revision_;
        save();
    }
    return ClipboardCollectionMergeOutcome{changed, missingCollectionBlobs()};
}

std::vector<CollectionBlobTarget> ClipboardHistoryStore::missingCollectionBlobs() const {
    std::vector<CollectionBlobTarget> out;
    std::set<std::string> seen;
    for (const auto& item : items_) {
        if (!item.favorite && item.listIds.empty()) continue;
        if (!isHex64(item.contentHashHex)) continue;
        for (const auto& f : item.expectedFormats) {
            if (!isSyncableCollectionFormat(f.type)) continue;
            // Windows store persists utf8-plain-text, png, rtf, html.
            if (f.type == "public.tiff") continue;
            if (itemHasLocalFormat(item, f.type)) continue;
            const auto key = item.contentHashHex + "|" + f.type;
            if (!seen.insert(key).second) continue;
            out.push_back(CollectionBlobTarget{item.contentHashHex, f.type, f.byteCount, f.sha256});
        }
    }
    return out;
}

std::optional<ClipboardCollectionSyncMessage> ClipboardHistoryStore::readCollectionBlobChunk(
    const std::string& contentHash, const std::string& type, std::uint32_t offset,
    std::size_t maxLength) const {
    if (!isHex64(contentHash) || !isSyncableCollectionFormat(type)) return std::nullopt;
    if (maxLength == 0 || maxLength > kClipboardCollectionsMaxChunkBytes) return std::nullopt;
    auto it = std::find_if(items_.begin(), items_.end(), [&](const ClipboardHistoryItem& item) {
        return item.contentHashHex == contentHash && (item.favorite || !item.listIds.empty());
    });
    if (it == items_.end()) return std::nullopt;
    auto raw = loadItemFormatBytes(*it, type);
    if (!raw) return std::nullopt;
    if (offset > raw->size()) return std::nullopt;
    const auto len = std::min<std::size_t>(maxLength, raw->size() - offset);

    ClipboardCollectionSyncMessage msg;
    msg.kind = ClipboardCollectionMessageKind::blobChunk;
    msg.contentHash = contentHash;
    msg.type = type;
    msg.offset = offset;
    msg.totalBytes = static_cast<std::int64_t>(raw->size());
    msg.sha256 = toHex(sha256(*raw));
    msg.data.assign(raw->begin() + offset, raw->begin() + offset + len);
    msg.finalChunk = (offset + len) == raw->size();
    return msg;
}

bool ClipboardHistoryStore::commitCollectionBlob(const std::string& contentHash,
                                                 const std::string& type,
                                                 const std::string& expectedSha256,
                                                 const Bytes& bytes) {
    if (!isHex64(contentHash) || !isHex64(expectedSha256) || !isSyncableCollectionFormat(type))
        return false;
    if (bytes.size() > kClipboardCollectionsMaxBlobBytes) return false;
    if (toHex(sha256(bytes)) != expectedSha256) return false;

    auto it = std::find_if(items_.begin(), items_.end(), [&](const ClipboardHistoryItem& item) {
        return item.contentHashHex == contentHash;
    });
    if (it == items_.end()) return false;

    std::map<std::string, Bytes> existingFormats;
    if (auto loaded = loadFormats(it->id)) existingFormats = std::move(*loaded);
    existingFormats[type] = bytes;
    persistItemFormats(*it, existingFormats);
    populateItemMetadataFromFormats(*it, existingFormats);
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
        obj["title"] = Json(item.customTitle.empty() ? item.title : item.customTitle);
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
