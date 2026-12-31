#include "app/file_transfer.hpp"

#include <algorithm>
#include <array>
#include <deque>
#include <fstream>
#include <map>
#include <set>
#include <tuple>
#include <vector>

#ifdef _WIN32
#include <windows.h>
#else
#include <fcntl.h>
#include <unistd.h>
#endif

#include "common/crypto.hpp"
#include "common/json.hpp"

namespace dfw {
namespace {
constexpr std::string_view controlMagic = "DF2XFER1", bulkMagic = "DF2FILE1";
constexpr std::uint64_t maxSize = 8ULL * 1024 * 1024 * 1024;
// 16 KiB 分块沿用 24 块在途窗口；1 MiB 大分块与 macOS 一致，每文件 4 块在途（接收队列上限约 12 MiB）。
constexpr std::uint64_t kPullWindowSmall = 24, kPullWindowLarge = 4;
constexpr std::size_t kIoBufferBytes = 256 * 1024;

Bytes packet(std::string_view magic, std::uint8_t tag) {
    Bytes data;
    append(data, magic);
    data.push_back(tag);
    return data;
}

bool matches(std::span<const std::uint8_t> data, std::string_view magic) {
    return data.size() > magic.size() && std::memcmp(data.data(), magic.data(), magic.size()) == 0;
}

bool validName(const std::string& name) {
    if (name.empty() || name.size() > 255 || name.back() == ' ' || name.back() == '.' ||
        name.find_first_of("/\\:*?\"<>|") != std::string::npos) return false;
    for (unsigned char symbol : name) if (symbol < 32 || symbol == 127) return false;
    auto base = name.substr(0, name.find('.'));
    while (!base.empty() && base.back() == ' ') base.pop_back();
    for (auto& symbol : base) if (symbol >= 'a' && symbol <= 'z') symbol -= 'a' - 'A';
    if (base == "CON" || base == "PRN" || base == "AUX" || base == "NUL") return false;
    if (base.starts_with("COM") || base.starts_with("LPT")) {
        const auto suffix = base.substr(3);
        if ((suffix.size() == 1 && suffix[0] >= '1' && suffix[0] <= '9') ||
            suffix == "\xc2\xb9" || suffix == "\xc2\xb2" || suffix == "\xc2\xb3") return false;
    }
    return true;
}

std::filesystem::path portablePath(const std::string& name) {
    return std::filesystem::path(std::u8string(name.begin(), name.end()));
}
struct Entry {
    std::string name;
    bool directory = false;
    std::uint64_t size = 0;
    Bytes hash;
};
struct File {
    Uuid id{};
    Bytes hash;
    std::vector<Entry> entries;
    std::uint64_t size = 0, chunk = transferChunkSmall;
    std::size_t roots = 0;

    FileTransferSnapshot offered(bool openAfter) const {
        // A recycled wire id must not turn acceptance of an ordinary download
        // into consent to open another document. Keep the wire id in File.
        return {.phase = FileTransferPhase::offered, .offerId = openAfter ? randomUuid() : id,
                .filename = roots == 1 ? entries.front().name : std::to_string(roots) + " 个项目",
                .totalBytes = size, .openAfter = openAfter};
    }

    void validate() {
        if (entries.empty() || entries.size() > 4096) throw WireError("文件项目数超限");
        std::ranges::sort(entries, {}, &Entry::name);
        std::set<std::string> dirs, seen;
        size = 0; roots = 0;
        for (const auto& entry : entries) {
            const auto slash = entry.name.rfind('/');
            const auto leaf = entry.name.substr(slash == std::string::npos ? 0 : slash + 1);
            if (!validName(leaf) || entry.name.size() > 4096 || std::ranges::count(entry.name, '/') >= 64 ||
                !seen.insert(entry.name).second || entry.size > maxSize - size ||
                (slash != std::string::npos && !dirs.contains(entry.name.substr(0, slash))))
                throw WireError("文件清单含无效路径或大小超限");
            if (slash == std::string::npos) ++roots;
            if (entry.directory) dirs.insert(entry.name);
            size += entry.size;
        }
    }
    Bytes canonical() const {
        Bytes data;
        append(data, std::string_view{"DF2FILES1\0", 10}); append(data, id);
        storeLE64(data, chunk); storeLE64(data, entries.size());
        for (const auto& entry : entries) {
            data.push_back(entry.directory ? 1 : 2); storeLE64(data, entry.name.size());
            append(data, entry.name); storeLE64(data, entry.size); append(data, entry.hash);
        }
        return sha256(data);
    }
    Bytes offer() const {
        Json::Array list;
        for (const auto& entry : entries) {
            Json::Object dto{{"path", entry.name}, {"kind", entry.directory ? 1 : 2}, {"byteCount", static_cast<std::int64_t>(entry.size)}};
            if (!entry.directory) dto["sha256"] = base64Encode(entry.hash);
            list.emplace_back(std::move(dto));
        }
        auto data = packet(controlMagic, 1);
        append(data, Json(Json::Object{{"version", chunk == transferChunkSmall ? 1 : 2}, {"transferID", uuidString(id)},
            {"chunkBytes", static_cast<int>(chunk)}, {"entries", std::move(list)}, {"sha256", base64Encode(hash)}}).dump());
        return data;
    }
    Bytes control(std::uint8_t kind, std::uint8_t status = 0) const {
        auto data = packet(controlMagic, kind);
        append(data, id);
        append(data, hash);
        if (kind == 2) data.push_back(status);
        return data;
    }

