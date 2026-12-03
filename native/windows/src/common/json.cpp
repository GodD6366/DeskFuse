#include "common/json.hpp"

#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstdlib>

namespace dfw {
namespace {

void appendEscaped(std::string& out, const std::string& text) {
    out.push_back('"');
    for (unsigned char c : text) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buffer[7];
                    std::snprintf(buffer, sizeof(buffer), "\\u%04X", c);
                    out += buffer;
                } else {
                    out.push_back(static_cast<char>(c));
                }
        }
    }
    out.push_back('"');
}

void dumpInto(const Json& value, std::string& out) {
    if (value.isNull()) {
        out += "null";
    } else if (value.isBool()) {
        out += value.asBool() ? "true" : "false";
    } else if (value.isInteger()) {
        out += std::to_string(value.asInt());
    } else if (value.isNumber()) {
        char buffer[64];
        std::snprintf(buffer, sizeof(buffer), "%.17g", value.asDouble());
        out += buffer;
    } else if (value.isString()) {
        appendEscaped(out, value.asString());
    } else if (value.isArray()) {
        out.push_back('[');
        bool first = true;
        for (const auto& item : value.asArray()) {
            if (!first) out.push_back(',');
            first = false;
            dumpInto(item, out);
        }
        out.push_back(']');
    } else {
        out.push_back('{');
        bool first = true;
        for (const auto& [key, item] : value.asObject()) {
            if (!first) out.push_back(',');
            first = false;
            appendEscaped(out, key);
            out.push_back(':');
            dumpInto(item, out);
        }
        out.push_back('}');
    }
}

class Parser {
  public:
    explicit Parser(const std::string& text) : text_(text) {}

    std::optional<Json> parse() {
        skip();
        auto value = parseValue(0);
        skip();
        if (!value || pos_ != text_.size()) return std::nullopt;
        return value;
    }

  private:
    const std::string& text_;
    std::size_t pos_ = 0;

    void skip() {
        while (pos_ < text_.size()) {
            char c = text_[pos_];
            if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
                ++pos_;
            } else {
                break;
            }
        }
    }
    bool consume(char expected) {
        if (pos_ >= text_.size() || text_[pos_] != expected) return false;
        ++pos_;
        return true;
    }
    std::optional<std::string> string() {
        if (!consume('"')) return std::nullopt;
        std::string out;
        while (pos_ < text_.size()) {
            char c = text_[pos_++];
            if (c == '"') return out;
            if (static_cast<unsigned char>(c) < 0x20) return std::nullopt;
            if (c != '\\') {
                out.push_back(c);
                continue;
            }
            if (pos_ >= text_.size()) return std::nullopt;
            char esc = text_[pos_++];
            switch (esc) {
                case '"': out.push_back('"'); break;
                case '\\': out.push_back('\\'); break;
                case '/': out.push_back('/'); break;
                case 'b': out.push_back('\b'); break;
                case 'f': out.push_back('\f'); break;
                case 'n': out.push_back('\n'); break;
                case 'r': out.push_back('\r'); break;
                case 't': out.push_back('\t'); break;
                case 'u': {
                    if (pos_ + 4 > text_.size()) return std::nullopt;
                    unsigned value = 0;
                    for (int i = 0; i < 4; ++i) {
                        char h = text_[pos_++];
                        value <<= 4;
                        if (h >= '0' && h <= '9') value |= static_cast<unsigned>(h - '0');
                        else if (h >= 'a' && h <= 'f') value |= static_cast<unsigned>(h - 'a' + 10);
                        else if (h >= 'A' && h <= 'F') value |= static_cast<unsigned>(h - 'A' + 10);
                        else return std::nullopt;
                    }
                    if (value >= 0xD800 && value <= 0xDFFF) return std::nullopt;  // no surrogate pairs in this schema
                    if (value < 0x80) {
                        out.push_back(static_cast<char>(value));
                    } else if (value < 0x800) {
                        out.push_back(static_cast<char>(0xC0 | (value >> 6)));
                        out.push_back(static_cast<char>(0x80 | (value & 0x3F)));
                    } else {
                        out.push_back(static_cast<char>(0xE0 | (value >> 12)));
                        out.push_back(static_cast<char>(0x80 | ((value >> 6) & 0x3F)));
                        out.push_back(static_cast<char>(0x80 | (value & 0x3F)));
                    }
                    break;
                }
                default: return std::nullopt;
            }
        }
        return std::nullopt;
    }
    std::optional<Json> parseValue(int depth) {
        if (depth > 64) return std::nullopt;
        skip();
        if (pos_ >= text_.size()) return std::nullopt;
        char c = text_[pos_];
        if (c == 'n') {
            if (text_.compare(pos_, 4, "null") != 0) return std::nullopt;
            pos_ += 4;
            return Json(nullptr);
        }
        if (c == 't') {
            if (text_.compare(pos_, 4, "true") != 0) return std::nullopt;
            pos_ += 4;
            return Json(true);
        }
        if (c == 'f') {
            if (text_.compare(pos_, 5, "false") != 0) return std::nullopt;
            pos_ += 5;
            return Json(false);
        }
        if (c == '"') {
            auto s = string();
            if (!s) return std::nullopt;
            return Json(std::move(*s));
        }
        if (c == '[') {
            ++pos_;
            Json::Array array;
            skip();
            if (consume(']')) return Json(std::move(array));
            while (true) {
                auto item = parseValue(depth + 1);
                if (!item) return std::nullopt;
                array.push_back(std::move(*item));
                skip();
                if (consume(']')) return Json(std::move(array));
                if (!consume(',')) return std::nullopt;
            }
        }
        if (c == '{') {
            ++pos_;
            Json::Object object;
            skip();
            if (consume('}')) return Json(std::move(object));
            while (true) {
                skip();
                auto key = string();
                if (!key) return std::nullopt;
                skip();
                if (!consume(':')) return std::nullopt;
                auto item = parseValue(depth + 1);
                if (!item) return std::nullopt;
                if (!object.emplace(std::move(*key), std::move(*item)).second) return std::nullopt;
                skip();
                if (consume('}')) return Json(std::move(object));
                if (!consume(',')) return std::nullopt;
            }
        }
        if (c == '-' || (c >= '0' && c <= '9')) {
            std::size_t start = pos_;
            if (text_[pos_] == '-') ++pos_;
            if (pos_ >= text_.size() || text_[pos_] < '0' || text_[pos_] > '9') return std::nullopt;
            if (text_[pos_] == '0') {
                ++pos_;
            } else {
                while (pos_ < text_.size() && text_[pos_] >= '0' && text_[pos_] <= '9') ++pos_;
            }
            bool floating = false;
            if (pos_ < text_.size() && text_[pos_] == '.') {
                floating = true;
                ++pos_;
                std::size_t digits = pos_;
                while (pos_ < text_.size() && text_[pos_] >= '0' && text_[pos_] <= '9') ++pos_;
                if (pos_ == digits) return std::nullopt;
            }
            if (pos_ < text_.size() && (text_[pos_] == 'e' || text_[pos_] == 'E')) {
                floating = true;
                ++pos_;
                if (pos_ < text_.size() && (text_[pos_] == '+' || text_[pos_] == '-')) ++pos_;
                std::size_t digits = pos_;
                while (pos_ < text_.size() && text_[pos_] >= '0' && text_[pos_] <= '9') ++pos_;
                if (pos_ == digits) return std::nullopt;
            }
            auto token = text_.substr(start, pos_ - start);
            if (!floating) {
                errno = 0;
                char* endp = nullptr;
                long long v = std::strtoll(token.c_str(), &endp, 10);
                if (errno != 0 || endp != token.c_str() + token.size()) return std::nullopt;
                return Json(static_cast<std::int64_t>(v));
            }
            errno = 0;
            char* endp = nullptr;
            double v = std::strtod(token.c_str(), &endp);
            if (errno != 0 || endp != token.c_str() + token.size() || !std::isfinite(v)) return std::nullopt;
            return Json(v);
        }
        return std::nullopt;
    }
};

}  // namespace

