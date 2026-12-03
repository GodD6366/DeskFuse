// Minimal strict JSON used only for the fixed clipboard/trust documents.
// It deliberately avoids a third-party dependency and rejects oversized or
// deeply nested input before allocating.
#pragma once

#include <cstdint>
#include <map>
#include <memory>
#include <optional>
#include <string>
#include <variant>
#include <vector>

#include "common/bytes.hpp"

namespace dfw {

class Json {
  public:
    using Array = std::vector<Json>;
    using Object = std::map<std::string, Json>;

    Json() : value_(nullptr) {}
    Json(std::nullptr_t) : value_(nullptr) {}
    Json(bool value) : value_(value) {}
    Json(int value) : value_(static_cast<std::int64_t>(value)) {}
    Json(std::int64_t value) : value_(value) {}
    Json(std::uint32_t value) : value_(static_cast<std::int64_t>(value)) {}
    Json(double value) : value_(value) {}
    Json(std::string value) : value_(std::move(value)) {}
    Json(const char* value) : value_(std::string(value)) {}
    Json(Array value) : value_(std::move(value)) {}
    Json(Object value) : value_(std::move(value)) {}

    bool isNull() const { return std::holds_alternative<std::nullptr_t>(value_); }
    bool isBool() const { return std::holds_alternative<bool>(value_); }
    bool isNumber() const {
        return std::holds_alternative<std::int64_t>(value_) || std::holds_alternative<double>(value_);
    }
    bool isInteger() const { return std::holds_alternative<std::int64_t>(value_); }
    bool isString() const { return std::holds_alternative<std::string>(value_); }
    bool isArray() const { return std::holds_alternative<Array>(value_); }
    bool isObject() const { return std::holds_alternative<Object>(value_); }

    bool asBool() const { return std::get<bool>(value_); }
    std::int64_t asInt() const {
        if (auto p = std::get_if<std::int64_t>(&value_)) return *p;
        return static_cast<std::int64_t>(std::get<double>(value_));
    }
    std::uint32_t asU32() const {
        auto value = asInt();
        if (value < 0 || value > 0xFFFFFFFFLL) throw WireError("json integer out of range");
        return static_cast<std::uint32_t>(value);
    }
    double asDouble() const {
        if (auto p = std::get_if<double>(&value_)) return *p;
        return static_cast<double>(std::get<std::int64_t>(value_));
    }
    const std::string& asString() const { return std::get<std::string>(value_); }
    const Array& asArray() const { return std::get<Array>(value_); }
    const Object& asObject() const { return std::get<Object>(value_); }

    const Json* find(const std::string& key) const {
        if (!isObject()) return nullptr;
        auto it = asObject().find(key);
        return it == asObject().end() ? nullptr : &it->second;
    }

    std::string dump() const;

    static std::optional<Json> parse(const std::string& text, std::string* error = nullptr);

  private:
    std::variant<std::nullptr_t, bool, std::int64_t, double, std::string, Array, Object> value_;
};

std::string base64Encode(std::span<const std::uint8_t> bytes);
std::optional<Bytes> base64Decode(const std::string& text);

}  // namespace dfw