    std::size_t length(std::size_t fileIndex, std::uint64_t index) const {
        const auto size = entries.at(fileIndex).size;
        if (index >= (size ? (size + chunk - 1) / chunk : 1)) throw WireError("无效的文件分块");
        return static_cast<std::size_t>(std::min(chunk, size - index * chunk));
    }
};

std::string field(const Json& object, const char* key) {
    const auto* value = object.find(key);
    return value && value->isString() ? value->asString() : std::string{};
}

std::int64_t number(const Json& object, const char* key) {
    const auto* value = object.find(key);
    return value && value->isInteger() ? value->asInt() : -1;
}

std::optional<File> readOffer(const Bytes& data, File& identity) {
    auto json = Json::parse(std::string(data.begin() + 9, data.end()));
    if (!json) return {};
    const auto id = parseUuid(field(*json, "transferID"));
    const auto hash = base64Decode(field(*json, "sha256"));
    if (!id || !hash || hash->size() != 32) return {};
    identity.id = *id;
    identity.hash = *hash;
    const auto* entries = json->find("entries");
    const auto chunkBytes = number(*json, "chunkBytes");
    // 清单版本随分块大小：v1 = 16 KiB，v2 = 1 MiB（与 macOS TransferManifest 一致）。
    const auto version = number(*json, "version");
    if (!((version == 1 && chunkBytes == transferChunkSmall) || (version == 2 && chunkBytes == transferChunkLarge)) ||
        !entries || !entries->isArray() || entries->asArray().empty() || entries->asArray().size() > 4096) return {};
    File file; file.id = *id; file.hash = *hash; file.chunk = static_cast<std::uint64_t>(chunkBytes);
    for (const auto& entry : entries->asArray()) {
        auto name = field(entry, "path"); const auto size = number(entry, "byteCount"), kind = number(entry, "kind");
        auto content = base64Decode(field(entry, "sha256"));
        if (size < 0 || (kind != 1 && kind != 2) || (kind == 1 && (size || (entry.find("sha256") && !entry.find("sha256")->isNull()))) ||
            (kind == 2 && (!content || content->size() != 32))) return {};
        file.entries.push_back({name, kind == 1, static_cast<std::uint64_t>(size), content.value_or(Bytes{})});
    }
    if (data[8] == 15 && (file.entries.size() != 1 || file.entries.front().directory)) return {};
    try { file.validate(); } catch (const WireError&) { return {}; }
    return file.canonical() == file.hash ? std::optional(std::move(file)) : std::nullopt;
}

using Digest = std::unique_ptr<EVP_MD_CTX, decltype(&EVP_MD_CTX_free)>;
Digest startHash() {
    Digest digest(EVP_MD_CTX_new(), EVP_MD_CTX_free);
    if (!digest || EVP_DigestInit_ex(digest.get(), EVP_sha256(), nullptr) != 1) throw WireError("无法计算文件校验值");
    return digest;
}

Bytes finishHash(EVP_MD_CTX* digest) {
    Bytes hash(32);
    unsigned int size = 0;
    if (EVP_DigestFinal_ex(digest, hash.data(), &size) != 1 || size != hash.size()) throw WireError("无法计算文件校验值");
    return hash;
}

bool reserve(const std::filesystem::path& path) {
#ifdef _WIN32
    const auto handle = CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (handle == INVALID_HANDLE_VALUE) return false;
    CloseHandle(handle);
#else
    const auto descriptor = ::open(path.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (descriptor < 0) return false;
    ::close(descriptor);
#endif
    return true;
}

bool publish(const std::filesystem::path& temporary, const std::filesystem::path& destination) {
#ifdef _WIN32
    return MoveFileW(temporary.c_str(), destination.c_str()) != 0;
#else
    std::error_code error;
    if (std::filesystem::is_directory(temporary)) {
#ifdef __APPLE__
        return renamex_np(temporary.c_str(), destination.c_str(), RENAME_EXCL) == 0;
#else
        return renameat2(AT_FDCWD, temporary.c_str(), AT_FDCWD, destination.c_str(), RENAME_NOREPLACE) == 0;
#endif
    }
    std::filesystem::create_hard_link(temporary, destination, error);
    return !error;
#endif
}
}  // namespace

struct FileTransfer::Impl {
    explicit Impl(FileTransferCallbacks value)
        : callbacks(std::move(value)), outputBuf(kIoBufferBytes) {}
    ~Impl() { clear(); }
    FileTransferCallbacks callbacks;
    std::optional<Binding> binding;
    FileTransferSnapshot state;
    std::optional<File> file;
    std::optional<Uuid> shelfItem;
    // Buffers declared before fstreams so fstreams close/destroy before buffers.
    struct Source {
        std::vector<char> buffer;
        std::ifstream stream;
        std::size_t index = 0;
        Uuid request{};
        std::uint64_t offset = 0;
    };
    // macOS 同时拉取两个文件，每个请求保留自己的句柄和读取位置。
    std::array<Source, 2> sources;
    std::size_t nextSource = 0;
    std::vector<char> outputBuf;
    std::ofstream output;
    std::filesystem::path temporary, destination;
    bool downloads = false;
    Digest digest{nullptr, EVP_MD_CTX_free};
    std::uint64_t activity = 0, nextExpectedChunk = 0, nextPullChunk = 0, hashed = 0;
    std::uint32_t stream = 0;
    Uuid request{};
    // 协商 transferLink 后（传输开始时确定）文件消息整条走 Bulk 连接，不开主连接数据流。
    bool linkMode = false;
    // 发送端：已绑定一条对端请求（Bulk 重连后由新的请求 ID 取代）。
    bool requestActive = false;
    Bytes input;
    std::size_t inputOffset = 0;
    struct Pull { std::size_t file; std::uint64_t chunk; Uuid request; };
    std::deque<Pull> pulls;
    std::size_t fileIndex = 0;
    // Each manifest root may have a different local parent. Never put those paths on the wire.
    std::map<std::string, std::filesystem::path> sourceParents;
    struct Scan {
        std::vector<std::filesystem::path> roots;
        std::size_t nextRoot = 0;
        std::filesystem::path parent;
        std::filesystem::recursive_directory_iterator child;
    };
    std::optional<Scan> scan;
    bool clipboard = false;
    std::map<Uuid, std::size_t> serving;

