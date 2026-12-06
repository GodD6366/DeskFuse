#include "protocol/clipboard_collections.hpp"

#include <algorithm>
#include <array>
#include <cstring>
#include <set>

#include "common/crypto.hpp"
#include "common/json.hpp"

namespace dfw {
namespace {

constexpr std::string_view kMagic = "DF2COL01";
constexpr std::string_view kDigestDomain = "DeskFuse/v2/clipboard-collections-digest";

std::string bytesToHex(std::span<const std::uint8_t> bytes) {
    static constexpr char digits[] = "0123456789abcdef";
    std::string out;
    out.reserve(bytes.size() * 2);
    for (auto b : bytes) {
        out.push_back(digits[(b >> 4) & 0x0F]);
        out.push_back(digits[b & 0x0F]);
    }
    return out;
}

bool isHex64(const std::string& s) {
    if (s.size() != 64) return false;
    for (unsigned char c : s) {
        const bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
        if (!ok) return false;
    }
    return true;
}

bool isValidActor(const std::string& s) {
    if (s.size() > 128) return false;
    for (unsigned char c : s) {
        if (c < 0x20 || c > 0x7E) return false;
    }
    return true;
}

bool isValidRound(const std::string& s) {
    if (s.empty() || s.size() > 64) return false;
    for (unsigned char c : s) {
        if (c < 0x21 || c > 0x7E) return false;
    }
    return true;
}

bool hasNul(const std::string& s) {
    return s.find('\0') != std::string::npos;
}

void appendLengthPrefixed(Bytes& out, const std::string& s) {
    storeLE32(out, static_cast<std::uint32_t>(s.size()));
    append(out, s);
}

void validateList(const SyncedClipboardList& list) {
    if (list.id.empty() || list.id.size() > 128 || hasNul(list.id))
        throw WireError("collection list id");
    if (!list.deleted && list.name.empty())
        throw WireError("collection list name empty");
    if (list.name.size() > 4096 || hasNul(list.name))
        throw WireError("collection list name");
    if (list.position < 0 || list.createdAtMs < 0 || list.updatedAtMs < 0)
        throw WireError("collection list numbers");
    if (!isValidActor(list.updatedBy))
        throw WireError("collection list actor");
}

void validateMembership(const SyncedClipboardMembership& m) {
    if (m.listID.empty() || m.listID.size() > 128 || hasNul(m.listID))
        throw WireError("collection membership listID");
    if (m.position < 0 || m.updatedAtMs < 0)
        throw WireError("collection membership numbers");
    if (!isValidActor(m.updatedBy))
        throw WireError("collection membership actor");
}

void validateFormat(const SyncedClipboardFormat& f) {
    if (!isSyncableCollectionFormat(f.type))
        throw WireError("collection format type");
    if (f.byteCount < 0 || static_cast<std::size_t>(f.byteCount) > kClipboardCollectionsMaxBlobBytes)
        throw WireError("collection format size");
    if (!isHex64(f.sha256))
        throw WireError("collection format sha256");
}

void validateEntry(const SyncedClipboardEntry& e) {
    if (!isHex64(e.contentHash))
        throw WireError("collection entry contentHash");
    if (e.title.size() > 16 * 1024 || hasNul(e.title))
        throw WireError("collection entry title");
    if (e.titleUpdatedAtMs < 0 || e.favoriteUpdatedAtMs < 0 || e.deletedAtMs < 0 || e.lastUsedMs < 0)
        throw WireError("collection entry timestamps");
    if (!isValidActor(e.titleUpdatedBy) || !isValidActor(e.favoriteUpdatedBy) || !isValidActor(e.deletedBy))
        throw WireError("collection entry actor");
    if (e.sourceAppID.size() > 255 || hasNul(e.sourceAppID))
        throw WireError("collection entry sourceAppID");
    if (e.memberships.size() > 256)
        throw WireError("collection entry memberships too many");
    std::set<std::string> seenLists;
    for (const auto& m : e.memberships) {
        validateMembership(m);
        if (!seenLists.insert(m.listID).second)
            throw WireError("collection entry duplicate membership");
    }
    if (e.formats.size() > 8)
        throw WireError("collection entry formats too many");
    std::map<std::string, SyncedClipboardFormat> formatMap;
    for (const auto& f : e.formats) {
        validateFormat(f);
        if (!formatMap.emplace(f.type, f).second)
            throw WireError("collection entry duplicate format");
    }
    std::size_t totalInline = 0;
    for (const auto& [type, b64] : e.inlinePayloads) {
        auto it = formatMap.find(type);
        if (it == formatMap.end())
            throw WireError("collection inline format mismatch");
        auto decoded = base64Decode(b64);
        if (!decoded)
            throw WireError("collection inline base64");
        if (static_cast<std::int64_t>(decoded->size()) != it->second.byteCount)
            throw WireError("collection inline size mismatch");
        if (bytesToHex(sha256(*decoded)) != it->second.sha256)
            throw WireError("collection inline hash mismatch");
        totalInline += decoded->size();
        if (totalInline > kClipboardCollectionsMaxInlineEntryBytes)
            throw WireError("collection inline too large");
    }
}

void validateMessage(const ClipboardCollectionSyncMessage& msg) {
    switch (msg.kind) {
        case ClipboardCollectionMessageKind::summary:
        case ClipboardCollectionMessageKind::ack:
            if (!isHex64(msg.digest)) throw WireError("collection digest");
            break;
        case ClipboardCollectionMessageKind::request:
            if (!isValidRound(msg.round)) throw WireError("collection round");
            if (msg.cursor < 0 || static_cast<std::size_t>(msg.cursor) > kClipboardCollectionsMaxEntries)
                throw WireError("collection cursor");
            break;
        case ClipboardCollectionMessageKind::page:
            if (!isValidRound(msg.round)) throw WireError("collection round");
            if (!isHex64(msg.digest)) throw WireError("collection digest");
            if (msg.cursor < 0 || msg.nextCursor < msg.cursor ||
                static_cast<std::size_t>(msg.nextCursor) > kClipboardCollectionsMaxEntries)
                throw WireError("collection page cursor");
            if (msg.lists.size() > kClipboardCollectionsMaxLists ||
                msg.entries.size() > kClipboardCollectionsMaxEntriesPerPage)
                throw WireError("collection page size");
            if (msg.more && (msg.entries.empty() || msg.nextCursor <= msg.cursor))
                throw WireError("collection page more invalid");
            for (const auto& l : msg.lists) validateList(l);
            for (const auto& e : msg.entries) validateEntry(e);
            break;
        case ClipboardCollectionMessageKind::unavailable:
            if (!isValidRound(msg.round)) throw WireError("collection round");
            break;
        case ClipboardCollectionMessageKind::blobRequest:
            if (!isHex64(msg.contentHash)) throw WireError("collection blob contentHash");
            if (!isSyncableCollectionFormat(msg.type)) throw WireError("collection blob type");
            if (msg.offset > kClipboardCollectionsMaxBlobBytes) throw WireError("collection blob offset");
            break;
        case ClipboardCollectionMessageKind::blobChunk:
            if (!isHex64(msg.contentHash)) throw WireError("collection blob contentHash");
            if (!isSyncableCollectionFormat(msg.type)) throw WireError("collection blob type");
            if (!isHex64(msg.sha256)) throw WireError("collection blob sha256");
            if (msg.totalBytes < 0 ||
                static_cast<std::size_t>(msg.totalBytes) > kClipboardCollectionsMaxBlobBytes ||
                msg.data.size() > kClipboardCollectionsMaxChunkBytes ||
                static_cast<std::int64_t>(msg.offset) > msg.totalBytes ||
                static_cast<std::int64_t>(msg.offset) + static_cast<std::int64_t>(msg.data.size()) > msg.totalBytes)
                throw WireError("collection blob chunk bounds");
            if (!msg.finalChunk && msg.data.empty())
                throw WireError("collection blob empty non-final chunk");
            break;
        case ClipboardCollectionMessageKind::blobUnavailable:
            if (!isHex64(msg.contentHash)) throw WireError("collection blob contentHash");
            if (!isSyncableCollectionFormat(msg.type)) throw WireError("collection blob type");
            break;
    }
}

Json encodeList(const SyncedClipboardList& l) {
    Json::Object obj;
    obj["id"] = Json(l.id);
    obj["name"] = Json(l.name);
    obj["position"] = Json(l.position);
    obj["createdAtMs"] = Json(l.createdAtMs);
    obj["updatedAtMs"] = Json(l.updatedAtMs);
    obj["updatedBy"] = Json(l.updatedBy);
    obj["deleted"] = Json(l.deleted);
    return Json(std::move(obj));
}

Json encodeEntry(const SyncedClipboardEntry& e) {
    Json::Object obj;
    obj["contentHash"] = Json(e.contentHash);
    obj["title"] = Json(e.title);
    obj["titleUpdatedAtMs"] = Json(e.titleUpdatedAtMs);
    obj["titleUpdatedBy"] = Json(e.titleUpdatedBy);
    obj["favorite"] = Json(e.favorite);
    obj["favoriteUpdatedAtMs"] = Json(e.favoriteUpdatedAtMs);
    obj["favoriteUpdatedBy"] = Json(e.favoriteUpdatedBy);
    obj["deletedAtMs"] = Json(e.deletedAtMs);
    obj["deletedBy"] = Json(e.deletedBy);
    obj["lastUsedMs"] = Json(e.lastUsedMs);
    obj["sourceAppID"] = Json(e.sourceAppID);

    Json::Array memberships;
    for (const auto& m : e.memberships) {
        Json::Object mo;
        mo["listID"] = Json(m.listID);
        mo["present"] = Json(m.present);
        mo["position"] = Json(m.position);
        mo["updatedAtMs"] = Json(m.updatedAtMs);
        mo["updatedBy"] = Json(m.updatedBy);
        memberships.emplace_back(std::move(mo));
    }
    obj["memberships"] = Json(std::move(memberships));

    Json::Array formats;
    for (const auto& f : e.formats) {
        Json::Object fo;
        fo["type"] = Json(f.type);
        fo["byteCount"] = Json(f.byteCount);
        fo["sha256"] = Json(f.sha256);
        formats.emplace_back(std::move(fo));
    }
    obj["formats"] = Json(std::move(formats));

    Json::Object inlineObj;
    for (const auto& [k, v] : e.inlinePayloads) {
        inlineObj[k] = Json(v);
    }
    obj["inlinePayloads"] = Json(std::move(inlineObj));
    return Json(std::move(obj));
}

std::string reqString(const Json& obj, const std::string& key) {
    const auto* v = obj.find(key);
    if (!v || !v->isString()) throw WireError("collection missing string: " + key);
    return v->asString();
}

std::int64_t reqInt(const Json& obj, const std::string& key) {
    const auto* v = obj.find(key);
    if (!v || !v->isNumber()) throw WireError("collection missing int: " + key);
    return v->asInt();
}

bool reqBool(const Json& obj, const std::string& key) {
    const auto* v = obj.find(key);
    if (!v || !v->isBool()) throw WireError("collection missing bool: " + key);
    return v->asBool();
}

SyncedClipboardList decodeList(const Json& obj) {
    if (!obj.isObject()) throw WireError("collection list object");
    SyncedClipboardList l;
    l.id = reqString(obj, "id");
    l.name = reqString(obj, "name");
    l.position = reqInt(obj, "position");
    l.createdAtMs = reqInt(obj, "createdAtMs");
    l.updatedAtMs = reqInt(obj, "updatedAtMs");
    l.updatedBy = reqString(obj, "updatedBy");
    l.deleted = reqBool(obj, "deleted");
    return l;
}

SyncedClipboardEntry decodeEntry(const Json& obj) {
    if (!obj.isObject()) throw WireError("collection entry object");
    SyncedClipboardEntry e;
    e.contentHash = reqString(obj, "contentHash");
    e.title = reqString(obj, "title");
    e.titleUpdatedAtMs = reqInt(obj, "titleUpdatedAtMs");
    e.titleUpdatedBy = reqString(obj, "titleUpdatedBy");
    e.favorite = reqBool(obj, "favorite");
    e.favoriteUpdatedAtMs = reqInt(obj, "favoriteUpdatedAtMs");
    e.favoriteUpdatedBy = reqString(obj, "favoriteUpdatedBy");
    e.deletedAtMs = reqInt(obj, "deletedAtMs");
    e.deletedBy = reqString(obj, "deletedBy");
    e.lastUsedMs = reqInt(obj, "lastUsedMs");
    e.sourceAppID = reqString(obj, "sourceAppID");

    if (const auto* memberships = obj.find("memberships"); memberships && memberships->isArray()) {
        for (const auto& mo : memberships->asArray()) {
            if (!mo.isObject()) throw WireError("collection membership object");
            SyncedClipboardMembership m;
            m.listID = reqString(mo, "listID");
            m.present = reqBool(mo, "present");
            m.position = reqInt(mo, "position");
            m.updatedAtMs = reqInt(mo, "updatedAtMs");
            m.updatedBy = reqString(mo, "updatedBy");
            e.memberships.push_back(std::move(m));
        }
    }
    if (const auto* formats = obj.find("formats"); formats && formats->isArray()) {
        for (const auto& fo : formats->asArray()) {
            if (!fo.isObject()) throw WireError("collection format object");
            SyncedClipboardFormat f;
            f.type = reqString(fo, "type");
            f.byteCount = reqInt(fo, "byteCount");
            f.sha256 = reqString(fo, "sha256");
            e.formats.push_back(std::move(f));
        }
    }
    if (const auto* inlines = obj.find("inlinePayloads"); inlines && inlines->isObject()) {
        for (const auto& [k, v] : inlines->asObject()) {
            if (!v.isString()) throw WireError("collection inline value");
            e.inlinePayloads[k] = v.asString();
        }
    }
    return e;
}

}  // namespace

bool isSyncableCollectionFormat(const std::string& type) {
    return type == "public.utf8-plain-text" || type == "public.rtf" ||
           type == "public.html" || type == "public.png" || type == "public.tiff";
}

std::string clipboardCollectionActorId(const DeviceId& deviceId) {
    return bytesToHex(deviceId);
}

bool isClipboardCollectionNewer(std::int64_t candidateMs, const std::string& candidateBy,
                                std::int64_t existingMs, const std::string& existingBy) {
    if (candidateMs != existingMs) return candidateMs > existingMs;
    return candidateBy > existingBy;
}

std::string computeClipboardCollectionsDigest(const std::vector<SyncedClipboardList>& lists,
                                              const std::vector<SyncedClipboardEntry>& entries) {
    auto sortedLists = lists;
    std::sort(sortedLists.begin(), sortedLists.end(),
              [](const SyncedClipboardList& a, const SyncedClipboardList& b) { return a.id < b.id; });
    auto sortedEntries = entries;
    std::sort(sortedEntries.begin(), sortedEntries.end(),
              [](const SyncedClipboardEntry& a, const SyncedClipboardEntry& b) {
                  return a.contentHash < b.contentHash;
              });

    Bytes canonical;
    append(canonical, kDigestDomain);
    canonical.push_back(0);
    storeLE32(canonical, static_cast<std::uint32_t>(sortedLists.size()));
    for (const auto& l : sortedLists) {
        canonical.push_back(0x4C);  // 'L'
        appendLengthPrefixed(canonical, l.id);
        canonical.push_back(l.deleted ? 1 : 0);
        appendLengthPrefixed(canonical, l.name);
        storeLE64(canonical, static_cast<std::uint64_t>(l.position));
        storeLE64(canonical, static_cast<std::uint64_t>(l.updatedAtMs));
        appendLengthPrefixed(canonical, l.updatedBy);
    }
    storeLE32(canonical, static_cast<std::uint32_t>(sortedEntries.size()));
    for (const auto& e : sortedEntries) {
        canonical.push_back(0x45);  // 'E'
        appendLengthPrefixed(canonical, e.contentHash);
        canonical.push_back(e.favorite ? 1 : 0);
        storeLE64(canonical, static_cast<std::uint64_t>(e.favoriteUpdatedAtMs));
        appendLengthPrefixed(canonical, e.favoriteUpdatedBy);
        appendLengthPrefixed(canonical, e.title);
        storeLE64(canonical, static_cast<std::uint64_t>(e.titleUpdatedAtMs));
        appendLengthPrefixed(canonical, e.titleUpdatedBy);
        storeLE64(canonical, static_cast<std::uint64_t>(e.deletedAtMs));
        appendLengthPrefixed(canonical, e.deletedBy);
        auto sortedMemberships = e.memberships;
        std::sort(sortedMemberships.begin(), sortedMemberships.end(),
                  [](const SyncedClipboardMembership& a, const SyncedClipboardMembership& b) {
                      return a.listID < b.listID;
                  });
        storeLE32(canonical, static_cast<std::uint32_t>(sortedMemberships.size()));
        for (const auto& m : sortedMemberships) {
            canonical.push_back(0x4D);  // 'M'
            appendLengthPrefixed(canonical, m.listID);
            canonical.push_back(m.present ? 1 : 0);
            storeLE64(canonical, static_cast<std::uint64_t>(m.position));
            storeLE64(canonical, static_cast<std::uint64_t>(m.updatedAtMs));
            appendLengthPrefixed(canonical, m.updatedBy);
        }
    }
    return bytesToHex(sha256(canonical));
}

Bytes encodeClipboardCollectionSyncMessage(const ClipboardCollectionSyncMessage& message) {
    validateMessage(message);
    Json::Object obj;
    switch (message.kind) {
        case ClipboardCollectionMessageKind::summary:
            obj["kind"] = Json("summary");
            obj["digest"] = Json(message.digest);
            break;
        case ClipboardCollectionMessageKind::ack:
            obj["kind"] = Json("ack");
            obj["digest"] = Json(message.digest);
            break;
        case ClipboardCollectionMessageKind::request:
            obj["kind"] = Json("request");
            obj["round"] = Json(message.round);
            obj["cursor"] = Json(message.cursor);
            break;
        case ClipboardCollectionMessageKind::page: {
            obj["kind"] = Json("page");
            obj["round"] = Json(message.round);
            obj["cursor"] = Json(message.cursor);
            obj["nextCursor"] = Json(message.nextCursor);
            obj["digest"] = Json(message.digest);
            obj["more"] = Json(message.more);
            Json::Array listsArr;
            for (const auto& l : message.lists) listsArr.push_back(encodeList(l));
            obj["lists"] = Json(std::move(listsArr));
            Json::Array entriesArr;
            for (const auto& e : message.entries) entriesArr.push_back(encodeEntry(e));
            obj["entries"] = Json(std::move(entriesArr));
            break;
        }
        case ClipboardCollectionMessageKind::unavailable:
            obj["kind"] = Json("unavailable");
            obj["round"] = Json(message.round);
            break;
        case ClipboardCollectionMessageKind::blobRequest:
            obj["kind"] = Json("blobRequest");
            obj["contentHash"] = Json(message.contentHash);
            obj["type"] = Json(message.type);
            obj["offset"] = Json(message.offset);
            break;
        case ClipboardCollectionMessageKind::blobChunk:
            obj["kind"] = Json("blobChunk");
            obj["contentHash"] = Json(message.contentHash);
            obj["type"] = Json(message.type);
            obj["offset"] = Json(message.offset);
            obj["totalBytes"] = Json(message.totalBytes);
            obj["sha256"] = Json(message.sha256);
            obj["data"] = Json(base64Encode(message.data));
            obj["final"] = Json(message.finalChunk);
            break;
        case ClipboardCollectionMessageKind::blobUnavailable:
            obj["kind"] = Json("blobUnavailable");
            obj["contentHash"] = Json(message.contentHash);
            obj["type"] = Json(message.type);
            break;
    }

    Bytes out;
    append(out, kMagic);
    const auto dumped = Json(std::move(obj)).dump();
    append(out, dumped);
    if (out.size() > kClipboardCollectionsMaxBodyBytes)
        throw WireError("clipboard collections message too large");
    return out;
}

ClipboardCollectionSyncMessage decodeClipboardCollectionSyncMessage(
    std::span<const std::uint8_t> data) {
    if (data.size() < kMagic.size() || data.size() > kClipboardCollectionsMaxBodyBytes)
        throw WireError("clipboard collections size");
    if (std::memcmp(data.data(), kMagic.data(), kMagic.size()) != 0)
        throw WireError("clipboard collections magic");

    std::string jsonText(reinterpret_cast<const char*>(data.data() + kMagic.size()),
                         data.size() - kMagic.size());
    auto parsed = Json::parse(jsonText);
    if (!parsed || !parsed->isObject())
        throw WireError("clipboard collections json");

    const auto kind = reqString(*parsed, "kind");
    ClipboardCollectionSyncMessage msg;
    if (kind == "summary") {
        msg.kind = ClipboardCollectionMessageKind::summary;
        msg.digest = reqString(*parsed, "digest");
    } else if (kind == "ack") {
        msg.kind = ClipboardCollectionMessageKind::ack;
        msg.digest = reqString(*parsed, "digest");
    } else if (kind == "request") {
        msg.kind = ClipboardCollectionMessageKind::request;
        msg.round = reqString(*parsed, "round");
        msg.cursor = reqInt(*parsed, "cursor");
    } else if (kind == "page") {
        msg.kind = ClipboardCollectionMessageKind::page;
        msg.round = reqString(*parsed, "round");
        msg.cursor = reqInt(*parsed, "cursor");
        msg.nextCursor = reqInt(*parsed, "nextCursor");
        msg.digest = reqString(*parsed, "digest");
        msg.more = reqBool(*parsed, "more");
        if (const auto* lists = parsed->find("lists"); lists && lists->isArray()) {
            for (const auto& l : lists->asArray()) msg.lists.push_back(decodeList(l));
        }
        if (const auto* entries = parsed->find("entries"); entries && entries->isArray()) {
            for (const auto& e : entries->asArray()) msg.entries.push_back(decodeEntry(e));
        }
    } else if (kind == "unavailable") {
        msg.kind = ClipboardCollectionMessageKind::unavailable;
        msg.round = reqString(*parsed, "round");
    } else if (kind == "blobRequest") {
        msg.kind = ClipboardCollectionMessageKind::blobRequest;
        msg.contentHash = reqString(*parsed, "contentHash");
        msg.type = reqString(*parsed, "type");
        auto off = reqInt(*parsed, "offset");
        if (off < 0 || off > 0xFFFFFFFFLL) throw WireError("collection blob offset");
        msg.offset = static_cast<std::uint32_t>(off);
    } else if (kind == "blobChunk") {
        msg.kind = ClipboardCollectionMessageKind::blobChunk;
        msg.contentHash = reqString(*parsed, "contentHash");
        msg.type = reqString(*parsed, "type");
        auto off = reqInt(*parsed, "offset");
        if (off < 0 || off > 0xFFFFFFFFLL) throw WireError("collection blob offset");
        msg.offset = static_cast<std::uint32_t>(off);
        msg.totalBytes = reqInt(*parsed, "totalBytes");
        msg.sha256 = reqString(*parsed, "sha256");
        auto decoded = base64Decode(reqString(*parsed, "data"));
        if (!decoded) throw WireError("collection blob base64");
        msg.data = std::move(*decoded);
        msg.finalChunk = reqBool(*parsed, "final");
    } else if (kind == "blobUnavailable") {
        msg.kind = ClipboardCollectionMessageKind::blobUnavailable;
        msg.contentHash = reqString(*parsed, "contentHash");
        msg.type = reqString(*parsed, "type");
    } else {
        throw WireError("collection unknown kind");
    }

    validateMessage(msg);
    return msg;
}

}  // namespace dfw
