/* SPDX-License-Identifier: MIT */
#include "../../../src/dxvk/shaders/rtx/utility/shader_types.h"
#include "../../../src/dxvk/shaders/rtx/utility/volume_integral.h"
#include "../../../src/dxvk/shaders/rtx/utility/volume_radiance.h"

#include <array>
#include <cstdio>
#include <cstdlib>
#include <limits>
#include <random>

namespace {
  struct Segment {
    double radiance = 0;
    double transmittance = 1;
  };

  void require(bool condition, const char* message) {
    if (!condition) {
      std::fprintf(stderr, "FAIL: %s\n", message);
      std::exit(1);
    }
  }

  Segment integrate(float scatteringExtinction, float absorption, float source, float length) {
    float extinction = scatteringExtinction + absorption;
    float transmittance = dxvk::volumeTransmittance(extinction, length);
    return { source * dxvk::volumeSourceIntegral(extinction, length, transmittance), transmittance };
  }

  Segment compose(Segment leading, Segment trailing) {
    return { leading.radiance + leading.transmittance * trailing.radiance, leading.transmittance * trailing.transmittance };
  }

  double reference(float extinction, float source, float length) {
    // Independent double-precision solution of dL/ds = source - extinction * L.
    return extinction > 0 ? -source * std::expm1(-double(extinction) * length) / extinction : double(source) * length;
  }

  void verify(Segment actual, Segment expected, const char* message) {
    require(std::abs(actual.radiance - expected.radiance) < 0.00002 * std::max(1.0, std::abs(expected.radiance))
      && std::abs(actual.transmittance - expected.transmittance) < 0.00002, message);
  }

  void verifyDirectionalRadiance() {
    constexpr double sphereArea = 12.56637061435917295;
    const dxvk::float3 east(1, 0, 0), west(-1, 0, 0);
    const dxvk::float4 red = dxvk::volumePhaseBasis(east, 1);
    const dxvk::float4 blue = dxvk::volumePhaseBasis(west, 1);
    const dxvk::float4 green(0.0f);
    for (float g : { -0.25f, 0.0f, 0.25f }) {
      for (const auto& view : { east, west, dxvk::float3(0, 1, 0) }) {
        const auto result = dxvk::evaluateVolumeMoments(red, green, blue, dxvk::volumePhaseBasis(view, g));
        // Two opposite unit-energy lights have equal DC and opposite first moments.
        require(std::abs(result.x - (1.0 + 3.0 * g * view.x) / sphereArea) < 1e-7 &&
          std::abs(result.z - (1.0 - 3.0 * g * view.x) / sphereArea) < 1e-7 && result.y == 0.0f,
          "Opposite red and blue light directions lost their independent phase response");
      }
    }

    // A sky linear in direction has no energy above degree one. Six antipodal
    // samples integrate its moments exactly, including its white isotropic mean.
    std::array<dxvk::float4, 3> sky = {};
    for (auto ray : { east, west, dxvk::float3(0, 1, 0), dxvk::float3(0, -1, 0),
                               dxvk::float3(0, 0, 1), dxvk::float3(0, 0, -1) }) {
      const auto basis = dxvk::volumePhaseBasis(ray, 1) * float(sphereArea / 6.0);
      sky[0] += basis * (1.0f + 0.8f * ray.x);
      sky[1] += basis;
      sky[2] += basis * (1.0f - 0.8f * ray.x);
    }
    for (float g : { -0.8f, 0.0f, 0.8f }) {
      const auto result = dxvk::evaluateVolumeMoments(sky[0], sky[1], sky[2], dxvk::volumePhaseBasis(east, g));
      require(std::abs(result.x - (1.0f + 0.8f * g)) < 1e-6f && std::abs(result.y - 1.0f) < 1e-6f &&
        std::abs(result.z - (1.0f - 0.8f * g)) < 1e-6f, "HG convolution changed the sky's colour or mean energy");
    }
  }