    // 每次准备只枚举一批，保留迭代器，下一轮网络轮询后继续。
    bool scanSources() {
        const auto started = nowMs();
        const std::filesystem::recursive_directory_iterator end;
        for (int pass = 0; pass < 32; ++pass) {
            const bool root = scan->child == end;
            const auto& path = root ? scan->roots[scan->nextRoot++] : scan->child->path();
            if (root) {
                if (!path.has_filename() || path.filename() == "." || path.filename() == "..")
                    throw WireError("请选择具体的文件或文件夹");
                scan->parent = path.parent_path();
            }
            const auto type = std::filesystem::symlink_status(path);
#ifdef _WIN32
            if (GetFileAttributesW(path.c_str()) & FILE_ATTRIBUTE_REPARSE_POINT) throw WireError("不支持链接文件");
#endif
            const bool directory = is_directory(type);
            if (state.openAfter && !is_regular_file(type)) throw WireError("只能请求打开单个普通文件");
            if (root || !is_regular_file(type) || path.filename() != ".DS_Store") {
                if ((!is_regular_file(type) && !directory) || file->entries.size() >= 4096)
                    throw WireError("只支持普通文件和最多 4096 项的文件夹");
                const auto relative = path.lexically_relative(scan->parent).generic_u8string();
                file->entries.push_back({{relative.begin(), relative.end()}, directory, directory ? 0 : std::filesystem::file_size(path)});
            }
            if (root) {
                if (!sourceParents.emplace(file->entries.back().name, scan->parent).second)
                    throw WireError("所选项目重名，请分开发送");
                if (directory) scan->child = std::filesystem::recursive_directory_iterator(path);
            } else {
                ++scan->child;
            }
            if (scan->child == end && scan->nextRoot == scan->roots.size()) {
                scan.reset();
                file->validate();
                state.totalBytes = file->size;
                return true;
            }
            if (nowMs() - started >= 2) break;
        }
        return false;
    }

    void openSource(Source& source, std::size_t index, const Uuid& id) {
        if (source.stream.is_open()) source.stream.close();
        source.stream.clear();
        const auto& name = file->entries[index].name;
        auto path = sourceParents.at(name.substr(0, name.find('/')));
        for (const auto& part : portablePath(file->entries[index].name)) {
            path /= part;
#ifdef _WIN32
            const auto attributes = GetFileAttributesW(path.c_str());
            if (attributes == INVALID_FILE_ATTRIBUTES || (attributes & FILE_ATTRIBUTE_REPARSE_POINT)) throw WireError("不支持链接文件");
#else
            if (std::filesystem::is_symlink(std::filesystem::symlink_status(path))) throw WireError("不支持链接文件");
#endif
        }
        if (source.buffer.empty()) {
            source.buffer.resize(kIoBufferBytes);
            source.stream.rdbuf()->pubsetbuf(source.buffer.data(), static_cast<std::streamsize>(source.buffer.size()));
        }
        source.stream.open(path, std::ios::binary);
        if (!source.stream || !std::filesystem::is_regular_file(path)) throw WireError("无法读取源文件");
        if (std::filesystem::file_size(path) != file->entries[index].size) throw WireError("文件已更改，请重新选择");
        source.index = index; source.request = id; source.offset = 0;
    }
    Source& sourceFor(const Pull& pull) {
        for (auto& source : sources) {
            if (source.stream.is_open() && source.index == pull.file && source.request == pull.request) return source;
        }
        auto it = std::ranges::find_if(sources, [](const auto& source) { return !source.stream.is_open(); });
        auto& source = it == sources.end() ? sources[nextSource++ % sources.size()] : *it;
        openSource(source, pull.file, pull.request);
        return source;
    }
    void closeSources(std::optional<Uuid> id = {}) {
        for (auto& source : sources) {
            if (source.stream.is_open() && (!id || source.request == *id)) source.stream.close();
        }
    }
    std::map<std::uint64_t, Bytes> outOfOrderChunks;

    std::uint64_t totalChunks() const {
        const auto size = file->entries[fileIndex].size;
        return size ? (size + file->chunk - 1) / file->chunk : 1;
    }

    bool linkNegotiated() const { return callbacks.linkNegotiated && callbacks.linkNegotiated(); }
    bool bulkReady() const { return callbacks.bulkReady && callbacks.bulkReady(); }
    std::uint64_t window() const { return file && file->chunk == transferChunkSmall ? kPullWindowSmall : kPullWindowLarge; }

