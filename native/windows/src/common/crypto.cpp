#include "common/crypto.hpp"

#include <openssl/bn.h>
#include <openssl/ec.h>
#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/x509v3.h>

#include <chrono>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <vector>

#ifdef _WIN32
#include <aclapi.h>
#include <windows.h>
#else
#include <sys/stat.h>
#endif

namespace dfw {
namespace {

struct PkeyDeleter { void operator()(EVP_PKEY* p) const { EVP_PKEY_free(p); } };
struct X509Deleter { void operator()(X509* p) const { X509_free(p); } };
struct BioDeleter { void operator()(BIO* p) const { BIO_free_all(p); } };
struct BnDeleter { void operator()(BIGNUM* p) const { BN_free(p); } };
using PkeyPtr = std::unique_ptr<EVP_PKEY, PkeyDeleter>;
using X509Ptr = std::unique_ptr<X509, X509Deleter>;
using BioPtr = std::unique_ptr<BIO, BioDeleter>;
using BnPtr = std::unique_ptr<BIGNUM, BnDeleter>;

std::string opensslError() {
    unsigned long code = ERR_get_error();
    if (code == 0) return "openssl error";
    char buffer[256];
    ERR_error_string_n(code, buffer, sizeof(buffer));
    return buffer;
}

void addExtension(X509* cert, int nid, const char* value, X509V3_CTX* context) {
    X509_EXTENSION* ext = X509V3_EXT_nconf_nid(nullptr, context, nid, value);
    if (!ext) throw WireError("cannot build certificate extension");
    const int ok = X509_add_ext(cert, ext, -1);
    X509_EXTENSION_free(ext);
    if (ok != 1) throw WireError("cannot add certificate extension");
}

X509Ptr makeCertificate(EVP_PKEY* key) {
    X509Ptr cert(X509_new());
    if (!cert) throw WireError("X509_new: " + opensslError());
    X509_set_version(cert.get(), 2);

    BnPtr serialBn(BN_new());
    if (!serialBn) throw WireError("BN_new: " + opensslError());
    auto random = randomBytes(16);
    random[0] = static_cast<std::uint8_t>(random[0] & 0x7F);
    if (random[0] == 0) random[0] = 1;
    if (!BN_bin2bn(random.data(), static_cast<int>(random.size()), serialBn.get()))
        throw WireError("BN_bin2bn: " + opensslError());
    ASN1_INTEGER* serial = BN_to_ASN1_INTEGER(serialBn.get(), nullptr);
    if (!serial) throw WireError("serial: " + opensslError());
    X509_set_serialNumber(cert.get(), serial);
    ASN1_INTEGER_free(serial);

    X509_NAME* name = const_cast<X509_NAME*>(X509_get_subject_name(cert.get()));
    if (!name || X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_UTF8,
                                            reinterpret_cast<const unsigned char*>("DeskFuse v2"),
                                            -1, -1, 0) != 1)
        throw WireError("subject name: " + opensslError());
    X509_set_issuer_name(cert.get(), name);
    X509_set_pubkey(cert.get(), key);

    X509_gmtime_adj(X509_getm_notBefore(cert.get()), -300);
    X509_gmtime_adj(X509_getm_notAfter(cert.get()), 30LL * 24 * 60 * 60);

    X509V3_CTX context{};
    X509V3_set_ctx(&context, cert.get(), cert.get(), nullptr, nullptr, 0);
    addExtension(cert.get(), NID_basic_constraints, "critical,CA:TRUE", &context);
    addExtension(cert.get(), NID_key_usage, "critical,digitalSignature", &context);
    addExtension(cert.get(), NID_ext_key_usage, "serverAuth,clientAuth", &context);

