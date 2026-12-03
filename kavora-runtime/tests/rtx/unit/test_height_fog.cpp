/* SPDX-License-Identifier: MIT */
#include "../../../src/dxvk/shaders/rtx/utility/height_fog.h"

#include <cstdio>
#include <cstdlib>
#include <complex>
#include <random>

namespace {
  void require(bool condition, const char* message) {
    if (!condition) {
      std::fprintf(stderr, "FAIL: %s\n", message);
      std::exit(1);
    }
  }

  double reference(double from, double to, double base, double upper, double lower) {
    double result = 0;
    constexpr int steps = 8192;
    for (int i = 0; i < steps; ++i) {
      double y = from + (to - from) * (i + 0.5) / steps;
      double falloff = y < base ? lower : upper;
      result += falloff > 0 ? std::exp(-std::abs(y - base) / falloff) : 1.0;
    }
    return result / steps;
  }

  double mass(double from, double to, double base, double upper, double lower) {
    double low = std::min(from, to) - base;
    double high = std::max(from, to) - base;
    auto side = [](double nearest, double span, double falloff) {
      return falloff > 0 ? std::exp(-nearest / falloff) * falloff * -std::expm1(-span / falloff) : span;
    };
    double below = std::clamp(-low, 0.0, high - low);
    return side(std::max(-high, 0.0), below, lower)
      + side(std::max(low, 0.0), high - low - below, upper);
  }

  void checkSample(float from, float to, float base, float upper, float lower) {
    double total = mass(from, to, base, upper, lower);
    float previous = -1;
    for (int i = 0; i <= 32; ++i) {
      float u = float(i) / 32;
      float t = dxvk::heightFogSegmentSample(from, to, base, upper, u, lower);
      require(std::isfinite(t) && t >= previous && t >= 0 && t <= 1, "Mass inverse is not finite and monotone");
      previous = t;
      if (from == to) {
        require(t == u, "Horizontal mass inverse must be uniform");
      } else if (total > 1e-30) {
        double cumulative = mass(from, from + (double(to) - from) * t, base, upper, lower) / total;
        require(std::abs(cumulative - u) < 0.0002, "Mass inverse does not match the independent exponential integral");
      }
    }
  }

  double modulatedMass(float from, float to, double length, double frequency, double phase,
    int steps, bool optical) {
    double sum = 0;
    for (int i = 0; i < steps; ++i) {
      float t = optical ? dxvk::heightFogSegmentSample(from, to, 64, 12, float(i + 0.5) / steps)
        : float(i + 0.5) / steps;
      double patch = 0.5 + 0.45 * std::cos(frequency * length * t + phase);
      double density = optical ? dxvk::heightFogSegmentDensity(from, to, 64, 12)
        : dxvk::heightFogSegmentDensity(from + (to - from) * float(i) / steps,
          from + (to - from) * float(i + 1) / steps, 64, 12);
      sum += patch * density;
    }
    return length * sum / steps;
  }
}