    void clear() {
        scan.reset(); closeSources(); output.close(); output.clear(); digest.reset();
        if (!temporary.empty()) {
            std::error_code ignored;
            std::filesystem::remove_all(temporary, ignored);
            temporary.clear();
        }
        downloads = false; destination.clear(); file.reset(); shelfItem.reset(); stream = 0;
        input.clear(); inputOffset = 0;
        linkMode = false; requestActive = false;
        pulls.clear(); serving.clear(); fileIndex = 0; sourceParents.clear(); clipboard = false; outOfOrderChunks.clear();
        nextExpectedChunk = nextPullChunk = hashed = 0;
    }

    void report(const char* event, const char* level = "INFO") const {
        if (!callbacks.log) return;
        callbacks.log(std::string("event=") + event + (state.outgoing ? " direction=send" : " direction=receive") +
                      (linkMode ? " channel=bulk" : " channel=data") +
                      " transferred=" + std::to_string(state.transferredBytes) + " bytes=" + std::to_string(state.totalBytes),
                      level, shelfItem ? "shelf" : (clipboard ? "clipboard-files" : "transfer"));
    }

    void end(FileTransferPhase phase, std::string error = {}, bool notify = false) {
        if (stream) callbacks.resetData(stream);
        if (notify && linkMode && file && !state.outgoing && callbacks.sendBulk) {
            // 接收端失败：通知发送端释放源文件读取（尽力而为，主连接回执另行发送）。
            auto cancel = packet(bulkMagic, 4);
            append(cancel, request);
            callbacks.sendBulk(cancel);
        }
        if (notify && file && file->hash.size() == 32) {
            try { callbacks.sendControl(state.outgoing ? file->control(3) : file->control(2, 6)); }
            catch (const std::exception&) {}
        }
        if (phase == FileTransferPhase::failed) {
            report(state.phase == FileTransferPhase::preparing ? "prepare-failed" :
                   state.phase == FileTransferPhase::offered ? "accept-failed" :
                   state.phase == FileTransferPhase::waitingForPeer ? "offer-failed" : "transfer-failed", "ERROR");
        } else {
            report(phase == FileTransferPhase::completed ? "completed" : "declined");
        }
        clear(); state.phase = phase; state.error = std::move(error);
    }

    void fail(const std::exception& error) { end(FileTransferPhase::failed, error.what(), true); }

    void openStream(std::uint8_t role) {
        auto header = packet("DF2DATA1", 1);
        header.push_back(role);
        append(header, binding->session);
        storeLE64(header, binding->generation);
        append(header, file->id); append(header, file->hash); append(header, request);
        storeLE32(header, static_cast<std::uint32_t>(fileIndex));
        stream = callbacks.openData(header).value_or(0);
        if (!stream) throw WireError("无法打开文件连接");
    }

    bool write(const Bytes& body) {
        if (linkMode) return callbacks.sendBulk && callbacks.sendBulk(body);
        Bytes framed;
        framed.reserve(4 + body.size());
        storeLE32(framed, static_cast<std::uint32_t>(body.size()));
        append(framed, body);
        return callbacks.sendData(stream, framed);
    }

    void pullWindow() {
        if (!file || state.outgoing) return;
        if (linkMode) {
            // Bulk 尚未建好（含断线重连）：请求建立，待握手完成后再拉取。
            if (!bulkReady()) { if (callbacks.ensureBulk) callbacks.ensureBulk(); return; }
        } else if (!stream) {
            return;
        }
        const auto total = totalChunks();
        while (nextPullChunk < total && nextPullChunk < nextExpectedChunk + window()) {
            // Each pull record is 4 + 85 = 89 bytes.
            if (!linkMode && nextPullChunk > nextExpectedChunk && !callbacks.canWrite(stream, 89)) break;
            auto body = packet(bulkMagic, 1);
            append(body, file->id); append(body, file->hash); append(body, request);
            storeLE32(body, static_cast<std::uint32_t>(fileIndex)); storeLE64(body, nextPullChunk);
            if (!write(body)) {
                if (!linkMode && nextPullChunk == nextExpectedChunk) throw WireError("文件连接已关闭");
                break;
            }
            ++nextPullChunk;
        }
    }