    if (X509_sign(cert.get(), key, EVP_sha256()) <= 0)
        throw WireError("X509_sign: " + opensslError());
    return cert;
}

Bytes encodeX509(X509* cert) {
    unsigned char* raw = nullptr;
    const int size = i2d_X509(cert, &raw);
    if (size <= 0 || !raw) throw WireError("i2d_X509: " + opensslError());
    Bytes out(raw, raw + size);
    OPENSSL_free(raw);
    return out;
}

Bytes encodePublicKey(EVP_PKEY* key) {
    unsigned char* raw = nullptr;
    const int size = i2d_PUBKEY(key, &raw);
    if (size <= 0 || !raw) throw WireError("i2d_PUBKEY: " + opensslError());
    Bytes out(raw, raw + size);
    OPENSSL_free(raw);
    return out;
}

bool writeFile(const std::string& path, const Bytes& bytes, int mode) {
    const auto destination = std::filesystem::u8path(path);
    auto temporaryPath = destination;
    temporaryPath += ".tmp";
    const auto temporary = temporaryPath.string();
#ifdef _WIN32
    (void)mode;
    SECURITY_ATTRIBUTES attributes{};
    attributes.nLength = sizeof(attributes);
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    PACL acl = nullptr;
    HANDLE token = nullptr;
    std::vector<unsigned char> tokenBuffer;
    if (OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) {
        DWORD needed = 0;
        GetTokenInformation(token, TokenUser, nullptr, 0, &needed);
        if (needed > 0) {
            tokenBuffer.resize(needed);
            if (GetTokenInformation(token, TokenUser, tokenBuffer.data(), needed, &needed)) {
                auto* user = reinterpret_cast<TOKEN_USER*>(tokenBuffer.data());
                EXPLICIT_ACCESSW access{};
                access.grfAccessPermissions = GENERIC_ALL;
                access.grfAccessMode = SET_ACCESS;
                access.grfInheritance = NO_INHERITANCE;
                access.Trustee.TrusteeForm = TRUSTEE_IS_SID;
                access.Trustee.TrusteeType = TRUSTEE_IS_USER;
                access.Trustee.ptstrName = reinterpret_cast<LPWSTR>(user->User.Sid);
                if (SetEntriesInAclW(1, &access, nullptr, &acl) == ERROR_SUCCESS) {
                    descriptor = LocalAlloc(LPTR, SECURITY_DESCRIPTOR_MIN_LENGTH);
                    if (descriptor &&
                        InitializeSecurityDescriptor(descriptor, SECURITY_DESCRIPTOR_REVISION) &&
                        SetSecurityDescriptorDacl(descriptor, TRUE, acl, FALSE)) {
                        attributes.lpSecurityDescriptor = descriptor;
                        attributes.bInheritHandle = FALSE;
                    }
                }
            }
        }
        CloseHandle(token);
    }
    const auto tempPath = temporaryPath;
    HANDLE handle = CreateFileW(tempPath.wstring().c_str(), GENERIC_WRITE, 0,
                                attributes.lpSecurityDescriptor ? &attributes : nullptr,
                                CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (handle == INVALID_HANDLE_VALUE) {
        if (descriptor) {
            SetSecurityDescriptorDacl(descriptor, TRUE, nullptr, FALSE);
            LocalFree(descriptor);
        }
        if (acl) LocalFree(acl);
        return false;
    }
    bool ok = true;
    std::size_t offset = 0;
    while (offset < bytes.size()) {
        const DWORD chunk = static_cast<DWORD>(std::min<std::size_t>(bytes.size() - offset, 1 << 20));
        DWORD written = 0;
        if (!WriteFile(handle, bytes.data() + offset, chunk, &written, nullptr) ||
            written != chunk) {
            ok = false;
            break;
        }
        offset += written;
    }
    if (ok) ok = FlushFileBuffers(handle) != 0;
    CloseHandle(handle);
    if (descriptor) {
        SetSecurityDescriptorDacl(descriptor, TRUE, nullptr, FALSE);
        LocalFree(descriptor);
    }
    if (acl) LocalFree(acl);
    if (!ok) {
        DeleteFileW(tempPath.wstring().c_str());
        return false;
    }
    if (!MoveFileExW(tempPath.wstring().c_str(), destination.wstring().c_str(),
                     MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        DeleteFileW(tempPath.wstring().c_str());
        return false;
    }
#else
    std::ofstream out(temporaryPath, std::ios::binary | std::ios::trunc);
    if (!out) return false;
    out.write(reinterpret_cast<const char*>(bytes.data()), static_cast<std::streamsize>(bytes.size()));
    out.flush();
    if (!out) {
        std::filesystem::remove(temporary);
        return false;
    }
    chmod(temporaryPath.c_str(), static_cast<mode_t>(mode));
    std::error_code ec;
    std::filesystem::rename(temporaryPath, destination, ec);
    if (ec) {
        std::filesystem::remove(temporaryPath);
        return false;
    }
#endif
    return true;
}

std::optional<Bytes> readFile(const std::string& path, std::size_t limit) {
    std::error_code ec;
    auto size = std::filesystem::file_size(std::filesystem::u8path(path), ec);
    if (ec || size == 0 || size > limit) return std::nullopt;
    std::ifstream in(std::filesystem::u8path(path), std::ios::binary);
    if (!in) return std::nullopt;
    Bytes out(static_cast<std::size_t>(size));
    in.read(reinterpret_cast<char*>(out.data()), static_cast<std::streamsize>(out.size()));
    if (!in) return std::nullopt;
    return out;
}

}  // namespace

Bytes sha256(std::span<const std::uint8_t> bytes) {
    Bytes out(32);
    unsigned int length = 0;
    if (EVP_Digest(bytes.data(), bytes.size(), out.data(), &length, EVP_sha256(), nullptr) != 1 ||
        length != 32)
        throw WireError("sha256 failed");
    return out;
}

Identity::Identity(Identity&& other) noexcept
    : key(other.key), certificate(other.certificate),
      certificateDer(std::move(other.certificateDer)), deviceId(other.deviceId) {
    other.key = nullptr;
    other.certificate = nullptr;
}

Identity& Identity::operator=(Identity&& other) noexcept {
    if (this == &other) return *this;
    if (key) EVP_PKEY_free(key);
    if (certificate) X509_free(certificate);
    key = other.key;
    certificate = other.certificate;
    certificateDer = std::move(other.certificateDer);
    deviceId = other.deviceId;
    other.key = nullptr;
    other.certificate = nullptr;
    return *this;
}

Identity::~Identity() {
    if (key) EVP_PKEY_free(key);
    if (certificate) X509_free(certificate);
}

std::optional<Identity> Identity::loadOrCreate(const std::string& directory, std::string* error) {
    try {
        std::error_code ec;
        std::filesystem::create_directories(std::filesystem::u8path(directory), ec);
        if (ec) throw WireError("cannot create identity directory");
#ifndef _WIN32
        chmod(directory.c_str(), 0700);
#endif
        const std::string keyPath = directory + "/identity.pem";
        const std::string certPath = directory + "/certificate.der";

        auto keyRaw = readFile(keyPath, 16 * 1024);
        auto certRaw = readFile(certPath, 16 * 1024);
        PkeyPtr key;
        X509Ptr cert;
        if (keyRaw) {
            BioPtr bio(BIO_new_mem_buf(keyRaw->data(), static_cast<int>(keyRaw->size())));
            key.reset(PEM_read_bio_PrivateKey(bio.get(), nullptr, nullptr, nullptr));
            if (!key) throw WireError("existing identity key cannot be parsed");
        }
        if (key && certRaw) {
            const unsigned char* cursor = certRaw->data();
            cert.reset(d2i_X509(nullptr, &cursor, static_cast<long>(certRaw->size())));
            if (cert && X509_check_private_key(cert.get(), key.get()) == 1 &&
                verifyDeskFuseCertificate(*certRaw, std::nullopt, nullptr)) {
                // Existing unexpired identity: retain its certificate as-is.
            } else {
                cert.reset();
            }
        }
        if (!key) {
            PkeyPtr generated(EVP_PKEY_Q_keygen(nullptr, nullptr, "EC", "prime256v1"));
            if (!generated) throw WireError("EC key generation failed: " + opensslError());
            const auto pem = [&] {
                BioPtr bio(BIO_new(BIO_s_mem()));
                if (!bio || PEM_write_bio_PrivateKey(bio.get(), generated.get(), nullptr, nullptr, 0, nullptr, nullptr) != 1)
                    throw WireError("PEM encode failed");
                char* data = nullptr;
                const long size = BIO_get_mem_data(bio.get(), &data);
                return Bytes(data, data + size);
            }();
            if (!writeFile(keyPath, pem, 0600)) throw WireError("cannot persist identity key");
            key = std::move(generated);
        }
        if (!cert) {
            auto created = makeCertificate(key.get());
            auto der = encodeX509(created.get());
            if (!writeFile(certPath, der, 0600)) throw WireError("cannot persist identity certificate");
            cert = std::move(created);
        }
        Identity result;
        result.key = key.release();
        result.certificate = cert.release();
        result.certificateDer = encodeX509(result.certificate);
        result.deviceId = DeviceId{};
        auto verified = verifyDeskFuseCertificate(result.certificateDer, std::nullopt, nullptr);
        if (!verified) throw WireError("certificate validation failed");
        result.deviceId = verified->deviceId;
        return result;
    } catch (const std::exception& e) {
        if (error) *error = e.what();
        return std::nullopt;
    }
}

std::optional<CertificateCheck> verifyDeskFuseCertificate(
    const Bytes& der, std::optional<DeviceId> expectedPin, std::string* error, std::int64_t nowUnix) {
    auto fail = [&](const std::string& message) -> std::optional<CertificateCheck> {
        if (error) *error = message;
        return std::nullopt;
    };
    if (der.empty() || der.size() > 16 * 1024) return fail("certificate size");
    const unsigned char* cursor = der.data();
    X509Ptr cert(d2i_X509(nullptr, &cursor, static_cast<long>(der.size())));
    if (!cert || cursor != der.data() + der.size()) return fail("certificate parse");

    PkeyPtr publicKey(X509_get_pubkey(cert.get()));
    if (!publicKey) return fail("certificate public key");
    if (EVP_PKEY_base_id(publicKey.get()) != EVP_PKEY_EC) return fail("certificate key type");
    if (EVP_PKEY_bits(publicKey.get()) != 256) return fail("certificate key size");
    if (X509_get_signature_nid(cert.get()) != NID_ecdsa_with_SHA256)
        return fail("certificate signature algorithm");

    auto spki = encodePublicKey(publicKey.get());
    auto digest = sha256(spki);
    DeviceId device{};
    std::memcpy(device.data(), digest.data(), 32);
    if (expectedPin && device != *expectedPin) return fail("certificate pin mismatch");

    if (X509_NAME_cmp(X509_get_subject_name(cert.get()), X509_get_issuer_name(cert.get())) != 0)
        return fail("certificate is not self-issued");
    if (X509_verify(cert.get(), publicKey.get()) != 1) return fail("certificate signature");

    std::time_t now = static_cast<std::time_t>(
        nowUnix == 0
            ? std::chrono::duration_cast<std::chrono::seconds>(
                  std::chrono::system_clock::now().time_since_epoch())
                  .count()
            : nowUnix);
    const ASN1_TIME* before = X509_get0_notBefore(cert.get());
    const ASN1_TIME* after = X509_get0_notAfter(cert.get());
    if (X509_cmp_time(before, &now) > 0) return fail("certificate not yet valid");
    if (X509_cmp_time(after, &now) <= 0) return fail("certificate expired");
    int days = 0, seconds = 0;
    if (ASN1_TIME_diff(&days, &seconds, before, after) != 1) return fail("certificate validity");
    const auto lifetime = static_cast<long long>(days) * 86400 + seconds;
    if (lifetime > 31LL * 86400 + 300) return fail("certificate validity too long");

    CertificateCheck check;
    check.deviceId = device;
    char name[128] = {0};
    X509_NAME_oneline(X509_get_subject_name(cert.get()), name, sizeof(name));
    check.subject = name;
    return check;
}

std::string deviceIdFingerprint(const DeviceId& device) {
    return hex(std::span<const std::uint8_t>(device.data(), device.size()));
}

}  // namespace dfw
