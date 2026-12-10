#pragma once
#include <algorithm>
#include <random>

class SimulationClock {
 public:
  static constexpr int kLightning = 3;

  SimulationClock() : SimulationClock(std::random_device{}()) {
  }

  explicit SimulationClock(unsigned seed) : random_(seed) {
  }

  int LightningBaseBatch() const {
    return lightning_batch_;
  }

  static int JitteredSteps(int base, unsigned choice) {
    // At either limit keep the 50% hold probability and redirect outward
    // outcomes inward; interior batches use -1, 0, 0, +1.
    const bool hold = choice == 1 || choice == 2;
    if (base == 2)
      return hold ? 2 : 3;
    if (base == 64)
      return hold ? 64 : 63;
    return base + (choice == 0 ? -1 : choice == 3 ? 1 : 0);
  }

  static constexpr bool TemporalViewport(double width, double pitch, double limit) {
    return width > 0 && pitch >= 1 && width <= limit * pitch;
  }

  static constexpr double Hertz(int speed) {
    return speed == 1 ? 10.0 : speed == 2 ? 60.0 : 4.0;
  }

  template <class Step>
  void Advance(double elapsed,
               bool playing,
               int speed,
               Step step,
               double work_seconds = -1.0,
               double iteration_seconds = -1.0,
               bool jitter = true) {
    if (speed != previous_speed_ || !playing) {
      // Entering lightning mode advances immediately, as before.
      accumulated_ = 0.0;
      lightning_batch_ = 2;
    }
    previous_speed_ = speed;
    if (!playing)
      return;
    if (speed == kLightning) {
      // Batch generations independently of display refresh. Increase work while
      // there is frame-time headroom, back off to preserve input responsiveness.
      // The bound limits one command submission, not generations per second.
      // Display pacing is not available computation time. Hosted renderers
      // supply completed CPU+GPU work duration separately from wall-clock dt.
      const double feedback = work_seconds >= 0.0 ? work_seconds : elapsed;
      // Use measured total CPU+GPU frame work, including rendering, rather
      // than scaling fixed rendering costs with the generation count. The
      // iteration-only timing is retained in the interface for diagnostics.
      (void)iteration_seconds;
      if (feedback > 1.0 / 30.0)
        lightning_batch_ = std::max(2, lightning_batch_ / 2);
      else if (feedback >= 0 && feedback < 0.020)
        lightning_batch_ = std::min(64, lightning_batch_ * 2);
      const int steps = jitter ? JitteredSteps(lightning_batch_, std::uniform_int_distribution<unsigned>(0, 3)(random_))
                               : lightning_batch_;
      for (int i = 0; i < steps; ++i)
        step();
      return;
    }
    const double interval = 1.0 / Hertz(speed);
    accumulated_ += elapsed;
    while (accumulated_ + 1e-12 >= interval) {
      step();
      accumulated_ = std::max(0.0, accumulated_ - interval);
    }
  }

  double NextStepDelay(int speed) const {
    if (speed == kLightning)
      return 0.0;
    const double interval = 1.0 / Hertz(speed);
    return std::max(0.0, interval - accumulated_);
  }

 private:
  std::mt19937 random_;
  double accumulated_{0.0};
  int previous_speed_{0};
  int lightning_batch_{2};
};
