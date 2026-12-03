#pragma once

#include <openssl/evp.h>
#include <openssl/x509.h>

#include <memory>
#include <optional>
#include <string>

#include "common/bytes.hpp"

namespace dfw {

Bytes sha256(std::span<const std::uint8_t> bytes);

struct Identity {
    Identity() = default;
    Identity(const Identity&) = delete;
    Identity& operator=(const Identity&) = delete;
    Identity(Identity&& other) noexcept;
    Identity& operator=(Identity&& other) noexcept;
    ~Identity();

    EVP_PKEY* key = nullptr;
    X509* certificate = nullptr;
    Bytes certificateDer;
    DeviceId deviceId{};

    bool valid() const { return key != nullptr && certificate != nullptr; }
    static std::optional<Identity> loadOrCreate(const std::string& directory, std::string* error);
};

struct CertificateCheck {
    DeviceId deviceId{};
    std::string subject;
};

// Validates one self-signed DeskFuse certificate: exact P-256 SPKI pin when
// requested, self-issued signature, bounded validity and ECDSA-SHA256. This is
// an application pin check, not a public-CA chain.
std::optional<CertificateCheck> verifyDeskFuseCertificate(
    const Bytes& der, std::optional<DeviceId> expectedPin, std::string* error,
    std::int64_t nowUnix = 0);

std::string deviceIdFingerprint(const DeviceId& device);

}  // namespace dfw
