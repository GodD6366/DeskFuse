#pragma once

#include <set>
#include <vector>

#include "platform/platform.hpp"
#include "protocol/wire.hpp"

namespace dfw {

// Performs a forwarded Mac trackpad gesture the way Windows would: virtual
// desktops, Task View, Start, notifications, and Ctrl+wheel for pinch.
// `zoom` keeps pinch magnification not yet worth a whole wheel notch; keys the
// controller already holds are neither pressed nor released again.
std::vector<InjectionEvent> trackpadInjections(const TrackpadEvent& event,
                                               const std::set<InputControl>& held, double& zoom);

}  // namespace dfw
