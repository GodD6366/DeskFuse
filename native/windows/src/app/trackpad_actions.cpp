#include "app/trackpad_actions.hpp"

#include <cmath>
#include <initializer_list>

namespace dfw {
namespace {

constexpr std::uint16_t ctrl = 224, win = 227;
constexpr std::uint16_t right = 79, left = 80, tab = 43, d = 7, n = 17;
constexpr double zoomPerNotch = 0.25;  // magnification change worth one wheel notch

InjectionEvent keyEvent(std::uint16_t usage, bool down) {
    InjectionEvent event;
    event.kind = down ? InjectionEvent::Kind::keyDown : InjectionEvent::Kind::keyUp;
    event.control = InputControl::key(7, usage);
    return event;
}

void chord(std::vector<InjectionEvent>& out, const std::set<InputControl>& held,
           std::initializer_list<std::uint16_t> usages) {
    std::vector<std::uint16_t> keys;
    for (auto usage : usages)
        if (!held.contains(InputControl::key(7, usage))) keys.push_back(usage);
    for (auto usage : keys) out.push_back(keyEvent(usage, true));
    for (auto it = keys.rbegin(); it != keys.rend(); ++it) out.push_back(keyEvent(*it, false));
}

}  // namespace

std::vector<InjectionEvent> trackpadInjections(const TrackpadEvent& event,
                                               const std::set<InputControl>& held, double& zoom) {
    std::vector<InjectionEvent> out;
    switch (event.kind) {
        case TrackpadKind::swipe:
            switch (static_cast<TrackpadDirection>(event.argument)) {
                // Fingers moving left bring in the desktop on the right, as on the Mac.
                case TrackpadDirection::left: chord(out, held, {win, ctrl, right}); break;
                case TrackpadDirection::right: chord(out, held, {win, ctrl, left}); break;
                case TrackpadDirection::up: chord(out, held, {win, tab}); break;
                case TrackpadDirection::down: chord(out, held, {win, d}); break;
            }
            break;
        case TrackpadKind::spread: chord(out, held, {win, d}); break;
        case TrackpadKind::pinch: chord(out, held, {win}); break;
        case TrackpadKind::swipeFromRightEdge: chord(out, held, {win, n}); break;
        case TrackpadKind::magnify: {
            if (static_cast<TrackpadPhase>(event.argument) == TrackpadPhase::began) zoom = 0;
            zoom += event.value;
            const double notches = std::trunc(zoom / zoomPerNotch);
            if (static_cast<TrackpadPhase>(event.argument) == TrackpadPhase::ended) zoom = 0;
            else zoom -= notches * zoomPerNotch;
            if (notches == 0) break;
            const bool ctrlHeld = held.contains(InputControl::key(7, ctrl));
            if (!ctrlHeld) out.push_back(keyEvent(ctrl, true));
            InjectionEvent wheel;
            wheel.kind = InjectionEvent::Kind::scrollDiscrete;
            wheel.y = notches;  // wheel forward with Ctrl zooms in
            out.push_back(wheel);
            if (!ctrlHeld) out.push_back(keyEvent(ctrl, false));
            break;
        }
        // No Windows counterpart; scroll phases only matter to macOS apps.
        case TrackpadKind::threeFingerTap:
        case TrackpadKind::smartMagnify:
        case TrackpadKind::scrollPhase:
            break;
    }
    return out;
}

}  // namespace dfw
