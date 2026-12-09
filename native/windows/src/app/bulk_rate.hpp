#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <optional>
#include <vector>

namespace dfw {

// 键鼠/音频活跃时 Bulk 发送按主连接 Control ping RTT 自适应限速，与 macOS `BulkRateController` 逻辑一致（发送端本地行为，不改线协议）。
// RTT 不高于近期基线 +3 ms：上限 ×1.5 直至 2 GiB/s；高于基线 +12 ms：减半（下限 8 MiB/s）；空闲不限速；RTT ≥ 150 ms 固定 16 MiB/s。
struct BulkRateController {
    static constexpr std::uint64_t unlimited = 4ULL * 1024 * 1024 * 1024;
    static constexpr std::uint64_t initialRealtime = 64ULL * 1024 * 1024;
    static constexpr std::uint64_t minimumRealtime = 8ULL * 1024 * 1024;
    static constexpr std::uint64_t realtimeCeiling = 2ULL * 1024 * 1024 * 1024;
    static constexpr std::uint64_t slowLinkRtt = 150;
    static constexpr std::uint64_t slowLinkRate = 16ULL * 1024 * 1024;
    static constexpr std::uint64_t calmMarginMs = 3;
    static constexpr std::uint64_t congestedMarginMs = 12;
    static constexpr std::size_t baselineWindow = 50;
    // 实时流与 Bulk 发送重叠时请求的 ping 间隔。
    static constexpr std::uint64_t probeMs = 100;

    std::uint64_t realtimeRate = initialRealtime;

    // `sample` 每完成一次 ping 加一；同一次测量的重复读取被忽略，逐块调用不会叠加调整。
    void observe(std::optional<std::uint64_t> rtt, std::uint64_t sample, bool realtime) {
        if (!rtt || sample == lastSample_) return;
        lastSample_ = sample;
        const auto base = recent_.empty() ? *rtt : *std::min_element(recent_.begin(), recent_.end());
        recent_.push_back(*rtt);
        if (recent_.size() > baselineWindow) recent_.erase(recent_.begin(), recent_.end() - baselineWindow);
        if (!realtime) return;
        if (*rtt > base + congestedMarginMs) {
            realtimeRate = std::max(minimumRealtime, realtimeRate / 2);
        } else if (*rtt <= base + calmMarginMs) {
            realtimeRate = std::min(realtimeCeiling, realtimeRate + realtimeRate / 2);
        }
    }

    std::uint64_t rate(std::optional<std::uint64_t> rtt, bool realtime) const {
        if (rtt && *rtt >= slowLinkRtt) return slowLinkRate;
        return realtime ? realtimeRate : unlimited;
    }

  private:
    std::vector<std::uint64_t> recent_;
    std::uint64_t lastSample_ = 0;
};

// 独立于 TCP 拥塞控制的应用层入队限速；突发额度为当前速率 10 ms，至少 2 MiB（一个 1 MiB 分块加封装）。
struct BulkSendBudget {
    static constexpr std::uint64_t burstBytes = 2ULL * 1024 * 1024;

    // 返回 0 表示已扣额度可发送，否则为建议的重试延迟（ms）；重试在额度足够前不扣费。
    std::uint64_t admit(std::uint64_t bytes, std::uint64_t now, std::uint64_t rate) {
        if (rate == 0) rate = 1;
        const double burst = static_cast<double>(std::max(burstBytes, rate / 100));
        const double want = std::min(static_cast<double>(bytes), burst);
        if (updated_) {
            const auto elapsed = now >= *updated_ ? now - *updated_ : 0;
            const auto refill = std::min(previousRate_, rate);
            credit_ = std::min(burst, credit_ + static_cast<double>(elapsed) * static_cast<double>(refill) / 1000.0);
        } else {
            credit_ = burst;
        }
        updated_ = now;
        previousRate_ = rate;
        if (credit_ >= want) { credit_ -= want; return 0; }
        return std::max<std::uint64_t>(1, static_cast<std::uint64_t>(std::ceil((want - credit_) * 1000.0 / static_cast<double>(rate))));
    }

  private:
    double credit_ = 0;
    std::optional<std::uint64_t> updated_;
    std::uint64_t previousRate_ = 0;
};

}  // namespace dfw