  void verifyWaterSourceQuadrature() {
    const dxvk::float3 extinction(0.51f, 0.08f, 0.00001f);
    const dxvk::float3 scattering(0.30f, 0.07f, 0.000009f);
    constexpr float cacheEnd = 30.0f;
    for (const float begin : { 0.0f, 3.0f }) {
      for (const float hit : { 0.0f, 0.001f, 3.001f, 8.0f, 1e20f, std::numeric_limits<float>::max() }) {
        const float end = std::min(hit, cacheEnd);
        if (end <= begin) continue;
        const float span = end - begin;
        const dxvk::float3 transmission(dxvk::volumeTransmittance(extinction.x, span),
          dxvk::volumeTransmittance(extinction.y, span), dxvk::volumeTransmittance(extinction.z, span));
        const auto centroid = dxvk::volumeSourceCentroid(extinction * span, transmission);
        const auto integral = dxvk::volumeSourceIntegral(extinction, span, transmission);
        for (unsigned c = 0; c < 3; c++) {
          const double point = begin + span * centroid[c];
          require(point >= begin && point <= end, "Water source lies beyond the surface or the learned volume");
          const double weight = dxvk::volumeTransmittance(extinction[c], begin) * scattering[c] * integral[c];
          const double slope = (c + 1) * 0.05;
          const double estimate = weight * (0.7 + slope * point);
          // An affine incident field integrates exactly at the centroid of each colour's Beer kernel.
          double expected = 0.0;
          for (int i = 0; i < 4096; i++) {
            const double t = begin + (i + 0.5) * span / 4096.0;
            expected += scattering[c] * std::exp(-extinction[c] * t) * (0.7 + slope * t) * span / 4096.0;
          }
          require(std::abs(estimate - expected) <= 5e-6 * std::max(expected, 1e-10),
            "Water source quadrature changed the Beer-weighted colour of a linear light field");
        }
      }
    }
    require(dxvk::volumeSourceCentroid(0.0f, 1.0f) == 0.5f &&
      dxvk::volumeSourceCentroid(std::numeric_limits<float>::infinity(), 0.0f) == 0.0f,
      "Water source centroid has the wrong transparent or optically thick limit");
  }
}

int main() {
  verifyDirectionalRadiance();
  verifyWaterSourceQuadrature();
  require(dxvk::volumeSourceIntegral(0, 0, 1) == 0, "Empty segment emits light");
  require(dxvk::volumeSourceIntegral(0, 7, 1) == 7, "Zero extinction loses its finite integral");
  require(dxvk::volumeTransmittance(0, std::numeric_limits<float>::infinity()) == 1,
    "A clear-air sky miss loses its background");
  require(dxvk::volumeTransmittance(0.02f, std::numeric_limits<float>::infinity()) == 0,
    "An absorbing medium transmits an infinite ray");
  require(dxvk::volumeTransmittance(20, 0) == 1, "A zero-length ray absorbs light");
  verify(integrate(0, 0.2f, 0, 5), { 0, std::exp(-1.0) }, "Pure absorption is not Beer-Lambert transport");

  std::mt19937 random(0x20261108);
  std::uniform_real_distribution<float> extinctions(0, 0.3f), sources(0, 2), lengths(0, 80), fractions(0, 1);
  double maximumError = 0;
  for (int test = 0; test < 2000; ++test) {
    float fog = extinctions(random);
    float absorption = extinctions(random);
    float source = sources(random);
    float length = lengths(random);
    float totalExtinction = fog + absorption;
    Segment expected = { reference(totalExtinction, source, length), std::exp(-double(totalExtinction) * length) };
    Segment whole = integrate(fog, absorption, source, length);
    verify(whole, expected, "Joint absorption and scattering differ from the analytic solution");

    // Transparent cutouts change the partition, never the medium or its source.
    std::array<float, 33> cuts = {};
    cuts.back() = length;
    for (size_t i = 1; i + 1 < cuts.size(); ++i) {
      cuts[i] = fractions(random) * length;
    }
    std::sort(cuts.begin(), cuts.end());
    Segment split;
    for (size_t i = 1; i < cuts.size(); ++i) {
      split = compose(split, integrate(fog, absorption, source, cuts[i] - cuts[i - 1]));
    }
    verify(split, expected, "Transparent planes change accumulated radiance or attenuation");
    maximumError = std::max(maximumError, std::abs(split.radiance - expected.radiance));
  }

  // A fog slab has source-free absorbing medium both before and behind it.
  Segment slab = compose(integrate(0, 0.02f, 0, 5),
    compose(integrate(0.1f, 0.02f, 0.1f, 10), integrate(0, 0.02f, 0, 15)));
  verify(slab, { std::exp(-0.1) * reference(0.12f, 0.1f, 10), std::exp(-1.6) },
    "Absorption outside the fog interval is lost or applied to the wrong source");

  // Include channels with no absorption alongside nearly opaque channels.
  for (float absorption : { 0.0f, 1e-8f, 0.02f, 20.0f }) {
    Segment empty = integrate(0, absorption, 0, 0);
    verify(empty, {}, "A zero-length segment changes a channel");
    Segment infinite = integrate(0, absorption, 0, std::numeric_limits<float>::max());
    require(std::isfinite(infinite.radiance) && infinite.radiance == 0,
      "An infinite source-free ray produces nonfinite radiance");
    require(infinite.transmittance == (absorption == 0 ? 1 : 0), "Infinite-distance absorption has the wrong limit");
  }
  std::printf("Volume transport: 2000 analytic and 32-cutout cases passed; max radiance error %.9g.\n", maximumError);
  return 0;
}
