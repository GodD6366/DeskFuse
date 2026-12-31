#include "app/screen_layout.hpp"

#include <algorithm>
#include <cmath>
#include <limits>
#include <set>

namespace dfw {

namespace {

bool validInputText(std::string_view value, std::size_t maximumBytes);

LayoutRect unionRects(const std::vector<LayoutRect>& rects) {
    if (rects.empty()) return {};
    double minX = rects[0].minX();
    double minY = rects[0].minY();
    double maxX = rects[0].maxX();
    double maxY = rects[0].maxY();
    for (std::size_t i = 1; i < rects.size(); ++i) {
        minX = std::min(minX, rects[i].minX());
        minY = std::min(minY, rects[i].minY());
        maxX = std::max(maxX, rects[i].maxX());
        maxY = std::max(maxY, rects[i].maxY());
    }
    return {minX, minY, maxX - minX, maxY - minY};
}

bool overlap(const LayoutRect& a, const LayoutRect& b) {
    return std::min(a.maxX(), b.maxX()) - std::max(a.minX(), b.minX()) > ScreenLayoutEngine::kContactTolerance &&
           std::min(a.maxY(), b.maxY()) - std::max(a.minY(), b.minY()) > ScreenLayoutEngine::kContactTolerance;
}

// Win32 supplies physical desktop coordinates. Dividing each monitor's global
// origin by its own DPI can create a gap or overlap between adjacent monitors.
// Lay out from the primary monitor along physical edges, without changing the
// logical origins advertised to the input injector.
void arrangeLocalDisplays(std::vector<LayoutDisplay>& displays) {
    if (displays.size() < 2) return;
    auto primary = std::find_if(displays.begin(), displays.end(), [](const auto& d) {
        return d.nativeBounds.contains(0, 0);
    });
    if (primary == displays.end()) primary = displays.begin();
    std::vector<LayoutDisplay*> placed{&*primary};
    for (std::size_t i = 0; i < placed.size(); ++i) {
        const auto& a = placed[i]->nativeBounds;
        const auto& anchor = placed[i]->frame;
        for (auto& next : displays) {
            if (std::find(placed.begin(), placed.end(), &next) != placed.end()) continue;
            const auto& b = next.nativeBounds;
            const bool beside = a.maxX() == b.minX() || b.maxX() == a.minX();
            const bool stacked = a.maxY() == b.minY() || b.maxY() == a.minY();
            if (!beside && !stacked) continue;
            const double start = beside ? a.y : a.x;
            const double size = beside ? a.height : a.width;
            const double otherStart = beside ? b.y : b.x;
            const double otherSize = beside ? b.height : b.width;
            if (otherStart >= start + size || start >= otherStart + otherSize) continue;
            const double low = beside ? anchor.y : anchor.x;
            const double span = beside ? anchor.height : anchor.width;
            const double otherSpan = beside ? next.frame.height : next.frame.width;
            const double delta = otherStart - start;
            double along = low + delta * (delta >= 0 ? span / size : otherSpan / otherSize);
            if (delta != 0 && otherStart + otherSize == start + size) along = low + span - otherSpan;
            along = std::clamp(std::round(along), low - otherSpan + 1, low + span - 1);
            auto frame = next.frame;
            if (beside) {
                frame.x = a.maxX() == b.minX() ? anchor.maxX() : anchor.x - frame.width;
                frame.y = along;
            } else {
                frame.x = along;
                frame.y = a.maxY() == b.minY() ? anchor.maxY() : anchor.y - frame.height;
            }
            if (std::any_of(placed.begin(), placed.end(), [&](const auto* p) { return overlap(p->frame, frame); }))
                continue;
            next.frame = frame;
            placed.push_back(&next);
        }
    }
}

// Layout identity is the full SPKI fingerprint, never the device label.
std::string canonicalFingerprint(const std::string& value) {
    if (value.size() != 64) return {};
    const auto bytes = unhex(value);
    return bytes ? hex(*bytes) : std::string{};
}

bool validLayoutRect(const LayoutRect& rect, bool native) {
    return rect.width >= 1 && rect.height >= 1 &&
           (!native || (rect.width <= 1e6 && rect.height <= 1e6)) &&
           std::abs(rect.minX()) <= 1e6 && std::abs(rect.maxX()) <= 1e6 &&
           std::abs(rect.minY()) <= 1e6 && std::abs(rect.maxY()) <= 1e6;
}

Json layoutRectJson(const LayoutRect& rect) {
    return Json::Object{{"x", rect.x}, {"y", rect.y}, {"width", rect.width}, {"height", rect.height}};
}

std::optional<LayoutRect> readLayoutRect(const Json* object) {
    if (!object) return std::nullopt;
    const auto* x = object->find("x");
    const auto* y = object->find("y");
    const auto* width = object->find("width");
    const auto* height = object->find("height");
    if (!x || !x->isNumber() || !y || !y->isNumber() ||
        !width || !width->isNumber() || !height || !height->isNumber()) return std::nullopt;
    return LayoutRect{x->asDouble(), y->asDouble(), width->asDouble(), height->asDouble()};
}

// Enforce the same limits as ScreenLayout.validateStructure, including
// displays belonging to other peers in a Mac author's multi-device layout.
bool validLayoutDisplays(const std::vector<LayoutDisplay>& displays) {
    if (displays.empty() || displays.size() > 32) return false;
    std::map<std::string, std::set<std::string>> ids;
    for (std::size_t i = 0; i < displays.size(); ++i) {
        const auto& display = displays[i];
        if (display.deviceFingerprint.empty() || !validInputText(display.displayId, 128) ||
            !validInputText(display.name, 128) || !validLayoutRect(display.frame, false) ||
            !validLayoutRect(display.advertisedBounds, true)) return false;
        auto& group = ids[display.deviceFingerprint];
        if (!group.insert(display.displayId).second || group.size() > 16 || ids.size() > 9) return false;
        for (std::size_t j = 0; j < i; ++j) {
            if (overlap(display.frame, displays[j].frame)) return false;
        }
    }
    return true;
}

}  // namespace

bool ScreenLayoutEngine::groupsOverlap(const std::vector<LayoutRect>& moving,
                                       const std::vector<LayoutRect>& stationary,
                                       double dx, double dy) {
    for (auto a : moving) {
        a.x += dx;
        a.y += dy;
        for (const auto& b : stationary) {
            if (overlap(a, b)) return true;
        }
    }
    return false;
}

void ScreenLayoutEngine::rebuild(const std::string& localFp,
                                 const std::vector<DisplayDescriptor>& localDisplays,
                                 double localScale,
                                 const std::string& peerFp,
                                 const std::vector<DisplayDescriptor>& peerDisplays,
                                 bool peerIncluded,
                                 std::optional<std::pair<double, double>> savedPeerOffset) {
    localFp_ = localFp;
    peerFp_ = peerFp;
    displays_.clear();
    seams_.clear();
    peerOffset_.reset();

    const double scale = (std::isfinite(localScale) && localScale >= 0.5 && localScale <= 6.0)
                             ? localScale
                             : 1.0;

    // 1. Place local displays rigidly in logical pt space, anchored at (0, 0).
    std::vector<LayoutRect> localRects;
    for (const auto& d : localDisplays) {
        if (d.width < 1 || d.height < 1) continue;
        const auto ld = toLogicalDisplay(d, scale);
        LayoutDisplay item;
        item.deviceFingerprint = localFp_;
        item.displayId = d.id;
        item.name = d.name;
        item.isLocal = true;
        item.nativeBounds = {d.x, d.y, d.width, d.height};
        item.advertisedBounds = {ld.x, ld.y, ld.width, ld.height};
        item.frame = item.advertisedBounds;
        displays_.push_back(std::move(item));
    }
    arrangeLocalDisplays(displays_);
    for (const auto& d : displays_) localRects.push_back(d.frame);
    const auto localOrigin = unionRects(localRects);
    for (std::size_t i = 0; i < displays_.size(); ++i) {
        localRects[i].x -= localOrigin.x;
        localRects[i].y -= localOrigin.y;
        displays_[i].frame = localRects[i];
    }

    if (!peerIncluded || peerDisplays.empty() || localRects.empty() || peerFp_.empty()) {
        recomputeSeams();
        return;
    }

    // 2. Normalize peer displays to their own top-left origin before applying offset.
    double peerMinX = peerDisplays[0].x;
    double peerMinY = peerDisplays[0].y;
    for (const auto& d : peerDisplays) {
        peerMinX = std::min(peerMinX, d.x);
        peerMinY = std::min(peerMinY, d.y);
    }

    std::vector<LayoutRect> basePeerRects;
    std::vector<LayoutDisplay> peerItems;
    for (const auto& d : peerDisplays) {
        if (d.width < 1 || d.height < 1) continue;
        LayoutDisplay item;
        item.deviceFingerprint = peerFp_;
        item.displayId = d.id;
        item.name = d.name;
        item.isLocal = false;
        item.nativeBounds = {d.x, d.y, d.width, d.height};
        item.advertisedBounds = item.nativeBounds;
        item.frame = {d.x - peerMinX, d.y - peerMinY, d.width, d.height};
        basePeerRects.push_back(item.frame);
        peerItems.push_back(std::move(item));
    }
    if (peerItems.empty()) {
        recomputeSeams();
        return;
    }

    // Default placement: flush right of local displays, bottom-aligned (exact macOS default!).
    const auto localUnion = unionRects(localRects);
    const auto peerUnion = unionRects(basePeerRects);
    double ox = localUnion.maxX();
    double oy = localUnion.maxY() - peerUnion.height;

    if (savedPeerOffset && std::abs(savedPeerOffset->first) <= 1e6 &&
        std::abs(savedPeerOffset->second) <= 1e6) {
        ox = savedPeerOffset->first;
        oy = savedPeerOffset->second;
    }

    for (auto& p : peerItems) {
        p.frame.x += ox;
        p.frame.y += oy;
        displays_.push_back(std::move(p));
    }
    peerOffset_ = std::make_pair(ox, oy);
    recomputeSeams();
    // Keep valid saved offsets exact. Magnetic alignment is for editing or
    // repairing a disconnected/overlapping group after a topology change.
    if ((!hasPeerSeam() || groupsOverlap(basePeerRects, localRects, ox, oy)) && !commitMovePeer(0, 0)) {
        for (std::size_t i = 0; i < basePeerRects.size(); ++i) {
            auto& frame = displays_[localRects.size() + i].frame;
            frame.x = basePeerRects[i].x + localUnion.maxX();
            frame.y = basePeerRects[i].y + localUnion.maxY() - peerUnion.height;
        }
        peerOffset_ = std::make_pair(localUnion.maxX(), localUnion.maxY() - peerUnion.height);
        recomputeSeams();
    }
}

bool ScreenLayoutEngine::hasPeerSeam() const {
    return std::any_of(seams_.begin(), seams_.end(), [](const auto& seam) { return seam.crossDevice; });
}

std::optional<Bytes> ScreenLayoutEngine::encodeLayoutSync(std::uint64_t revision) const {
    const auto local = canonicalFingerprint(localFp_);
    const auto peer = canonicalFingerprint(peerFp_);
    if (!peerOffset_ || local.empty() || peer.empty() || local == peer || revision == 0 ||
        revision > static_cast<std::uint64_t>(std::numeric_limits<std::int64_t>::max()) ||
        !validLayoutDisplays(displays_) || !hasPeerSeam())
        return std::nullopt;
    Json::Array entries;
    for (const auto& display : displays_) {
        Json::Object key{{"deviceFingerprint", display.isLocal ? local : peer}, {"displayID", display.displayId}};
        entries.emplace_back(Json::Object{
            {"key", std::move(key)}, {"name", display.name}, {"role", display.isLocal ? "local" : "remote"},
            {"frame", layoutRectJson(display.frame)}, {"nativeBounds", layoutRectJson(display.advertisedBounds)}});
    }
    const Json document = Json::Object{{"schema", 1}, {"revision", static_cast<std::int64_t>(revision)},
                                       {"localDevice", local}, {"displays", std::move(entries)}};
    const auto text = document.dump();
    if (text.size() > inputLayoutPayloadMaximum) return std::nullopt;
    return Bytes(text.begin(), text.end());
}

bool ScreenLayoutEngine::applyLayoutSync(const Bytes& payload, bool savedLocally) {
    if (!peerOffset_ || payload.empty() || payload.size() > inputLayoutPayloadMaximum) return false;
    const auto local = canonicalFingerprint(localFp_);
    const auto peer = canonicalFingerprint(peerFp_);
    if (local.empty() || peer.empty() || local == peer) return false;
    const auto document = Json::parse(std::string(payload.begin(), payload.end()));
    if (!document) return false;
    const auto* schema = document->find("schema");
    const auto* revision = document->find("revision");
    const auto* owner = document->find("localDevice");
    const auto* entries = document->find("displays");
    const auto& author = savedLocally ? local : peer;
    if (!schema || !schema->isInteger() || schema->asInt() != 1 ||
        !revision || !revision->isInteger() || revision->asInt() <= 0 ||
        !owner || !owner->isString() || canonicalFingerprint(owner->asString()) != author ||
        !entries || !entries->isArray() || entries->asArray().size() > 32) return false;

    std::vector<LayoutDisplay> incoming;
    for (const auto& entry : entries->asArray()) {
        const auto* key = entry.find("key");
        const auto* device = key ? key->find("deviceFingerprint") : nullptr;
        const auto* id = key ? key->find("displayID") : nullptr;
        const auto* role = entry.find("role");
        const auto* name = entry.find("name");
        const auto frame = readLayoutRect(entry.find("frame"));
        const auto bounds = readLayoutRect(entry.find("nativeBounds"));
        if (!device || !device->isString() || !id || !id->isString() || !role || !role->isString() ||
            !name || !name->isString() || !frame || !bounds) return false;
        const auto fp = canonicalFingerprint(device->asString());
        if (role->asString() != (fp == author ? "local" : "remote")) return false;
        incoming.push_back({fp, id->asString(), name->asString(), fp == local, *frame, {}, *bounds});
    }
    if (!validLayoutDisplays(incoming)) return false;

    // After a DPI or monitor change, only a saved local document may provide
    // scale hints. Keep the freshly arranged frames and all current identities.
    const auto restoreScales = [&] {
        if (!savedLocally) return false;
        bool restored = false;
        for (const auto& device : {local, peer}) {
            const auto match = std::find_if(incoming.begin(), incoming.end(), [&](const auto& item) {
                return item.deviceFingerprint == device && findDisplay(device, item.displayId);
            });
            if (match == incoming.end() || match->layoutScale() == 1.0) continue;
            if (auto resized = scaled({device == local, match->layoutScale(), 4})) {
                *this = std::move(*resized);
                restored = true;
            }
        }
        return restored;
    };

    // Retarget by identity, never by list order. Preserve the native pixels
    // used by the Windows injector and reject stale topology atomically.
    auto next = *this;
    std::vector<LayoutRect> localRects, peerRects;
    for (const auto& item : incoming) {
        if (!item.isLocal && item.deviceFingerprint != peer) continue;
        const auto found = std::find_if(next.displays_.begin(), next.displays_.end(), [&](const auto& display) {
            return display.isLocal == item.isLocal && display.displayId == item.displayId;
        });
        if (found == next.displays_.end() || found->advertisedBounds != item.advertisedBounds) return restoreScales();
        found->frame = item.frame;
        (item.isLocal ? localRects : peerRects).push_back(item.frame);
    }
    if (localRects.empty() || peerRects.empty() || localRects.size() + peerRects.size() != displays_.size())
        return restoreScales();
    const auto origin = unionRects(localRects);
    const auto remote = unionRects(peerRects);
    // A common translation preserves seams and offsets, including offsets
    // smaller than the editor's 48 pt magnetic alignment threshold.
    for (auto& display : next.displays_) {
        display.frame.x -= origin.x;
        display.frame.y -= origin.y;
        if (!validLayoutRect(display.frame, false)) return false;
    }
    next.peerOffset_ = std::make_pair(remote.x - origin.x, remote.y - origin.y);
    next.recomputeSeams();
    if (!next.hasPeerSeam()) return false;
    *this = std::move(next);
    return true;
}

SnapResult ScreenLayoutEngine::previewMovePeer(double dx, double dy,
                                               std::optional<double> snapDistance) const {
    if (!std::isfinite(dx) || !std::isfinite(dy)) return {};

    std::vector<LayoutRect> moving;
    std::vector<LayoutRect> stationary;
    for (const auto& d : displays_) {
        if (!d.isLocal) moving.push_back(d.frame);
        else stationary.push_back(d.frame);
    }
    if (moving.empty() || stationary.empty()) return {dx, dy, false, std::nullopt, std::nullopt, std::nullopt};

    const double alignThreshold = snapDistance.value_or(48.0);

    // Check raw overlap preference (matching ScreenLayoutSnap.swift:68-84).
    double maxOverlapArea = 0.0;
    std::optional<bool> overlapPrefersHorizontal;
    for (const auto& a : moving) {
        for (const auto& b : stationary) {
            const double ox = std::min(a.maxX() + dx, b.maxX()) - std::max(a.minX() + dx, b.minX());
            const double oy = std::min(a.maxY() + dy, b.maxY()) - std::max(a.minY() + dy, b.minY());
            if (ox > kContactTolerance && oy > kContactTolerance) {
                const double area = ox * oy;
                if (area > maxOverlapArea) {
                    maxOverlapArea = area;
                    overlapPrefersHorizontal = (ox <= oy);
                }
            }
        }
    }

    struct Candidate {
        double cost = 0;
        double correction = 0;
        double x = 0;
        double y = 0;
        ScreenEdge edge = ScreenEdge::right;
        std::optional<double> guideX;
        std::optional<double> guideY;
    };

    std::vector<Candidate> candidates;
    for (const auto& af : moving) {
        for (const auto& bf : stationary) {
            for (bool horizontal : {true, false}) {
                const double aStart = horizontal ? af.minY() : af.minX();
                const double aSize = horizontal ? af.height : af.width;
                const double bStart = horizontal ? bf.minY() : bf.minX();
                const double bSize = horizontal ? bf.height : bf.width;
                const double desired = horizontal ? dy : dx;

                const double minOverlap = std::max(kMinSeamLength, std::min(32.0, std::min(aSize * 0.5, bSize * 0.5)));
                const double low = bStart - aStart - aSize + minOverlap;
                const double high = bStart + bSize - aStart - minOverlap;
                if (low > high) continue;

                const std::pair<double, double> aligned[3] = {
                    {bStart - aStart, bStart},
                    {bStart + bSize - aStart - aSize, bStart + bSize},
                    {bStart + bSize * 0.5 - aStart - aSize * 0.5, bStart + bSize * 0.5},
                };

                double along = std::clamp(desired, low, high);
                std::optional<double> crossGuide;
                double bestDist = std::numeric_limits<double>::infinity();
                for (const auto& al : aligned) {
                    const double dist = std::abs(al.first - desired);
                    if (dist < bestDist && dist <= alignThreshold &&
                        al.first >= low - kContactTolerance && al.first <= high + kContactTolerance) {
                        bestDist = dist;
                        along = std::clamp(al.first, low, high);
                        crossGuide = al.second;
                    }
                }

                const std::pair<double, std::optional<double>> crossValues[3] = {
                    {along, crossGuide},
                    {low, std::nullopt},
                    {high, std::nullopt},
                };

                struct SeamOpt {
                    double delta;
                    ScreenEdge edge;
                    double guide;
                };
                const SeamOpt seams2[2] = {
                    horizontal ? SeamOpt{bf.minX() - af.maxX(), ScreenEdge::left, bf.minX()}
                               : SeamOpt{bf.minY() - af.maxY(), ScreenEdge::above, bf.minY()},
                    horizontal ? SeamOpt{bf.maxX() - af.minX(), ScreenEdge::right, bf.maxX()}
                               : SeamOpt{bf.maxY() - af.minY(), ScreenEdge::below, bf.maxY()},
                };

                for (const auto& cross : crossValues) {
                    for (const auto& seam : seams2) {
                        const double candX = horizontal ? seam.delta : cross.first;
                        const double candY = horizontal ? cross.first : seam.delta;
                        const double correction = std::hypot(candX - dx, candY - dy);
                        if (snapDistance.has_value() && correction > *snapDistance) continue;
                        if (groupsOverlap(moving, stationary, candX, candY)) continue;

                        double cost = correction;
                        if (overlapPrefersHorizontal.has_value() && *overlapPrefersHorizontal != horizontal) {
                            cost += 12.0;
                        }
                        Candidate c;
                        c.cost = cost;
                        c.correction = correction;
                        c.x = candX;
                        c.y = candY;
                        c.edge = seam.edge;
                        c.guideX = horizontal ? std::optional<double>(seam.guide) : cross.second;
                        c.guideY = horizontal ? cross.second : std::optional<double>(seam.guide);
                        candidates.push_back(c);
                    }
                }
            }
        }
    }

    if (candidates.empty()) {
        return {dx, dy, false, std::nullopt, std::nullopt, std::nullopt};
    }

    std::sort(candidates.begin(), candidates.end(), [](const Candidate& a, const Candidate& b) {
        if (a.cost != b.cost) return a.cost < b.cost;
        if (a.correction != b.correction) return a.correction < b.correction;
        if (a.x != b.x) return a.x < b.x;
        return a.y < b.y;
    });

    const auto& best = candidates[0];
    return {best.x, best.y, true, best.guideX, best.guideY, best.edge};
}

std::optional<std::pair<double, double>> ScreenLayoutEngine::commitMovePeer(double dx, double dy) {
    const auto snapped = previewMovePeer(dx, dy, std::nullopt);
    if (!snapped.snapped) return std::nullopt;
    for (auto& d : displays_) {
        if (!d.isLocal) {
            d.frame.x += snapped.dx;
            d.frame.y += snapped.dy;
        }
    }
    if (peerOffset_.has_value()) {
        peerOffset_->first += snapped.dx;
        peerOffset_->second += snapped.dy;
    }
    recomputeSeams();
    return peerOffset_;
}

std::optional<ScreenLayoutEngine> ScreenLayoutEngine::scaled(const LayoutScaleEdit& edit) const {
    if (!peerOffset_ || !std::isfinite(edit.scale) || edit.scale < 0.5 || edit.scale > 2.0 ||
        edit.corner < 0 || edit.corner > 4) return std::nullopt;

    // Use the same seam for all monitors on the selected computer. Its normal
    // coordinate stays fixed, so growing a display never opens a gap at the join.
    const LayoutSeam* joint = nullptr;
    for (const auto& seam : seams_) {
        if (!seam.crossDevice || seam.sourceDevice != (edit.local ? localFp_ : peerFp_)) continue;
        if (!joint || seam.overlapHigh - seam.overlapLow > joint->overlapHigh - joint->overlapLow)
            joint = &seam;
    }
    if (!joint) return std::nullopt;
    const auto* source = findDisplay(joint->sourceDevice, joint->sourceDisplayId);
    const auto* target = findDisplay(joint->targetDevice, joint->targetDisplayId);
    if (!source || !target || !validLayoutRect(source->advertisedBounds, true)) return std::nullopt;
    const double scale = std::round(edit.scale * 100.0) / 100.0;
    const double factorX = scale * source->advertisedBounds.width / source->frame.width;
    const double factorY = scale * source->advertisedBounds.height / source->frame.height;
    if (std::abs(factorX - 1.0) < 1e-9 && std::abs(factorY - 1.0) < 1e-9) return *this;

    const bool vertical = isVerticalEdge(joint->sourceEdge);
    const auto& a = source->frame;
    const auto& b = target->frame;
    const double start = vertical ? a.minY() : a.minX();
    const double end = vertical ? a.maxY() : a.maxX();
    const double middle = (start + end) * 0.5;
    // Equal screens match all three alignments. Prefer centring in that case.
    double along = middle;
    if (std::abs(middle - (vertical ? b.midY() : b.midX())) > kContactTolerance) {
        if (std::abs(start - (vertical ? b.minY() : b.minX())) <= kContactTolerance) along = start;
        else if (std::abs(end - (vertical ? b.maxY() : b.maxX())) <= kContactTolerance) along = end;
        else if (edit.corner == 4) along = (joint->overlapLow + joint->overlapHigh) * 0.5;
        else along = (vertical ? edit.corner < 2 : edit.corner % 2 == 0) ? joint->overlapHigh : joint->overlapLow;
    }
    const double anchorX = vertical ? joint->seamCoord : along;
    const double anchorY = vertical ? along : joint->seamCoord;

    // Scale the already arranged desktop. On mixed-DPI Windows the advertised
    // origins may overlap, while nativeBounds must stay in physical pixels.
    auto next = *this;
    std::vector<LayoutRect> local, remote;
    for (auto& display : next.displays_) {
        auto& f = display.frame;
        if (display.isLocal == edit.local) {
            f.x = anchorX + (f.x - anchorX) * factorX;
            f.y = anchorY + (f.y - anchorY) * factorY;
            f.width = display.advertisedBounds.width * scale;
            f.height = display.advertisedBounds.height * scale;
        }
        (display.isLocal ? local : remote).push_back(f);
    }
    const auto origin = unionRects(local);
    const auto peer = unionRects(remote);
    for (auto& display : next.displays_) {
        display.frame.x -= origin.x;
        display.frame.y -= origin.y;
    }
    next.peerOffset_ = std::make_pair(peer.x - origin.x, peer.y - origin.y);
    if (!validLayoutDisplays(next.displays_)) return std::nullopt;
    next.recomputeSeams();
    if (std::none_of(next.seams_.begin(), next.seams_.end(), [&](const auto& seam) {
            return seam.sourceDevice == joint->sourceDevice && seam.sourceDisplayId == joint->sourceDisplayId &&
                   seam.targetDevice == joint->targetDevice && seam.targetDisplayId == joint->targetDisplayId &&
                   seam.sourceEdge == joint->sourceEdge;
        })) return std::nullopt;
    return next;
}

void ScreenLayoutEngine::recomputeSeams() {
    seams_.clear();
    for (std::size_t i = 0; i < displays_.size(); ++i) {
        const auto& a = displays_[i];
        for (std::size_t j = 0; j < displays_.size(); ++j) {
            if (i == j) continue;
            const auto& b = displays_[j];
            const bool crossDev = a.deviceFingerprint != b.deviceFingerprint;

            // Right of a touching left of b
            if (std::abs(a.frame.maxX() - b.frame.minX()) <= kContactTolerance) {
                const double lo = std::max(a.frame.minY(), b.frame.minY());
                const double hi = std::min(a.frame.maxY(), b.frame.maxY());
                if (hi - lo >= kMinSeamLength) {
                    seams_.push_back({a.deviceFingerprint, a.displayId, ScreenEdge::right,
                                      b.deviceFingerprint, b.displayId, ScreenEdge::left,
                                      lo, hi, a.frame.maxX(), crossDev});
                }
            }
            // Left of a touching right of b
            if (std::abs(a.frame.minX() - b.frame.maxX()) <= kContactTolerance) {
                const double lo = std::max(a.frame.minY(), b.frame.minY());
                const double hi = std::min(a.frame.maxY(), b.frame.maxY());
                if (hi - lo >= kMinSeamLength) {
                    seams_.push_back({a.deviceFingerprint, a.displayId, ScreenEdge::left,
                                      b.deviceFingerprint, b.displayId, ScreenEdge::right,
                                      lo, hi, a.frame.minX(), crossDev});
                }
            }
            // Above of a touching below of b
            if (std::abs(a.frame.minY() - b.frame.maxY()) <= kContactTolerance) {
                const double lo = std::max(a.frame.minX(), b.frame.minX());
                const double hi = std::min(a.frame.maxX(), b.frame.maxX());
                if (hi - lo >= kMinSeamLength) {
                    seams_.push_back({a.deviceFingerprint, a.displayId, ScreenEdge::above,
                                      b.deviceFingerprint, b.displayId, ScreenEdge::below,
                                      lo, hi, a.frame.minY(), crossDev});
                }
            }
            // Below of a touching above of b
            if (std::abs(a.frame.maxY() - b.frame.minY()) <= kContactTolerance) {
                const double lo = std::max(a.frame.minX(), b.frame.minX());
                const double hi = std::min(a.frame.maxX(), b.frame.maxX());
                if (hi - lo >= kMinSeamLength) {
                    seams_.push_back({a.deviceFingerprint, a.displayId, ScreenEdge::below,
                                      b.deviceFingerprint, b.displayId, ScreenEdge::above,
                                      lo, hi, a.frame.maxY(), crossDev});
                }
            }
        }
    }
}

const LayoutDisplay* ScreenLayoutEngine::findDisplay(const std::string& deviceFp,
                                                     const std::string& displayId) const {
    for (const auto& d : displays_) {
        if (d.deviceFingerprint == deviceFp && d.displayId == displayId) return &d;
    }
    return nullptr;
}

const LayoutDisplay* ScreenLayoutEngine::localDisplayAt(double nativeX, double nativeY) const {
    const LayoutDisplay* fallback = nullptr;
    for (const auto& d : displays_) {
        if (!d.isLocal) continue;
        if (!fallback) fallback = &d;
        if (d.nativeBounds.contains(nativeX, nativeY)) return &d;
    }
    return fallback;
}

CrossingDecision ScreenLayoutEngine::decideCrossing(const std::string& activeDeviceFp,
                                                    const std::string& activeDisplayId,
                                                    double prevX, double prevY,
                                                    double curX, double curY,
                                                    bool pointerIsClamped) const {
    const auto* source = findDisplay(activeDeviceFp, activeDisplayId);
    if (!source) return {};

    struct EdgeCandidate {
        ScreenEdge edge;
        double distance;
        double outward;
        double layoutAlong;
        std::vector<const LayoutSeam*> matchingSeams;
    };

    std::vector<EdgeCandidate> candidates;
    const auto& nb = source->nativeBounds;
    const auto& fr = source->frame;

    for (ScreenEdge edge : {ScreenEdge::left, ScreenEdge::right, ScreenEdge::above, ScreenEdge::below}) {
        double distance = 0;
        double outward = 0;
        double alongFrac = 0;
        switch (edge) {
            case ScreenEdge::right:
                distance = nb.x + nb.width - 1.0 - curX;
                outward = curX - prevX;
                alongFrac = (curY - nb.y) / nb.height;
                break;
            case ScreenEdge::left:
                distance = curX - nb.x;
                outward = prevX - curX;
                alongFrac = (curY - nb.y) / nb.height;
                break;
            case ScreenEdge::above:
                distance = curY - nb.y;
                outward = prevY - curY;
                alongFrac = (curX - nb.x) / nb.width;
                break;
            case ScreenEdge::below:
                distance = nb.y + nb.height - 1.0 - curY;
                outward = curY - prevY;
                alongFrac = (curX - nb.x) / nb.width;
                break;
        }

        const bool triggered = pointerIsClamped ? (distance <= kLocalEdgeInset) : (distance < 0.0);
        if (!triggered || outward <= 0.0) continue;

        alongFrac = std::clamp(alongFrac, 0.0, 1.0);
        const double layoutAlong = isVerticalEdge(edge)
                                       ? (fr.minY() + alongFrac * fr.height)
                                       : (fr.minX() + alongFrac * fr.width);

        std::vector<const LayoutSeam*> matching;
        for (const auto& s : seams_) {
            if (s.sourceDevice != source->deviceFingerprint ||
                s.sourceDisplayId != source->displayId || s.sourceEdge != edge) {
                continue;
            }
            if (layoutAlong >= s.overlapLow - kContactTolerance &&
                layoutAlong <= s.overlapHigh + kContactTolerance) {
                // While on local Windows, skip local-to-local seams (OS handles those natively).
                if (source->isLocal && s.targetDevice == source->deviceFingerprint) continue;
                matching.push_back(&s);
            }
        }
        if (!matching.empty()) {
            candidates.push_back({edge, distance, outward, layoutAlong, std::move(matching)});
        }
    }

    if (candidates.empty()) return {};
    std::sort(candidates.begin(), candidates.end(),
              [](const EdgeCandidate& a, const EdgeCandidate& b) { return a.outward > b.outward; });

    const auto& chosenEdge = candidates[0];
    const LayoutSeam* seam = chosenEdge.matchingSeams[0];
    const auto* target = findDisplay(seam->targetDevice, seam->targetDisplayId);
    if (!target) return {};

    // Scale by full display extents in both directions. Clamp to the last
    // addressable pixel only after mapping the shared layout coordinate.
    const double targetStart = isVerticalEdge(seam->targetEdge) ? target->frame.minY() : target->frame.minX();
    const double targetSpan = isVerticalEdge(seam->targetEdge) ? target->frame.height : target->frame.width;
    const double targetFrac = std::clamp((chosenEdge.layoutAlong - targetStart) / std::max(1.0, targetSpan), 0.0, 1.0);

    const auto& tb = target->nativeBounds;
    const double inset = target->isLocal ? 7.0 : 2.0;
    double entryX = tb.midX();
    double entryY = tb.midY();
    if (isVerticalEdge(seam->targetEdge)) {
        entryY = tb.y + targetFrac * tb.height;
        entryX = (seam->targetEdge == ScreenEdge::left)
                     ? (tb.x + inset)
                     : (tb.x + tb.width - 1.0 - inset);
    } else {
        entryX = tb.x + targetFrac * tb.width;
        entryY = (seam->targetEdge == ScreenEdge::above)
                     ? (tb.y + inset)
                     : (tb.y + tb.height - 1.0 - inset);
    }
    entryX = std::clamp(entryX, tb.x, tb.x + std::max(0.0, tb.width - 1.0));
    entryY = std::clamp(entryY, tb.y, tb.y + std::max(0.0, tb.height - 1.0));

    return {
        true,
        source->deviceFingerprint,
        source->displayId,
        target->deviceFingerprint,
        target->displayId,
        target->isLocal,
        entryX,
        entryY,
        chosenEdge.edge,
        chosenEdge.outward,
        std::min(chosenEdge.layoutAlong - (isVerticalEdge(chosenEdge.edge) ? fr.minY() : fr.minX()),
                 (isVerticalEdge(chosenEdge.edge) ? fr.maxY() : fr.maxX()) - chosenEdge.layoutAlong)
            / (isVerticalEdge(chosenEdge.edge) ? fr.height : fr.width),
        (seam->overlapHigh - seam->overlapLow) / (isVerticalEdge(chosenEdge.edge) ? fr.height : fr.width),
    };
}

Json ScreenLayoutEngine::toJson(const std::string& localDeviceName, const std::string& peerName,
                                bool peerOnline, const std::string& activeRemoteDisplayId) const {
    Json::Array dispArr;
    for (const auto& d : displays_) {
        Json::Object obj;
        obj["deviceFingerprint"] = Json(d.deviceFingerprint);
        obj["displayId"] = Json(d.displayId);
        obj["name"] = Json(d.name);
        obj["deviceLabel"] = Json(d.isLocal ? localDeviceName : peerName);
        obj["isLocal"] = Json(d.isLocal);
        obj["offline"] = Json(!d.isLocal && !peerOnline);
        obj["controlling"] = Json(!d.isLocal && !activeRemoteDisplayId.empty() &&
                                  d.displayId == activeRemoteDisplayId);
        obj["x"] = Json(d.frame.x);
        obj["y"] = Json(d.frame.y);
        obj["width"] = Json(d.frame.width);
        obj["height"] = Json(d.frame.height);
        obj["scale"] = Json(d.layoutScale());
        obj["nativeWidth"] = Json(d.nativeBounds.width);
        obj["nativeHeight"] = Json(d.nativeBounds.height);
        dispArr.emplace_back(std::move(obj));
    }

    Json::Array seamArr;
    for (const auto& s : seams_) {
        if (!s.crossDevice || s.sourceDevice != localFp_) continue;
        Json::Object obj;
        obj["sourceDisplayId"] = Json(s.sourceDisplayId);
        obj["targetDisplayId"] = Json(s.targetDisplayId);
        obj["edge"] = Json(edgeName(s.sourceEdge));
        obj["vertical"] = Json(isVerticalEdge(s.sourceEdge));
        obj["seamCoord"] = Json(s.seamCoord);
        obj["low"] = Json(s.overlapLow);
        obj["high"] = Json(s.overlapHigh);
        seamArr.emplace_back(std::move(obj));
    }

    Json::Object root;
    root["displays"] = Json(std::move(dispArr));
    root["seams"] = Json(std::move(seamArr));
    return Json(std::move(root));
}

namespace {
bool validInputText(std::string_view value, std::size_t maximumBytes) {
    if (value.empty() || value.size() > maximumBytes) return false;
    std::size_t i = 0;
    while (i < value.size()) {
        const auto b0 = static_cast<unsigned char>(value[i]);
        if (b0 < 0x80u) {
            if (b0 < 0x20u || b0 == 0x7Fu) return false;
            ++i;
            continue;
        }
        std::uint32_t cp = 0;
        std::size_t need = 0;
        std::uint32_t minCp = 0;
        if ((b0 & 0xE0u) == 0xC0u) {
            cp = b0 & 0x1Fu;
            need = 2;
            minCp = 0x80u;
        } else if ((b0 & 0xF0u) == 0xE0u) {
            cp = b0 & 0x0Fu;
            need = 3;
            minCp = 0x800u;
        } else if ((b0 & 0xF8u) == 0xF0u) {
            cp = b0 & 0x07u;
            need = 4;
            minCp = 0x10000u;
        } else {
            return false;
        }
        if (i + need > value.size()) return false;
        for (std::size_t j = 1; j < need; ++j) {
            const auto bx = static_cast<unsigned char>(value[i + j]);
            if ((bx & 0xC0u) != 0x80u) return false;
            cp = (cp << 6) | (bx & 0x3Fu);
        }
        if (cp < minCp || cp > 0x10FFFFu) return false;
        if (cp >= 0xD800u && cp <= 0xDFFFu) return false;  // UTF-16 surrogates
        if (cp >= 0x80u && cp <= 0x9Fu) return false;      // C1 control characters
        i += need;
    }
    return true;
}
}  // namespace

// MARK: - Wi-Fi SSID & Same-Desk Proximity Rules

bool isValidWifiSsid(std::string_view value) {
    return validInputText(value, inputSsidMaximum);
}

std::optional<std::string> sanitizeWifiSsid(const std::optional<std::string>& ssid) {
    if (!ssid.has_value() || !isValidWifiSsid(*ssid)) return std::nullopt;
    return *ssid;
}

bool isPeerOnSameDesk(const std::optional<std::string>& localSsid,
                      const std::optional<std::string>& peerSsid,
                      PeerLinkLocality locality,
                      bool includedInLayout) {
    const auto cleanLocal = sanitizeWifiSsid(localSsid);
    const auto cleanPeer = sanitizeWifiSsid(peerSsid);
    switch (locality) {
        case PeerLinkLocality::thunderboltDirect:
            return true;
        case PeerLinkLocality::sameLan:
            if (cleanLocal.has_value() && cleanPeer.has_value()) {
                return (*cleanLocal == *cleanPeer) || includedInLayout;
            }
            return true;
        case PeerLinkLocality::remoteTunnel:
            return cleanLocal.has_value() && cleanPeer.has_value() && (*cleanLocal == *cleanPeer);
        case PeerLinkLocality::unknown:
            if (cleanLocal.has_value() && cleanPeer.has_value()) {
                return *cleanLocal == *cleanPeer;
            }
            return true;
    }
    return true;
}

// MARK: - InputRoleMachine

void InputRoleMachine::configure(const std::string& localFp, const std::string& peerFp,
                                 bool localControllerEnabled,
                                 std::optional<std::uint64_t> localClaimedAtMs) {
    const bool peerChanged = (peerFp != peerFp_);
    localFp_ = localFp;
    peerFp_ = peerFp;
    localControllerEnabled_ = localControllerEnabled;
    localClaimedAtMs_ = localControllerEnabled ? localClaimedAtMs : std::nullopt;
    if (peerChanged) {
        setPeerDisconnected();
    }
}

void InputRoleMachine::setLocalSsid(std::optional<std::string> ssid) {
    localSsid_ = sanitizeWifiSsid(ssid);
}

void InputRoleMachine::setPeerLinkContext(PeerLinkLocality locality, bool includedInLayout) {
    peerLocality_ = locality;
    peerIncludedInLayout_ = includedInLayout;
}

void InputRoleMachine::setPeerDisconnected() {
    peerPresent_ = false;
    peerIsController_ = false;
    peerReceiverPaused_ = false;
    peerClaimedAtMs_.reset();
    peerSsid_.reset();
    peerLocality_ = PeerLinkLocality::unknown;
    peerSeenAtMs_ = 0;
    localSuspended_ = false;
    if (electedMeshController_.empty()) {
        receiverPaused_ = false;
        pausedPeerClaimedAtMs_.reset();
    }
}

void InputRoleMachine::updateMeshController(const std::string& peer, const InputLeaseMessage& presence,
                                            PeerLinkLocality locality, bool included, std::uint64_t nowMs) {
    if (presence.isController) {
        meshClaims_[peer] = {presence.claimedAtMs.value_or(0), nowMs, sanitizeWifiSsid(presence.ssid), locality, included};
    } else {
        removeMeshController(peer);
    }
}

void InputRoleMachine::removeMeshController(const std::string& peer) {
    meshClaims_.erase(peer);
    if (electedMeshController_ == peer) electedMeshController_.clear();
}

bool InputRoleMachine::allowsMeshController(const std::string& peer) const {
    return !receiverPaused_ && !electedMeshController_.empty() && electedMeshController_ == peer;
}

bool InputRoleMachine::peerIsSameDesk() const {
    return isPeerOnSameDesk(localSsid_, peerSsid_, peerLocality_, peerIncludedInLayout_);
}

std::vector<InputLeaseMessage> InputRoleMachine::enableLocalController(const DeviceId& localId,
                                                                       std::uint64_t wallMs,
                                                                       std::uint64_t nowMs) {
    localControllerEnabled_ = true;
    // Advance the same-desk claim clock even when the two wall clocks differ.
    auto latest = localClaimedAtMs_.value_or(0);
    if (peerIsSameDesk()) latest = std::max(latest, peerClaimedAtMs_.value_or(0));
    for (const auto& [peer, claim] : meshClaims_) {
        if (isPeerOnSameDesk(localSsid_, claim.ssid, claim.locality, claim.included))
            latest = std::max(latest, claim.claim);
    }
    localClaimedAtMs_ = std::max(wallMs, latest == std::numeric_limits<std::uint64_t>::max() ? latest : latest + 1);
    localSuspended_ = false;
    receiverPaused_ = false;
    pausedPeerClaimedAtMs_.reset();

    (void)nowMs;
    const auto cleanSsid = sanitizeWifiSsid(localSsid_);
    std::vector<InputLeaseMessage> out;
    InputLeaseMessage sel;
    sel.kind = LeaseKind::controllerSelection;
    sel.selectedController = localId;
    sel.ssid = cleanSsid;
    sel.remember = cleanSsid.has_value();
    out.push_back(sel);
    out.push_back(presenceMessage(localId));
    return out;
}

std::vector<InputLeaseMessage> InputRoleMachine::stopLocalController(std::uint64_t nowMs) {
    (void)nowMs;
    localControllerEnabled_ = false;
    localClaimedAtMs_.reset();
    localSuspended_ = false;
    InputLeaseMessage presence;
    presence.kind = LeaseKind::controllerPresence;
    presence.isController = false;
    presence.ssid = sanitizeWifiSsid(localSsid_);
    presence.receiverPaused = receiverPaused_;
    return {presence};
}

InputLeaseMessage InputRoleMachine::closeIncomingControl() {
    receiverPaused_ = true;
    pausedPeerClaimedAtMs_ = peerClaimedAtMs_;
    InputLeaseMessage presence;
    presence.kind = LeaseKind::controllerPresence;
    presence.isController = localControllerEnabled_;
    presence.ssid = sanitizeWifiSsid(localSsid_);
    presence.claimedAtMs = localControllerEnabled_ ? localClaimedAtMs_ : std::nullopt;
    presence.receiverPaused = true;
    return presence;
}

InputLeaseMessage InputRoleMachine::resumeIncomingControl() {
    receiverPaused_ = false;
    pausedPeerClaimedAtMs_.reset();
    InputLeaseMessage presence;
    presence.kind = LeaseKind::controllerPresence;
    presence.isController = localControllerEnabled_;
    presence.ssid = sanitizeWifiSsid(localSsid_);
    presence.claimedAtMs = localControllerEnabled_ ? localClaimedAtMs_ : std::nullopt;
    presence.receiverPaused = false;
    return presence;
}

void InputRoleMachine::onPeerPresence(bool isController, std::optional<std::uint64_t> claimedAtMs,
                                      bool receiverPaused, std::uint64_t nowMs,
                                      std::optional<std::string> peerSsid) {
    peerPresent_ = true;
    peerIsController_ = isController;
    peerClaimedAtMs_ = isController ? claimedAtMs : std::nullopt;
    peerReceiverPaused_ = receiverPaused;
    peerSsid_ = sanitizeWifiSsid(peerSsid);
    peerSeenAtMs_ = nowMs;

    if (receiverPaused_ && electedMeshController_.empty()) {
        if (!isController || (claimedAtMs.has_value() && pausedPeerClaimedAtMs_.has_value() &&
                              *claimedAtMs > *pausedPeerClaimedAtMs_)) {
            receiverPaused_ = false;
            pausedPeerClaimedAtMs_.reset();
        }
    }
}

void InputRoleMachine::onPeerSelection(const std::string& selectedFp, std::uint64_t wallMs,
                                       std::optional<std::string> peerSsid) {
    const auto cleanSelSsid = sanitizeWifiSsid(peerSsid);
    const auto& effectivePeerSsid =
        (peerPresent_ || !cleanSelSsid.has_value()) ? peerSsid_ : cleanSelSsid;
    if (!isPeerOnSameDesk(localSsid_, effectivePeerSsid, peerLocality_, peerIncludedInLayout_)) {
        return;
    }
    if (!peerPresent_ && cleanSelSsid.has_value()) {
        peerSsid_ = cleanSelSsid;
    }
    if (selectedFp == localFp_ && localControllerEnabled_) {
        localClaimedAtMs_ = std::max(wallMs, localClaimedAtMs_.value_or(0) + 1);
    } else if (selectedFp == peerFp_ && !localControllerEnabled_) {
        peerPresent_ = true;
        peerIsController_ = true;
    }
}

void InputRoleMachine::tick(std::uint64_t nowMs, bool peerConnected, bool hasActiveIncomingLease) {
    if (!peerConnected) {
        setPeerDisconnected();
    }
    if (peerPresent_ && nowMs >= peerSeenAtMs_ && nowMs - peerSeenAtMs_ >= kPeerPresenceTimeoutMs) {
        peerPresent_ = false;
        peerIsController_ = false;
        peerReceiverPaused_ = false;
        peerClaimedAtMs_.reset();
        peerSsid_.reset();
    }

    const bool sameDesk = peerIsSameDesk();

    // Arbitrate dual controllers identically to macOS newestControllerClaim:
    // newest claimedAtMs wins; tie-breaker is lexicographically greater fingerprint.
    // Peers not on the same physical desk never suspend or take over the local controller.
    std::erase_if(meshClaims_, [nowMs](const auto& entry) {
        return nowMs >= entry.second.seen && nowMs - entry.second.seen >= kPeerPresenceTimeoutMs;
    });
    electedMeshController_.clear();
    auto winner = std::pair<std::uint64_t, std::string_view>{0, {}};
    if (localControllerEnabled_) winner = {localClaimedAtMs_.value_or(0), localFp_};
    if (sameDesk && peerIsController()) {
        winner = std::max(winner, {peerClaimedAtMs_.value_or(0), peerFp_});
    }
    for (const auto& [peer, claim] : meshClaims_) {
        if (!isPeerOnSameDesk(localSsid_, claim.ssid, claim.locality, claim.included)) continue;
        const std::pair<std::uint64_t, std::string_view> candidate{claim.claim, peer};
        if (candidate > winner) {
            winner = candidate;
            electedMeshController_ = peer;
        }
    }
    localSuspended_ = localControllerEnabled_ && winner.second != localFp_;
    if (electedMeshController_.empty() && (!sameDesk || !peerIsController_) && !hasActiveIncomingLease) {
        receiverPaused_ = false;
        pausedPeerClaimedAtMs_.reset();
    }
}

InputLeaseMessage InputRoleMachine::presenceMessage(const DeviceId& localId) const {
    InputLeaseMessage msg;
    msg.kind = LeaseKind::controllerPresence;
    msg.isController = localControllerEnabled_;
    msg.ssid = sanitizeWifiSsid(localSsid_);
    if (localControllerEnabled_) {
        msg.preferredController = localId;
        msg.claimedAtMs = localClaimedAtMs_;
    }
    msg.receiverPaused = receiverPaused_;
    return msg;
}

InputRoleState InputRoleMachine::roleState(bool peerConnected, bool hasActiveIncomingLease) const {
    if (hasActiveIncomingLease || !electedMeshController_.empty()) {
        return receiverPaused_ ? InputRoleState::controlledPaused : InputRoleState::controlled;
    }
    if (localControllerEnabled_ && !localSuspended_) {
        return InputRoleState::activeController;
    }
    if (peerConnected && peerIsSameDesk() && peerPresent_ && peerIsController_) {
        return receiverPaused_ ? InputRoleState::controlledPaused : InputRoleState::controlled;
    }
    if (localControllerEnabled_ && localSuspended_) {
        return InputRoleState::controllerSuspended;
    }
    return InputRoleState::waitingForController;
}

bool InputRoleMachine::shouldAllowIncomingControl(bool peerConnected, bool peerSupportsEnv) const {
    if (!peerConnected || receiverPaused_ || !electedMeshController_.empty()) return false;
    if (!peerIsSameDesk()) return false;
    if (localControllerEnabled_ && !localSuspended_) return false;
    if (!peerSupportsEnv) return true;  // Older peer without capInputEnvironment
    return (peerPresent_ && peerIsController_) || !localControllerEnabled_;
}

}  // namespace dfw