std::string Json::dump() const {
    std::string out;
    dumpInto(*this, out);
    return out;
}

std::optional<Json> Json::parse(const std::string& text, std::string* error) {
    if (text.size() > 8 * 1024 * 1024) {
        if (error) *error = "document too large";
        return std::nullopt;
    }
    Parser parser(text);
    auto value = parser.parse();
    if (!value && error) *error = "invalid json";
    return value;
}

std::string base64Encode(std::span<const std::uint8_t> bytes) {
    static constexpr char alphabet[] =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string out;
    out.reserve(((bytes.size() + 2) / 3) * 4);
    std::size_t i = 0;
    while (i + 3 <= bytes.size()) {
        std::uint32_t v = (std::uint32_t(bytes[i]) << 16) | (std::uint32_t(bytes[i + 1]) << 8) | bytes[i + 2];
        out.push_back(alphabet[(v >> 18) & 63]);
        out.push_back(alphabet[(v >> 12) & 63]);
        out.push_back(alphabet[(v >> 6) & 63]);
        out.push_back(alphabet[v & 63]);
        i += 3;
    }
    if (i + 1 == bytes.size()) {
        std::uint32_t v = std::uint32_t(bytes[i]) << 16;
        out.push_back(alphabet[(v >> 18) & 63]);
        out.push_back(alphabet[(v >> 12) & 63]);
        out += "==";
    } else if (i + 2 == bytes.size()) {
        std::uint32_t v = (std::uint32_t(bytes[i]) << 16) | (std::uint32_t(bytes[i + 1]) << 8);
        out.push_back(alphabet[(v >> 18) & 63]);
        out.push_back(alphabet[(v >> 12) & 63]);
        out.push_back(alphabet[(v >> 6) & 63]);
        out.push_back('=');
    }
    return out;
}

std::optional<Bytes> base64Decode(const std::string& text) {
    auto value = [](char c) -> int {
        if (c >= 'A' && c <= 'Z') return c - 'A';
        if (c >= 'a' && c <= 'z') return c - 'a' + 26;
        if (c >= '0' && c <= '9') return c - '0' + 52;
        if (c == '+') return 62;
        if (c == '/') return 63;
        return -1;
    };
    if (text.size() % 4 != 0) return std::nullopt;
    Bytes out;
    out.reserve(text.size() / 4 * 3);
    for (std::size_t i = 0; i < text.size(); i += 4) {
        int a = value(text[i]);
        int b = value(text[i + 1]);
        int c = text[i + 2] == '=' ? -2 : value(text[i + 2]);
        int d = text[i + 3] == '=' ? -2 : value(text[i + 3]);
        if (a < 0 || b < 0 || c == -1 || d == -1) return std::nullopt;
        if (c == -2 && d != -2) return std::nullopt;
        if (i + 4 != text.size() && (c == -2 || d == -2)) return std::nullopt;
        out.push_back(static_cast<std::uint8_t>((a << 2) | (b >> 4)));
        if (c >= 0) out.push_back(static_cast<std::uint8_t>(((b & 15) << 4) | (c >> 2)));
        if (d >= 0) out.push_back(static_cast<std::uint8_t>(((c & 3) << 6) | d));
    }
    return out;
}

}  // namespace dfw