    std::filesystem::path stagingPath(std::size_t index) const {
        if (downloads || file->roots > 1) return temporary / portablePath(file->entries[index].name);
        if (!file->entries.front().directory) return temporary;
        return temporary / portablePath(file->entries[index].name.substr(file->entries.front().name.size() + 1));
    }
    void nextFile() {
        while (fileIndex < file->entries.size() && file->entries[fileIndex].directory) ++fileIndex;
        if (fileIndex == file->entries.size()) {
            if (downloads) {
                state.savedPath = destination;
                for (const auto& entry : file->entries) if (entry.name.find('/') == std::string::npos) {
                    const auto name = portablePath(entry.name);
                    auto target = destination / name;
                    for (unsigned suffix = 2; !publish(temporary / name, target); ++suffix) {
                        if (!std::filesystem::exists(std::filesystem::symlink_status(target)) || suffix > 10000)
                            throw WireError("未能将全部项目保存到下载目录，请检查磁盘空间");
                        auto disambiguated = entry.directory ? name : name.stem();
                        disambiguated += " (" + std::to_string(suffix) + ")";
                        if (!entry.directory) disambiguated += name.extension();
                        target = destination / disambiguated;
                    }
                    if (file->roots == 1) state.savedPath = target;
                }
            } else {
                if (!publish(temporary, destination)) throw WireError("无法保存文件，目标位置可能已有同名文件");
                state.savedPath = destination;
            }
            callbacks.sendControl(file->control(2, 4));
            const bool notifyOpen = downloads && state.openAfter && callbacks.onOpenFile && binding;
            end(FileTransferPhase::completed);
            if (notifyOpen) {
                try { callbacks.onOpenFile(*binding, state.savedPath); }
                catch (const std::exception&) { report("open-unavailable", "WARN"); }
            }
            return;
        }
        output.clear(); output.open(stagingPath(fileIndex), std::ios::binary | std::ios::trunc);
        if (!output) throw WireError("无法写入接收文件");
        digest = startHash(); request = randomUuid(); nextExpectedChunk = nextPullChunk = 0;
        if (!linkMode) openStream(2);
        pullWindow();
    }
    void pumpPulls(std::uint64_t now) {
        for (int pass = 0; pass < 32 && !pulls.empty() && (stream || linkMode); ++pass) {
            const auto pull = pulls.front();
            const auto index = pull.chunk;
            const auto length = file->length(pull.file, index);
            if (linkMode) {
                // 队列空间与自适应限速额度一并预留，通过后才读盘，避免被限速挡住时反复读同一块。
                if (!bulkReady() || !callbacks.reserveBulk || !callbacks.reserveBulk(37 + length)) break;
            } else if (!callbacks.canWrite(stream, 37 + length)) {
                break;
            }
            auto body = packet(bulkMagic, 2);
            body.reserve(9 + 16 + 8 + length);
            append(body, pull.request);
            storeLE64(body, index);
            auto& source = sourceFor(pull);
            const auto offset = body.size();
            body.resize(offset + length);
            const auto targetOffset = index * file->chunk;
            if (source.offset != targetOffset) {
                source.stream.seekg(static_cast<std::streamoff>(targetOffset));
                source.offset = targetOffset;
            }
            if (length) {
                source.stream.read(reinterpret_cast<char*>(body.data() + offset),
                                   static_cast<std::streamsize>(length));
                source.offset += length;
            }
            if (!source.stream) throw WireError("无法读取文件或文件已更改");
            if (!write(body)) break;
            pulls.pop_front();
            activity = now;
            state.transferredBytes = std::max(state.transferredBytes, targetOffset + length);
        }
    }

    void handlePull(Reader& reader, bool priming) {
        const auto id = reader.uuid(); const auto hash = reader.take(32); const auto remoteRequest = reader.uuid();
        const auto index = reader.u32(); const auto chunk = reader.u64(); reader.end();
        if (!file || !state.outgoing || file->hash.size() != 32 || id != file->id ||
            !std::equal(hash.begin(), hash.end(), file->hash.begin()) || index >= file->entries.size() || file->entries[index].directory || (stream && remoteRequest != request)) {
            if (priming) {
                auto unavailable = packet(bulkMagic, 5);
                append(unavailable, remoteRequest);
                if (linkMode) write(unavailable); else callbacks.sendBulkSignal(unavailable);
            }
            return;
        }
        (void)file->length(index, chunk);
        if (linkMode) {
            // Bulk 断线重连后接收端换新请求 ID 从已落盘进度重新拉取：旧请求排队的分块作废。
            if (serving.size() >= 16 && !serving.contains(remoteRequest)) throw WireError("文件读取请求过多");
            serving[remoteRequest] = index;
            request = remoteRequest; requestActive = true;
        } else if (!stream) { request = remoteRequest; fileIndex = index; openStream(1); }
        if (pulls.size() >= 64) throw WireError("文件请求过多");
        pulls.push_back({index, chunk, remoteRequest}); state.phase = FileTransferPhase::sending; activity = nowMs();
        pumpPulls(activity);
    }

