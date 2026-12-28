#pragma once

// E4 S25a: live broadband feed-forward filter (head FIR at the native rate plus a decimated
// tail). The C interface, the design and the realtime contract are in n60/ff_live.h.

#include "n60/ff_live.h"
#include "ff_echo.hpp"
#include "n60/fxlms.hpp"

#include <array>
#include <atomic>
#include <cstdint>
#include <memory>

namespace n60::anc {

class FeedForwardLive {
public:
    static constexpr std::uint32_t kChannels = 2;
    static constexpr std::uint32_t kMaxTaps = N60FeedForwardLiveMaxTaps;
    static constexpr std::uint32_t kHistory = 9;   // interpolator phases of fd outputs

    explicit FeedForwardLive(const N60FeedForwardLiveConfig &config) noexcept;
    // Designs the kernels and sizes every buffer (control thread). False on out-of-memory (G25); the object must then be
    // destroyed without further use. FeedForwardLive is not moved after init() (the echo stage points into it).
    [[nodiscard]] bool init() noexcept;

    bool setWeights(const float *left, const float *right, std::uint32_t count) noexcept;
    std::uint32_t arm(double leadSeconds, double requiredSeconds) noexcept;
    void disarm() noexcept { armRequested_.store(false, std::memory_order_release); }
    // E12 G102 compare pause (any thread). Fades the output to zero without leaving Armed, and on release observes
    // before ramping back in. It never raises output, never arms, and is not cleared by disarm, trip or reset.
    void setPaused(bool paused) noexcept { pauseRequested_.store(paused, std::memory_order_release); }
    bool paused() const noexcept { return pauseRequested_.load(std::memory_order_acquire); }
    void markReferenceLost() noexcept { referenceLost_.store(true, std::memory_order_release); }
    // E4 S22b3 echo stage. Control thread: SetEcho, SetEchoTiming. Audio thread: PushDrive, NoteGaps.
    bool setEcho(const N60FeedForwardLiveEcho *echo) noexcept { return echo_->setModel(echo); }
    bool setEchoTiming(std::uint32_t baseLagFrames) noexcept { return echo_->setTiming(baseLagFrames); }
    void pushDrive(const float *left, const float *right, std::uint32_t frames) noexcept;
    void noteGaps(std::uint32_t zeroFrames, std::uint32_t skippedFrames) noexcept {
        echo_->noteGaps(zeroFrames, skippedFrames);
    }
    N60FeedForwardLiveEchoStatus echoStatus() const noexcept { return echo_->status(); }
    void process(const float *reference, float *left, float *right, std::uint32_t frames) noexcept;
    void reset() noexcept;
    N60FeedForwardLiveStatus status() const noexcept;
    // Audio thread only (gain_ is audio state).
    bool quiescent() const noexcept {
        return !armRequested_.load(std::memory_order_acquire) && !referenceLost_.load(std::memory_order_acquire)
            && state_.load(std::memory_order_acquire) != N60FeedForwardLiveArmed && gain_ <= 0.0f
            && echo_->status().state == N60FeedForwardLiveEchoOff;
    }

private:
    // One weight set, already split. The head is stored reversed for a contiguous dot product,
    // the tail reversed and zero-padded to kMaxTaps.
    struct Set {
        std::array<n60::NothrowArray<float>, kChannels> head;   // headCapacity_ floats, right-aligned
        std::array<n60::NothrowArray<float>, kChannels> tail;   // kMaxTaps floats
        std::uint32_t tailTaps = 0;
        bool valid = false;
    };

    // False on out-of-memory (nothing published).
    bool makeSet(Set &set, const float *left, const float *right, std::uint32_t count) noexcept;
    void copySet(Set &to, const Set &from) const noexcept;
    void processChunk(const float *reference, float *left, float *right,
                      std::uint32_t frames) noexcept;
    static float dot(const float *a, const float *b, std::uint32_t count) noexcept;
    void restartState() noexcept;
    // Trips (armed or still fading) or lets an idle stage search again.
    void handleEchoFault(LiveEcho::Fault fault, std::uint32_t &state) noexcept;

    // Fixed after construction.
    double sampleRate_;
    std::uint32_t factor_;
    std::uint32_t half_;
    std::uint32_t offset_;           // T0, fd samples
    std::uint32_t kernelLength_;     // 2 half D + 1
    std::uint32_t headLength_;       // (2 T0 - 1) D + 1
    std::uint32_t headCapacity_;     // padded to a multiple of 8
    std::uint32_t maxBlock_;
    std::uint32_t fadeFrames_;
    std::uint32_t rampUp_;
    std::uint32_t rampDown_;
    std::uint32_t pauseFrames_;
    std::uint32_t observeFrames_;
    float peakLimit_;
    n60::NothrowArray<double> decimator_;      // unity DC gain
    n60::NothrowArray<double> interpolator_;   // DC gain D
    n60::NothrowArray<double> chain_;          // decimator * interpolator
    n60::NothrowArray<float> decimatorReversed_;
    n60::NothrowArray<float> polyphase_;       // [D][kHistory]
    n60::NothrowArray<double> headScratch_;    // headLength_ doubles; control thread only, single caller (makeSet)

    std::unique_ptr<LiveEcho> echo_;
    n60::NothrowArray<float> cleaned_;         // the reference after the echo stage, maxBlock_
    LiveEcho::Fault pendingFault_ = LiveEcho::Fault::None;

    // Control plane.
    TripleBuffer<Set> mailbox_;
    std::atomic<bool> armRequested_{false};
    std::atomic<bool> referenceLost_{false};
    std::atomic<bool> pauseRequested_{false};
    std::atomic<bool> hasWeights_{false};
    std::atomic<std::uint32_t> publishedTail_{0};

    // Audio thread state.
    Set active_, previous_;
    bool haveActive_ = false;
    std::uint32_t fadeLeft_ = 0;
    n60::NothrowArray<float> history_;
    std::uint32_t lastFrames_ = 0;
    std::uint32_t historyKept_;          // headCapacity_ - 1 samples preserved between chunks
    n60::NothrowArray<float> decimated_;       // mirrored ring, 2 * kMaxTaps
    std::uint32_t decimatedPosition_ = 0;
    std::uint32_t phase_ = 0;
    std::uint32_t sinceOutput_ = 0;
    std::array<std::array<float, kHistory>, kChannels> outputs_{};
    float gain_ = 0;
    std::uint32_t observeLeft_ = 0;   // frames still held at zero after a pause is released
    std::atomic<std::uint32_t> state_{N60FeedForwardLiveIdle};
    std::atomic<std::uint32_t> tripReason_{N60FeedForwardLiveTripNone};
    std::atomic<std::uint64_t> setsApplied_{0};
    std::atomic<std::uint64_t> clamped_{0};
    std::atomic<float> peak_{0};
    std::atomic<float> gainPublished_{0};
};

}  // namespace n60::anc
