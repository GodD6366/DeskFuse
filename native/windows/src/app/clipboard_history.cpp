#include "app/clipboard_history.hpp"

#include <algorithm>
#include <array>
#include <cctype>
#include <chrono>
#include <cstring>
#include <fstream>
#include <memory>
#include <set>

#include <openssl/evp.h>

#include "common/crypto.hpp"

namespace dfw {
namespace {

constexpr std::size_t kMaxUnprotectedItems = 500;
constexpr std::size_t kMaxBlobBytes = kClipboardHistoryMaxBlobBytes;
constexpr std::uint64_t kImageSemanticDedupeWindowMs = 10'000;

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

std::optional<std::pair<std::uint64_t, std::string>> hashBlobFileStreaming(
    const std::filesystem::path& path, std::size_t limit) {
    std::error_code ec;
    const auto sz = std::filesystem::file_size(path, ec);
    if (ec || sz > limit) return std::nullopt;
    std::ifstream in(path, std::ios::binary);
    if (!in) return std::nullopt;
    using MdCtx = std::unique_ptr<EVP_MD_CTX, decltype(&EVP_MD_CTX_free)>;
    MdCtx ctx(EVP_MD_CTX_new(), EVP_MD_CTX_free);
    if (!ctx || EVP_DigestInit_ex(ctx.get(), EVP_sha256(), nullptr) != 1) return std::nullopt;
    std::array<char, 64 * 1024> buf;
    std::uint64_t total = 0;
    while (total < sz) {
        const auto want = static_cast<std::streamsize>(
            std::min<std::uint64_t>(buf.size(), sz - total));
        in.read(buf.data(), want);
        const auto got = in.gcount();
        if (got <= 0) return std::nullopt;
        if (EVP_DigestUpdate(ctx.get(), buf.data(), static_cast<std::size_t>(got)) != 1)
            return std::nullopt;
        total += static_cast<std::uint64_t>(got);
    }
    std::array<std::uint8_t, 32> digest{};
    unsigned int outLen = 0;
    if (EVP_DigestFinal_ex(ctx.get(), digest.data(), &outLen) != 1 || outLen != digest.size())
        return std::nullopt;
    return std::make_pair(total, toHex(digest));
}

std::size_t estimateJsonEscapedStringBytes(const std::string& s) {
    std::size_t bytes = 2;  // quotes
    for (unsigned char c : s) {
        if (c == '"' || c == '\\' || c == '\b' || c == '\f' || c == '\n' || c == '\r' || c == '\t') {
            bytes += 2;
        } else if (c < 0x20) {
            bytes += 6;
        } else {
            ++bytes;
        }
    }
    return bytes;
}

std::size_t estimateSyncedEntryJsonBytes(const SyncedClipboardEntry& e) {
    // Fixed JSON keys, numbers (int64 up to 20 chars), booleans, punctuation.
    std::size_t bytes = 320;
    bytes += estimateJsonEscapedStringBytes(e.contentHash);
    bytes += estimateJsonEscapedStringBytes(e.title);
    bytes += estimateJsonEscapedStringBytes(e.titleUpdatedBy);
    bytes += estimateJsonEscapedStringBytes(e.favoriteUpdatedBy);
    bytes += estimateJsonEscapedStringBytes(e.deletedBy);
    bytes += estimateJsonEscapedStringBytes(e.sourceAppID);
    for (const auto& m : e.memberships) {
        bytes += 120 + estimateJsonEscapedStringBytes(m.listID) +
                 estimateJsonEscapedStringBytes(m.updatedBy);
    }
    for (const auto& f : e.formats) {
        bytes += 80 + estimateJsonEscapedStringBytes(f.type) +
                 estimateJsonEscapedStringBytes(f.sha256);
    }
    for (const auto& [k, v] : e.inlinePayloads) {
        bytes += 8 + estimateJsonEscapedStringBytes(k) + v.size();
    }
    return bytes;
}

}  // namespace

ClipboardHistoryStore::ClipboardHistoryStore(std::string dataDirectory)
    : directory_(std::move(dataDirectory)) {
    openDatabase();
}

ClipboardHistoryStore::~ClipboardHistoryStore() {
    if (database_) sqlite3_close(database_);
}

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

std::filesystem::path ClipboardHistoryStore::databasePath() const {
    return historyDir() / "history.sqlite";
}

bool ClipboardHistoryStore::openDatabase() {
    if (database_) return true;
    std::error_code ec;
    std::filesystem::create_directories(historyDir(), ec);
    if (ec) return false;
    const auto path = pathToUtf8(databasePath());
    if (sqlite3_open_v2(path.c_str(), &database_, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
                        nullptr) != SQLITE_OK) {
        if (database_) sqlite3_close(database_);
        database_ = nullptr;
        return false;
    }
    sqlite3_busy_timeout(database_, 2000);
    return initializeDatabase();
}

bool ClipboardHistoryStore::initializeDatabase() {
    if (!database_) return false;
    const char* schema = R"sql(
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        PRAGMA foreign_keys=ON;
        PRAGMA busy_timeout=2000;
        CREATE TABLE IF NOT EXISTS metadata (
            key TEXT PRIMARY KEY,
            value INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS items (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            title TEXT NOT NULL,
            custom_title TEXT NOT NULL,
            preview TEXT NOT NULL,
            format_label TEXT NOT NULL,
            source TEXT NOT NULL,
            is_remote INTEGER NOT NULL,
            byte_count INTEGER NOT NULL,
            created_at_ms INTEGER NOT NULL,
            favorite INTEGER NOT NULL,
            content_hash TEXT NOT NULL,
            text_blob_file TEXT NOT NULL,
            image_blob_file TEXT NOT NULL,
            rtf_blob_file TEXT NOT NULL,
            html_blob_file TEXT NOT NULL,
            image_width INTEGER NOT NULL,
            image_height INTEGER NOT NULL,
            sort_order INTEGER NOT NULL
        );
        CREATE UNIQUE INDEX IF NOT EXISTS items_content_hash ON items(content_hash);
        CREATE INDEX IF NOT EXISTS items_order ON items(sort_order);
        CREATE TABLE IF NOT EXISTS lists (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            created_at_ms INTEGER NOT NULL,
            position INTEGER NOT NULL,
            updated_at_ms INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS item_lists (
            item_id TEXT NOT NULL REFERENCES items(id) ON DELETE CASCADE,
            list_id TEXT NOT NULL REFERENCES lists(id) ON DELETE CASCADE,
            position INTEGER NOT NULL,
            PRIMARY KEY(item_id, list_id)
        );
        CREATE INDEX IF NOT EXISTS item_lists_list ON item_lists(list_id, position, item_id);
        CREATE TABLE IF NOT EXISTS expected_formats (
            item_id TEXT NOT NULL REFERENCES items(id) ON DELETE CASCADE,
            type TEXT NOT NULL,
            byte_count INTEGER NOT NULL,
            sha256 TEXT NOT NULL,
            PRIMARY KEY(item_id, type)
        );
        CREATE TABLE IF NOT EXISTS list_syncs (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            position INTEGER NOT NULL,
            created_at_ms INTEGER NOT NULL,
            updated_at_ms INTEGER NOT NULL,
            updated_by TEXT NOT NULL,
            deleted INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS entry_syncs (
            content_hash TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            title_updated_at_ms INTEGER NOT NULL,
            title_updated_by TEXT NOT NULL,
            favorite INTEGER NOT NULL,
            favorite_updated_at_ms INTEGER NOT NULL,
            favorite_updated_by TEXT NOT NULL,
            deleted_at_ms INTEGER NOT NULL,
            deleted_by TEXT NOT NULL,
            last_used_ms INTEGER NOT NULL,
            source_app_id TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS entry_memberships (
            content_hash TEXT NOT NULL REFERENCES entry_syncs(content_hash) ON DELETE CASCADE,
            list_id TEXT NOT NULL,
            present INTEGER NOT NULL,
            position INTEGER NOT NULL,
            updated_at_ms INTEGER NOT NULL,
            updated_by TEXT NOT NULL,
            PRIMARY KEY(content_hash, list_id)
        );
    )sql";
    return sqlite3_exec(database_, schema, nullptr, nullptr, nullptr) == SQLITE_OK;
}

bool ClipboardHistoryStore::loadDatabase() {
    if (!database_) return false;
    auto text = [](sqlite3_stmt* statement, int column) -> std::string {
        const auto* value = sqlite3_column_text(statement, column);
        const auto length = sqlite3_column_bytes(statement, column);
        return value && length > 0 ? std::string(reinterpret_cast<const char*>(value), length) : std::string();
    };
    auto integer = [](sqlite3_stmt* statement, int column) -> std::int64_t {
        return sqlite3_column_int64(statement, column);
    };
    auto prepare = [&](const char* sql, sqlite3_stmt** statement) {
        return sqlite3_prepare_v2(database_, sql, -1, statement, nullptr) == SQLITE_OK;
    };
    auto step = [](sqlite3_stmt* statement) { return sqlite3_step(statement) == SQLITE_ROW; };

    items_.clear();
    lists_.clear();
    listSyncs_.clear();
    entrySyncs_.clear();
    cachedCollectionDigest_.clear();
    cachedMissingBlobs_.clear();
    cachedDigestCollectionRevision_ = UINT64_MAX;
    cachedMissingBlobsRevision_ = UINT64_MAX;
    blobMetaCache_.clear();

    sqlite3_stmt* statement = nullptr;
    if (!prepare("SELECT id,kind,title,custom_title,preview,format_label,source,is_remote,"
                 "byte_count,created_at_ms,favorite,content_hash,text_blob_file,image_blob_file,"
                 "rtf_blob_file,html_blob_file,image_width,image_height FROM items ORDER BY sort_order,id",
                 &statement)) return false;
    while (step(statement)) {
        ClipboardHistoryItem item;
        item.id = text(statement, 0);
        item.kind = text(statement, 1);
        item.title = text(statement, 2);
        item.customTitle = text(statement, 3);
        item.preview = text(statement, 4);
        item.formatLabel = text(statement, 5);
        item.source = text(statement, 6);
        item.isRemote = integer(statement, 7) != 0;
        item.byteCount = static_cast<std::uint64_t>(std::max<std::int64_t>(0, integer(statement, 8)));
        item.createdAtMs = static_cast<std::uint64_t>(std::max<std::int64_t>(0, integer(statement, 9)));
        item.favorite = integer(statement, 10) != 0;
        item.contentHashHex = text(statement, 11);
        item.textBlobFile = text(statement, 12);
        item.imageBlobFile = text(statement, 13);
        item.rtfBlobFile = text(statement, 14);
        item.htmlBlobFile = text(statement, 15);
        item.imageWidth = static_cast<std::uint32_t>(std::max<std::int64_t>(0, integer(statement, 16)));
        item.imageHeight = static_cast<std::uint32_t>(std::max<std::int64_t>(0, integer(statement, 17)));
        items_.push_back(std::move(item));
    }
    sqlite3_finalize(statement);

    if (!prepare("SELECT id,name,created_at_ms,position,updated_at_ms FROM lists ORDER BY position,id",
                 &statement)) return false;
    while (step(statement)) {
        ClipboardList list;
        list.id = text(statement, 0);
        list.name = text(statement, 1);
        list.createdAtMs = static_cast<std::uint64_t>(std::max<std::int64_t>(0, integer(statement, 2)));
        list.position = integer(statement, 3);
        list.updatedAtMs = static_cast<std::uint64_t>(std::max<std::int64_t>(0, integer(statement, 4)));
        lists_.push_back(std::move(list));
    }
    sqlite3_finalize(statement);

    std::map<std::string, ClipboardHistoryItem*> itemsByID;
    for (auto& item : items_) itemsByID[item.id] = &item;
    if (!prepare("SELECT item_id,list_id FROM item_lists ORDER BY item_id,position,list_id", &statement)) return false;
    while (step(statement)) {
        auto item = itemsByID.find(text(statement, 0));
        if (item != itemsByID.end()) item->second->listIds.push_back(text(statement, 1));
    }
    sqlite3_finalize(statement);

    if (!prepare("SELECT item_id,type,byte_count,sha256 FROM expected_formats ORDER BY item_id,type",
                 &statement)) return false;
    while (step(statement)) {
        auto item = itemsByID.find(text(statement, 0));
        if (item == itemsByID.end()) continue;
        item->second->expectedFormats.push_back(SyncedClipboardFormat{
            text(statement, 1), static_cast<std::int64_t>(std::max<std::int64_t>(0, integer(statement, 2))),
            text(statement, 3)});
    }
    sqlite3_finalize(statement);

    if (!prepare("SELECT id,name,position,created_at_ms,updated_at_ms,updated_by,deleted FROM list_syncs ORDER BY id",
                 &statement)) return false;
    while (step(statement)) {
        SyncedClipboardList list;
        list.id = text(statement, 0);
        list.name = text(statement, 1);
        list.position = integer(statement, 2);
        list.createdAtMs = integer(statement, 3);
        list.updatedAtMs = integer(statement, 4);
        list.updatedBy = text(statement, 5);
        list.deleted = integer(statement, 6) != 0;
        listSyncs_[list.id] = std::move(list);
    }
    sqlite3_finalize(statement);

    if (!prepare("SELECT content_hash,title,title_updated_at_ms,title_updated_by,favorite,"
                 "favorite_updated_at_ms,favorite_updated_by,deleted_at_ms,deleted_by,last_used_ms,source_app_id "
                 "FROM entry_syncs ORDER BY content_hash", &statement)) return false;
    while (step(statement)) {
        SyncedClipboardEntry entry;
        entry.contentHash = text(statement, 0);
        entry.title = text(statement, 1);
        entry.titleUpdatedAtMs = integer(statement, 2);
        entry.titleUpdatedBy = text(statement, 3);
        entry.favorite = integer(statement, 4) != 0;
        entry.favoriteUpdatedAtMs = integer(statement, 5);
        entry.favoriteUpdatedBy = text(statement, 6);
        entry.deletedAtMs = integer(statement, 7);
        entry.deletedBy = text(statement, 8);
        entry.lastUsedMs = integer(statement, 9);
        entry.sourceAppID = text(statement, 10);
        entrySyncs_[entry.contentHash] = std::move(entry);
    }
    sqlite3_finalize(statement);

    if (!prepare("SELECT content_hash,list_id,present,position,updated_at_ms,updated_by "
                 "FROM entry_memberships ORDER BY content_hash,list_id", &statement)) return false;
    while (step(statement)) {
        auto entry = entrySyncs_.find(text(statement, 0));
        if (entry == entrySyncs_.end()) continue;
        entry->second.memberships.push_back(SyncedClipboardMembership{
            text(statement, 1), integer(statement, 2) != 0, integer(statement, 3),
            integer(statement, 4), text(statement, 5)});
    }
    sqlite3_finalize(statement);

    revision_ = 1;
    collectionRevision_ = 1;
    if (prepare("SELECT key,value FROM metadata", &statement)) {
        while (step(statement)) {
            const auto key = text(statement, 0);
            if (key == "revision") revision_ = static_cast<std::uint64_t>(std::max<std::int64_t>(1, integer(statement, 1)));
            if (key == "collection_revision") collectionRevision_ = static_cast<std::uint64_t>(std::max<std::int64_t>(1, integer(statement, 1)));
        }
        sqlite3_finalize(statement);
    }
    syncMetadataBackfilled_ = true;
    return true;
}

bool ClipboardHistoryStore::saveDatabase() const {
    if (!database_) return false;
    auto exec = [&](const char* sql) { return sqlite3_exec(database_, sql, nullptr, nullptr, nullptr) == SQLITE_OK; };
    if (!exec("BEGIN IMMEDIATE; DELETE FROM item_lists; DELETE FROM expected_formats; DELETE FROM entry_memberships; "
              "DELETE FROM items; DELETE FROM lists; DELETE FROM list_syncs; DELETE FROM entry_syncs;")) {
        sqlite3_exec(database_, "ROLLBACK", nullptr, nullptr, nullptr);
        return false;
    }
    auto bindText = [](sqlite3_stmt* statement, int index, const std::string& value) {
        return sqlite3_bind_text(statement, index, value.data(), static_cast<int>(value.size()), SQLITE_TRANSIENT) == SQLITE_OK;
    };
    auto bindInteger = [](sqlite3_stmt* statement, int index, std::int64_t value) {
        return sqlite3_bind_int64(statement, index, value) == SQLITE_OK;
    };
    auto insert = [&](const char* sql, const auto& bind) {
        sqlite3_stmt* statement = nullptr;
        if (sqlite3_prepare_v2(database_, sql, -1, &statement, nullptr) != SQLITE_OK) {
            return false;
        }
        const bool bound = bind(statement);
        const bool done = bound && sqlite3_step(statement) == SQLITE_DONE;
        sqlite3_finalize(statement);
        return done;
    };
    bool ok = true;
    for (std::size_t index = 0; ok && index < items_.size(); ++index) {
        const auto& item = items_[index];
        ok = insert("INSERT INTO items VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", [&](sqlite3_stmt* s) {
            return bindText(s, 1, item.id) && bindText(s, 2, item.kind) && bindText(s, 3, item.title) &&
                   bindText(s, 4, item.customTitle) && bindText(s, 5, item.preview) && bindText(s, 6, item.formatLabel) &&
                   bindText(s, 7, item.source) && bindInteger(s, 8, item.isRemote) && bindInteger(s, 9, item.byteCount) &&
                   bindInteger(s, 10, item.createdAtMs) && bindInteger(s, 11, item.favorite) && bindText(s, 12, item.contentHashHex) &&
                   bindText(s, 13, item.textBlobFile) && bindText(s, 14, item.imageBlobFile) && bindText(s, 15, item.rtfBlobFile) &&
                   bindText(s, 16, item.htmlBlobFile) && bindInteger(s, 17, item.imageWidth) && bindInteger(s, 18, item.imageHeight) &&
                   bindInteger(s, 19, static_cast<std::int64_t>(index));
        });
        for (const auto& format : item.expectedFormats) {
            ok = ok && insert("INSERT INTO expected_formats(item_id,type,byte_count,sha256) VALUES(?,?,?,?)", [&](sqlite3_stmt* s) {
                return bindText(s, 1, item.id) && bindText(s, 2, format.type) && bindInteger(s, 3, format.byteCount) && bindText(s, 4, format.sha256);
            });
        }
    }
    for (std::size_t index = 0; ok && index < lists_.size(); ++index) {
        const auto& list = lists_[index];
        ok = insert("INSERT INTO lists VALUES(?,?,?,?,?)", [&](sqlite3_stmt* s) {
            return bindText(s, 1, list.id) && bindText(s, 2, list.name) && bindInteger(s, 3, list.createdAtMs) &&
                   bindInteger(s, 4, list.position) && bindInteger(s, 5, list.updatedAtMs);
        });
    }
    for (const auto& item : items_) {
        if (!ok) break;
        for (std::size_t position = 0; position < item.listIds.size(); ++position) {
            const auto& listID = item.listIds[position];
            ok = insert("INSERT INTO item_lists(item_id,list_id,position) VALUES(?,?,?)", [&](sqlite3_stmt* s) {
                return bindText(s, 1, item.id) && bindText(s, 2, listID) &&
                       bindInteger(s, 3, static_cast<std::int64_t>(position));
            });
            if (!ok) break;
        }
    }
    for (const auto& [_, list] : listSyncs_) {
        if (!ok) break;
        ok = insert("INSERT INTO list_syncs VALUES(?,?,?,?,?,?,?)", [&](sqlite3_stmt* s) {
            return bindText(s, 1, list.id) && bindText(s, 2, list.name) && bindInteger(s, 3, list.position) &&
                   bindInteger(s, 4, list.createdAtMs) && bindInteger(s, 5, list.updatedAtMs) && bindText(s, 6, list.updatedBy) &&
                   bindInteger(s, 7, list.deleted);
        });
    }
    for (const auto& [_, entry] : entrySyncs_) {
        if (!ok) break;
        ok = insert("INSERT INTO entry_syncs VALUES(?,?,?,?,?,?,?,?,?,?,?)", [&](sqlite3_stmt* s) {
            return bindText(s, 1, entry.contentHash) && bindText(s, 2, entry.title) && bindInteger(s, 3, entry.titleUpdatedAtMs) &&
                   bindText(s, 4, entry.titleUpdatedBy) && bindInteger(s, 5, entry.favorite) && bindInteger(s, 6, entry.favoriteUpdatedAtMs) &&
                   bindText(s, 7, entry.favoriteUpdatedBy) && bindInteger(s, 8, entry.deletedAtMs) && bindText(s, 9, entry.deletedBy) &&
                   bindInteger(s, 10, entry.lastUsedMs) && bindText(s, 11, entry.sourceAppID);
        });
        for (const auto& membership : entry.memberships) {
            if (!ok) break;
            ok = insert("INSERT INTO entry_memberships VALUES(?,?,?,?,?,?)", [&](sqlite3_stmt* s) {
                return bindText(s, 1, entry.contentHash) && bindText(s, 2, membership.listID) && bindInteger(s, 3, membership.present) &&
                       bindInteger(s, 4, membership.position) && bindInteger(s, 5, membership.updatedAtMs) && bindText(s, 6, membership.updatedBy);
            });
        }
    }
    if (ok) {
        ok = insert("INSERT OR REPLACE INTO metadata(key,value) VALUES('revision',?)", [&](sqlite3_stmt* s) {
            return bindInteger(s, 1, revision_);
        });
    }
    if (ok) {
        ok = insert("INSERT OR REPLACE INTO metadata(key,value) VALUES('collection_revision',?)", [&](sqlite3_stmt* s) {
            return bindInteger(s, 1, collectionRevision_);
        });
    }
    if (ok) {
        ok = insert("INSERT OR REPLACE INTO metadata(key,value) VALUES('legacy_imported',1)", [&](sqlite3_stmt*) { return true; });
    }
    if (!ok || !exec("COMMIT")) {
        sqlite3_exec(database_, "ROLLBACK", nullptr, nullptr, nullptr);
        return false;
    }
    return true;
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
    syncMetadataBackfilled_ = false;
    cachedCollectionDigest_.clear();
    cachedDigestCollectionRevision_ = UINT64_MAX;
    cachedMissingBlobs_.clear();
    cachedMissingBlobsRevision_ = UINT64_MAX;
    blobMetaCache_.clear();
    std::error_code ec;
    const auto path = indexPath();
    if (openDatabase()) {
        bool legacyImported = false;
        sqlite3_stmt* marker = nullptr;
        if (sqlite3_prepare_v2(database_,
                               "SELECT value FROM metadata WHERE key='legacy_imported'",
                               -1, &marker, nullptr) == SQLITE_OK) {
            legacyImported = sqlite3_step(marker) == SQLITE_ROW;
            sqlite3_finalize(marker);
        }
        if (legacyImported || !std::filesystem::exists(path, ec)) {
            if (loadDatabase()) {
                if (!legacyImported) saveDatabase();
                return;
            }
        }
    }
    if (!std::filesystem::exists(path, ec)) {
        syncMetadataBackfilled_ = true;
        ++collectionRevision_;
        ++revision_;
        save();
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
    if (schema < 2) {
        for (auto& item : items_) {
            if (auto formats = loadFormats(item.id); formats && !formats->empty()) {
                const auto updatedHash = toHex(canonicalHash(*formats));
                if (updatedHash != item.contentHashHex) {
                    item.contentHashHex = updatedHash;
                }
            }
        }
    }
    ensureBackfilledSyncMetadata();
    ++collectionRevision_;
    ++revision_;
    save();
}

void ClipboardHistoryStore::save() const {
    (void)saveDatabase();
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
    for (const auto& type : {"public.utf8-plain-text", "public.png", "public.rtf", "public.html"}) {
        if (auto it = usable.find(type); it != usable.end()) {
            persistSingleItemFormat(item, type, it->second);
        }
    }
}

bool ClipboardHistoryStore::persistSingleItemFormat(
    ClipboardHistoryItem& item, const std::string& type, const Bytes& bytes,
    const std::optional<std::string>& knownSha256Hex) const {
    const auto blobs = blobsDir();
    std::string* field = nullptr;
    std::string ext;
    if (type == "public.utf8-plain-text") {
        field = &item.textBlobFile;
        ext = ".txt";
    } else if (type == "public.png") {
        field = &item.imageBlobFile;
        ext = ".png";
    } else if (type == "public.rtf") {
        field = &item.rtfBlobFile;
        ext = ".rtf";
    } else if (type == "public.html") {
        field = &item.htmlBlobFile;
        ext = ".html";
    } else {
        return false;
    }
    const auto filename = item.id + ext;
    if (!writeBlobFile(blobs / filename, bytes)) {
        field->clear();
        blobMetaCache_.erase(filename);
        return false;
    }
    *field = filename;
    if (knownSha256Hex && !knownSha256Hex->empty()) {
        blobMetaCache_[filename] = BlobMeta{static_cast<std::uint64_t>(bytes.size()), *knownSha256Hex};
    } else {
        blobMetaCache_.erase(filename);
    }
    return true;
}

std::string ClipboardHistoryStore::itemFormatBlobFilename(const ClipboardHistoryItem& item,
                                                          const std::string& type) const {
    if (type == "public.utf8-plain-text") return item.textBlobFile;
    if (type == "public.png") return item.imageBlobFile;
    if (type == "public.rtf") return item.rtfBlobFile;
    if (type == "public.html") return item.htmlBlobFile;
    return {};
}

std::optional<ClipboardHistoryStore::BlobMeta> ClipboardHistoryStore::getBlobMeta(
    const std::string& filename) const {
    if (filename.empty()) return std::nullopt;
    if (auto it = blobMetaCache_.find(filename); it != blobMetaCache_.end()) {
        return it->second;
    }
    auto hashed = hashBlobFileStreaming(blobsDir() / filename, kMaxBlobBytes);
    if (!hashed) return std::nullopt;
    BlobMeta meta{hashed->first, std::move(hashed->second)};
    blobMetaCache_[filename] = meta;
    return meta;
}

bool ClipboardHistoryStore::itemHasLocalFormat(const ClipboardHistoryItem& item,
                                               const std::string& type) const {
    const auto filename = itemFormatBlobFilename(item, type);
    if (filename.empty()) return false;
    std::error_code ec;
    return std::filesystem::exists(blobsDir() / filename, ec);
}

std::optional<Bytes> ClipboardHistoryStore::loadItemFormatBytes(const ClipboardHistoryItem& item,
                                                                const std::string& type) const {
    const auto filename = itemFormatBlobFilename(item, type);
    if (filename.empty()) return std::nullopt;
    return readBlobFile(blobsDir() / filename, kMaxBlobBytes);
}

std::optional<std::string> ClipboardHistoryStore::record(const std::map<std::string, Bytes>& formats,
                                                         const std::string& source, bool isRemote,
                                                         std::uint64_t nowEpochMs,
                                                         const std::string& imageSemanticKey) {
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

    // A screenshot that crosses devices is re-encoded (DIB <-> PNG) on every
    // hop, so its raw content hash changes while the pixels do not. Reuse the
    // recent visual item instead of adding another identical-looking card.
    if (hasImage && !imageSemanticKey.empty()) {
        for (auto it = items_.begin(); it != items_.end(); ++it) {
            if (it->imageSemanticKey != imageSemanticKey) continue;
            if (nowEpochMs < it->createdAtMs ||
                nowEpochMs - it->createdAtMs > kImageSemanticDedupeWindowMs) continue;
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
            if (!imageSemanticKey.empty()) existing.imageSemanticKey = imageSemanticKey;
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
    item.imageSemanticKey = hasImage ? imageSemanticKey : std::string{};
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
    if (syncMetadataBackfilled_) return;
    bool backfilled = false;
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
            backfilled = true;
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
            backfilled = true;
        }
        for (const auto& lid : item.listIds) {
            auto it = std::find_if(s.memberships.begin(), s.memberships.end(),
                                   [&](const SyncedClipboardMembership& m) { return m.listID == lid; });
            if (it == s.memberships.end()) {
                s.memberships.push_back(SyncedClipboardMembership{lid, true, 0, baseTs, syncActorId_});
                backfilled = true;
            }
        }
        std::sort(s.memberships.begin(), s.memberships.end(),
                  [](const SyncedClipboardMembership& a, const SyncedClipboardMembership& b) {
                      return a.listID < b.listID;
                  });
    }
    syncMetadataBackfilled_ = true;
    if (backfilled) ++collectionRevision_;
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

std::size_t ClipboardHistoryStore::clearRecent(std::uint64_t sinceEpochMs,
                                                std::uint64_t nowEpochMs) {
    if (sinceEpochMs == 0) return 0;
    const auto now = nowEpochMs > 0 ? nowEpochMs : fallbackEpochMs();
    std::size_t removed = 0;
    for (auto it = items_.begin(); it != items_.end();) {
        if (it->createdAtMs < sinceEpochMs || it->favorite || !it->customTitle.empty() ||
            !it->listIds.empty() || entrySyncs_.contains(it->contentHashHex)) {
            ++it;
            continue;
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
    ensureBackfilledSyncMetadata();
    if (cachedDigestCollectionRevision_ == collectionRevision_ && !cachedCollectionDigest_.empty()) {
        return cachedCollectionDigest_;
    }
    std::vector<SyncedClipboardList> lists;
    lists.reserve(listSyncs_.size());
    for (const auto& [_, list] : listSyncs_) lists.push_back(list);
    std::vector<SyncedClipboardEntry> entries;
    entries.reserve(entrySyncs_.size());
    for (const auto& [_, meta] : entrySyncs_) entries.push_back(meta);
    cachedCollectionDigest_ = computeClipboardCollectionsDigest(lists, entries);
    cachedDigestCollectionRevision_ = collectionRevision_;
    return cachedCollectionDigest_;
}

ClipboardCollectionSnapshot ClipboardHistoryStore::exportCollectionSyncSnapshot(bool includePayloads) {
    ensureBackfilledSyncMetadata();

    ClipboardCollectionSnapshot snapshot;
    std::set<std::string> activeListIds;
    snapshot.lists.reserve(listSyncs_.size());
    for (const auto& [_, list] : listSyncs_) {
        snapshot.lists.push_back(list);
        if (!list.deleted) activeListIds.insert(list.id);
    }

    std::map<std::string, const ClipboardHistoryItem*> itemsByHash;
    for (const auto& item : items_) {
        if (isHex64(item.contentHashHex)) itemsByHash[item.contentHashHex] = &item;
    }

    snapshot.entries.reserve(entrySyncs_.size());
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
                std::size_t totalBytes = 0;
                for (const auto& type : {"public.html", "public.png", "public.rtf", "public.utf8-plain-text"}) {
                    if (!isSyncableCollectionFormat(type)) continue;
                    const auto filename = itemFormatBlobFilename(item, type);
                    if (filename.empty()) continue;
                    auto blobMeta = getBlobMeta(filename);
                    if (!blobMeta) continue;
                    if (blobMeta->byteCount > kClipboardCollectionsMaxBlobBytes) continue;
                    entry.formats.push_back(SyncedClipboardFormat{
                        type, static_cast<std::int64_t>(blobMeta->byteCount), blobMeta->sha256Hex});
                    totalBytes += static_cast<std::size_t>(blobMeta->byteCount);
                }
                if (entry.formats.empty() && !item.expectedFormats.empty()) {
                    entry.formats = item.expectedFormats;
                } else if (includePayloads && !entry.formats.empty() &&
                           totalBytes <= kClipboardCollectionsMaxInlineEntryBytes) {
                    for (const auto& f : entry.formats) {
                        if (auto bytes = loadItemFormatBytes(item, f.type)) {
                            entry.inlinePayloads[f.type] = base64Encode(*bytes);
                        }
                    }
                }
            }
        }
        snapshot.entries.push_back(std::move(entry));
    }

    snapshot.digest = collectionSyncDigest();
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

    msg.nextCursor = static_cast<std::int64_t>(start);
    msg.more = true;
    std::size_t estimatedBytes = 0;
    try {
        estimatedBytes = encodeClipboardCollectionSyncMessage(msg).size() + 32;
    } catch (...) {
        estimatedBytes = 512;
    }

    std::vector<SyncedClipboardEntry> batch;
    batch.reserve(limit);
    for (std::size_t i = 0; i < limit; ++i) {
        const auto& candidateEntry = snapshot.entries[start + i];
        const auto entryBytes = estimateSyncedEntryJsonBytes(candidateEntry) + 1;
        if (!batch.empty() && estimatedBytes + entryBytes > kClipboardCollectionsMaxPageEncodedBytes) {
            break;
        }
        batch.push_back(candidateEntry);
        estimatedBytes += entryBytes;
    }

    auto fitsPage = [&](const std::vector<SyncedClipboardEntry>& entries) -> bool {
        msg.entries = entries;
        msg.nextCursor = static_cast<std::int64_t>(start + entries.size());
        msg.more = static_cast<std::size_t>(msg.nextCursor) < snapshot.entries.size();
        try {
            return encodeClipboardCollectionSyncMessage(msg).size() <=
                   kClipboardCollectionsMaxPageEncodedBytes;
        } catch (...) {
            return false;
        }
    };

    // Trim back only if the fast estimate was tighter than actual JSON size.
    while (!batch.empty() && !fitsPage(batch)) {
        if (batch.size() == 1) {
            if (!batch[0].inlinePayloads.empty()) {
                batch[0].inlinePayloads.clear();
                if (fitsPage(batch)) break;
            }
            break;
        }
        batch.pop_back();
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
        ++collectionRevision_;
        ++revision_;
        save();
    }
    return ClipboardCollectionMergeOutcome{changed, missingCollectionBlobs()};
}

std::vector<CollectionBlobTarget> ClipboardHistoryStore::missingCollectionBlobs() const {
    if (cachedMissingBlobsRevision_ == revision_) {
        return cachedMissingBlobs_;
    }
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
    cachedMissingBlobs_ = out;
    cachedMissingBlobsRevision_ = revision_;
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
    const auto filename = itemFormatBlobFilename(*it, type);
    if (filename.empty()) return std::nullopt;
    const auto meta = getBlobMeta(filename);
    if (!meta) return std::nullopt;
    if (offset > meta->byteCount) return std::nullopt;
    const auto len = std::min<std::size_t>(
        maxLength, static_cast<std::size_t>(meta->byteCount - offset));

    Bytes chunk(len);
    if (len > 0) {
        std::ifstream in(blobsDir() / filename, std::ios::binary);
        if (!in) return std::nullopt;
        in.seekg(static_cast<std::streamoff>(offset));
        in.read(reinterpret_cast<char*>(chunk.data()), static_cast<std::streamsize>(len));
        if (!in || static_cast<std::size_t>(in.gcount()) != len) return std::nullopt;
    }

    ClipboardCollectionSyncMessage msg;
    msg.kind = ClipboardCollectionMessageKind::blobChunk;
    msg.contentHash = contentHash;
    msg.type = type;
    msg.offset = offset;
    msg.totalBytes = static_cast<std::int64_t>(meta->byteCount);
    msg.sha256 = meta->sha256Hex;
    msg.data = std::move(chunk);
    msg.finalChunk = (static_cast<std::uint64_t>(offset) + len) == meta->byteCount;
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

    if (!persistSingleItemFormat(*it, type, bytes, expectedSha256)) return false;

    // Update item metadata without reloading or rewriting sibling blob files.
    const auto blobs = blobsDir();
    std::uint64_t totalBytes = 0;
    for (const auto& ftype : {"public.utf8-plain-text", "public.png", "public.rtf", "public.html"}) {
        const auto fn = itemFormatBlobFilename(*it, ftype);
        if (fn.empty()) continue;
        if (auto bm = blobMetaCache_.find(fn); bm != blobMetaCache_.end()) {
            totalBytes += bm->second.byteCount;
        } else {
            std::error_code ec;
            const auto sz = std::filesystem::file_size(blobs / fn, ec);
            if (!ec) totalBytes += static_cast<std::uint64_t>(sz);
        }
    }
    if (totalBytes > 0) it->byteCount = totalBytes;

    const bool hasImage = !it->imageBlobFile.empty();
    const bool hasHtml = !it->htmlBlobFile.empty();
    const bool hasRtf = !it->rtfBlobFile.empty();
    if (type == "public.png") {
        it->kind = "image";
        it->formatLabel = "PNG 图片";
        parsePngSize(bytes, it->imageWidth, it->imageHeight);
        if (it->imageWidth > 0 && it->imageHeight > 0) {
            it->title = "图片 · " + std::to_string(it->imageWidth) + " × " +
                        std::to_string(it->imageHeight);
        } else {
            it->title = "PNG 图片";
        }
        it->preview = it->title;
    } else if (!hasImage) {
        if (type == "public.utf8-plain-text") {
            std::string plainText(reinterpret_cast<const char*>(bytes.data()), bytes.size());
            if (!plainText.empty() && looksLikeLink(plainText)) {
                it->kind = "link";
                it->formatLabel = "链接";
            } else if (hasHtml || hasRtf) {
                it->kind = "rich";
                it->formatLabel = hasHtml ? "富文本 (HTML)" : "富文本 (RTF)";
            } else {
                it->kind = "text";
                it->formatLabel = "纯文本";
            }
            it->title = makeSingleLineTitle(plainText);
            it->preview = makePreviewText(plainText);
        } else if (type == "public.html" || type == "public.rtf") {
            if (it->kind != "link") {
                it->kind = "rich";
                it->formatLabel = hasHtml ? "富文本 (HTML)" : "富文本 (RTF)";
            }
            if (it->textBlobFile.empty()) {
                it->title = it->formatLabel;
                it->preview = it->formatLabel;
            }
        }
    }

    ++revision_;
    save();
    return true;
}

void ClipboardHistoryStore::removeBlobsFor(const ClipboardHistoryItem& item) const {
    std::error_code ec;
    const auto blobs = blobsDir();
    if (!item.textBlobFile.empty()) {
        std::filesystem::remove(blobs / item.textBlobFile, ec);
        blobMetaCache_.erase(item.textBlobFile);
    }
    if (!item.imageBlobFile.empty()) {
        std::filesystem::remove(blobs / item.imageBlobFile, ec);
        blobMetaCache_.erase(item.imageBlobFile);
    }
    if (!item.rtfBlobFile.empty()) {
        std::filesystem::remove(blobs / item.rtfBlobFile, ec);
        blobMetaCache_.erase(item.rtfBlobFile);
    }
    if (!item.htmlBlobFile.empty()) {
        std::filesystem::remove(blobs / item.htmlBlobFile, ec);
        blobMetaCache_.erase(item.htmlBlobFile);
    }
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
        obj["customTitle"] = Json(item.customTitle);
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