    void handleBody(const Bytes& body) {
        if (!matches(body, bulkMagic)) throw WireError("无效的文件消息");
        Reader reader(std::span<const std::uint8_t>(body).subspan(9));
        const auto tag = body[8];
        if (tag == 1 && state.outgoing) { handlePull(reader, false); return; }
        const auto reply = reader.uuid();
        if (state.outgoing && linkMode && (tag == 3 || tag == 4)) {
            reader.end(); serving.erase(reply); closeSources(reply);
            std::erase_if(pulls, [&](const auto& pull) { return pull.request == reply; });
            activity = nowMs(); return;
        }
        if (reply != request) {
            if (linkMode) return;  // 重连前遗留的旧请求消息：忽略，不拖垮当前传输
            throw WireError("文件请求不匹配");
        }
        if (tag == 2 && !state.outgoing) {
            const auto index = reader.u64();
            const auto expectedLength = file->length(fileIndex, index);
            if (index < nextExpectedChunk || index >= nextPullChunk || reader.remaining() != expectedLength)
                throw WireError("文件分块不匹配");
            const auto bytes = reader.take(reader.remaining());
            auto writeChunk = [&](std::span<const std::uint8_t> chunkBytes) {
                if (!chunkBytes.empty()) {
                    output.write(reinterpret_cast<const char*>(chunkBytes.data()),
                                 static_cast<std::streamsize>(chunkBytes.size()));
                    if (!output || EVP_DigestUpdate(digest.get(), chunkBytes.data(), chunkBytes.size()) != 1)
                        throw WireError("无法写入文件，请检查磁盘空间");
                    state.transferredBytes += chunkBytes.size();
                }
                ++nextExpectedChunk;
            };
            if (index == nextExpectedChunk) {
                writeChunk(bytes);
                while (!outOfOrderChunks.empty()) {
                    auto oit = outOfOrderChunks.begin();
                    if (oit->first != nextExpectedChunk) break;
                    writeChunk(oit->second);
                    outOfOrderChunks.erase(oit);
                }
            } else {
                if (!outOfOrderChunks.emplace(index, Bytes(bytes.begin(), bytes.end())).second)
                    throw WireError("文件分块不匹配");
            }
            activity = nowMs();
            if (nextExpectedChunk < totalChunks()) { pullWindow(); return; }
            output.close();
            if (!output || finishHash(digest.get()) != file->entries[fileIndex].hash) throw WireError("文件校验失败，请重新发送");
            auto done = packet(bulkMagic, 3); append(done, request); write(done);
            if (!linkMode) callbacks.finishData(stream);
            stream = 0; ++fileIndex; nextFile();
        } else if (tag == 3 && state.outgoing) {
            reader.end(); closeSources(reply);
            if (linkMode) { requestActive = false; pulls.clear(); }
            else { callbacks.resetData(stream); stream = 0; }
            activity = nowMs();
        } else if (tag == 4 || tag == 5) {
            reader.end(); end(FileTransferPhase::failed, "对方无法继续传输此文件");
        } else {
            throw WireError("不支持的文件消息");
        }
    }
};

FileTransfer::FileTransfer(FileTransferCallbacks callbacks) : impl_(std::make_unique<Impl>(std::move(callbacks))) {}
FileTransfer::~FileTransfer() = default;

void FileTransfer::connect(Binding binding) { disconnect(); impl_->binding = binding; impl_->state.phase = FileTransferPhase::idle; }
void FileTransfer::disconnect() {
    if (impl_->file) impl_->report("disconnected", "WARN");
    impl_->clear(); impl_->binding.reset(); impl_->state = {};
}

bool FileTransfer::send(std::filesystem::path path, std::optional<Uuid> shelfItem) {
    return sendMany({std::move(path)}, false, shelfItem);
}

bool FileTransfer::sendMany(const std::vector<std::filesystem::path>& paths, bool clipboard,
                            std::optional<Uuid> shelfItem, bool openAfter) {
    auto& job = *impl_;
    if (!job.binding || job.file || paths.empty() || paths.size() > 4096) return false;
    if (openAfter && (paths.size() != 1 || clipboard || shelfItem)) return false;
    try {
        const auto utf8 = paths.front().filename().u8string();
        std::string name(utf8.begin(), utf8.end());
        if (paths.size() > 1) name = std::to_string(paths.size()) + " 个项目";
        job.clipboard = clipboard;
        job.state = {.phase = FileTransferPhase::preparing, .outgoing = true, .filename = name, .openAfter = openAfter};
        job.linkMode = job.linkNegotiated();
        File manifest; manifest.id = randomUuid();
        manifest.chunk = job.linkMode && job.callbacks.largeChunks && job.callbacks.largeChunks() ? transferChunkLarge : transferChunkSmall;
        job.file = std::move(manifest);
        job.scan = Impl::Scan{paths};
        job.shelfItem = shelfItem; job.state.offerId = job.file->id;
        job.activity = nowMs();
        job.report("preparing");
        return true;
    } catch (const std::exception& error) { job.fail(error); return false; }
}

bool FileTransfer::accept(std::filesystem::path path) { return receive(std::move(path), false); }
bool FileTransfer::acceptToDownloads(std::filesystem::path directory) { return receive(std::move(directory), true); }
bool FileTransfer::receive(std::filesystem::path path, bool downloads) {
    auto& job = *impl_;
    if (job.state.phase != FileTransferPhase::offered || !job.file) return false;
    try {
        if (downloads && (!path.is_absolute() || !std::filesystem::is_directory(path))) throw WireError("无法打开下载目录，请检查目录设置后重试");
        std::error_code error;
        if (!downloads && (std::filesystem::exists(path, error) || error)) {
            job.state.error = "目标位置已有文件，请选择其他位置";
            return false;
        }
        job.downloads = downloads;
        auto temporary = (downloads ? path : path.parent_path()) / (".deskfuse-" + uuidString(randomUuid()) + ".part");
        const bool wrapped = downloads || job.file->roots > 1;
        const bool folder = wrapped || job.file->entries.front().directory;
        if (!(folder ? std::filesystem::create_directory(temporary) : reserve(temporary))) throw WireError("无法创建接收文件，请检查保存位置");
        job.temporary = std::move(temporary); job.destination = std::move(path);
        if (folder) {
            for (std::size_t index = wrapped ? 0 : 1; index < job.file->entries.size(); ++index) {
                const auto& entry = job.file->entries[index];
                const auto target = job.stagingPath(index);
                if (!(entry.directory ? std::filesystem::create_directory(target) : reserve(target))) throw WireError("文件夹中存在同名项目或路径不可写");
            }
        }
        job.output.rdbuf()->pubsetbuf(job.outputBuf.data(), static_cast<std::streamsize>(job.outputBuf.size()));
        if (!job.callbacks.sendControl(job.file->control(2, 1))) throw WireError("已断开连接");
        job.state.offerId = job.file->id;
        job.state.error.clear(); job.state.phase = FileTransferPhase::receiving; job.activity = nowMs();
        job.report("accepted");
        job.nextFile();
        return true;
    } catch (const std::exception& error) { job.fail(error); return false; }
}

bool FileTransfer::decline() {
    auto& job = *impl_;
    if (job.state.phase != FileTransferPhase::offered || !job.file) return false;
    try { job.callbacks.sendControl(job.file->control(2, 2)); } catch (const std::exception&) {}
    job.end(FileTransferPhase::declined); return true;
}

std::optional<PendingFileOffer> FileTransfer::inspectOffer(Bytes data, bool allowOpen) {
    if (!matches(data, controlMagic) || data.size() > transferMaximumBody ||
        (data[8] != 1 && !(allowOpen && data[8] == 15))) return {};
    File identity;
    const auto file = readOffer(data, identity);
    if (!file) return {};
    return PendingFileOffer{file->offered(data[8] == 15), std::move(data), file->control(3), file->control(2, 2)};
}

void FileTransfer::onControl(Bytes data, bool singleRootOnly,
                             const std::map<std::string, bool>* expectedRoots, bool allowOpen) {
    auto& job = *impl_;
    if (!job.binding || !matches(data, controlMagic) || data.size() > transferMaximumBody) return;
    try {
        const auto tag = data[8];
        if (tag == 1 || (tag == 15 && allowOpen)) {
            File identity;
            auto file = readOffer(data, identity);
            if (file && singleRootOnly && file->roots != 1) file.reset();
            if (file && expectedRoots) {
                std::map<std::string, bool> roots;
                for (const auto& entry : file->entries) {
                    if (entry.name.find('/') == std::string::npos) roots.emplace(entry.name, entry.directory);
                }
                if (roots != *expectedRoots) file.reset();
            }
            if (!file || job.file) {
                if (identity.hash.size() == 32 && (!job.file || job.file->id != identity.id))
                    job.callbacks.sendControl(identity.control(2, file ? 3 : 2));
                return;
            }
            job.state = file->offered(tag == 15);
            job.file = std::move(file); job.activity = nowMs();
            job.linkMode = job.linkNegotiated();
            job.report("offered");
        } else if ((tag == 2 || tag == 3) && job.file && job.file->hash.size() == 32) {
            Reader reader(std::span<const std::uint8_t>(data).subspan(9));
            if (reader.uuid() != job.file->id) return;
            const auto hash = reader.take(32);
            if (!std::equal(hash.begin(), hash.end(), job.file->hash.begin())) return;
            if (tag == 3 && !job.state.outgoing && reader.remaining() == 0) job.end(FileTransferPhase::declined);
            if (tag != 2 || !job.state.outgoing || reader.remaining() != 1) return;
            switch (reader.byte()) {
                case 1: job.activity = nowMs(); break;
                case 4: job.state.transferredBytes = job.state.totalBytes; job.end(FileTransferPhase::completed); break;
                case 2: case 3: case 5: job.end(FileTransferPhase::declined); break;
                case 6: job.end(FileTransferPhase::failed, "对方未能保存文件"); break;
            }
        }
    } catch (const std::exception&) {}
}

void FileTransfer::onBulk(const Bytes& data) {
    auto& job = *impl_;
    if (!job.binding || !matches(data, bulkMagic) || data.size() < 25) return;
    try {
        if (data[8] == 1) {
            // 旧路径：数据流模式下对端经 Bulk 发来的首个“引导” Pull。
            if (data.size() != 85) return;
            Reader reader(std::span<const std::uint8_t>(data).subspan(9));
            job.handlePull(reader, true);
        } else if (job.linkMode && job.file) {
            // transferLink：Chunk/Done/Cancel/Unavailable 都经 Bulk 到达。
            job.handleBody(data);
        }
    } catch (const std::exception& error) {
        if (job.file && (job.state.outgoing || job.linkMode)) job.fail(error);
    }
}

void FileTransfer::onBulkClosed() {
    auto& job = *impl_;
    if (!job.file || !job.linkMode) return;
    if (job.state.phase == FileTransferPhase::receiving) {
        // A resumed download must not replay an earlier open action.
        job.state.openAfter = false;
        // 已落盘的连续进度保留，未落盘的乱序块丢弃；换新请求 ID 从 nextExpectedChunk 重新拉取。
        job.request = randomUuid();
        job.outOfOrderChunks.clear();
        job.nextPullChunk = job.nextExpectedChunk;
        job.activity = nowMs();
    } else if (job.state.phase == FileTransferPhase::sending) {
        job.pulls.clear(); job.serving.clear(); job.closeSources();
        job.requestActive = false;
        job.activity = nowMs();
    }
}

void FileTransfer::onBulkWritable() {
    auto& job = *impl_;
    if (!job.file || !job.linkMode) return;
    try {
        if (job.state.outgoing) {
            if (job.state.phase == FileTransferPhase::sending) job.pumpPulls(nowMs());
        } else if (job.state.phase == FileTransferPhase::receiving) {
            job.pullWindow();
        }
    } catch (const std::exception& error) { job.fail(error); }
}

void FileTransfer::onData(std::uint32_t stream, Bytes data) {
    auto& job = *impl_;
    if (!job.file || stream != job.stream) return;
    try {
        append(job.input, data);
        while (job.input.size() - job.inputOffset >= 4) {
            const auto length = loadLE32(job.input.data() + job.inputOffset);
            if (length < 25 || length > 33 + job.file->chunk) throw WireError("无效的文件消息长度");
            if (job.input.size() - job.inputOffset < 4 + length) break;
            Bytes body(job.input.begin() + static_cast<std::ptrdiff_t>(job.inputOffset + 4),
                       job.input.begin() + static_cast<std::ptrdiff_t>(job.inputOffset + 4 + length));
            job.inputOffset += 4 + length;
            job.handleBody(body);
            if (job.stream != stream) break;
        }
        if (job.inputOffset >= job.input.size()) {
            job.input.clear();
            job.inputOffset = 0;
        } else if (job.inputOffset >= 64 * 1024) {
            job.input.erase(job.input.begin(),
                            job.input.begin() + static_cast<std::ptrdiff_t>(job.inputOffset));
            job.inputOffset = 0;
        }
    } catch (const std::exception& error) { job.fail(error); }
}

void FileTransfer::onWritable(std::uint32_t stream) {
    auto& job = *impl_;
    if (!job.file || stream != job.stream) return;
    try {
        if (job.state.outgoing) {
            job.pumpPulls(nowMs());
        } else if (job.state.phase == FileTransferPhase::receiving) {
            job.pullWindow();
        }
    } catch (const std::exception& error) { job.fail(error); }
}

void FileTransfer::onClosed(std::uint32_t stream) {
    auto& job = *impl_;
    if (!job.file || stream != job.stream) return;
    job.stream = 0;
    if (job.state.outgoing && job.state.transferredBytes == job.state.totalBytes) job.activity = nowMs();
    else job.end(FileTransferPhase::failed, "文件连接已关闭，请重新发送", true);
}

void FileTransfer::tick(std::uint64_t now) {
    auto& job = *impl_;
    if (!job.file) return;
    try {
        if (job.state.phase == FileTransferPhase::preparing) {
            if (job.scan && !job.scanSources()) return;
            auto& source = job.sources.front();
            std::vector<char> buffer(kIoBufferBytes);
            const auto startMs = nowMs();
            for (int pass = 0; pass < 64 && job.fileIndex < job.file->entries.size(); ++pass) {
                auto& entry = job.file->entries[job.fileIndex];
                if (entry.directory) { ++job.fileIndex; continue; }
                if (!source.stream.is_open()) { job.openSource(source, job.fileIndex, {}); job.digest = startHash(); job.hashed = 0; }
                const auto count = static_cast<std::streamsize>(std::min<std::uint64_t>(buffer.size(), entry.size - job.hashed));
                source.stream.read(buffer.data(), count);
                if (!source.stream || EVP_DigestUpdate(job.digest.get(), buffer.data(), count) != 1) throw WireError("无法读取文件或文件已更改");
                job.hashed += count;
                if (job.hashed == entry.size) {
                    if (source.stream.peek() != std::char_traits<char>::eof()) throw WireError("文件已更改，请重新选择");
                    entry.hash = finishHash(job.digest.get()); job.digest.reset();
                    source.stream.close(); ++job.fileIndex;
                }
                if (pass >= 3 && nowMs() - startMs >= 10) break;
            }
            if (job.fileIndex == job.file->entries.size()) {
                job.file->hash = job.file->canonical();
                auto offer = job.file->offer();
                if (job.state.openAfter) offer[8] = 15;
                if (job.clipboard) offer[8] = 4;
                if (job.shelfItem) { offer[8] = 7; offer.insert(offer.begin() + 9, job.shelfItem->begin(), job.shelfItem->end()); }
                if (offer.size() > transferMaximumBody || !job.callbacks.sendControl(offer)) throw WireError("无法发送文件请求");
                job.state.phase = FileTransferPhase::waitingForPeer;
                job.report("waiting-for-peer");
            }
            job.activity = now; return;
        }
        if (job.state.outgoing) {
            job.pumpPulls(now);
        } else if (job.state.phase == FileTransferPhase::receiving) {
            job.pullWindow();
        }
        const auto timeout = job.state.phase == FileTransferPhase::offered || job.state.phase == FileTransferPhase::waitingForPeer ? 300000u : 30000u;
        if (now > job.activity && now - job.activity > timeout) throw WireError("等待文件传输超时，请重新发送");
    } catch (const std::exception& error) { job.fail(error); }
}

bool FileTransfer::ownsBulk(const Bytes& payload) const {
    if (!impl_->file || payload.size() < 25) return false;
    if (impl_->state.outgoing && payload[8] != 1) {
        Uuid id; std::copy_n(payload.begin()+9, id.size(), id.begin()); return impl_->serving.contains(id);
    }
    const auto& id = payload[8] == 1 ? impl_->file->id : impl_->request;
    return id != Uuid{} && std::equal(id.begin(), id.end(), payload.begin() + 9);
}
bool FileTransfer::ownsStream(std::uint32_t stream) const { return stream && impl_->stream == stream; }
void FileTransfer::cancel() {
    if (impl_->file) impl_->end(FileTransferPhase::declined, {}, true);
}

bool FileTransfer::isActiveTransfer() const {
    const auto p = impl_->state.phase;
    return p == FileTransferPhase::preparing || p == FileTransferPhase::sending ||
           p == FileTransferPhase::receiving;
}

FileTransferPhase FileTransfer::phase() const { return impl_->state.phase; }
FileTransferSnapshot FileTransfer::snapshot() const { return impl_->state; }
}  // namespace dfw
