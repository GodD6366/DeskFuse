#include "app/file_transfer.hpp"

#include <algorithm>
#include <array>
#include <deque>
#include <fstream>
#include <map>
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
constexpr std::uint64_t chunkSize = 16384, maxSize = 8ULL * 1024 * 1024 * 1024;
constexpr std::uint64_t kPullWindow = 24;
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

struct File {
    Uuid id{};
    Bytes hash;
    std::string name;
    std::uint64_t size = 0;
    Bytes contentHash;

    Bytes canonical() const {
        Bytes data;
        append(data, std::string_view{"DF2FILES1\0", 10});
        append(data, id);
        storeLE64(data, chunkSize);
        storeLE64(data, 1);
        data.push_back(2);
        storeLE64(data, name.size());
        append(data, name);
        storeLE64(data, size);
        append(data, contentHash);
        return sha256(data);
    }

    Bytes offer() const {
        const Json entry = Json::Object{{"path", name}, {"kind", 2},
            {"byteCount", static_cast<std::int64_t>(size)}, {"sha256", base64Encode(contentHash)}};
        auto data = packet(controlMagic, 1);
        append(data, Json(Json::Object{{"version", 1}, {"transferID", uuidString(id)},
            {"chunkBytes", static_cast<int>(chunkSize)}, {"entries", Json::Array{entry}},
            {"sha256", base64Encode(hash)}}).dump());
        return data;
    }

    Bytes control(std::uint8_t kind, std::uint8_t status = 0) const {
        auto data = packet(controlMagic, kind);
        append(data, id);
        append(data, hash);
        if (kind == 2) data.push_back(status);
        return data;
    }

    std::size_t length(std::uint64_t index) const {
        if (index >= (size ? (size + chunkSize - 1) / chunkSize : 1)) throw WireError("无效的文件分块");
        return static_cast<std::size_t>(std::min(chunkSize, size - index * chunkSize));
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
    if (number(*json, "version") != 1 || number(*json, "chunkBytes") != chunkSize ||
        !entries || !entries->isArray() || entries->asArray().size() != 1) return {};
    const auto& entry = entries->asArray().front();
    auto name = field(entry, "path");
    const auto size = number(entry, "byteCount");
    auto content = base64Decode(field(entry, "sha256"));
    if (number(entry, "kind") != 2 || size < 0 || static_cast<std::uint64_t>(size) > maxSize ||
        !content || content->size() != 32 || !validName(name)) return {};
    File file{*id, *hash, std::move(name), static_cast<std::uint64_t>(size), std::move(*content)};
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
    std::filesystem::create_hard_link(temporary, destination, error);
    return !error;
#endif
}
}  // namespace

struct FileTransfer::Impl {
    explicit Impl(FileTransferCallbacks value)
        : callbacks(std::move(value)), sourceBuf(kIoBufferBytes), outputBuf(kIoBufferBytes) {}
    ~Impl() { clear(); }
    FileTransferCallbacks callbacks;
    std::optional<Binding> binding;
    FileTransferSnapshot state;
    std::optional<File> file;
    // Buffers declared before fstreams so fstreams close/destroy before buffers.
    std::vector<char> sourceBuf;
    std::vector<char> outputBuf;
    std::ifstream source;
    std::ofstream output;
    std::filesystem::path temporary, destination;
    Digest digest{nullptr, EVP_MD_CTX_free};
    std::uint64_t activity = 0, nextExpectedChunk = 0, nextPullChunk = 0, hashed = 0;
    std::uint64_t sourceOffset = 0;
    bool sourceOffsetValid = false;
    std::uint32_t stream = 0;
    Uuid request{};
    Bytes input;
    std::size_t inputOffset = 0;
    std::deque<std::uint64_t> pulls;
    std::map<std::uint64_t, Bytes> outOfOrderChunks;

    std::uint64_t totalChunks() const {
        return file && file->size ? (file->size + chunkSize - 1) / chunkSize : 1;
    }

    void clear() {
        source.close(); output.close(); source.clear(); output.clear(); digest.reset();
        if (!temporary.empty()) {
            std::error_code ignored;
            std::filesystem::remove(temporary, ignored);
            temporary.clear();
        }
        destination.clear(); file.reset(); stream = 0;
        input.clear(); inputOffset = 0;
        pulls.clear(); outOfOrderChunks.clear();
        nextExpectedChunk = nextPullChunk = hashed = 0;
        sourceOffset = 0; sourceOffsetValid = false;
    }