int main() {
  using dxvk::heightFogSegmentDensity;
  require(heightFogSegmentDensity(-1000, 1000, 64, 0) == 1, "Disabled height fog changes density");
  require(heightFogSegmentDensity(-100, 64, 64, 30) == 1, "Density below the base is not one");
  require(std::abs(heightFogSegmentDensity(94, 94, 64, 30) - std::exp(-1.0f)) < 1e-6f,
    "Horizontal ray does not preserve its local density");
  require(heightFogSegmentDensity(100000, 100001, 64, 1) == 0, "High-altitude density does not vanish");
  require(heightFogSegmentDensity(-100001, -100000, 64, 0, 1) == 0, "Low-altitude density does not vanish");
  require(std::abs(heightFogSegmentDensity(52, 52, 64, 14, 12) - std::exp(-1.0f)) < 1e-6f,
    "Horizontal ray below the peak does not preserve its local density");
  require(std::abs(heightFogSegmentDensity(63.999f, 64.001f, 64, 14, 12) - 1.0f) < 5e-5f,
    "Short segment at the peak does not preserve full density");
  require(std::abs(2048 * heightFogSegmentDensity(64 - 1024, 64 + 1024, 64, 14, 12) - 26.0f) < 1e-5f,
    "The integrated density through the layer must equal the sum of both scales");
  std::mt19937 random(0x20261103);
  std::uniform_real_distribution<float> heights(-256, 512), bases(-64, 192), falloffs(1, 128);
  for (int i = 0; i < 2000; ++i) {
    float from = heights(random), to = heights(random), base = bases(random);
    float upper = i % 3 == 0 ? 0.0f : falloffs(random);
    float lower = i % 3 == 1 ? 0.0f : falloffs(random);
    float value = heightFogSegmentDensity(from, to, base, upper, lower);
    require(value >= 0 && value <= 1 && std::isfinite(value), "Density is outside physical bounds");
    require(std::abs(value - reference(from, to, base, upper, lower)) < 0.0002,
      "Analytic optical depth differs from numerical integration");
    require(value == heightFogSegmentDensity(to, from, base, upper, lower), "Reversing a segment changes optical depth");
    require(std::abs(value - heightFogSegmentDensity(from * 100, to * 100, base * 100, upper * 100, lower * 100)) < 0.00001f,
      "Changing scene units changes optical depth");
    checkSample(from, to, base, upper, lower);
  }
  for (float from : { -2000.0f, 63.999f, 64.0f, 64.001f, 94.0f, 2000.0f }) {
    for (float to : { -2000.0f, 63.999f, 64.0f, 64.001f, 94.0f, 2000.0f }) {
      for (float lower : { 0.0f, 12.0f }) {
        checkSample(from, to, 64, 12, lower);
      }
    }
  }
  double oldError = 0;
  double newError = 0;
  double splitError = 0;
  double refinedError = 0;
  for (double degrees : { 1.0, 5.0, 10.0 }) {
    double slope = std::sin(degrees * 3.141592653589793 / 180);
    double radius = 6360000 + 64;
    double length = -radius * slope + std::sqrt(radius * radius * slope * slope
      + (6360000.0 + 2000) * (6360000.0 + 2000) - radius * radius);
    float endHeight = float(64 + slope * length);
    for (double frequency : { 1.0 / 128, 3.1 / 128 }) {
      for (int p = 0; p < 16; ++p) {
        double phase = p * (2 * 3.141592653589793 / 16);
        std::complex<double> rate(-double(endHeight - 64) / (12 * length), frequency);
        double expected = 0.5 * mass(64, endHeight, 64, 12, 0) * length / (endHeight - 64)
          + 0.45 * std::real(std::exp(std::complex<double>(0, phase)) * (std::exp(rate * length) - 1.0) / rate);
        double old = modulatedMass(64, endHeight, length, frequency, phase, 16, false);
        double value = modulatedMass(64, endHeight, length, frequency, phase, 16, true);
        // Independent material boundaries split the same world-space modulation.
        double split = 0;
        double refined = 0;
        for (int part = 0; part < 4; ++part) {
          double a = part * length / 4;
          float from = 64 + (endHeight - 64) * float(part) / 4;
          float to = 64 + (endHeight - 64) * float(part + 1) / 4;
          split += modulatedMass(from, to, length / 4, frequency, phase + frequency * a, 16, true);
        }
        for (int part = 0; part < 64; ++part) {
          double a = part * length / 64;
          float from = 64 + (endHeight - 64) * float(part) / 64;
          float to = 64 + (endHeight - 64) * float(part + 1) / 64;
          refined += modulatedMass(from, to, length / 64, frequency, phase + frequency * a, 16, true);
        }
        oldError += std::pow((old - expected) / (length * heightFogSegmentDensity(64, endHeight, 64, 12)), 2);
        newError += std::pow((value - expected) / (length * heightFogSegmentDensity(64, endHeight, 64, 12)), 2);
        splitError += std::pow((split - expected) / (length * heightFogSegmentDensity(64, endHeight, 64, 12)), 2);
        refinedError += std::pow((refined - expected) / (length * heightFogSegmentDensity(64, endHeight, 64, 12)), 2);
      }
    }
  }
  require(newError < oldError * 0.1, "Optical quadrature does not remove the distant-patch error");
  require(refinedError < newError * 0.1, "Partition refinement does not converge to the analytic modulated column");
  std::printf("96 dawn beams, mass-normalized RMS: distance %.6f, optical %.6f, 4 splits %.6f, 64 splits %.6f.\n",
    std::sqrt(oldError / 96), std::sqrt(newError / 96), std::sqrt(splitError / 96), std::sqrt(refinedError / 96));
  std::puts("Height fog conserves integrated optical depth across ray directions and scene units.");
  return 0;
}
