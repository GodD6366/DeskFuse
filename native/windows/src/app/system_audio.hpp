#pragma once

#include <atomic>
#include <condition_variable>
#include <deque>
#include <memory>
#include <mutex>
#include <thread>

#include "common/bytes.hpp"

namespace dfw {

// One bounded endpoint per live link. Dropping the last link-side reference
// revokes that endpoint without joining a driver thread on the input path.
class SystemAudioPort {
  public:
    static constexpr std::size_t frameBytes = 960 * 2;
    explicit SystemAudioPort(bool source) : capture(source) {}
    const bool capture;
    std::atomic_bool failed{false};
    std::atomic_bool ready{false};

    void push(Bytes samples);
    std::deque<Bytes> drain();

  private:
    std::mutex mutex_;
    std::deque<Bytes> frames_;
};

class SystemAudioBus {
  public:
    ~SystemAudioBus();
    std::shared_ptr<SystemAudioPort> attach(bool capture);

  private:
    void run();
    std::mutex mutex_;
    std::condition_variable changed_;
    std::vector<std::weak_ptr<SystemAudioPort>> pending_;
    bool stopping_ = false;
    std::thread worker_;
};

}  // namespace dfw