    void end(FileTransferPhase phase, std::string error = {}, bool notify = false) {
        if (stream) callbacks.resetData(stream);
        if (notify && file && file->hash.size() == 32) {
            try { callbacks.sendControl(state.outgoing ? file->control(3) : file->control(2, 6)); }
            catch (const std::exception&) {}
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
        storeLE32(header, 0);
        stream = callbacks.openData(header).value_or(0);
        if (!stream) throw WireError("无法打开文件连接");
    }

    bool write(const Bytes& body) {
        Bytes framed;
        framed.reserve(4 + body.size());
        storeLE32(framed, static_cast<std::uint32_t>(body.size()));
        append(framed, body);
        return callbacks.sendData(stream, framed);
    }

    void pullWindow() {
        if (!file || state.outgoing || !stream) return;
        const auto total = totalChunks();
        while (nextPullChunk < total && nextPullChunk < nextExpectedChunk + kPullWindow) {
            // Each pull record is 4 + 85 = 89 bytes.
            if (nextPullChunk > nextExpectedChunk && !callbacks.canWrite(stream, 89)) break;
            auto body = packet(bulkMagic, 1);
            append(body, file->id); append(body, file->hash); append(body, request);
            storeLE32(body, 0); storeLE64(body, nextPullChunk);
            if (!write(body)) {
                if (nextPullChunk == nextExpectedChunk) throw WireError("文件连接已关闭");
                break;
            }
            ++nextPullChunk;
        }
    }

    void pumpPulls(std::uint64_t now) {
        for (int pass = 0; pass < 32 && !pulls.empty() && stream; ++pass) {
            const auto index = pulls.front();
            const auto length = file->length(index);
            if (!callbacks.canWrite(stream, 37 + length)) break;
            auto body = packet(bulkMagic, 2);
            body.reserve(9 + 16 + 8 + length);
            append(body, request);
            storeLE64(body, index);
            const auto offset = body.size();
            body.resize(offset + length);
            const auto targetOffset = index * chunkSize;
            if (!sourceOffsetValid || sourceOffset != targetOffset) {
                source.seekg(static_cast<std::streamoff>(targetOffset));
                sourceOffset = targetOffset;
                sourceOffsetValid = true;
            }
            if (length) {
                source.read(reinterpret_cast<char*>(body.data() + offset),
                            static_cast<std::streamsize>(length));
                sourceOffset += length;
            }
            if (!source) {
                sourceOffsetValid = false;
                throw WireError("无法读取文件或文件已更改");
            }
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
            !std::equal(hash.begin(), hash.end(), file->hash.begin()) || index != 0 || (stream && remoteRequest != request)) {
            if (priming) {
                auto unavailable = packet(bulkMagic, 5);
                append(unavailable, remoteRequest);
                callbacks.sendBulkSignal(unavailable);
            }
            return;
        }
        (void)file->length(chunk);
        if (!stream) { request = remoteRequest; openStream(1); }
        if (pulls.size() >= 64) throw WireError("文件请求过多");
        pulls.push_back(chunk); state.phase = FileTransferPhase::sending; activity = nowMs();
        pumpPulls(activity);
    }

    void handleBody(const Bytes& body) {
        if (!matches(body, bulkMagic)) throw WireError("无效的文件消息");
        Reader reader(std::span<const std::uint8_t>(body).subspan(9));
        const auto tag = body[8];
        if (tag == 1 && state.outgoing) { handlePull(reader, false); return; }
        if (reader.uuid() != request) throw WireError("文件请求不匹配");
        if (tag == 2 && !state.outgoing) {
            const auto index = reader.u64();
            const auto expectedLength = file->length(index);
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
            if (!output || finishHash(digest.get()) != file->contentHash) throw WireError("文件校验失败，请重新发送");
            if (!publish(temporary, destination)) throw WireError("无法保存文件，目标位置可能已有同名文件");
            state.savedPath = destination;
            auto done = packet(bulkMagic, 3); append(done, request);
            write(done); callbacks.sendControl(file->control(2, 4)); callbacks.finishData(stream);
            stream = 0;
            end(FileTransferPhase::completed);
        } else if (tag == 3 && state.outgoing) {
            reader.end(); callbacks.resetData(stream); stream = 0; activity = nowMs();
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
void FileTransfer::disconnect() { impl_->clear(); impl_->binding.reset(); impl_->state = {}; }

bool FileTransfer::send(std::filesystem::path path) {
    auto& job = *impl_;
    if (!job.binding || job.file) return false;
    try {
        const auto utf8 = path.filename().u8string();
        std::string name(utf8.begin(), utf8.end());
        job.state = {.phase = FileTransferPhase::preparing, .outgoing = true, .filename = name};
        if (!validName(name) || !std::filesystem::is_regular_file(std::filesystem::symlink_status(path)))
            throw WireError("请选择文件名有效的普通文件");
        const auto size = std::filesystem::file_size(path);
        if (size > maxSize) throw WireError("单个文件不能超过 8 GiB");
        job.source.rdbuf()->pubsetbuf(job.sourceBuf.data(),
                                      static_cast<std::streamsize>(job.sourceBuf.size()));
        job.source.open(path, std::ios::binary);
        if (!job.source) throw WireError("无法打开所选文件");
        job.file = File{randomUuid(), {}, std::move(name), size, {}};
        job.digest = startHash(); job.state.totalBytes = size; job.activity = nowMs();
        return true;
    } catch (const std::exception& error) { job.fail(error); return false; }
}

bool FileTransfer::accept(std::filesystem::path path) {
    auto& job = *impl_;
    if (job.state.phase != FileTransferPhase::offered || !job.file) return false;
    try {
        std::error_code error;
        if (std::filesystem::exists(path, error) || error) {
            job.state.error = "目标位置已有文件，请选择其他位置";
            return false;
        }
        auto temporary = path.parent_path() / (".deskfuse-" + uuidString(randomUuid()) + ".part");
        if (!reserve(temporary)) throw WireError("无法创建接收文件，请检查保存位置");
        job.temporary = std::move(temporary); job.destination = std::move(path);
        job.output.rdbuf()->pubsetbuf(job.outputBuf.data(),
                                      static_cast<std::streamsize>(job.outputBuf.size()));
        job.output.open(job.temporary, std::ios::binary | std::ios::trunc);
        if (!job.output) throw WireError("无法写入接收文件");
        job.digest = startHash(); job.request = randomUuid(); job.openStream(2);
        if (!job.callbacks.sendControl(job.file->control(2, 1))) throw WireError("已断开连接");
        job.state.error.clear(); job.state.phase = FileTransferPhase::receiving; job.activity = nowMs(); job.pullWindow();
        return true;
    } catch (const std::exception& error) { job.fail(error); return false; }
}

bool FileTransfer::decline() {
    auto& job = *impl_;
    if (job.state.phase != FileTransferPhase::offered || !job.file) return false;
    try { job.callbacks.sendControl(job.file->control(2, 2)); } catch (const std::exception&) {}
    job.end(FileTransferPhase::declined); return true;
}

void FileTransfer::onControl(Bytes data) {
    auto& job = *impl_;
    if (!job.binding || !matches(data, controlMagic)) return;
    try {
        const auto tag = data[8];
        if (tag == 1) {
            File identity;
            auto file = readOffer(data, identity);
            if (!file || job.file) {
                if (identity.hash.size() == 32 && (!job.file || job.file->id != identity.id))
                    job.callbacks.sendControl(identity.control(2, file ? 3 : 2));
                return;
            }
            job.state = {.phase = FileTransferPhase::offered, .offerId = file->id,
                         .filename = file->name, .totalBytes = file->size};
            job.file = std::move(file); job.activity = nowMs();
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
    if (!job.binding || !matches(data, bulkMagic) || data[8] != 1 || data.size() != 85) return;
    try { Reader reader(std::span<const std::uint8_t>(data).subspan(9)); job.handlePull(reader, true); }
    catch (const std::exception& error) { if (job.file && job.state.outgoing) job.fail(error); }
}

void FileTransfer::onData(std::uint32_t stream, Bytes data) {
    auto& job = *impl_;
    if (!job.file || stream != job.stream) return;
    try {
        append(job.input, data);
        while (job.input.size() - job.inputOffset >= 4) {
            const auto length = loadLE32(job.input.data() + job.inputOffset);
            if (length < 25 || length > 33 + chunkSize) throw WireError("无效的文件消息长度");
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
            std::vector<char> buffer(kIoBufferBytes);
            const auto startMs = nowMs();
            for (int pass = 0; pass < 64 && job.hashed < job.file->size; ++pass) {
                const auto count = static_cast<std::streamsize>(
                    std::min<std::uint64_t>(buffer.size(), job.file->size - job.hashed));
                job.source.read(buffer.data(), count);
                if (!job.source || EVP_DigestUpdate(job.digest.get(), buffer.data(), count) != 1)
                    throw WireError("无法读取文件或文件已更改");
                job.hashed += count;
                if (pass >= 3 && nowMs() - startMs >= 10) break;
            }
            if (job.hashed == job.file->size) {
                if (job.source.peek() != std::char_traits<char>::eof()) throw WireError("文件已更改，请重新选择");
                job.source.clear(); job.sourceOffsetValid = false;
                job.file->contentHash = finishHash(job.digest.get()); job.digest.reset();
                job.file->hash = job.file->canonical();
                if (!job.callbacks.sendControl(job.file->offer())) throw WireError("无法发送文件请求");
                job.state.phase = FileTransferPhase::waitingForPeer;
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

bool FileTransfer::isActiveTransfer() const {
    const auto p = impl_->state.phase;
    return p == FileTransferPhase::preparing || p == FileTransferPhase::sending ||
           p == FileTransferPhase::receiving;
}

FileTransferSnapshot FileTransfer::snapshot() const { return impl_->state; }
}  // namespace dfw
