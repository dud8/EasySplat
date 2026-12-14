// Modified by the EasySplat project in 2026 from msplat 1.1.3.
// Licensed under Apache-2.0; see Tools/MsplatNative/NOTICE.md.

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <limits>
#include <numeric>
#include <random>
#include <sstream>
#include <simd/simd.h>
#include <stdexcept>
#include <string>
#include <tuple>
#include <vector>

#include <unistd.h>

#include "bindings.h"
#include "geofisher_oracle.hpp"
#include "hypersplat.hpp"
#include "loaders.hpp"
#include "model.hpp"
#include "random_iter.hpp"

void msplat_copy_last_raster_reference_debug(
    float *xys,
    float *depths,
    int *radii,
    float *aabb,
    float *conics,
    float *raw_colors,
    float *render_gradients,
    float *projected_position_gradients,
    float *raster_color_gradients,
    float *opacity_gradients,
    int point_count,
    int pixel_count
);
void msplat_exact_prefix_sum_for_testing(
    const std::int32_t *input,
    std::uint32_t count,
    std::uint64_t *output
);
void msplat_quaternion_vjp_for_testing(
    const float *quaternion,
    const float *rotationGradient,
    float *quaternionGradient
);
void msplat_projection_vjp_for_testing(
    const float *mat,
    const float *point,
    unsigned int width,
    unsigned int height,
    const float *principalPoint,
    const float *viewGradient,
    float *outPixel,
    float *outGradient
);

namespace {

constexpr std::uint64_t memoryBudgetBytes = 512ULL * 1024ULL * 1024ULL;
constexpr std::uint64_t benchmarkMemoryBudgetBytes = 8ULL * 1024ULL * 1024ULL * 1024ULL;
constexpr float relativeTolerance = 2.0e-3f;
constexpr float absoluteTolerance = 2.0e-4f;
// A near-threshold reciprocal with enough headroom for projected attenuation.
// At the splat center, (1 - opacity)^2050 stays above the 1e-4 early stop.
constexpr float overflowReferenceOpacity = 1.0f / 240.0f;
constexpr int stageTimingIterations = 512;
constexpr int geometryAdamShDegreeInterval = 4;

void quaternionRotation(
    const double *quaternion,
    double *rotation
) {
    const double norm = std::sqrt(
        quaternion[0] * quaternion[0] +
        quaternion[1] * quaternion[1] +
        quaternion[2] * quaternion[2] +
        quaternion[3] * quaternion[3]
    );
    if (!std::isfinite(norm) || norm <= 0) {
        throw std::runtime_error("quaternion VJP oracle received an invalid quaternion");
    }
    const double w = quaternion[0] / norm;
    const double x = quaternion[1] / norm;
    const double y = quaternion[2] / norm;
    const double z = quaternion[3] / norm;
    const double values[] = {
        1.0 - 2.0 * (y * y + z * z),
        2.0 * (x * y + w * z),
        2.0 * (x * z - w * y),
        2.0 * (x * y - w * z),
        1.0 - 2.0 * (x * x + z * z),
        2.0 * (y * z + w * x),
        2.0 * (x * z + w * y),
        2.0 * (y * z - w * x),
        1.0 - 2.0 * (x * x + y * y),
    };
    std::copy(std::begin(values), std::end(values), rotation);
}

double quaternionRotationObjective(
    const double *quaternion,
    const float *rotationGradient
) {
    double rotation[9];
    quaternionRotation(quaternion, rotation);
    double result = 0;
    for (int index = 0; index < 9; ++index) {
        result += rotation[index] * static_cast<double>(rotationGradient[index]);
    }
    return result;
}

// project_pix divides by the homogeneous w, so its VJP has to carry the quotient-rule
// term for w and the projection matrix's denominator row. Both were absent, which left
// the world-space position gradient pointing in the wrong direction for every visible
// gaussian rather than merely being mis-scaled. Central differences of the forward are
// the only check that catches that: the shipped form stayed finite, stayed smooth, and
// stayed wrong.
void verifyProjectionVJP() {
    // A perspective matrix with a non-trivial denominator row, row major, at bonsai's
    // images_2 intrinsics.
    const unsigned int width = 1559;
    const unsigned int height = 1039;
    const float focal = 1611.35f;
    const float znear = 0.01f;
    const float zfar = 100.0f;
    const float principalPoint[2] = {0.5f * width, 0.5f * height};

    const float projection[16] = {
        2.0f * focal / width, 0.0f, 0.0f, 0.0f,
        0.0f, 2.0f * focal / height, 0.0f, 0.0f,
        0.0f, 0.0f, (zfar + znear) / (zfar - znear), -2.0f * zfar * znear / (zfar - znear),
        0.0f, 0.0f, 1.0f, 0.0f,
    };

    const float points[5][3] = {
        {0.10f, -0.05f, 2.00f},
        {-0.60f, 0.40f, 1.20f},
        {0.85f, 0.70f, 3.50f},
        {-0.30f, -0.90f, 0.80f},
        {0.02f, 0.01f, 6.00f},
    };
    const float cotangents[3][2] = {
        {1.0f, 0.0f},
        {0.0f, 1.0f},
        {0.7f, -1.3f},
    };

    double worst = 0;
    double worstExact = 0;
    double worstAbsolute = 0;
    // Gradients here run to order 1e3 (focal length over depth), so a bare 1e-5
    // absolute bound would be stricter than single precision can represent. Scale it
    // by the largest gradient the sweep produces.
    double gradientScale = 0;
    for (const auto &point : points) {
        for (const auto &cotangent : cotangents) {
            float pixel[2];
            float gradient[3];
            msplat_projection_vjp_for_testing(
                projection, point, width, height, principalPoint, cotangent, pixel, gradient
            );
            for (int axis = 0; axis < 3; ++axis) {
                if (!std::isfinite(gradient[axis])) {
                    throw std::runtime_error("projection VJP contains a non-finite value");
                }
                gradientScale = std::max(gradientScale, std::abs(static_cast<double>(gradient[axis])));
            }

            // Central differences of the same forward, stepped in world space.
            double reference[3];
            for (int axis = 0; axis < 3; ++axis) {
                const float step = 1.0e-3f;
                float forward[3] = {point[0], point[1], point[2]};
                float backward[3] = {point[0], point[1], point[2]};
                forward[axis] += step;
                backward[axis] -= step;
                float forwardPixel[2];
                float backwardPixel[2];
                float ignored[3];
                msplat_projection_vjp_for_testing(
                    projection, forward, width, height, principalPoint, cotangent,
                    forwardPixel, ignored
                );
                msplat_projection_vjp_for_testing(
                    projection, backward, width, height, principalPoint, cotangent,
                    backwardPixel, ignored
                );
                reference[axis] =
                    (static_cast<double>(cotangent[0]) *
                         (forwardPixel[0] - backwardPixel[0]) +
                     static_cast<double>(cotangent[1]) *
                         (forwardPixel[1] - backwardPixel[1])) /
                    (2.0 * step);
            }

            // Closed-form reference in double. This is the helper-level check the
            // contract asks for; the finite differences below are the independent
            // end-to-end one, and they are what would catch a sign or index slip that
            // an algebra transcription could reproduce faithfully in both places.
            double homogeneous[4] = {0, 0, 0, 0};
            for (int row = 0; row < 4; ++row) {
                homogeneous[row] =
                    static_cast<double>(projection[row * 4 + 0]) * point[0] +
                    static_cast<double>(projection[row * 4 + 1]) * point[1] +
                    static_cast<double>(projection[row * 4 + 2]) * point[2] +
                    static_cast<double>(projection[row * 4 + 3]);
            }
            const double reciprocalW = 1.0 / (homogeneous[3] + 1.0e-6);
            const double ndcX = 0.5 * width * static_cast<double>(cotangent[0]);
            const double ndcY = 0.5 * height * static_cast<double>(cotangent[1]);
            const double projected[4] = {
                ndcX * reciprocalW,
                ndcY * reciprocalW,
                0.0,
                -(ndcX * homogeneous[0] + ndcY * homogeneous[1]) *
                    reciprocalW * reciprocalW,
            };
            double exact[3];
            for (int axis = 0; axis < 3; ++axis) {
                exact[axis] =
                    static_cast<double>(projection[axis]) * projected[0] +
                    static_cast<double>(projection[4 + axis]) * projected[1] +
                    static_cast<double>(projection[8 + axis]) * projected[2] +
                    static_cast<double>(projection[12 + axis]) * projected[3];
            }

            double exactNumerator = 0;
            double exactDenominator = 0;
            for (int axis = 0; axis < 3; ++axis) {
                const double difference = static_cast<double>(gradient[axis]) - exact[axis];
                exactNumerator += difference * difference;
                exactDenominator += exact[axis] * exact[axis];
                worstAbsolute = std::max(worstAbsolute, std::abs(difference));
            }
            if (exactDenominator > 0) {
                worstExact = std::max(worstExact, std::sqrt(exactNumerator / exactDenominator));
            }

            double numerator = 0;
            double denominator = 0;
            for (int axis = 0; axis < 3; ++axis) {
                const double difference =
                    static_cast<double>(gradient[axis]) - reference[axis];
                numerator += difference * difference;
                denominator += reference[axis] * reference[axis];
            }
            if (denominator <= 0) {
                continue;
            }
            worst = std::max(worst, std::sqrt(numerator / denominator));
        }
    }

    // research-quality-v1: helpers are 1e-5 absolute and 1e-4 relative against CPU
    // double; end-to-end finite differences are 1e-3. The finite-difference figure is
    // looser because a 1e-3 world step in single precision cannot do better.
    if (worstExact > 1.0e-4) {
        throw std::runtime_error(
            "projection VJP disagrees with the double-precision closed form: relative L2 " +
            std::to_string(worstExact)
        );
    }
    if (worstAbsolute > 1.0e-5 * std::max(1.0, gradientScale)) {
        throw std::runtime_error(
            "projection VJP absolute error exceeds tolerance: " +
            std::to_string(worstAbsolute)
        );
    }
    if (worst > 1.0e-3) {
        throw std::runtime_error(
            "projection VJP disagrees with central differences: relative L2 " +
            std::to_string(worst)
        );
    }
    std::cout << "projection_vjp passed (exact relative L2 " << worstExact
              << ", absolute " << worstAbsolute
              << ", central-difference relative L2 " << worst << ")\n";
}

void verifyQuaternionVJP() {
    const float quaternion[] = {2.0f, -0.7f, 1.3f, 0.4f};
    const float rotationGradient[] = {
        0.4f, -0.2f, 0.7f,
        -0.6f, 0.3f, 0.1f,
        0.8f, -0.5f, 0.9f,
    };
    float gradient[4];
    msplat_quaternion_vjp_for_testing(quaternion, rotationGradient, gradient);

    double radialDerivative = 0;
    for (int index = 0; index < 4; ++index) {
        if (!std::isfinite(gradient[index])) {
            throw std::runtime_error("quaternion VJP contains a non-finite value");
        }
        radialDerivative += static_cast<double>(quaternion[index]) * gradient[index];
    }
    if (std::abs(radialDerivative) > 2.0e-4) {
        throw std::runtime_error(
            "quaternion VJP is not tangent to the scale-invariant rotation: " +
            std::to_string(radialDerivative)
        );
    }

    float scaledQuaternion[4];
    float scaledGradient[4];
    for (int index = 0; index < 4; ++index) {
        scaledQuaternion[index] = quaternion[index] * 2.0f;
    }
    msplat_quaternion_vjp_for_testing(
        scaledQuaternion,
        rotationGradient,
        scaledGradient
    );
    for (int index = 0; index < 4; ++index) {
        const double expected = static_cast<double>(gradient[index]) * 0.5;
        if (!std::isfinite(scaledGradient[index]) ||
            std::abs(static_cast<double>(scaledGradient[index]) - expected) > 2.0e-4) {
            throw std::runtime_error(
                "quaternion VJP does not scale inversely with quaternion norm"
            );
        }
    }

    constexpr double epsilon = 1.0e-4;
    for (int component = 0; component < 4; ++component) {
        double positive[4];
        double negative[4];
        for (int index = 0; index < 4; ++index) {
            positive[index] = quaternion[index];
            negative[index] = quaternion[index];
        }
        positive[component] += epsilon;
        negative[component] -= epsilon;
        const double finiteDifference = (
            quaternionRotationObjective(positive, rotationGradient) -
            quaternionRotationObjective(negative, rotationGradient)
        ) / (2.0 * epsilon);
        const double actual = gradient[component];
        const double tolerance = 3.0e-3 * std::max(1.0, std::abs(finiteDifference));
        if (!std::isfinite(finiteDifference) || std::abs(actual - finiteDifference) > tolerance) {
            throw std::runtime_error(
                "quaternion VJP differs from finite differences at component " +
                std::to_string(component) + ": actual=" + std::to_string(actual) +
                " expected=" + std::to_string(finiteDifference)
            );
        }
    }

    cleanup_msplat_metal();
    std::cout << "quaternion_vjp passed\n";
}

void verifyExactRadixPassPlanning() {
    struct PassCase {
        std::uint32_t tileCount;
        std::uint32_t expectedPasses;
    };
    const PassCase cases[] = {
        {1, 4},
        {2, 6},
        {256, 6},
        {257, 6},
        {65'536, 6},
        {65'537, 8},
        {16'777'216, 8},
        {16'777'217, 8},
        {std::numeric_limits<std::uint32_t>::max(), 8},
    };
    for (const auto &testCase : cases) {
        const std::uint32_t actual =
            msplat_exact_radix_pass_count_for_testing(testCase.tileCount);
        if (actual != testCase.expectedPasses) {
            throw std::runtime_error(
                "exact radix pass count for " + std::to_string(testCase.tileCount) +
                " tiles expected " + std::to_string(testCase.expectedPasses) +
                ", got " + std::to_string(actual)
            );
        }
    }

    bool rejectedEmptyGrid = false;
    try {
        (void)msplat_exact_radix_pass_count_for_testing(0);
    } catch (const std::runtime_error &) {
        rejectedEmptyGrid = true;
    }
    if (!rejectedEmptyGrid) {
        throw std::runtime_error("exact radix planner accepted an empty tile grid");
    }
}

void verifyExactPrefixCase(std::uint32_t count) {
    constexpr std::size_t canaryCount = 16;
    constexpr std::uint64_t canary = 0xd15ea5e5c0decafeULL;
    std::vector<std::int32_t> input(count);
    for (std::uint32_t index = 0; index < count; ++index) {
        input[index] = static_cast<std::int32_t>((index * 17u + index / 13u) % 11u) - 3;
    }
    const std::vector<std::int32_t> original = input;
    std::vector<std::uint64_t> expected(count);
    std::uint64_t running = 0;
    for (std::uint32_t index = 0; index < count; ++index) {
        running += static_cast<std::uint64_t>(std::max(input[index], 0));
        expected[index] = running;
    }
    std::vector<std::uint64_t> actual(
        static_cast<std::size_t>(count) + canaryCount,
        canary
    );
    msplat_exact_prefix_sum_for_testing(input.data(), count, actual.data());
    for (std::uint32_t index = 0; index < count; ++index) {
        if (actual[index] != expected[index]) {
            throw std::runtime_error(
                "exact prefix count " + std::to_string(count) +
                " differs at index " + std::to_string(index) +
                ": expected=" + std::to_string(expected[index]) +
                " actual=" + std::to_string(actual[index])
            );
        }
    }
    for (std::size_t index = count; index < actual.size(); ++index) {
        if (actual[index] != canary) {
            throw std::runtime_error(
                "exact prefix count " + std::to_string(count) +
                " wrote beyond its logical output"
            );
        }
    }
    if (input != original) {
        throw std::runtime_error(
            "exact prefix count " + std::to_string(count) + " modified its input"
        );
    }
    std::cout << "exact_prefix_oracle count=" << count << " final=" << running << '\n';
}

void verifyExactPrefixOracle() {
    for (const std::uint32_t count : {1023u, 1024u, 1025u, 2048u, 2049u}) {
        verifyExactPrefixCase(count);
    }
}

struct RadixEntry {
    std::uint64_t key;
    std::uint32_t value;
};

constexpr std::size_t radixCanaryCount = 16;
constexpr std::uint64_t radixKeyCanary = 0xd15ea5e5c0decafeULL;
constexpr std::uint32_t radixValueCanary = 0xf00dcafeU;

std::uint32_t radixValue(std::size_t index) {
    return 0x9e3779b9U ^ static_cast<std::uint32_t>(index * 2'654'435'761ULL);
}

std::string radixMismatch(
    const std::string &label,
    int repetition,
    std::size_t index,
    const RadixEntry &expected,
    std::uint64_t actualKey,
    std::uint32_t actualValue
) {
    std::ostringstream message;
    message << label << " repetition " << repetition
            << " differs from stable CPU order at index " << index
            << std::hex
            << ": expected key=0x" << expected.key
            << " value=0x" << expected.value
            << ", got key=0x" << actualKey
            << " value=0x" << actualValue;
    return message.str();
}

void verifyExactRadixCase(
    const std::string &label,
    const std::vector<std::uint64_t> &keys,
    std::uint32_t capacity,
    std::uint32_t tileCount,
    int repetitions,
    bool verifyTileDepthOrder = false
) {
    if (keys.size() > capacity) {
        throw std::runtime_error(label + " test data exceeds its declared capacity");
    }

    const std::uint32_t count = static_cast<std::uint32_t>(keys.size());
    const std::size_t allocationCount =
        static_cast<std::size_t>(capacity) + radixCanaryCount;
    std::vector<std::uint64_t> inputKeys(allocationCount, radixKeyCanary);
    std::vector<std::uint32_t> inputValues(allocationCount, radixValueCanary);
    std::vector<RadixEntry> expected;
    expected.reserve(keys.size());
    for (std::size_t index = 0; index < keys.size(); ++index) {
        const std::uint32_t value = radixValue(index);
        inputKeys[index] = keys[index];
        inputValues[index] = value;
        expected.push_back({keys[index], value});
    }
    std::stable_sort(
        expected.begin(),
        expected.end(),
        [](const RadixEntry &left, const RadixEntry &right) {
            return left.key < right.key;
        }
    );
    const std::vector<std::uint64_t> originalKeys = inputKeys;
    const std::vector<std::uint32_t> originalValues = inputValues;

    for (int repetition = 0; repetition < repetitions; ++repetition) {
        std::vector<std::uint64_t> actualKeys(allocationCount, radixKeyCanary);
        std::vector<std::uint32_t> actualValues(allocationCount, radixValueCanary);
        msplat_exact_radix_sort_for_testing(
            inputKeys.data(),
            inputValues.data(),
            count,
            capacity,
            tileCount,
            actualKeys.data(),
            actualValues.data()
        );

        for (std::size_t index = 0; index < expected.size(); ++index) {
            if (actualKeys[index] != expected[index].key ||
                actualValues[index] != expected[index].value) {
                throw std::runtime_error(
                    radixMismatch(
                        label,
                        repetition + 1,
                        index,
                        expected[index],
                        actualKeys[index],
                        actualValues[index]
                    )
                );
            }
        }
        if (verifyTileDepthOrder) {
            for (std::size_t index = 1; index < count; ++index) {
                const std::uint32_t previousTile =
                    static_cast<std::uint32_t>(actualKeys[index - 1] >> 32);
                const std::uint32_t tile =
                    static_cast<std::uint32_t>(actualKeys[index] >> 32);
                const std::uint32_t previousDepthBits =
                    static_cast<std::uint32_t>(actualKeys[index - 1]);
                const std::uint32_t depthBits =
                    static_cast<std::uint32_t>(actualKeys[index]);
                float previousDepth = 0;
                float depth = 0;
                std::memcpy(&previousDepth, &previousDepthBits, sizeof(previousDepth));
                std::memcpy(&depth, &depthBits, sizeof(depth));
                if (tile < previousTile ||
                    (tile == previousTile && depth < previousDepth)) {
                    throw std::runtime_error(
                        label + " is not numerically ordered by tile and positive depth"
                    );
                }
            }
        }
        for (std::size_t index = count; index < allocationCount; ++index) {
            if (actualKeys[index] != radixKeyCanary ||
                actualValues[index] != radixValueCanary) {
                throw std::runtime_error(
                    label + " wrote beyond its logical output at index " +
                    std::to_string(index)
                );
            }
        }
        if (inputKeys != originalKeys || inputValues != originalValues) {
            throw std::runtime_error(label + " modified its input buffers");
        }
    }
    std::cout << "radix_oracle_case=" << label
              << " count=" << count
              << " capacity=" << capacity
              << " repetitions=" << repetitions << '\n';
}

std::uint64_t nextRadixRandom(std::uint64_t &state) {
    state ^= state >> 12;
    state ^= state << 25;
    state ^= state >> 27;
    return state * 2'685'821'657'736'338'717ULL;
}

void deterministicShuffle(std::vector<std::uint64_t> &values, std::uint64_t seed) {
    for (std::size_t index = values.size(); index > 1; --index) {
        const std::size_t destination = static_cast<std::size_t>(
            nextRadixRandom(seed) % index
        );
        std::swap(values[index - 1], values[destination]);
    }
}

std::uint32_t positiveFloatBits(float value) {
    std::uint32_t bits = 0;
    static_assert(sizeof(bits) == sizeof(value));
    std::memcpy(&bits, &value, sizeof(bits));
    return bits;
}

void verifyExactRadixOracle() {
    msplat_exact_radix_sort_for_testing(nullptr, nullptr, 0, 0, 1, nullptr, nullptr);
    verifyExactRadixCase("empty", {}, 0, 1, 2);
    verifyExactRadixCase("single", {0x12345678ULL}, 1, 1, 2);

    verifyExactRadixCase(
        "equal_513",
        std::vector<std::uint64_t>(513, 0x01020304ULL),
        1024,
        1,
        2
    );

    std::vector<std::uint64_t> sameLowDigit;
    sameLowDigit.reserve(256);
    for (std::uint64_t index = 0; index < 256; ++index) {
        sameLowDigit.push_back(((index * 193) % 256) << 8 | 0x5aULL);
    }
    verifyExactRadixCase("same_low_digit_256", sameLowDigit, 256, 1, 2);

    std::vector<std::uint64_t> everyDigit;
    everyDigit.reserve(256);
    for (std::uint64_t digit = 0; digit < 256; ++digit) {
        everyDigit.push_back(digit);
    }
    deterministicShuffle(everyDigit, 0x256d1617ULL);
    verifyExactRadixCase("all_low_digits_shuffled", everyDigit, 256, 1, 2);

    std::vector<std::uint64_t> crossSimdDuplicates;
    crossSimdDuplicates.reserve(512);
    for (std::uint64_t index = 0; index < 512; ++index) {
        const std::uint64_t key = ((index * 37 + index / 32) % 23) << 8 |
            ((index * 11) % 7);
        crossSimdDuplicates.push_back(key);
    }
    verifyExactRadixCase(
        "cross_simd_duplicates_512", crossSimdDuplicates, 512, 1, 2
    );

    std::vector<std::uint64_t> partialGroup;
    partialGroup.reserve(239);
    for (std::uint64_t index = 0; index < 239; ++index) {
        partialGroup.push_back((((index * 73) % 67) + (index % 5) * 256) << 8);
    }
    verifyExactRadixCase(
        "partial_group_digit_zero_239", partialGroup, 2048, 1, 2
    );

    for (std::uint32_t count : {31U, 32U, 33U, 255U, 256U, 257U, 511U, 512U, 513U}) {
        std::vector<std::uint64_t> boundary;
        boundary.reserve(count);
        std::uint64_t state = 0x424f554e44415259ULL ^ count;
        for (std::uint32_t index = 0; index < count; ++index) {
            const std::uint64_t random = nextRadixRandom(state);
            const std::uint64_t tile = random % 513;
            const std::uint64_t depth = (random >> 16) & 0xffffU;
            boundary.push_back(tile << 32 | depth);
        }
        verifyExactRadixCase(
            "boundary_" + std::to_string(count),
            boundary,
            count,
            513,
            2
        );
    }

    std::vector<std::uint64_t> realistic;
    realistic.reserve(4096);
    constexpr float depths[] = {
        0.01f, 0.5f, 0.5f, 1.0f, 3.25f, 10.0f, 10.0f, 250.0f,
    };
    for (std::uint32_t index = 0; index < 4096; ++index) {
        const std::uint32_t tile = (index * 193 + index / 17) % 258;
        const float depth = depths[(index * 5 + index / 11) % std::size(depths)];
        realistic.push_back(
            static_cast<std::uint64_t>(tile) << 32 | positiveFloatBits(depth)
        );
    }
    deterministicShuffle(realistic, 0x7265616c69737469ULL);
    verifyExactRadixCase(
        "realistic_tile_depth_ties", realistic, 8192, 258, 2, true
    );

    std::vector<std::uint64_t> eightPass {
        0ULL,
        1ULL << 63,
        std::numeric_limits<std::uint64_t>::max(),
        1ULL << 56,
        1ULL << 48,
        (1ULL << 48) | 0xffffffffULL,
        0x7fffffffffffffffULL,
        0xff00000000000000ULL,
        0x0102030405060708ULL,
        0x0102030405060708ULL,
    };
    deterministicShuffle(eightPass, 0x3862697470617373ULL);
    verifyExactRadixCase("eight_pass_high_bits", eightPass, 64, 65'537, 2);

    constexpr std::uint32_t stressCount = 1'048'579;
    constexpr std::uint32_t stressCapacity = 2'097'152;
    std::vector<std::uint64_t> stress;
    stress.reserve(stressCount);
    std::uint64_t state = 0x6d73706c61742d31ULL;
    for (std::uint32_t index = 0; index < stressCount; ++index) {
        std::uint64_t key = nextRadixRandom(state);
        if (index % 17 == 0) {
            key &= 0x0000fffffffff000ULL;
        }
        stress.push_back(key);
    }
    verifyExactRadixCase(
        "deterministic_stress_1048579",
        stress,
        stressCapacity,
        65'537,
        1
    );

    cleanup_msplat_metal();
    std::cout << "msplat exact radix oracle passed\n";
}

void requireRelativeNear(
    const std::string &label,
    double actual,
    double expected,
    double relativeTolerance
) {
    const double scale = std::max(std::abs(expected), 1.0);
    if (!std::isfinite(actual) || std::abs(actual - expected) > scale * relativeTolerance) {
        throw std::runtime_error(
            label + " expected " + std::to_string(expected) +
            ", got " + std::to_string(actual)
        );
    }
}

void verifyTimestampMath() {
    struct ConversionCase {
        std::uint64_t ticks;
        double frequencyHz;
        double expectedSeconds;
    };
    const ConversionCase cases[] = {
        {24'000'000ULL, 24'000'000.0, 1.0},
        {37'500'000ULL, 25'000'000.0, 1.5},
        {2'000'000'000ULL, 1'000'000'000.0, 2.0},
        {5'000'000'000ULL, 2'500'000'000.0, 2.0},
    };
    for (const auto &testCase : cases) {
        requireRelativeNear(
            "GPU tick conversion",
            msplat_gpu_ticks_to_seconds_for_testing(testCase.ticks, testCase.frequencyHz),
            testCase.expectedSeconds,
            1.0e-12
        );
    }
    for (double invalidFrequency : {
             0.0,
             -1.0,
             100.0,
             1.0e12,
             std::numeric_limits<double>::infinity(),
             std::numeric_limits<double>::quiet_NaN(),
         }) {
        if (std::isfinite(msplat_gpu_ticks_to_seconds_for_testing(1, invalidFrequency))) {
            throw std::runtime_error("invalid GPU frequency produced a finite duration");
        }
    }
    if (!msplat_stage_timing_sample_valid_for_testing(0.001, 1.0) ||
        !msplat_stage_timing_sample_valid_for_testing(1.05, 1.0) ||
        msplat_stage_timing_sample_valid_for_testing(1.051, 1.0) ||
        msplat_stage_timing_sample_valid_for_testing(0.0, 1.0) ||
        msplat_stage_timing_sample_valid_for_testing(1.0, 0.0)) {
        throw std::runtime_error("GPU stage timing sample bounds are invalid");
    }
    if (!msplat_stage_timing_aggregate_coherent_for_testing(0.25, 1.0) ||
        !msplat_stage_timing_aggregate_coherent_for_testing(1.05, 1.0) ||
        msplat_stage_timing_aggregate_coherent_for_testing(0.249, 1.0) ||
        !msplat_stage_timing_aggregate_coherent_for_testing(1.5, 1.0) ||
        msplat_stage_timing_aggregate_coherent_for_testing(0.0, 1.0) ||
        msplat_stage_timing_aggregate_coherent_for_testing(1.0, 0.0)) {
        throw std::runtime_error("GPU aggregate stage timing bounds are invalid");
    }

    constexpr std::uint32_t numer = 125;
    constexpr std::uint32_t denom = 3;
    constexpr double expectedFrequency = 24'000'000.0;
    constexpr std::uint64_t cpuStep = 48'000;
    constexpr std::uint64_t gpuStep = 48'000;
    std::uint64_t cpuSamples[] = {
        10'000'000,
        10'048'000,
        10'096'000,
        10'144'000,
        10'192'000,
        10'240'000,
        10'288'000,
    };
    std::uint64_t gpuSamples[] = {
        20'000'000,
        20'000'000 + gpuStep,
        20'000'000 + gpuStep * 2,
        20'000'000 + gpuStep * 3,
        20'000'000 + gpuStep * 4,
        20'000'000 + gpuStep * 5,
        20'000'000 + gpuStep * 6 + 12'000,
    };
    std::uint32_t validIntervals = 0;
    const double calibrated = msplat_gpu_frequency_from_timestamp_pairs_for_testing(
        cpuSamples,
        gpuSamples,
        std::size(cpuSamples),
        numer,
        denom,
        &validIntervals
    );
    requireRelativeNear(
        "GPU timestamp calibration",
        calibrated,
        expectedFrequency,
        1.0e-12
    );
    if (validIntervals != std::size(cpuSamples) - 1) {
        throw std::runtime_error("legacy calibration did not inspect every valid interval");
    }

    const std::uint64_t invalidCPU[] = {7, 7, 6, 5, 4};
    const std::uint64_t invalidGPU[] = {9, 9, 8, 7, 6};
    validIntervals = 99;
    const double rejected = msplat_gpu_frequency_from_timestamp_pairs_for_testing(
        invalidCPU,
        invalidGPU,
        std::size(invalidCPU),
        numer,
        denom,
        &validIntervals
    );
    if (std::isfinite(rejected) || validIntervals != 0) {
        throw std::runtime_error("invalid timestamp pairs produced a calibration");
    }

    std::cout << "gpu_timestamp_math passed\n";
}

std::uint64_t geometricCapacity(std::uint64_t required) {
    const std::uint64_t maximum = std::numeric_limits<std::uint32_t>::max();
    std::uint64_t capacity = 1;
    while (capacity < required && capacity <= maximum / 2) capacity *= 2;
    return capacity < required ? maximum : capacity;
}

struct RasterResult {
    std::vector<float> rgb;
    std::vector<float> alpha;
    std::vector<float> positionGradients;
    std::vector<float> colorGradients;
    std::vector<float> opacityGradients;
    std::vector<float> positions;
    std::vector<float> colors;
    std::vector<float> opacities;
    std::vector<float> positionFirstMoment;
    std::vector<float> positionSecondMoment;
    std::vector<float> colorFirstMoment;
    std::vector<float> colorSecondMoment;
    std::vector<float> opacityFirstMoment;
    std::vector<float> opacitySecondMoment;
    std::vector<std::uint32_t> contributingPixelCounts;
    std::size_t maxContributorsPerPixel = 0;
    float maximumCandidateAlpha = 0.0f;
    MsplatRasterStats stats {};
};

struct RasterReferenceInputs {
    int width = 0;
    int height = 0;
    std::vector<float> xys;
    std::vector<float> depths;
    std::vector<int> radii;
    std::vector<float> aabb;
    std::vector<float> conics;
    std::vector<float> rawColors;
    std::vector<float> opacityLogits;
    std::vector<float> renderGradients;
    std::vector<float> projectedPositionGradients;
    std::vector<float> rasterColorGradients;
    std::vector<float> opacityGradients;
};

void requireNear(
    const std::string &label,
    const std::vector<float> &reference,
    const std::vector<float> &candidate,
    float absolute = absoluteTolerance,
    float relative = relativeTolerance
);

struct ModelSnapshot {
    std::vector<float> positions;
    std::vector<float> scales;
    std::vector<float> quaternions;
    std::vector<float> colorsDc;
    std::vector<float> colorsRest;
    std::vector<float> opacities;
    std::vector<float> positionFirstMoment;
    std::vector<float> positionSecondMoment;
    std::vector<float> scaleFirstMoment;
    std::vector<float> scaleSecondMoment;
    std::vector<float> quaternionFirstMoment;
    std::vector<float> quaternionSecondMoment;
    std::vector<float> colorDcFirstMoment;
    std::vector<float> colorDcSecondMoment;
    std::vector<float> colorRestFirstMoment;
    std::vector<float> colorRestSecondMoment;
    std::vector<float> opacityFirstMoment;
    std::vector<float> opacitySecondMoment;
    std::vector<float> rendered;
};

std::vector<float> copyTensor(const MTensor &tensor) {
    const float *values = tensor.data<float>();
    return std::vector<float>(values, values + tensor.numel());
}

Model makeModel(const InputData &inputData, int shDegreeInterval = 1000) {
    constexpr float background[3] = {0.0f, 0.0f, 0.0f};
    return Model(
        inputData,
        static_cast<int>(inputData.cameras.size()),
        0,
        3000,
        3,
        shDegreeInterval,
        100,
        500,
        30,
        0.0002f,
        0.01f,
        4000,
        0.05f,
        3000,
        false,
        background
    );
}

struct IsolationProjection {
    std::vector<float> xys;
    std::vector<float> depths;
    std::vector<int> radii;
    std::vector<float> conics;
};

struct IsolationLiftResources {
    MTensor mask;
    MTensor selected;
    MTensor records;
    MTensor counts;
    MTensor alpha;
    MTensor status;
};

struct IsolationLiftSnapshot {
    std::vector<MsplatIsolationContributionRecord> records;
    std::vector<std::uint32_t> counts;
    std::vector<float> alpha;
};

void encodeIsolationPrepare(
    Model &model,
    Camera &camera,
    Model::CamSetup &setup
) {
    msplat_prepare_isolation_view(
        model.num_active,
        model.means,
        model.scales,
        1.0f,
        model.quats,
        camera.cachedViewMat,
        camera.cachedProjViewMat,
        setup.fx,
        setup.fy,
        setup.cx,
        setup.cy,
        static_cast<unsigned>(setup.height),
        static_cast<unsigned>(setup.width),
        setup.tileBounds,
        0.01f,
        static_cast<unsigned>(setup.degree),
        static_cast<unsigned>(setup.degreesToUse),
        setup.cam_pos,
        model.featuresDc,
        model.featuresRest,
        model.opacities,
        model.backgroundColor
    );
    msplat_commit();
}

IsolationLiftResources makeIsolationLiftResources(
    int pointCount,
    int width,
    int height
) {
    const std::int64_t pixelCount =
        static_cast<std::int64_t>(width) * static_cast<std::int64_t>(height);
    const std::int64_t recordCount =
        pixelCount * MSPLAT_ISOLATION_RECORDS_PER_PIXEL;
    IsolationLiftResources resources {
        gpu_empty({height, width}, DType::UInt8),
        gpu_empty({pointCount}, DType::UInt8),
        gpu_empty(
            {
                recordCount *
                    static_cast<std::int64_t>(
                        sizeof(MsplatIsolationContributionRecord)
                    )
            },
            DType::UInt8
        ),
        gpu_empty({pixelCount}, DType::Int32),
        gpu_empty({pixelCount}, DType::Float32),
        gpu_empty({1}, DType::Int32),
    };
    std::fill(
        resources.selected.data<std::uint8_t>(),
        resources.selected.data<std::uint8_t>() + pointCount,
        std::uint8_t {1}
    );
    std::uint8_t *labels = resources.mask.data<std::uint8_t>();
    for (int y = 0; y < height; ++y) {
        for (int x = 0; x < width; ++x) {
            const std::size_t pixel =
                static_cast<std::size_t>(y) * static_cast<std::size_t>(width) +
                static_cast<std::size_t>(x);
            labels[pixel] =
                x < width / 3 ? std::uint8_t {0}
                : x < 2 * width / 3 ? std::uint8_t {7}
                                    : std::uint8_t {203};
        }
    }
    return resources;
}

IsolationLiftSnapshot captureIsolationLift(
    IsolationLiftResources &resources,
    int width,
    int height
) {
    resources.records.zero();
    resources.counts.zero();
    resources.alpha.zero();
    resources.status.zero();
    msplat_lift_isolation_stripe(
        static_cast<unsigned>(height),
        static_cast<unsigned>(width),
        resources.mask,
        resources.selected,
        false,
        0,
        static_cast<unsigned>(height),
        resources.records,
        resources.counts,
        resources.alpha,
        resources.status
    );
    msplat_commit();
    msplat_gpu_sync();
    if (resources.status.data<std::uint32_t>()[0] != 0) {
        throw std::runtime_error(
            "isolation lift exceeded its bounded per-pixel record capacity"
        );
    }

    const std::size_t pixelCount =
        static_cast<std::size_t>(width) * static_cast<std::size_t>(height);
    const std::size_t recordCount =
        pixelCount * MSPLAT_ISOLATION_RECORDS_PER_PIXEL;
    const auto *recordValues =
        resources.records.data<MsplatIsolationContributionRecord>();
    const auto *countValues = resources.counts.data<std::uint32_t>();
    const auto *alphaValues = resources.alpha.data<float>();
    return IsolationLiftSnapshot {
        std::vector<MsplatIsolationContributionRecord>(
            recordValues,
            recordValues + recordCount
        ),
        std::vector<std::uint32_t>(
            countValues,
            countValues + pixelCount
        ),
        std::vector<float>(alphaValues, alphaValues + pixelCount),
    };
}

void requireIsolationLiftMatchesOracle(
    const IsolationLiftSnapshot &actual,
    const IsolationProjection &projection,
    const std::vector<float> &opacityLogits,
    const std::uint8_t *labels,
    int width,
    int height
) {
    constexpr float contributionFloor = 0.04f;
    constexpr float weightTolerance = 2.0e-5f;
    constexpr float alphaTolerance = 2.0e-5f;
    const std::size_t pointCount = opacityLogits.size();
    std::vector<std::size_t> order(pointCount);
    std::iota(order.begin(), order.end(), std::size_t {0});
    std::stable_sort(
        order.begin(),
        order.end(),
        [&](std::size_t left, std::size_t right) {
            if (projection.depths[left] != projection.depths[right]) {
                return projection.depths[left] < projection.depths[right];
            }
            return left < right;
        }
    );

    std::size_t comparedRecords = 0;
    std::size_t foregroundRecords = 0;
    for (int y = 0; y < height; ++y) {
        for (int x = 0; x < width; ++x) {
            const std::size_t pixel =
                static_cast<std::size_t>(y) * static_cast<std::size_t>(width) +
                static_cast<std::size_t>(x);
            std::vector<MsplatIsolationContributionRecord> expected;
            float transmittance = 1.0f;
            const float normalizedX =
                (static_cast<float>(x) + 0.5f - 0.5f * width) /
                std::max(0.5f * width, 1.0f);
            const float normalizedY =
                (static_cast<float>(y) + 0.5f - 0.5f * height) /
                std::max(0.5f * height, 1.0f);
            const float centrality = std::clamp(
                1.0f -
                    std::sqrt(
                        normalizedX * normalizedX +
                        normalizedY * normalizedY
                    ) /
                        std::sqrt(2.0f),
                0.0f,
                1.0f
            );
            for (std::size_t gaussian : order) {
                if (projection.radii[gaussian] <= 0) continue;
                const float deltaX =
                    projection.xys[gaussian * 2] - static_cast<float>(x);
                const float deltaY =
                    projection.xys[gaussian * 2 + 1] - static_cast<float>(y);
                const float *conic = &projection.conics[gaussian * 3];
                const float sigma = std::fma(
                    0.5f,
                    std::fma(
                        conic[0],
                        deltaX * deltaX,
                        conic[2] * deltaY * deltaY
                    ),
                    conic[1] * deltaX * deltaY
                );
                if (sigma < 0.0f || sigma >= 5.55f) continue;
                const float opacity =
                    1.0f / (1.0f + std::exp(-opacityLogits[gaussian]));
                const float alpha =
                    std::min(0.999f, opacity * std::exp(-sigma));
                if (alpha < 1.0f / 255.0f) continue;
                const float nextTransmittance =
                    transmittance * (1.0f - alpha);
                if (nextTransmittance <= 1.0e-4f) break;
                const float weight = alpha * transmittance;
                if (weight >= contributionFloor) {
                    expected.push_back(MsplatIsolationContributionRecord {
                        static_cast<std::uint32_t>(gaussian),
                        labels[pixel],
                        0,
                        weight,
                        weight * centrality,
                    });
                }
                transmittance = nextTransmittance;
            }

            if (actual.counts[pixel] != expected.size()) {
                throw std::runtime_error(
                    "isolation lift record count differs from the CPU alpha*T "
                    "oracle at pixel " +
                    std::to_string(pixel) + ": actual=" +
                    std::to_string(actual.counts[pixel]) + " expected=" +
                    std::to_string(expected.size())
                );
            }
            const float expectedAlpha = 1.0f - transmittance;
            if (!std::isfinite(actual.alpha[pixel]) ||
                std::abs(actual.alpha[pixel] - expectedAlpha) > alphaTolerance) {
                throw std::runtime_error(
                    "isolation lift soft alpha differs from the CPU oracle at "
                    "pixel " +
                    std::to_string(pixel)
                );
            }

            std::vector<std::uint32_t> seen;
            for (std::size_t index = 0; index < expected.size(); ++index) {
                const auto &candidate =
                    actual.records[
                        pixel * MSPLAT_ISOLATION_RECORDS_PER_PIXEL + index
                    ];
                const auto &reference = expected[index];
                if (candidate.gaussian_id != reference.gaussian_id ||
                    candidate.label != reference.label ||
                    candidate.reserved != 0 ||
                    std::abs(candidate.weight - reference.weight) >
                        weightTolerance ||
                    std::abs(
                        candidate.centrality_weight -
                        reference.centrality_weight
                    ) > weightTolerance) {
                    throw std::runtime_error(
                        "isolation lift record differs from the CPU alpha*T "
                        "oracle at pixel " +
                        std::to_string(pixel) + " record " +
                        std::to_string(index)
                    );
                }
                if (std::find(
                        seen.begin(),
                        seen.end(),
                        candidate.gaussian_id
                    ) != seen.end()) {
                    throw std::runtime_error(
                        "isolation lift duplicated a Gaussian within one pixel"
                    );
                }
                seen.push_back(candidate.gaussian_id);
                ++comparedRecords;
                if (candidate.label != 0) ++foregroundRecords;
            }
        }
    }
    if (comparedRecords < pointCount || foregroundRecords == 0) {
        throw std::runtime_error(
            "isolation oracle fixture did not expose sufficient labeled "
            "contributions"
        );
    }
}

void requireIsolationSnapshotsIdentical(
    const IsolationLiftSnapshot &reference,
    const IsolationLiftSnapshot &candidate
) {
    if (reference.counts != candidate.counts ||
        reference.alpha != candidate.alpha ||
        reference.records.size() != candidate.records.size() ||
        std::memcmp(
            reference.records.data(),
            candidate.records.data(),
            reference.records.size() *
                sizeof(MsplatIsolationContributionRecord)
        ) != 0) {
        throw std::runtime_error(
            "isolation exact-capacity replay changed lifted evidence"
        );
    }
}

void verifyIsolationLiftOracle(const std::string &dataset) {
    constexpr int pointCount = 4;
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_force_exact_for_testing(false);

    {
        InputData inputData = inputDataFromX(dataset);
        if (inputData.cameras.empty() ||
            inputData.points.count < pointCount) {
            throw std::runtime_error(
                "isolation oracle fixture lacks a camera or sparse points"
            );
        }
        Camera &camera = inputData.cameras.front();
        Model model = makeModel(inputData);
        model.num_active = pointCount;
        model.refreshViews();
        Model::CamSetup setup = model.prepareCam(camera, 1);
        if (setup.width != 32 || setup.height != 32) {
            throw std::runtime_error(
                "isolation oracle requires the 32x32 parity camera"
            );
        }

        const float opacities[pointCount] = {0.52f, 0.46f, 0.40f, 0.34f};
        for (int index = 0; index < pointCount; ++index) {
            const float depth =
                2.35f + 0.12f * static_cast<float>(index);
            for (int axis = 0; axis < 3; ++axis) {
                model.means.data<float>()[index * 3 + axis] =
                    setup.cam_pos[axis] -
                    camera.camToWorld[axis * 4 + 2] * depth;
            }
            for (int axis = 0; axis < 3; ++axis) {
                model.scales.data<float>()[index * 3 + axis] =
                    std::log(0.065f);
            }
            model.quats.data<float>()[index * 4] = 0.0f;
            model.quats.data<float>()[index * 4 + 1] = 0.0f;
            model.quats.data<float>()[index * 4 + 2] = 0.0f;
            model.quats.data<float>()[index * 4 + 3] = 1.0f;
            model.opacities.data<float>()[index] =
                std::log(opacities[index] / (1.0f - opacities[index]));
        }
        const std::vector<float> opacityLogits = copyTensor(model.opacities);
        IsolationLiftResources resources = makeIsolationLiftResources(
            pointCount,
            setup.width,
            setup.height
        );

        encodeIsolationPrepare(model, camera, setup);
        msplat_gpu_sync_for_raster_replay();
        const MsplatRasterStats initialOverflow = msplat_get_raster_stats();
        if (!initialOverflow.capacity_exceeded ||
            initialOverflow.memory_budget_exceeded ||
            initialOverflow.resource_limit_exceeded ||
            initialOverflow.latest_intersection_count <= 1 ||
            initialOverflow.dropped_intersection_count != 0) {
            throw std::runtime_error(
                "isolation oracle did not establish a recoverable exact "
                "capacity probe"
            );
        }
        msplat_grow_exact_raster_capacity(
            initialOverflow.latest_intersection_count
        );
        msplat_clear_raster_capacity_failure();
        encodeIsolationPrepare(model, camera, setup);
        msplat_gpu_sync();

        IsolationProjection projection {
            std::vector<float>(pointCount * 2),
            std::vector<float>(pointCount),
            std::vector<int>(pointCount),
            std::vector<float>(pointCount * 3),
        };
        msplat_copy_isolation_projection_for_testing(
            projection.xys.data(),
            projection.depths.data(),
            projection.radii.data(),
            projection.conics.data(),
            pointCount
        );
        for (int index = 0; index < pointCount; ++index) {
            if (!std::isfinite(projection.xys[index * 2]) ||
                !std::isfinite(projection.xys[index * 2 + 1]) ||
                !std::isfinite(projection.depths[index]) ||
                projection.radii[index] < 2 ||
                std::abs(
                    projection.xys[index * 2] -
                    static_cast<float>(setup.width) / 2.0f
                ) > 1.0f ||
                std::abs(
                    projection.xys[index * 2 + 1] -
                    static_cast<float>(setup.height) / 2.0f
                ) > 1.0f) {
                throw std::runtime_error(
                    "isolation oracle Gaussians did not form the expected "
                    "centered layers"
                );
            }
        }

        const IsolationLiftSnapshot reference = captureIsolationLift(
            resources,
            setup.width,
            setup.height
        );
        requireIsolationLiftMatchesOracle(
            reference,
            projection,
            opacityLogits,
            resources.mask.data<std::uint8_t>(),
            setup.width,
            setup.height
        );

        msplat_set_exact_execution_capacity_for_testing(1);
        encodeIsolationPrepare(model, camera, setup);
        msplat_gpu_sync_for_raster_replay();
        const MsplatRasterStats forcedOverflow = msplat_get_raster_stats();
        if (!forcedOverflow.capacity_exceeded ||
            forcedOverflow.memory_budget_exceeded ||
            forcedOverflow.resource_limit_exceeded ||
            forcedOverflow.latest_intersection_count !=
                initialOverflow.latest_intersection_count ||
            forcedOverflow.dropped_intersection_count != 0) {
            throw std::runtime_error(
                "forced isolation exact-capacity failure lost authoritative "
                "intersection evidence"
            );
        }

        bool refusedBeforeReplay = false;
        try {
            msplat_lift_isolation_stripe(
                static_cast<unsigned>(setup.height),
                static_cast<unsigned>(setup.width),
                resources.mask,
                resources.selected,
                false,
                0,
                static_cast<unsigned>(setup.height),
                resources.records,
                resources.counts,
                resources.alpha,
                resources.status
            );
        } catch (const std::invalid_argument &) {
            refusedBeforeReplay = true;
        }
        if (!refusedBeforeReplay) {
            throw std::runtime_error(
                "isolation lift accepted a failed exact prepare before replay"
            );
        }

        msplat_grow_exact_raster_capacity(
            forcedOverflow.latest_intersection_count
        );
        msplat_clear_raster_capacity_failure();
        encodeIsolationPrepare(model, camera, setup);
        msplat_gpu_sync();
        const IsolationLiftSnapshot replayed = captureIsolationLift(
            resources,
            setup.width,
            setup.height
        );
        requireIsolationSnapshotsIdentical(reference, replayed);

        const MsplatRasterStats completed = msplat_get_raster_stats();
        if (completed.capacity_exceeded ||
            completed.memory_budget_exceeded ||
            completed.resource_limit_exceeded ||
            completed.dropped_intersection_count != 0 ||
            completed.fallback_count < 2 ||
            completed.exact_buffer_growth_count == 0 ||
            completed.exact_buffer_bytes_added == 0) {
            throw std::runtime_error(
                "isolation exact replay did not finish losslessly with "
                "durable recovery metrics"
            );
        }
    }
    cleanup_msplat_metal();
    std::cout << "isolation_lift_oracle passed\n";
}

void verifyPartialThreadgroupLossAccounting(const std::string &dataset) {
    constexpr int width = 33;
    constexpr int height = 35;
    constexpr int step = 1;
    constexpr float edgeDelta = 0.25f;

    auto measureLoss = [&](bool perturbBottomRightPixel, float ssimWeight) {
        cleanup_msplat_metal();
        msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
        msplat_set_raster_fallback_count(0);
        msplat_set_force_exact_for_testing(false);
        msplat_set_geometry_adam_fusion_enabled_for_testing(true);

        float loss = std::numeric_limits<float>::quiet_NaN();
        {
            InputData inputData = inputDataFromX(dataset);
            if (inputData.cameras.empty() || inputData.points.count <= 0) {
                throw std::runtime_error(
                    "partial-threadgroup loss fixture has no camera or sparse points"
                );
            }
            Camera &camera = inputData.cameras.front();
            const float scaleX = static_cast<float>(width) /
                static_cast<float>(camera.width);
            const float scaleY = static_cast<float>(height) /
                static_cast<float>(camera.height);
            camera.fx *= scaleX;
            camera.cx *= scaleX;
            camera.fy *= scaleY;
            camera.cy *= scaleY;
            camera.width = width;
            camera.height = height;
            camera.image = {};
            camera.imagePyramids.clear();
            camera.mtensorImageCache.clear();
            camera.cachedViewMat = MTensor();
            camera.cachedProjViewMat = MTensor();
            camera.cachedFovX = 0;
            camera.cachedFovY = 0;

            Model model = makeModel(inputData);
            MTensor rendered = model.render(camera, step);
            msplat_commit();
            msplat_gpu_sync();

            std::vector<float> targetPixels = copyTensor(rendered);
            const std::size_t expectedPixelCount =
                static_cast<std::size_t>(width) * height * 3;
            if (targetPixels.size() != expectedPixelCount) {
                throw std::runtime_error(
                    "partial-threadgroup render has an unexpected pixel count"
                );
            }
            if (perturbBottomRightPixel) {
                const std::size_t edge =
                    (static_cast<std::size_t>(height - 1) * width + width - 1) * 3;
                for (int channel = 0; channel < 3; ++channel) {
                    targetPixels[edge + channel] += edgeDelta;
                }
            }

            MTensor target = gpu_empty({height, width, 3}, DType::Float32);
            std::memcpy(
                target.data_ptr(),
                targetPixels.data(),
                targetPixels.size() * sizeof(float)
            );
            msplat_set_raster_iteration_context(step, 0);
            model.fullIteration(camera, step, target, ssimWeight);
            msplat_record_last_loss(
                0,
                1,
                1.0f / static_cast<float>(width * height)
            );
            msplat_commit();
            msplat_sync_loss_window(1, &loss);
        }
        cleanup_msplat_metal();
        return loss;
    };

    const float identityLoss = measureLoss(false, 0.2f);
    if (!std::isfinite(identityLoss) || std::abs(identityLoss) > 1.0e-6f) {
        throw std::runtime_error(
            "partial SSIM threadgroup identity loss was not zero: " +
            std::to_string(identityLoss)
        );
    }

    const float edgeLoss = measureLoss(true, 0.0f);
    const float expectedEdgeLoss = edgeDelta / static_cast<float>(width * height);
    const float edgeTolerance = std::max(1.0e-7f, expectedEdgeLoss * 1.0e-3f);
    if (!std::isfinite(edgeLoss) ||
        std::abs(edgeLoss - expectedEdgeLoss) > edgeTolerance) {
        throw std::runtime_error(
            "partial threadgroup omitted an edge loss contribution: actual=" +
            std::to_string(edgeLoss) +
            " expected=" + std::to_string(expectedEdgeLoss)
        );
    }

    std::cout << "partial threadgroup loss accounting passed\n";
}

void setUniformOpacity(Model &model, float opacity) {
    if (!(opacity > 1.0f / 255.0f && opacity < 1.0f)) {
        throw std::runtime_error("test opacity must survive the raster alpha threshold");
    }
    const float logit = std::log(opacity / (1.0f - opacity));
    std::fill(
        model.opacities.data<float>(),
        model.opacities.data<float>() + model.opacities.numel(),
        logit
    );
}

class TemporaryCheckpoint {
public:
    explicit TemporaryCheckpoint(const char *name = "easysplat-geometry-adam-parity.XXXXXX") {
        const std::string pattern = (
            std::filesystem::temp_directory_path() / name
        ).string();
        std::vector<char> writablePattern(pattern.begin(), pattern.end());
        writablePattern.push_back('\0');
        const int descriptor = ::mkstemp(writablePattern.data());
        if (descriptor == -1) {
            throw std::runtime_error("could not create a unique test checkpoint");
        }
        path_ = writablePattern.data();
        if (::close(descriptor) != 0) {
            std::error_code ignored;
            std::filesystem::remove(path_, ignored);
            path_.clear();
            throw std::runtime_error("could not close the temporary test checkpoint");
        }
    }

    ~TemporaryCheckpoint() {
        std::error_code ignored;
        std::filesystem::remove(path_, ignored);
    }

    TemporaryCheckpoint(const TemporaryCheckpoint &) = delete;
    TemporaryCheckpoint &operator=(const TemporaryCheckpoint &) = delete;

    const std::filesystem::path &path() const { return path_; }

private:
    std::filesystem::path path_;
};

void verifyDensificationScratchLifecycle(const std::string &dataset) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    {
        InputData inputData = inputDataFromX(dataset);
        Model model = makeModel(inputData);
        if (model.densify_compact_scratch.defined()) {
            throw std::runtime_error("densification scratch memory was allocated eagerly");
        }

        const int pointCount = model.num_active;
        const int64_t featureStride = model.featuresRest_buf.stride0();
        model.ensureCapacity(3 * pointCount);
        model.ensureDensificationCompactScratch(pointCount);
        const int64_t expectedElements = 2LL * pointCount * featureStride;
        if (!model.densify_compact_scratch.defined() ||
            model.densify_compact_scratch.numel() != expectedElements) {
            throw std::runtime_error("densification scratch memory has an invalid shape");
        }
        const void *storage = model.densify_compact_scratch.data_ptr();
        model.ensureDensificationCompactScratch(pointCount);
        if (model.densify_compact_scratch.data_ptr() != storage) {
            throw std::runtime_error("sufficient densification scratch memory was reallocated");
        }

        // Culling continues past stopSplitAt, so the compaction scratch must survive the
        // growth boundary rather than being released there. Zeroed visibility counts
        // make the classify kernel early-return, so this exercises the cull path
        // deterministically without needing a full training iteration.
        model.radii = gpu_zeros({pointCount}, DType::Float32);
        model.xysGradNorm = gpu_zeros({pointCount}, DType::Float32);
        model.visCounts = gpu_zeros({pointCount}, DType::Float32);
        model.max2DSize = gpu_zeros({pointCount}, DType::Float32);
        model.afterTrain(model.stopSplitAt);
        if (!model.densify_compact_scratch.defined()) {
            throw std::runtime_error("densification scratch memory was released at the growth boundary");
        }
        const void *survivingStorage = model.densify_compact_scratch.data_ptr();
        try {
            model.ensureDensificationCompactScratch(0);
            throw std::runtime_error("invalid densification point count was accepted");
        } catch (const std::runtime_error &error) {
            if (std::string(error.what()).find("inconsistent densification scratch") ==
                std::string::npos) {
                throw;
            }
        }
        if (!model.densify_compact_scratch.defined() ||
            model.densify_compact_scratch.data_ptr() != survivingStorage) {
            throw std::runtime_error("a rejected densification request disturbed scratch memory");
        }
    }
    for (bool rejectGrowth : {false, true}) {
        cleanup_msplat_metal();
        msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
        {
            InputData inputData = inputDataFromX(dataset);
            Model model = makeModel(inputData);
            (void)model.render(inputData.cameras.front(), 1);
            msplat_commit();
            msplat_gpu_sync();

            const int pointCount = model.num_active;
            const int oldCapacity = model.buf_capacity;
            const int newCapacity = 2 * oldCapacity;
            if (pointCount != 500 || oldCapacity != 4 * pointCount) {
                throw std::runtime_error("growth fixture requires 500 points and 4N capacity");
            }
            struct Pair {
                MTensor *backing;
                MTensor *view;
                const void *oldStorage = nullptr;
                std::vector<int64_t> activeShape;
                std::vector<float> active;
            };
            std::vector<Pair> pairs {
                {&model.means_buf, &model.means}, {&model.scales_buf, &model.scales},
                {&model.quats_buf, &model.quats}, {&model.featuresDc_buf, &model.featuresDc},
                {&model.featuresRest_buf, &model.featuresRest}, {&model.opacities_buf, &model.opacities},
            };
            for (int group = 0; group < Model::N_ADAM_GROUPS; ++group) {
                pairs.push_back({&model.adam_exp_avg_buf[group], &model.adam_exp_avg[group]});
                pairs.push_back({&model.adam_exp_avg_sq_buf[group], &model.adam_exp_avg_sq[group]});
            }
            for (std::size_t index = 0; index < pairs.size(); ++index) {
                Pair &pair = pairs[index];
                if (!pair.backing->isGpu() || !pair.view->isGpu() ||
                    pair.backing->size(0) != oldCapacity || pair.view->size(0) != pointCount ||
                    pair.backing->data_ptr() != pair.view->data_ptr()) {
                    throw std::runtime_error("growth fixture started with an incoherent backing/view pair");
                }
                // Seed after the forward pass, including every Adam moment, so skipped copies fail.
                float *active = pair.view->data<float>();
                for (int64_t element = 0; element < pair.view->numel(); ++element) {
                    active[element] = float((index + 1) * 1024 + element % 257) / 1024.0f;
                }
                pair.oldStorage = pair.backing->data_ptr();
                pair.activeShape = pair.view->shape();
                pair.active = copyTensor(*pair.view);
            }

            std::uint64_t growthBudget = memoryBudgetBytes;
            if (rejectGrowth) {
                msplat_set_raster_memory_budget_for_testing(1);
                bool rejected = false;
                try { (void)gpu_empty({1}, DType::Float32); }
                catch (const std::exception &) { rejected = true; }
                const MsplatRasterStats probe = msplat_get_raster_stats();
                if (!rejected || !probe.memory_budget_exceeded || probe.resource_limit_exceeded ||
                    probe.allocation_unavailable || probe.budget_bytes != 1 ||
                    probe.required_bytes <= sizeof(float) || probe.latest_intersection_count != 0) {
                    throw std::runtime_error("growth fixture could not measure current device allocation");
                }
                const std::uint64_t currentBytes = probe.required_bytes - sizeof(float);
                const std::uint64_t newMeansBytes =
                    std::uint64_t(newCapacity) * model.means_buf.stride0() * sizeof(float);
                growthBudget = currentBytes + 3 * newMeansBytes / 2;
                msplat_set_raster_memory_budget_for_testing(growthBudget);
            }
            bool rejected = false;
            try { model.ensureCapacity(oldCapacity + 1); }
            catch (const std::exception &) { rejected = true; }
            const MsplatRasterStats growth = msplat_get_raster_stats();
            msplat_set_raster_memory_budget_for_testing(memoryBudgetBytes);
            if (rejected != rejectGrowth || model.num_active != pointCount ||
                model.buf_capacity != (rejectGrowth ? oldCapacity : newCapacity) ||
                (rejectGrowth && (!growth.memory_budget_exceeded || growth.resource_limit_exceeded ||
                    growth.allocation_unavailable || growth.budget_bytes != growthBudget ||
                    growth.required_bytes <= growthBudget))) {
                throw std::runtime_error("growth fixture did not reach the expected capacity/budget outcome");
            }
            std::size_t grownPairs = 0;
            for (std::size_t index = 0; index < pairs.size(); ++index) {
                const Pair &pair = pairs[index];
                const bool grown = pair.backing->size(0) == newCapacity;
                auto backingShape = pair.activeShape;
                backingShape[0] = grown ? newCapacity : oldCapacity;
                const std::size_t activeBytes = pair.active.size() * sizeof(float);
                if (grown) {
                    if (grownPairs != index) {
                        throw std::runtime_error("growth did not commit a contiguous prefix of pairs");
                    }
                    ++grownPairs;
                }
                if (pair.backing->shape() != backingShape || pair.view->shape() != pair.activeShape ||
                    pair.backing->data_ptr() != pair.view->data_ptr() ||
                    (pair.backing->data_ptr() != pair.oldStorage) != grown ||
                    std::memcmp(pair.backing->data_ptr(), pair.active.data(), activeBytes) != 0 ||
                    std::memcmp(pair.view->data_ptr(), pair.active.data(), activeBytes) != 0) {
                    throw std::runtime_error("growth pair " + std::to_string(index) +
                        " changed active bytes or left an incoherent backing/view pair");
                }
            }
            if (pairs.size() != 18 || (rejectGrowth ? grownPairs < 1 || grownPairs > 2
                                                   : grownPairs != pairs.size())) {
                throw std::runtime_error("growth fixture did not commit the expected backing/view pairs");
            }
            std::cout << "densification_growth rejected=" << rejectGrowth
                      << " committed_pairs=" << grownPairs << " budget=" << growthBudget << '\n';
        }
    }
    cleanup_msplat_metal();
    std::cout << "densification scratch lifecycle passed\n";
}

// Drive a model to the point where a densify pass would fire, so a caller can observe
// whether the capacity ceiling refuses it. Zeroed visibility counts make the classify
// kernel early-return, so the gradients have to be primed explicitly.
void primeForDensification(Model &model) {
    const int pointCount = model.num_active;
    model.lastWidth = 1024;
    model.lastHeight = 1024;
    model.radii = gpu_zeros({pointCount}, DType::Float32);
    model.xysGradNorm = gpu_zeros({pointCount}, DType::Float32);
    model.visCounts = gpu_zeros({pointCount}, DType::Float32);
    model.max2DSize = gpu_zeros({pointCount}, DType::Float32);
    float *grad = model.xysGradNorm.data<float>();
    float *vis = model.visCounts.data<float>();
    for (int i = 0; i < pointCount; i++) {
        grad[i] = 1.0f;
        vis[i] = 1.0f;
    }
}

void verifyCapacityCeilingBoundsGrowth(const std::string &dataset) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    {
        InputData inputData = inputDataFromX(dataset);
        // Inside the growth window: past warmupLength, before stopSplitAt (maxSteps/2),
        // on a refineEvery boundary, and clear of the post-reset blackout.
        const int growthStep = 600;

        // Baseline with the ceiling disabled, to prove the fixture actually grows here.
        // Without it a ceiling that silently did nothing would still pass.
        {
            Model model = makeModel(inputData);
            model.maxCapacity = 0;
            primeForDensification(model);
            const int before = model.num_active;
            model.afterTrain(growthStep);
            if (model.num_active <= before) {
                throw std::runtime_error(
                    "capacity ceiling fixture does not densify without a ceiling");
            }
        }

        Model model = makeModel(inputData);
        const int pointCount = model.num_active;
        // One slot below the worst case the pass could allocate. The population is far
        // under this, so a ceiling that gates on population instead of capacity would
        // admit the pass and let buf_capacity settle above the bound for good.
        model.maxCapacity = 3 * pointCount - 1;
        const int capacityBefore = model.buf_capacity;
        primeForDensification(model);
        model.afterTrain(growthStep);

        if (model.num_active > pointCount) {
            throw std::runtime_error(
                "capacity ceiling admitted a densify pass that grew the population");
        }
        // The bound governs growth, not the seed allocation: setupOptimizers already
        // reserved 4x the point count before the ceiling could have any say.
        if (model.buf_capacity != capacityBefore) {
            throw std::runtime_error(
                "capacity ceiling did not prevent buffer growth");
        }
        if (!model.densify_compact_scratch.defined()) {
            throw std::runtime_error(
                "capacity ceiling suppressed the cull pass along with densification");
        }
    }
    cleanup_msplat_metal();
    std::cout << "capacity ceiling bounds growth passed\n";
}

void verifyTailCullRemovesOversizedOnShortRuns(const std::string &dataset) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    {
        InputData inputData = inputDataFromX(dataset);
        Model model = makeModel(inputData);
        const int pointCount = model.num_active;

        // Scale culling used to be gated on step > refineEvery * resetAlphaEvery, which
        // is 3000 - exactly where the fast profile ends. Its entire tail therefore ran
        // opacity culling only. Plant an oversized round gaussian well inside that
        // window and require the tail pass to remove it.
        float *scales = model.scales.data<float>();
        scales[0] = scales[1] = scales[2] = 0.0f;  // exp(0) = 1.0, far above kCullScale

        model.radii = gpu_zeros({pointCount}, DType::Float32);
        model.xysGradNorm = gpu_zeros({pointCount}, DType::Float32);
        model.visCounts = gpu_zeros({pointCount}, DType::Float32);
        model.max2DSize = gpu_zeros({pointCount}, DType::Float32);
        model.lastWidth = 1024;
        model.lastHeight = 1024;

        // stopSplitAt is maxSteps / 2 = 1500 for this model, and the tail culls every
        // 500 steps, so this is the first tail pass - and it is below 3000.
        const int tailStep = model.stopSplitAt;
        if (tailStep >= 3000) {
            throw std::runtime_error("tail-cull fixture no longer exercises a short run");
        }
        model.afterTrain(tailStep);

        const float *survivors = model.scales.data<float>();
        float largest = 0.0f;
        for (int i = 0; i < model.num_active; i++) {
            for (int axis = 0; axis < 3; axis++) {
                largest = (std::max)(largest, std::exp(survivors[i * 3 + axis]));
            }
        }
        if (largest >= 1.0f) {
            throw std::runtime_error(
                "tail cull left an oversized gaussian on a run shorter than the "
                "opacity-reset interval");
        }
    }
    cleanup_msplat_metal();
    std::cout << "tail cull removes oversized on short runs passed\n";
}

// The capacity ceiling takes the same relaxed scale threshold as the post-stopSplitAt
// tail, and it fires inside the growth window rather than after it. That is the common
// production path, not an edge case: training always carries a memory budget, so the
// ceiling is always live, and on mip-NeRF 360 flowers it binds at step 6000 of 15000.
// verifyCapacityCeilingBoundsGrowth proves growth is refused and a cull still runs, but
// it never touches scales, so nothing observed which threshold that cull used.
void verifyCeilingCullKeepsOrdinaryGeometry(const std::string &dataset) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    {
        InputData inputData = inputDataFromX(dataset);
        Model model = makeModel(inputData);
        const int pointCount = model.num_active;

        // One slot below the worst case, so the pass is refused and takes the tail
        // branch. Step 600 is past warmupLength, before stopSplitAt, on a refine
        // boundary, and clear of the post-reset blackout.
        model.maxCapacity = 3 * pointCount - 1;
        const int growthStep = 600;

        // Well clear of the 0.005 opacity cull that still applies inside the window,
        // so opacity cannot explain either outcome below.
        setUniformOpacity(model, 0.5f);

        // Round, so the thin-disc exemption cannot explain a survival, and uniformly
        // below kCullScale so the two planted scales identify themselves afterwards.
        float *scales = model.scales.data<float>();
        std::fill(scales, scales + 3 * pointCount, std::log(0.05f));
        for (int axis = 0; axis < 3; axis++) {
            scales[0 * 3 + axis] = std::log(0.2f);  // over kCullScale, under kTailCullScale
            scales[1 * 3 + axis] = std::log(1.0f);  // over both
        }

        primeForDensification(model);
        model.afterTrain(growthStep);

        int ordinary = 0;
        int oversized = 0;
        const float *survivors = model.scales.data<float>();
        for (int i = 0; i < model.num_active; i++) {
            float largest = 0.0f;
            for (int axis = 0; axis < 3; axis++) {
                largest = (std::max)(largest, std::exp(survivors[i * 3 + axis]));
            }
            if (largest > 0.15f && largest < 0.5f) {
                ordinary++;
            } else if (largest >= 0.5f) {
                oversized++;
            }
        }
        if (ordinary != 1) {
            throw std::runtime_error(
                "the capacity-ceiling cull removed ordinary geometry that densification "
                "is no longer running to replace");
        }
        if (oversized != 0) {
            throw std::runtime_error(
                "the capacity-ceiling cull kept an oversized gaussian");
        }
        if (model.num_active != pointCount - 1) {
            throw std::runtime_error(
                "the capacity-ceiling cull removed something other than the oversized "
                "gaussian");
        }
    }
    cleanup_msplat_metal();
    std::cout << "ceiling cull keeps ordinary geometry passed\n";
}

void enqueueStep(Model &model, Camera &camera, int step, std::size_t cameraIndex) {
    if (camera.image.empty()) {
        camera.loadImage(1.0f);
        if (camera.image.empty()) {
            throw std::runtime_error("replay fixture image did not decode");
        }
    }
    MTensor target = camera.getGPUImage(model.getDownscaleFactor(step));
    msplat_set_raster_iteration_context(step, cameraIndex);
    model.fullIteration(camera, step, target, 0.2f, static_cast<int>(cameraIndex));
    model.schedulersStep(step);
    msplat_commit();
}

ModelSnapshot snapshotModel(const Model &model, const MTensor *rendered = nullptr) {
    return ModelSnapshot {
        copyTensor(model.means),
        copyTensor(model.scales),
        copyTensor(model.quats),
        copyTensor(model.featuresDc),
        copyTensor(model.featuresRest),
        copyTensor(model.opacities),
        copyTensor(model.adam_exp_avg[0]),
        copyTensor(model.adam_exp_avg_sq[0]),
        copyTensor(model.adam_exp_avg[1]),
        copyTensor(model.adam_exp_avg_sq[1]),
        copyTensor(model.adam_exp_avg[2]),
        copyTensor(model.adam_exp_avg_sq[2]),
        copyTensor(model.adam_exp_avg[3]),
        copyTensor(model.adam_exp_avg_sq[3]),
        copyTensor(model.adam_exp_avg[4]),
        copyTensor(model.adam_exp_avg_sq[4]),
        copyTensor(model.adam_exp_avg[5]),
        copyTensor(model.adam_exp_avg_sq[5]),
        rendered == nullptr ? std::vector<float> {} : copyTensor(*rendered),
    };
}

void makeBroadSplats(Model &model) {
    float *scales = model.scales.data<float>();
    std::fill(scales, scales + model.scales.numel(), 0.0f);
}

void configureOverflowReferenceModel(Model &model) {
    makeBroadSplats(model);
    setUniformOpacity(model, overflowReferenceOpacity);
}

RasterResult runSingleStep(
    const std::string &dataset,
    bool forceExact,
    bool tileSpanCulling = false,
    bool overflowReferenceConfiguration = false
) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_force_exact_for_testing(forceExact);
    msplat_set_tile_culling_min_area_for_testing(tileSpanCulling ? 4 : 0);

    RasterResult result;
    {
        InputData inputData = inputDataFromX(dataset);
        if (inputData.cameras.empty() || inputData.points.count <= 0) {
            throw std::runtime_error("parity fixture has no camera or sparse points");
        }
        Camera &camera = inputData.cameras.front();
        camera.loadImage(1.0f);
        if (camera.image.empty()) {
            throw std::runtime_error("parity fixture image did not decode");
        }

        Model model = makeModel(inputData);
        if (overflowReferenceConfiguration) configureOverflowReferenceModel(model);
        if (forceExact) {
            // The production path discovers exact capacity from the GPU count,
            // then replays the failed iteration without committing optimizer
            // state. Exercise that same path for parity instead of reserving a
            // guessed worst-case workspace.
            enqueueStep(model, camera, 1, 0);
            msplat_gpu_sync_for_raster_replay();
            const MsplatRasterStats overflow = msplat_get_raster_stats();
            if (!overflow.capacity_exceeded || overflow.memory_budget_exceeded ||
                overflow.resource_limit_exceeded ||
                overflow.latest_intersection_count == 0) {
                throw std::runtime_error("exact parity probe did not report recoverable capacity");
            }
            model.adam_step_count = 0;
            model.schedulersStep(0);
            msplat_grow_exact_raster_capacity(overflow.latest_intersection_count);
            msplat_clear_raster_capacity_failure();
            enqueueStep(model, camera, 1, 0);
        } else {
            enqueueStep(model, camera, 1, 0);
        }
        msplat_gpu_sync();

        const int pointCount = model.num_active;
        const int pixelCount = model.lastWidth * model.lastHeight;
        result.rgb.resize(static_cast<std::size_t>(pixelCount) * 3);
        result.alpha.resize(pixelCount);
        result.positionGradients.resize(static_cast<std::size_t>(pointCount) * 3);
        result.colorGradients.resize(static_cast<std::size_t>(pointCount) * 3);
        result.opacityGradients.resize(pointCount);
        msplat_copy_last_raster_debug(
            result.rgb.data(),
            result.alpha.data(),
            pixelCount,
            result.positionGradients.data(),
            result.colorGradients.data(),
            result.opacityGradients.data(),
            pointCount
        );

        result.positions = copyTensor(model.means);
        result.colors = copyTensor(model.featuresDc);
        result.opacities = copyTensor(model.opacities);
        result.positionFirstMoment = copyTensor(model.adam_exp_avg[0]);
        result.positionSecondMoment = copyTensor(model.adam_exp_avg_sq[0]);
        result.colorFirstMoment = copyTensor(model.adam_exp_avg[3]);
        result.colorSecondMoment = copyTensor(model.adam_exp_avg_sq[3]);
        result.opacityFirstMoment = copyTensor(model.adam_exp_avg[5]);
        result.opacitySecondMoment = copyTensor(model.adam_exp_avg_sq[5]);
        const float gradientScale = 1.0f / (1.0f - model.adam_beta1);
        std::transform(
            result.colorFirstMoment.begin(), result.colorFirstMoment.end(),
            result.colorGradients.begin(),
            [gradientScale](float value) { return value * gradientScale; }
        );
        result.stats = msplat_get_raster_stats();
    }
    cleanup_msplat_metal();
    return result;
}

RasterReferenceInputs runOverflowReferenceFixture(const std::string &dataset) {
    if (std::pow(1.0f - overflowReferenceOpacity, 2050.0f) <= 1.0e-4f) {
        throw std::runtime_error("overflow reference opacity cannot expose points after 2048");
    }
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_force_exact_for_testing(true);

    RasterReferenceInputs result;
    {
        InputData inputData = inputDataFromX(dataset);
        if (inputData.cameras.empty() || inputData.points.count <= 2048) {
            throw std::runtime_error("overflow reference fixture must exceed 2048 points");
        }
        Camera &camera = inputData.cameras.front();
        camera.loadImage(1.0f);
        Model model = makeModel(inputData);
        configureOverflowReferenceModel(model);
        result.opacityLogits = copyTensor(model.opacities);

        enqueueStep(model, camera, 1, 0);
        msplat_gpu_sync_for_raster_replay();
        const MsplatRasterStats overflow = msplat_get_raster_stats();
        if (!overflow.capacity_exceeded || overflow.latest_intersection_count <= 2048 ||
            overflow.dropped_intersection_count != 0) {
            throw std::runtime_error("overflow reference probe did not exceed 2048 intersections");
        }
        model.adam_step_count = 0;
        model.schedulersStep(0);
        msplat_grow_exact_raster_capacity(overflow.latest_intersection_count);
        msplat_clear_raster_capacity_failure();
        enqueueStep(model, camera, 1, 0);
        msplat_gpu_sync();

        const int pointCount = model.num_active;
        const int pixelCount = model.lastWidth * model.lastHeight;
        result.width = model.lastWidth;
        result.height = model.lastHeight;
        result.xys.resize(static_cast<std::size_t>(pointCount) * 2);
        result.depths.resize(pointCount);
        result.radii.resize(pointCount);
        result.aabb.resize(static_cast<std::size_t>(pointCount) * 2);
        result.conics.resize(static_cast<std::size_t>(pointCount) * 3);
        result.rawColors.resize(static_cast<std::size_t>(pointCount) * 3);
        result.renderGradients.resize(static_cast<std::size_t>(pixelCount) * 3);
        result.projectedPositionGradients.resize(static_cast<std::size_t>(pointCount) * 2);
        result.rasterColorGradients.resize(static_cast<std::size_t>(pointCount) * 3);
        result.opacityGradients.resize(pointCount);
        msplat_copy_last_raster_reference_debug(
            result.xys.data(), result.depths.data(), result.radii.data(), result.aabb.data(),
            result.conics.data(), result.rawColors.data(), result.renderGradients.data(),
            result.projectedPositionGradients.data(), result.rasterColorGradients.data(),
            result.opacityGradients.data(), pointCount, pixelCount
        );
        const MsplatRasterStats completed = msplat_get_raster_stats();
        if (completed.fallback_count != 1 || completed.capacity_exceeded ||
            completed.dropped_intersection_count != 0) {
            throw std::runtime_error("overflow reference exact rerun was not lossless");
        }
    }
    cleanup_msplat_metal();
    return result;
}

RasterResult cpuRasterReference(const RasterReferenceInputs &input) {
    const std::size_t pointCount = input.depths.size();
    const std::size_t pixelCount = static_cast<std::size_t>(input.width) * input.height;
    if (pointCount <= 2048 || input.opacityLogits.size() != pointCount) {
        throw std::runtime_error("CPU raster reference received an invalid overflow fixture");
    }
    RasterResult result;
    result.rgb.assign(pixelCount * 3, 0.0f);
    result.alpha.assign(pixelCount, 0.0f);
    result.positionGradients.assign(pointCount * 2, 0.0f);
    result.colorGradients.assign(pointCount * 3, 0.0f);
    result.opacityGradients.assign(pointCount, 0.0f);
    result.contributingPixelCounts.assign(pointCount, 0);

    std::vector<std::size_t> depthOrder(pointCount);
    std::iota(depthOrder.begin(), depthOrder.end(), 0);
    std::stable_sort(depthOrder.begin(), depthOrder.end(), [&](std::size_t lhs, std::size_t rhs) {
        return input.depths[lhs] < input.depths[rhs];
    });

    struct Contribution { std::size_t point; float alpha; };
    std::vector<Contribution> contributions;
    contributions.reserve(pointCount);
    const int tilesX = (input.width + 15) / 16;
    const int tilesY = (input.height + 15) / 16;
    for (int py = 0; py < input.height; ++py) {
        for (int px = 0; px < input.width; ++px) {
            const std::size_t pixel = static_cast<std::size_t>(py) * input.width + px;
            const int pixelTileX = px / 16;
            const int pixelTileY = py / 16;
            contributions.clear();
            float transmittance = 1.0f;
            float color[3] = {0.0f, 0.0f, 0.0f};
            for (const std::size_t point : depthOrder) {
                if (input.radii[point] <= 0) continue;
                const float centerX = input.xys[point * 2];
                const float centerY = input.xys[point * 2 + 1];
                const float radiusX = input.aabb[point * 2];
                const float radiusY = input.aabb[point * 2 + 1];
                const int tileMinX = std::clamp(static_cast<int>(centerX / 16.0f - radiusX / 16.0f), 0, tilesX);
                const int tileMaxX = std::clamp(static_cast<int>(centerX / 16.0f + radiusX / 16.0f + 1.0f), 0, tilesX);
                const int tileMinY = std::clamp(static_cast<int>(centerY / 16.0f - radiusY / 16.0f), 0, tilesY);
                const int tileMaxY = std::clamp(static_cast<int>(centerY / 16.0f + radiusY / 16.0f + 1.0f), 0, tilesY);
                if (pixelTileX < tileMinX || pixelTileX >= tileMaxX ||
                    pixelTileY < tileMinY || pixelTileY >= tileMaxY) continue;
                const float dx = centerX - static_cast<float>(px);
                const float dy = centerY - static_cast<float>(py);
                const float *conic = &input.conics[point * 3];
                const float sigma = 0.5f * (conic[0] * dx * dx + conic[2] * dy * dy) +
                    conic[1] * dx * dy;
                if (sigma < 0.0f || sigma >= 5.55f) continue;
                const float opacity = 1.0f / (1.0f + std::exp(-input.opacityLogits[point]));
                const float alpha = std::min(0.999f, opacity * std::exp(-sigma));
                result.maximumCandidateAlpha = std::max(result.maximumCandidateAlpha, alpha);
                if (alpha < 1.0f / 255.0f) continue;
                const float nextTransmittance = transmittance * (1.0f - alpha);
                if (nextTransmittance <= 1.0e-4f) break;
                contributions.push_back({point, alpha});
                for (int channel = 0; channel < 3; ++channel) {
                    const float rgb = std::max(input.rawColors[point * 3 + channel] + 0.5f, 0.0f);
                    color[channel] = std::fma(rgb, alpha * transmittance, color[channel]);
                }
                transmittance = nextTransmittance;
            }
            result.alpha[pixel] = 1.0f - transmittance;
            result.maxContributorsPerPixel = std::max(
                result.maxContributorsPerPixel,
                contributions.size()
            );
            for (const Contribution &contribution : contributions) {
                ++result.contributingPixelCounts[contribution.point];
            }
            for (int channel = 0; channel < 3; ++channel) {
                result.rgb[pixel * 3 + channel] = std::clamp(color[channel], 0.0f, 1.0f);
            }

            float reverseTransmittance = transmittance;
            float buffer[3] = {0.0f, 0.0f, 0.0f};
            for (auto iterator = contributions.rbegin(); iterator != contributions.rend(); ++iterator) {
                const std::size_t point = iterator->point;
                const float alpha = iterator->alpha;
                if (alpha >= 0.999f) continue;
                const float reciprocalAlpha = 1.0f / (1.0f - alpha);
                reverseTransmittance *= reciprocalAlpha;
                const float factor = alpha * reverseTransmittance;
                float vAlpha = 0.0f;
                for (int channel = 0; channel < 3; ++channel) {
                    const float outputGradient = input.renderGradients[pixel * 3 + channel];
                    const float unclampedRgb = input.rawColors[point * 3 + channel] + 0.5f;
                    if (unclampedRgb >= 0.0f) {
                        result.colorGradients[point * 3 + channel] += factor * outputGradient;
                    }
                    const float rgb = std::max(unclampedRgb, 0.0f);
                    vAlpha += (rgb * reverseTransmittance - buffer[channel] * reciprocalAlpha) * outputGradient;
                    buffer[channel] = std::fma(rgb, factor, buffer[channel]);
                }
                const float vSigma = -alpha * vAlpha;
                const float dx = input.xys[point * 2] - static_cast<float>(px);
                const float dy = input.xys[point * 2 + 1] - static_cast<float>(py);
                const float *conic = &input.conics[point * 3];
                result.positionGradients[point * 2] +=
                    vSigma * (conic[0] * dx + conic[1] * dy);
                result.positionGradients[point * 2 + 1] +=
                    vSigma * (conic[1] * dx + conic[2] * dy);
                const float opacity = 1.0f / (1.0f + std::exp(-input.opacityLogits[point]));
                result.opacityGradients[point] += -vSigma * (1.0f - opacity);
            }
        }
    }
    return result;
}

float maximumAbsoluteGradientAfter(
    const std::vector<float> &gradients,
    std::size_t pointBoundary,
    std::size_t valuesPerPoint
) {
    const std::size_t first = pointBoundary * valuesPerPoint;
    if (valuesPerPoint == 0 || first >= gradients.size() ||
        gradients.size() % valuesPerPoint != 0) {
        throw std::runtime_error("invalid tail-gradient boundary");
    }
    float maximum = 0.0f;
    for (std::size_t index = first; index < gradients.size(); ++index) {
        maximum = std::max(maximum, std::abs(gradients[index]));
    }
    return maximum;
}

void requireMeaningfulTailGradient(
    const std::string &label,
    const std::vector<float> &gradients,
    std::size_t pointBoundary,
    std::size_t valuesPerPoint
) {
    const float overall = maximumAbsoluteGradientAfter(gradients, 0, valuesPerPoint);
    const float tail = maximumAbsoluteGradientAfter(
        gradients,
        pointBoundary,
        valuesPerPoint
    );
    const float minimum = std::max(1.0e-12f, overall * 1.0e-6f);
    if (!std::isfinite(tail) || tail < minimum) {
        throw std::runtime_error(
            label + " has no meaningful gradient at or after point " +
            std::to_string(pointBoundary) + ": tail=" + std::to_string(tail) +
            " required=" + std::to_string(minimum)
        );
    }
}

void requireOverflowTailEvidence(
    const RasterResult &reference,
    const RasterResult &actual,
    std::size_t pointBoundary
) {
    const std::size_t firstTailPoint = pointBoundary + 1;
    if (firstTailPoint >= reference.contributingPixelCounts.size()) {
        throw std::runtime_error("invalid overflow contribution boundary");
    }
    const std::uint64_t tailContributions = std::accumulate(
        reference.contributingPixelCounts.begin() + firstTailPoint,
        reference.contributingPixelCounts.end(),
        std::uint64_t {0}
    );
    if (tailContributions == 0) {
        throw std::runtime_error(
            "CPU raster reference has no supporting contribution after point " +
            std::to_string(pointBoundary) + "; maximum contributors per pixel=" +
            std::to_string(reference.maxContributorsPerPixel) +
            " maximum candidate alpha=" + std::to_string(reference.maximumCandidateAlpha)
        );
    }

    requireMeaningfulTailGradient(
        "CPU projected-position oracle", reference.positionGradients, firstTailPoint, 2
    );
    requireMeaningfulTailGradient(
        "GPU projected-position result", actual.positionGradients, firstTailPoint, 2
    );
    requireMeaningfulTailGradient(
        "CPU raster-color oracle", reference.colorGradients, firstTailPoint, 3
    );
    requireMeaningfulTailGradient(
        "GPU raster-color result", actual.colorGradients, firstTailPoint, 3
    );
    requireMeaningfulTailGradient(
        "CPU opacity oracle", reference.opacityGradients, firstTailPoint, 1
    );
    requireMeaningfulTailGradient(
        "GPU opacity result", actual.opacityGradients, firstTailPoint, 1
    );
    std::cout << "overflow_tail_evidence after_index=" << pointBoundary
              << " supporting_contributions=" << tailContributions << '\n';
}

void verifyOverflowCPUReference(const std::string &dataset) {
    const RasterReferenceInputs exact = runOverflowReferenceFixture(dataset);
    const RasterResult reference = cpuRasterReference(exact);
    RasterResult actual;
    actual.rgb.resize(reference.rgb.size());
    actual.alpha.resize(reference.alpha.size());
    actual.positionGradients = exact.projectedPositionGradients;
    actual.colorGradients = exact.rasterColorGradients;
    actual.opacityGradients = exact.opacityGradients;
    requireOverflowTailEvidence(reference, actual, 1024);
    requireOverflowTailEvidence(reference, actual, 2048);

    cleanup_msplat_metal();
    // The raw image/alpha debug values are copied by the existing test hook in
    // a separate exact run, keeping the CPU oracle independent of exact bins.
    const RasterResult raw = runSingleStep(
        dataset,
        true,
        false,
        true
    );
    actual.rgb = raw.rgb;
    actual.alpha = raw.alpha;
    requireNear("overflow_cpu_forward_rgb", reference.rgb, actual.rgb);
    requireNear("overflow_cpu_forward_alpha", reference.alpha, actual.alpha);
    requireNear("overflow_cpu_position_gradients", reference.positionGradients, actual.positionGradients);
    requireNear("overflow_cpu_color_gradients", reference.colorGradients, actual.colorGradients);
    requireNear("overflow_cpu_opacity_gradients", reference.opacityGradients, actual.opacityGradients);
    std::cout << "overflow_cpu_raster_reference passed\n";
}

void requireNear(
    const std::string &label,
    const std::vector<float> &fast,
    const std::vector<float> &exact,
    float absolute,
    float relative
) {
    if (fast.size() != exact.size() || fast.empty()) {
        throw std::runtime_error(label + " shape mismatch");
    }
    float worstError = 0;
    std::size_t worstIndex = 0;
    for (std::size_t index = 0; index < fast.size(); ++index) {
        if (!std::isfinite(fast[index]) || !std::isfinite(exact[index])) {
            throw std::runtime_error(label + " contains a non-finite value");
        }
        const float error = std::abs(fast[index] - exact[index]);
        const float tolerance = absolute + relative * std::abs(fast[index]);
        if (error > worstError) {
            worstError = error;
            worstIndex = index;
        }
        if (error > tolerance) {
            throw std::runtime_error(
                label + " differs at index " + std::to_string(index) +
                ": fast=" + std::to_string(fast[index]) +
                " exact=" + std::to_string(exact[index]) +
                " error=" + std::to_string(error) +
                " tolerance=" + std::to_string(tolerance)
            );
        }
    }
    std::cout << label << " max_abs_error=" << worstError
              << " index=" << worstIndex << '\n';
}

void requireModelNear(
    const std::string &label,
    const ModelSnapshot &reference,
    const ModelSnapshot &candidate
) {
    requireNear(label + "_positions", reference.positions, candidate.positions);
    requireNear(label + "_scales", reference.scales, candidate.scales);
    requireNear(label + "_quaternions", reference.quaternions, candidate.quaternions);
    requireNear(label + "_colors_dc", reference.colorsDc, candidate.colorsDc);
    requireNear(label + "_colors_rest", reference.colorsRest, candidate.colorsRest);
    requireNear(label + "_opacities", reference.opacities, candidate.opacities);
    requireNear(
        label + "_position_first_moment",
        reference.positionFirstMoment,
        candidate.positionFirstMoment
    );
    requireNear(
        label + "_position_second_moment",
        reference.positionSecondMoment,
        candidate.positionSecondMoment
    );
    requireNear(
        label + "_scale_first_moment",
        reference.scaleFirstMoment,
        candidate.scaleFirstMoment
    );
    requireNear(
        label + "_scale_second_moment",
        reference.scaleSecondMoment,
        candidate.scaleSecondMoment
    );
    requireNear(
        label + "_quaternion_first_moment",
        reference.quaternionFirstMoment,
        candidate.quaternionFirstMoment
    );
    requireNear(
        label + "_quaternion_second_moment",
        reference.quaternionSecondMoment,
        candidate.quaternionSecondMoment
    );
    requireNear(
        label + "_color_dc_first_moment",
        reference.colorDcFirstMoment,
        candidate.colorDcFirstMoment
    );
    requireNear(
        label + "_color_dc_second_moment",
        reference.colorDcSecondMoment,
        candidate.colorDcSecondMoment
    );
    requireNear(
        label + "_color_rest_first_moment",
        reference.colorRestFirstMoment,
        candidate.colorRestFirstMoment
    );
    requireNear(
        label + "_color_rest_second_moment",
        reference.colorRestSecondMoment,
        candidate.colorRestSecondMoment
    );
    requireNear(
        label + "_opacity_first_moment",
        reference.opacityFirstMoment,
        candidate.opacityFirstMoment
    );
    requireNear(
        label + "_opacity_second_moment",
        reference.opacitySecondMoment,
        candidate.opacitySecondMoment
    );
    if (!reference.rendered.empty() || !candidate.rendered.empty()) {
        requireNear(label + "_rendered", reference.rendered, candidate.rendered);
    }
}

void requireSphericalHarmonicStateExercised(
    const std::string &label,
    const ModelSnapshot &snapshot
) {
    constexpr std::size_t colorChannels = 3;
    constexpr std::size_t basesWithoutDc = 15;
    constexpr std::size_t pointStride = basesWithoutDc * colorChannels;

    const auto requireNonzeroDegree = [&](
        const std::string &stateLabel,
        const std::vector<float> &values,
        int degree
    ) {
        if (values.empty() || values.size() % pointStride != 0) {
            throw std::runtime_error(label + "_" + stateLabel + " has an invalid SH shape");
        }
        const std::size_t firstBasis = static_cast<std::size_t>(degree * degree - 1);
        const std::size_t basisCount = static_cast<std::size_t>(2 * degree + 1);
        const std::size_t firstValue = firstBasis * colorChannels;
        const std::size_t valueCount = basisCount * colorChannels;
        bool foundNonzero = false;
        for (std::size_t point = 0; point < values.size(); point += pointStride) {
            for (std::size_t offset = 0; offset < valueCount; ++offset) {
                const float value = values[point + firstValue + offset];
                if (!std::isfinite(value)) {
                    throw std::runtime_error(
                        label + "_" + stateLabel + " contains a non-finite value"
                    );
                }
                foundNonzero = foundNonzero || value != 0.0f;
            }
        }
        if (!foundNonzero) {
            throw std::runtime_error(
                label + "_" + stateLabel + " did not exercise SH degree " +
                std::to_string(degree)
            );
        }
    };

    for (int degree = 1; degree <= 3; ++degree) {
        requireNonzeroDegree("coefficients", snapshot.colorsRest, degree);
        requireNonzeroDegree("first_moment", snapshot.colorRestFirstMoment, degree);
        requireNonzeroDegree("second_moment", snapshot.colorRestSecondMoment, degree);
    }
}

std::uint64_t primeExactWorkspace(
    Model &model,
    Camera &camera,
    int probeIteration,
    std::size_t cameraIndex
);

ModelSnapshot runGeometryAdamWindow(
    const std::string &dataset,
    bool fused,
    bool forceExact,
    int firstStep,
    int lastStep,
    const std::string &resumeCheckpoint = {}
) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_force_exact_for_testing(forceExact);
    msplat_set_geometry_adam_fusion_enabled_for_testing(fused);

    ModelSnapshot snapshot;
    {
        InputData inputData = inputDataFromX(dataset);
        if (inputData.cameras.empty()) {
            throw std::runtime_error("geometry-Adam parity fixture has no camera");
        }
        Camera &camera = inputData.cameras.front();
        Model model = makeModel(inputData, geometryAdamShDegreeInterval);
        if (!resumeCheckpoint.empty()) {
            const int loadedStep = model.loadCheckpoint(resumeCheckpoint);
            if (loadedStep != firstStep - 1) {
                throw std::runtime_error("geometry-Adam checkpoint resumed at the wrong step");
            }
        }
        if (forceExact && resumeCheckpoint.empty()) {
            (void)primeExactWorkspace(model, camera, 1, 0);
        }
        for (int step = firstStep; step <= lastStep; ++step) {
            enqueueStep(model, camera, step, 0);
        }
        msplat_gpu_sync_for_raster_replay();
        Camera &renderCamera = forceExact ? camera : inputData.cameras.back();
        MTensor rendered = model.render(renderCamera, lastStep);
        msplat_commit();
        msplat_gpu_sync();
        snapshot = snapshotModel(model, &rendered);
    }
    cleanup_msplat_metal();
    return snapshot;
}

ModelSnapshot runGeometryAdamCheckpointPrefix(
    const std::string &dataset,
    bool fused,
    int lastStep,
    const std::string &checkpoint
) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_force_exact_for_testing(false);
    msplat_set_geometry_adam_fusion_enabled_for_testing(fused);

    ModelSnapshot snapshot;
    {
        InputData inputData = inputDataFromX(dataset);
        Camera &camera = inputData.cameras.front();
        Model model = makeModel(inputData, geometryAdamShDegreeInterval);
        for (int step = 1; step <= lastStep; ++step) {
            enqueueStep(model, camera, step, 0);
        }
        model.saveCheckpoint(checkpoint, lastStep);
        snapshot = snapshotModel(model);
    }
    cleanup_msplat_metal();
    return snapshot;
}

void verifyGeometryAdamFusionParity(const std::string &dataset) {
    constexpr int lastStep = 24;
    const ModelSnapshot legacy = runGeometryAdamWindow(
        dataset, false, false, 1, lastStep
    );
    const ModelSnapshot fused = runGeometryAdamWindow(
        dataset, true, false, 1, lastStep
    );
    requireSphericalHarmonicStateExercised("geometry_adam_common", fused);
    requireModelNear("geometry_adam_common", legacy, fused);

    const ModelSnapshot exactLegacy = runGeometryAdamWindow(
        dataset, false, true, 1, lastStep
    );
    const ModelSnapshot exactFused = runGeometryAdamWindow(
        dataset, true, true, 1, lastStep
    );
    requireSphericalHarmonicStateExercised("geometry_adam_exact", exactFused);
    requireModelNear("geometry_adam_exact", exactLegacy, exactFused);

    const TemporaryCheckpoint checkpoint;
    constexpr int checkpointStep = 12;
    const ModelSnapshot checkpointPrefix = runGeometryAdamCheckpointPrefix(
        dataset, true, checkpointStep, checkpoint.path().string()
    );
    {
        std::ifstream payload(checkpoint.path(), std::ios::binary);
        uint32_t header[2] {};
        payload.read(reinterpret_cast<char *>(header), sizeof(header));
        if (!payload || header[1] != HyperSplatOptions::legacyCheckpointVersion) {
            throw std::runtime_error("Geometry-Adam checkpoint is not v2");
        }
    }
    requireSphericalHarmonicStateExercised(
        "geometry_adam_checkpoint_prefix", checkpointPrefix
    );
    const ModelSnapshot resumed = runGeometryAdamWindow(
        dataset, true, false, checkpointStep + 1, lastStep, checkpoint.path().string()
    );
    requireSphericalHarmonicStateExercised("geometry_adam_checkpoint_resume", resumed);
    requireModelNear("geometry_adam_checkpoint_resume", fused, resumed);
    std::cout << "geometry_adam_fusion_parity passed\n";
}

void verifyGeometryAdamMultiSIMDParity(const std::string &dataset) {
    constexpr int lastStep = 8;
    const ModelSnapshot legacy = runGeometryAdamWindow(
        dataset, false, false, 1, lastStep
    );
    const ModelSnapshot fused = runGeometryAdamWindow(
        dataset, true, false, 1, lastStep
    );
    constexpr std::size_t channels = 3;
    constexpr std::size_t simdWidth = 32;
    if (legacy.rendered.size() <= channels * simdWidth ||
        fused.rendered.size() != legacy.rendered.size()) {
        throw std::runtime_error(
            "geometry-Adam multi-SIMD fixture did not span multiple SIMD groups"
        );
    }
    requireModelNear("geometry_adam_multisimd", legacy, fused);
    std::cout << "geometry_adam_multisimd_parity passed\n";
}

double benchmarkCommonPath(const std::string &dataset, bool exactDispatchEnabled) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_exact_fallback_enabled_for_testing(exactDispatchEnabled);

    double elapsed = 0;
    {
        InputData inputData = inputDataFromX(dataset);
        Camera &camera = inputData.cameras.front();
        camera.loadImage(1.0f);
        Model model = makeModel(inputData);
        MTensor target = camera.getGPUImage(1);

        constexpr int warmupSteps = 20;
        constexpr int measuredSteps = 200;
        for (int step = 1; step <= warmupSteps; ++step) {
            model.fullIteration(camera, step, target, 0.2f);
            msplat_commit();
        }
        msplat_gpu_sync();
        const auto started = std::chrono::steady_clock::now();
        for (int step = warmupSteps + 1; step <= warmupSteps + measuredSteps; ++step) {
            model.fullIteration(camera, step, target, 0.2f);
            msplat_commit();
        }
        msplat_gpu_sync();
        elapsed = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - started
        ).count();
        const MsplatRasterStats stats = msplat_get_raster_stats();
        if (stats.fallback_count != 0 || stats.dropped_intersection_count != 0) {
            throw std::runtime_error("common-path benchmark unexpectedly used exact fallback");
        }
    }
    cleanup_msplat_metal();
    return elapsed;
}

double median(std::vector<double> values);

double benchmarkGeometryAdamPath(const std::string &dataset, bool fused) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(benchmarkMemoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_geometry_adam_fusion_enabled_for_testing(fused);

    double elapsed = 0;
    {
        InputData inputData = inputDataFromX(dataset);
        Camera &camera = inputData.cameras.front();
        camera.loadImage(1.0f);
        Model model = makeModel(inputData);
        MTensor target = camera.getGPUImage(1);

        constexpr int warmupSteps = 100;
        constexpr int measuredSteps = 1000;
        for (int step = 1; step <= warmupSteps; ++step) {
            model.fullIteration(camera, step, target, 0.2f);
            msplat_commit();
        }
        msplat_gpu_sync();
        const auto started = std::chrono::steady_clock::now();
        for (int step = warmupSteps + 1; step <= warmupSteps + measuredSteps; ++step) {
            model.fullIteration(camera, step, target, 0.2f);
            msplat_commit();
        }
        msplat_gpu_sync();
        elapsed = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - started
        ).count();
        const MsplatRasterStats stats = msplat_get_raster_stats();
        if (stats.fallback_count != 0 || stats.dropped_intersection_count != 0) {
            throw std::runtime_error("geometry-Adam benchmark left the common raster path");
        }
    }
    cleanup_msplat_metal();
    return elapsed;
}

void benchmarkGeometryAdamFusion(const std::string &dataset) {
    std::vector<double> legacySamples;
    std::vector<double> fusedSamples;
    for (int sample = 0; sample < 5; ++sample) {
        if (sample % 2 == 0) {
            legacySamples.push_back(benchmarkGeometryAdamPath(dataset, false));
            fusedSamples.push_back(benchmarkGeometryAdamPath(dataset, true));
        } else {
            fusedSamples.push_back(benchmarkGeometryAdamPath(dataset, true));
            legacySamples.push_back(benchmarkGeometryAdamPath(dataset, false));
        }
    }
    const double legacyMedian = median(legacySamples);
    const double fusedMedian = median(fusedSamples);
    std::cout << "geometry_adam_legacy_seconds=" << legacyMedian
              << " fused_seconds=" << fusedMedian
              << " speedup=" << legacyMedian / fusedMedian << '\n';
}

double median(std::vector<double> values) {
    std::sort(values.begin(), values.end());
    return values[values.size() / 2];
}

void verifyMixedResolutionGrowth(const std::string &dataset) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    {
        InputData inputData = inputDataFromX(dataset);
        if (inputData.cameras.size() != 2 ||
            inputData.cameras[0].width >= inputData.cameras[1].width ||
            inputData.cameras[0].height >= inputData.cameras[1].height) {
            throw std::runtime_error("mixed-resolution fixture order is invalid");
        }
        Model model = makeModel(inputData);
        std::uint64_t firstAllocation = 0;
        for (std::size_t index = 0; index < inputData.cameras.size(); ++index) {
            Camera &camera = inputData.cameras[index];
            camera.loadImage(1.0f);
            MTensor target = camera.getGPUImage(1);
            model.fullIteration(camera, static_cast<int>(index) + 1, target, 0.2f);
            msplat_commit();
            msplat_gpu_sync();
            const MsplatRasterStats stats = msplat_get_raster_stats();
            if (stats.memory_budget_exceeded || stats.dropped_intersection_count != 0 ||
                stats.fallback_count != 0) {
                throw std::runtime_error("mixed-resolution common path became unsafe");
            }
            if (index == 0) {
                firstAllocation = stats.allocation_bytes;
            } else if (stats.allocation_bytes <= firstAllocation) {
                throw std::runtime_error("mixed-resolution raster workspace did not grow");
            }
        }
    }
    cleanup_msplat_metal();
    std::cout << "mixed_resolution_growth passed\n";
}

void verifyExactOnlyBudgetEvidence(const std::string &dataset) {
    struct Probe {
        std::uint64_t preciseRequired;
        std::uint64_t conservativeEstimate;
    };

    auto runProbe = [&](std::uint64_t growthBudget) {
        cleanup_msplat_metal();
        msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
        msplat_set_raster_fallback_count(0);
        msplat_set_force_exact_for_testing(true);

        Probe evidence {};
        {
            InputData inputData = inputDataFromX(dataset);
            if (inputData.cameras.empty()) {
                throw std::runtime_error("exact-only budget fixture has no camera");
            }
            Camera &camera = inputData.cameras.back();
            Model model = makeModel(inputData);
            makeBroadSplats(model);
            enqueueStep(model, camera, 1, 0);
            msplat_gpu_sync_for_raster_replay();
            const MsplatRasterStats overflow = msplat_get_raster_stats();
            const std::uint64_t tilesX =
                (static_cast<std::uint64_t>(model.lastWidth) + 15) / 16;
            const std::uint64_t tilesY =
                (static_cast<std::uint64_t>(model.lastHeight) + 15) / 16;
            const std::uint64_t packedCapacity = tilesX * tilesY * 2048;
            if (!overflow.capacity_exceeded || overflow.memory_budget_exceeded ||
                overflow.latest_intersection_count <= 2048 ||
                overflow.latest_intersection_count > packedCapacity) {
                throw std::runtime_error(
                    "exact-only budget fixture also requires packed-buffer growth"
                );
            }

            evidence.conservativeEstimate = overflow.allocation_bytes +
                overflow.latest_intersection_count * 64;
            model.adam_step_count = 0;
            model.schedulersStep(0);
            if (growthBudget != 0) {
                msplat_set_raster_memory_budget_for_testing(growthBudget);
            }
            msplat_grow_exact_raster_capacity(overflow.latest_intersection_count);
            const MsplatRasterStats grown = msplat_get_raster_stats();
            evidence.preciseRequired = grown.required_bytes;
            if (grown.required_bytes == 0 ||
                (growthBudget != 0 && grown.required_bytes > growthBudget)) {
                throw std::runtime_error("exact-only grow reported invalid budget evidence");
            }
        }
        cleanup_msplat_metal();
        return evidence;
    };

    const Probe measured = runProbe(0);
    if (measured.conservativeEstimate <= measured.preciseRequired + 1) {
        throw std::runtime_error(
            "exact-only fixture does not distinguish precise and conservative budgets: precise=" +
            std::to_string(measured.preciseRequired) + " conservative=" +
            std::to_string(measured.conservativeEstimate)
        );
    }
    const std::uint64_t boundary = measured.preciseRequired +
        (measured.conservativeEstimate - measured.preciseRequired) / 2;
    const Probe bounded = runProbe(boundary);
    if (bounded.preciseRequired > boundary ||
        bounded.conservativeEstimate <= boundary) {
        throw std::runtime_error(
            "exact-only grow did not prove the precise near-budget path"
        );
    }
    std::cout << "exact_only_budget_evidence passed\n";
}

void verifySharedAllocationBudget(const std::string &dataset) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_force_exact_for_testing(true);
    msplat_set_geometry_adam_fusion_enabled_for_testing(true);
    {
        InputData inputData = inputDataFromX(dataset);
        Camera &camera = inputData.cameras.front();
        Model model = makeModel(inputData);
        msplat_set_exact_execution_capacity_for_testing(2048);
        enqueueStep(model, camera, 1, 0);
        msplat_gpu_sync_for_raster_replay();
        const MsplatRasterStats overflow = msplat_get_raster_stats();
        if (!overflow.capacity_exceeded || overflow.latest_intersection_count == 0) {
            throw std::runtime_error(
                "shared allocation fixture did not establish prior raster evidence"
            );
        }

        msplat_set_raster_memory_budget_for_testing(1);
        bool rejected = false;
        try {
            (void)gpu_empty({4096}, DType::Float32);
        } catch (const std::exception &) {
            rejected = true;
        }
        const MsplatRasterStats stats = msplat_get_raster_stats();
        if (!rejected || !stats.memory_budget_exceeded ||
            !msplat_raster_memory_budget_was_exceeded() ||
            stats.resource_limit_exceeded || stats.required_bytes <= stats.budget_bytes ||
            stats.latest_intersection_count != 0) {
            throw std::runtime_error(
                "shared Metal allocation inherited stale raster evidence"
            );
        }
    }
    cleanup_msplat_metal();
    std::cout << "shared_allocation_budget passed\n";
}

std::uint64_t primeExactWorkspace(
    Model &model,
    Camera &camera,
    int probeIteration,
    std::size_t cameraIndex
) {
    msplat_set_exact_execution_capacity_for_testing(2048);
    enqueueStep(model, camera, probeIteration, cameraIndex);
    msplat_gpu_sync_for_raster_replay();
    const MsplatRasterStats stats = msplat_get_raster_stats();
    if (!stats.capacity_exceeded || stats.memory_budget_exceeded ||
        stats.first_overflow_iteration != static_cast<std::uint64_t>(probeIteration) ||
        stats.first_overflow_camera != cameraIndex ||
        stats.latest_intersection_count == 0) {
        throw std::runtime_error(
            "exact workspace probe did not produce recoverable evidence: failed=" +
            std::to_string(stats.capacity_exceeded) + " memory=" +
            std::to_string(stats.memory_budget_exceeded) + " iteration=" +
            std::to_string(stats.first_overflow_iteration) + " camera=" +
            std::to_string(stats.first_overflow_camera) + " actual=" +
            std::to_string(stats.latest_intersection_count)
        );
    }
    model.adam_step_count = 0;
    model.schedulersStep(0);
    msplat_grow_exact_raster_capacity(stats.latest_intersection_count);
    msplat_clear_raster_capacity_failure();
    return stats.latest_intersection_count;
}

ModelSnapshot runSingleCameraWindow(
    const std::string &dataset,
    int overflowIteration,
    int cancelReplayAfter
) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_force_exact_for_testing(true);
    msplat_set_geometry_adam_fusion_enabled_for_testing(true);

    ModelSnapshot snapshot;
    {
        InputData inputData = inputDataFromX(dataset);
        if (inputData.cameras.empty()) {
            throw std::runtime_error("replay fixture has no camera");
        }
        Camera &camera = inputData.cameras.front();
        Model model = makeModel(inputData);
        const std::uint64_t exactIntersections = primeExactWorkspace(model, camera, 1, 0);
        if (exactIntersections <= 2048) {
            throw std::runtime_error("replay fixture does not exceed the forced exact capacity");
        }

        constexpr int windowEnd = 100;
        for (int step = 1; step <= windowEnd; ++step) {
            if (step == overflowIteration) {
                msplat_set_exact_execution_capacity_for_testing(2048);
            }
            enqueueStep(model, camera, step, 0);
        }
        msplat_gpu_sync_for_raster_replay();

        if (overflowIteration > 0) {
            const MsplatRasterStats overflow = msplat_get_raster_stats();
            if (!overflow.capacity_exceeded || overflow.memory_budget_exceeded ||
                overflow.first_overflow_iteration !=
                    static_cast<std::uint64_t>(overflowIteration) ||
                overflow.first_overflow_camera != 0 ||
                overflow.latest_intersection_count != exactIntersections) {
                throw std::runtime_error("window overflow was not attributed to its first iteration");
            }
            const int successfulPrefix = overflowIteration - 1;
            model.adam_step_count = successfulPrefix;
            model.schedulersStep(successfulPrefix);
            msplat_grow_exact_raster_capacity(overflow.latest_intersection_count);
            msplat_clear_raster_capacity_failure();

            const int replayEnd = cancelReplayAfter > 0
                ? std::min(windowEnd, overflowIteration + cancelReplayAfter - 1)
                : windowEnd;
            for (int step = overflowIteration; step <= replayEnd; ++step) {
                enqueueStep(model, camera, step, 0);
            }
            msplat_gpu_sync_for_raster_replay();
            const MsplatRasterStats replayed = msplat_get_raster_stats();
            if (replayed.capacity_exceeded || replayed.memory_budget_exceeded ||
                replayed.dropped_intersection_count != 0 ||
                replayed.fallback_count != static_cast<std::uint64_t>(replayEnd)) {
                throw std::runtime_error("window replay did not commit an exact prefix");
            }
        }
        snapshot = snapshotModel(model);
    }
    cleanup_msplat_metal();
    return snapshot;
}

void verifyWindowReplayNumericalParity(const std::string &dataset) {
    const ModelSnapshot reference = runSingleCameraWindow(dataset, 0, 0);
    for (int overflowIteration : {1, 50, 100}) {
        const ModelSnapshot replayed = runSingleCameraWindow(dataset, overflowIteration, 0);
        requireModelNear(
            "replay_iteration_" + std::to_string(overflowIteration),
            reference,
            replayed
        );
    }

    constexpr int cancelledReplayLength = 37;
    // A stopped replay must remain numerically equivalent after the same number
    // of committed exact iterations.
    // Run the short reference directly so cancellation cannot accidentally retain
    // any guarded optimizer work from the original 100-step attempt.
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_force_exact_for_testing(true);
    msplat_set_geometry_adam_fusion_enabled_for_testing(true);
    ModelSnapshot shortReference;
    {
        InputData inputData = inputDataFromX(dataset);
        Camera &camera = inputData.cameras.front();
        Model model = makeModel(inputData);
        (void)primeExactWorkspace(model, camera, 1, 0);
        for (int step = 1; step <= cancelledReplayLength; ++step) {
            enqueueStep(model, camera, step, 0);
        }
        msplat_gpu_sync_for_raster_replay();
        shortReference = snapshotModel(model);
    }
    cleanup_msplat_metal();
    const ModelSnapshot cancelled = runSingleCameraWindow(
        dataset,
        1,
        cancelledReplayLength
    );
    requireModelNear("cancelled_replay_prefix", shortReference, cancelled);
    std::cout << "window_replay_numerical_parity passed\n";
}

void verifyRepeatedExactFallbackMetrics(const std::string &dataset) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    // A fallback means some tile exceeded MAX_TILE_ELEMS intersections, so a restored
    // history claiming a fallback must also report a global capacity above that budget.
    // These values track MAX_TILE_ELEMS and must move with it.
    constexpr std::uint64_t kTileElementBudget = 2048;
    constexpr std::uint64_t kCapacityAtBudget = kTileElementBudget;
    constexpr std::uint64_t kCapacityAboveBudget = kTileElementBudget + 512;
    const std::vector<std::tuple<std::uint64_t, double, std::uint64_t,
                                 std::uint64_t, std::uint64_t>> invalidHistory {
        {0, 0.1, 0, 0, 0},
        {1, 0.0, 0, 0, 0},
        {1, 0.1, 0, 0, 0},
        {1, 0.1, 1, 0, kCapacityAboveBudget},
        {1, 0.1, 1, 4096, kCapacityAtBudget},
        {1, 0.1, 2, 4096, kCapacityAboveBudget},
        {1, 0.1, 1, memoryBudgetBytes + 1, kCapacityAboveBudget},
        {1, 0.1, 1, 4096, std::uint64_t {1} << 32},
    };
    for (const auto &[fallbacks, elapsed, growths, bytes, peak] : invalidHistory) {
        bool rejected = false;
        try {
            msplat_restore_raster_metrics(fallbacks, elapsed, growths, bytes, peak);
        } catch (const std::invalid_argument &) {
            rejected = true;
        }
        if (!rejected) {
            throw std::runtime_error("native raster restore accepted inconsistent history");
        }
    }
    msplat_restore_raster_metrics(3, 0.1, 2, memoryBudgetBytes + 1, kCapacityAboveBudget);
    const MsplatRasterStats restored = msplat_get_raster_stats();
    if (restored.fallback_count != 3 || restored.exact_fallback_elapsed_seconds != 0.1 ||
        restored.exact_buffer_growth_count != 2 ||
        restored.exact_buffer_bytes_added != memoryBudgetBytes + 1 ||
        restored.peak_exact_intersection_capacity != kCapacityAboveBudget) {
        throw std::runtime_error("native raster restore rejected consistent history");
    }
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_force_exact_for_testing(true);

    {
        InputData inputData = inputDataFromX(dataset);
        if (inputData.cameras.empty()) {
            throw std::runtime_error("repeated exact-fallback fixture has no camera");
        }
        Camera &camera = inputData.cameras.front();
        Model model = makeModel(inputData);
        const std::uint64_t intersections = primeExactWorkspace(model, camera, 1, 0);
        const MsplatRasterStats grown = msplat_get_raster_stats();
        const std::uint64_t expectedHeadroom = geometricCapacity(intersections);
        if (grown.exact_buffer_growth_count != 1 ||
            grown.exact_buffer_bytes_added == 0 ||
            grown.peak_exact_intersection_capacity != expectedHeadroom) {
            throw std::runtime_error("exact buffer growth did not reserve geometric headroom");
        }

        enqueueStep(model, camera, 1, 0);
        msplat_gpu_sync_for_raster_replay();
        const MsplatRasterStats first = msplat_get_raster_stats();
        enqueueStep(model, camera, 2, 0);
        msplat_gpu_sync_for_raster_replay();
        const MsplatRasterStats second = msplat_get_raster_stats();

        if (second.fallback_count != 2 ||
            second.exact_buffer_growth_count != 1 ||
            second.exact_buffer_bytes_added != grown.exact_buffer_bytes_added ||
            second.peak_exact_intersection_capacity != grown.peak_exact_intersection_capacity ||
            second.exact_fallback_elapsed_seconds <= 0 ||
            second.exact_fallback_elapsed_seconds < first.exact_fallback_elapsed_seconds) {
            throw std::runtime_error(
                "repeated exact dispatches were confused with buffer allocations"
            );
        }

        msplat_grow_exact_raster_capacity(intersections);
        const MsplatRasterStats cached = msplat_get_raster_stats();
        if (cached.exact_buffer_growth_count != 1 ||
            cached.exact_buffer_bytes_added != grown.exact_buffer_bytes_added) {
            throw std::runtime_error("cached exact capacity was counted as new growth");
        }
    }

    cleanup_msplat_metal();
    std::cout << "repeated_exact_fallback_metrics passed\n";
}

void verifyRestoredExactCapacity(const std::string &dataset) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_force_exact_for_testing(true);

    MsplatRasterStats durable {};
    {
        InputData inputData = inputDataFromX(dataset);
        Camera &camera = inputData.cameras.front();
        Model model = makeModel(inputData);
        (void)primeExactWorkspace(model, camera, 1, 0);
        enqueueStep(model, camera, 1, 0);
        msplat_gpu_sync_for_raster_replay();
        durable = msplat_get_raster_stats();
        if (durable.fallback_count != 1 || durable.exact_buffer_growth_count != 1 ||
            durable.peak_exact_intersection_capacity <= 2048) {
            throw std::runtime_error("restored-capacity fixture has no durable exact history");
        }
    }

    const std::uint64_t persistedCapacity = durable.latest_intersection_count;
    if (persistedCapacity <= 2048 || geometricCapacity(persistedCapacity) == persistedCapacity) {
        throw std::runtime_error(
            "restored-capacity fixture did not produce a non-geometric durable capacity"
        );
    }

    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_restore_raster_metrics(
        durable.fallback_count,
        durable.exact_fallback_elapsed_seconds,
        durable.exact_buffer_growth_count,
        durable.exact_buffer_bytes_added,
        persistedCapacity
    );
    msplat_set_force_exact_for_testing(true);
    {
        InputData inputData = inputDataFromX(dataset);
        Camera &camera = inputData.cameras.front();
        Model model = makeModel(inputData);
        msplat_preflight_raster_memory(
            model.num_active,
            camera.height,
            camera.width,
            static_cast<int>(model.featuresRest.size(-2))
        );
        msplat_restore_exact_raster_capacity(persistedCapacity);

        const MsplatRasterStats restored = msplat_get_raster_stats();
        if (restored.memory_budget_exceeded || restored.resource_limit_exceeded ||
            restored.required_bytes > restored.budget_bytes ||
            restored.exact_buffer_growth_count != durable.exact_buffer_growth_count ||
            restored.exact_buffer_bytes_added != durable.exact_buffer_bytes_added ||
            restored.peak_exact_intersection_capacity != persistedCapacity) {
            throw std::runtime_error("restored exact capacity changed durable history");
        }

        enqueueStep(model, camera, 1, 0);
        msplat_gpu_sync_for_raster_replay();
        const MsplatRasterStats resumed = msplat_get_raster_stats();
        if (resumed.capacity_exceeded || resumed.dropped_intersection_count != 0 ||
            resumed.fallback_count != durable.fallback_count + 1 ||
            resumed.exact_buffer_growth_count != durable.exact_buffer_growth_count ||
            resumed.exact_buffer_bytes_added != durable.exact_buffer_bytes_added ||
            resumed.peak_exact_intersection_capacity != persistedCapacity) {
            throw std::runtime_error("restored exact capacity replayed or changed history");
        }
    }
    cleanup_msplat_metal();
    std::cout << "restored_exact_capacity passed\n";
}

void verifyQueuedExactFallbackTiming(const std::string &dataset) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_force_exact_for_testing(true);

    double wallSeconds = 0;
    double exactSeconds = 0;
    {
        InputData inputData = inputDataFromX(dataset);
        if (inputData.cameras.empty()) {
            throw std::runtime_error("queued-timing fixture has no camera");
        }
        Camera &camera = inputData.cameras.front();
        Model model = makeModel(inputData);
        (void)primeExactWorkspace(model, camera, 1, 0);

        constexpr int batchSize = 100;
        const auto started = std::chrono::steady_clock::now();
        for (int step = 1; step <= batchSize; ++step) {
            enqueueStep(model, camera, step, 0);
        }
        msplat_gpu_sync_for_raster_replay();
        wallSeconds = std::chrono::duration<double>(
            std::chrono::steady_clock::now() - started
        ).count();
        const MsplatRasterStats stats = msplat_get_raster_stats();
        exactSeconds = stats.exact_fallback_elapsed_seconds;
        if (stats.fallback_count != batchSize || !std::isfinite(exactSeconds) ||
            exactSeconds <= 0 || exactSeconds > wallSeconds + 1.0e-6) {
            throw std::runtime_error(
                "queued exact GPU timing exceeded its enclosing wall time: exact=" +
                std::to_string(exactSeconds) + " wall=" + std::to_string(wallSeconds)
            );
        }
    }

    cleanup_msplat_metal();
    std::cout << "queued_exact_gpu_seconds=" << exactSeconds
              << " wall_seconds=" << wallSeconds
              << " queued_exact_timing passed\n";
}

void verifySyncFailureDrainsTimingHandlers(const std::string &dataset) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_force_exact_for_testing(true);

    {
        InputData inputData = inputDataFromX(dataset);
        if (inputData.cameras.empty()) {
            throw std::runtime_error("sync-failure fixture has no camera");
        }
        Camera &camera = inputData.cameras.front();
        Model model = makeModel(inputData);
        (void)primeExactWorkspace(model, camera, 1, 0);

        msplat_fail_next_sync_for_testing();
        enqueueStep(model, camera, 1, 0);
        if (msplat_pending_exact_raster_timing_handlers_for_testing() == 0) {
            throw std::runtime_error(
                "sync-failure fixture did not queue an exact-raster timing handler"
            );
        }
        bool syncRejected = false;
        try {
            msplat_gpu_sync_for_raster_replay();
        } catch (const std::runtime_error &error) {
            syncRejected = std::string(error.what()).find("injected sync failure") !=
                std::string::npos;
        }
        if (!syncRejected ||
            msplat_pending_exact_raster_timing_handlers_for_testing() != 0) {
            throw std::runtime_error(
                "sync failure escaped before exact-raster timing handlers drained"
            );
        }

        msplat_fail_next_sync_for_testing();
        enqueueStep(model, camera, 2, 0);
        if (msplat_pending_exact_raster_timing_handlers_for_testing() == 0) {
            throw std::runtime_error(
                "cleanup fixture did not queue an exact-raster timing handler"
            );
        }
        bool cleanupRejected = false;
        try {
            cleanup_msplat_metal();
        } catch (const std::runtime_error &error) {
            cleanupRejected = std::string(error.what()).find("injected sync failure") !=
                std::string::npos;
        }
        const MsplatRasterStats reset = msplat_get_raster_stats();
        if (!cleanupRejected ||
            msplat_pending_exact_raster_timing_handlers_for_testing() != 0 ||
            reset.fallback_count != 0 ||
            reset.exact_fallback_elapsed_seconds != 0 ||
            reset.exact_buffer_growth_count != 0 ||
            reset.exact_buffer_bytes_added != 0 ||
            reset.peak_exact_intersection_capacity != 0) {
            throw std::runtime_error(
                "cleanup failure did not drain handlers and reset exact-raster state"
            );
        }
    }

    // A failed cleanup must leave the next lifecycle usable.
    cleanup_msplat_metal();
    std::cout << "sync_failure_timing_lifecycle passed\n";
}

ModelSnapshot runIncreasingWindow(const std::string &dataset, bool replay) {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_force_exact_for_testing(true);
    msplat_set_geometry_adam_fusion_enabled_for_testing(true);

    ModelSnapshot snapshot;
    {
        InputData inputData = inputDataFromX(dataset);
        if (inputData.cameras.size() != 2) {
            throw std::runtime_error("increasing-overflow fixture must have two cameras");
        }
        Model model = makeModel(inputData);
        constexpr int windowEnd = 100;
        constexpr int secondCameraStep = 50;

        if (!replay) {
            const std::uint64_t first = primeExactWorkspace(model, inputData.cameras[0], 1, 0);
            const std::uint64_t second = primeExactWorkspace(
                model,
                inputData.cameras[1],
                secondCameraStep,
                1
            );
            if (second <= first || geometricCapacity(second) <= geometricCapacity(first)) {
                throw std::runtime_error(
                    "increasing-overflow fixture does not cross a geometric bucket"
                );
            }
        }

        int replayStart = 1;
        std::vector<std::uint64_t> growths;
        while (true) {
            for (int step = replayStart; step <= windowEnd; ++step) {
                const std::size_t cameraIndex = step < secondCameraStep ? 0 : 1;
                enqueueStep(model, inputData.cameras[cameraIndex], step, cameraIndex);
            }
            msplat_gpu_sync_for_raster_replay();
            const MsplatRasterStats stats = msplat_get_raster_stats();
            if (!stats.capacity_exceeded) break;
            if (stats.memory_budget_exceeded || stats.first_overflow_iteration == 0 ||
                stats.first_overflow_iteration > windowEnd ||
                stats.latest_intersection_count == 0) {
                throw std::runtime_error("increasing replay produced invalid overflow evidence");
            }
            const int firstOverflow = static_cast<int>(stats.first_overflow_iteration);
            model.adam_step_count = firstOverflow - 1;
            model.schedulersStep(firstOverflow - 1);
            growths.push_back(stats.latest_intersection_count);
            msplat_grow_exact_raster_capacity(stats.latest_intersection_count);
            msplat_clear_raster_capacity_failure();
            replayStart = firstOverflow;
        }
        if (replay && (growths.size() != 2 || growths[1] <= growths[0])) {
            throw std::runtime_error(
                "window replay did not perform two geometric bucket grows"
            );
        }
        const MsplatRasterStats completed = msplat_get_raster_stats();
        if (completed.capacity_exceeded || completed.memory_budget_exceeded ||
            completed.dropped_intersection_count != 0 || completed.fallback_count != windowEnd) {
            throw std::runtime_error("increasing window did not finish losslessly");
        }
        snapshot = snapshotModel(model);
    }
    cleanup_msplat_metal();
    return snapshot;
}

void verifyIncreasingWindowReplay(const std::string &dataset) {
    const ModelSnapshot reference = runIncreasingWindow(dataset, false);
    const ModelSnapshot replayed = runIncreasingWindow(dataset, true);
    requireModelNear("increasing_window_replay", reference, replayed);
    std::cout << "increasing_window_replay passed\n";
}

void verifyGPUCapacityFailure(const std::string &dataset) {
    auto probe = [&](std::uint64_t budget) {
        cleanup_msplat_metal();
        msplat_set_raster_memory_budget_bytes(budget);
        msplat_set_raster_fallback_count(0);
        msplat_set_force_exact_for_testing(true);
        InputData inputData = inputDataFromX(dataset);
        Camera &camera = inputData.cameras.front();
        Model model = makeModel(inputData);
        makeBroadSplats(model);
        enqueueStep(model, camera, 1, 0);
        msplat_gpu_sync_for_raster_replay();
        const MsplatRasterStats stats = msplat_get_raster_stats();
        if (!stats.capacity_exceeded || stats.memory_budget_exceeded ||
            stats.resource_limit_exceeded || stats.latest_intersection_count <= 2048 ||
            stats.dropped_intersection_count != 0 ||
            stats.first_overflow_iteration != 1 || stats.first_overflow_camera != 0) {
            throw std::runtime_error(
                std::string("GPU raster-capacity probe lost authoritative evidence:") +
                " intersections=" + std::to_string(stats.latest_intersection_count) +
                " allocation=" + std::to_string(stats.allocation_bytes) +
                " required=" + std::to_string(stats.required_bytes) +
                " budget=" + std::to_string(stats.budget_bytes)
            );
        }
        return stats;
    };

    const MsplatRasterStats initialFailure = probe(memoryBudgetBytes);
    const std::uint64_t intersections = initialFailure.latest_intersection_count;

    auto growProbe = [&](bool clampToObserved, std::uint64_t budgetOverride) {
        cleanup_msplat_metal();
        msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
        msplat_set_raster_fallback_count(0);
        msplat_set_force_exact_for_testing(true);
        if (clampToObserved) {
            msplat_set_exact_capacity_limit_for_testing(intersections);
        }
        InputData inputData = inputDataFromX(dataset);
        Camera &camera = inputData.cameras.front();
        Model model = makeModel(inputData);
        makeBroadSplats(model);
        enqueueStep(model, camera, 1, 0);
        msplat_gpu_sync_for_raster_replay();
        const MsplatRasterStats overflow = msplat_get_raster_stats();
        if (!overflow.capacity_exceeded || overflow.latest_intersection_count != intersections) {
            throw std::runtime_error("geometric budget probe changed the intersection count");
        }
        if (budgetOverride != 0) {
            msplat_set_raster_memory_budget_for_testing(budgetOverride);
        }
        msplat_grow_exact_raster_capacity(intersections);
        return msplat_get_raster_stats();
    };

    const MsplatRasterStats minimumGrowth = growProbe(true, 0);
    const MsplatRasterStats geometricGrowth = growProbe(false, 0);
    if (minimumGrowth.peak_exact_intersection_capacity != intersections ||
        geometricGrowth.peak_exact_intersection_capacity != geometricCapacity(intersections) ||
        geometricGrowth.required_bytes <= minimumGrowth.required_bytes) {
        throw std::runtime_error("geometric budget probe did not create distinct capacities");
    }
    const std::uint64_t tightBudget = minimumGrowth.required_bytes +
        (geometricGrowth.required_bytes - minimumGrowth.required_bytes) / 4;
    const MsplatRasterStats tightGrowth = growProbe(false, tightBudget);
    if (tightGrowth.memory_budget_exceeded || tightGrowth.resource_limit_exceeded ||
        msplat_raster_memory_budget_was_exceeded() ||
        msplat_raster_resource_limit_was_exceeded() ||
        tightGrowth.required_bytes > tightGrowth.budget_bytes ||
        tightGrowth.peak_exact_intersection_capacity != intersections) {
        throw std::runtime_error(
            "geometric headroom did not fall back to the minimum fitting capacity"
        );
    }

    // A device buffer limit is distinct from memory pressure. Make the exact
    // growth fail after the GPU count so the typed evidence is authoritative.
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_force_exact_for_testing(true);
    msplat_set_exact_capacity_limit_for_testing(intersections - 1);
    {
        InputData inputData = inputDataFromX(dataset);
        Camera &camera = inputData.cameras.front();
        Model model = makeModel(inputData);
        makeBroadSplats(model);
        enqueueStep(model, camera, 1, 0);
        msplat_gpu_sync_for_raster_replay();
        bool rejected = false;
        try {
            msplat_grow_exact_raster_capacity(intersections);
        } catch (const std::exception &) {
            rejected = true;
        }
        const MsplatRasterStats stats = msplat_get_raster_stats();
        if (!rejected || !stats.resource_limit_exceeded ||
            !msplat_raster_resource_limit_was_exceeded() ||
            stats.memory_budget_exceeded || stats.max_buffer_bytes == 0 ||
            stats.required_bytes <= stats.max_buffer_bytes ||
            stats.latest_intersection_count != intersections ||
            stats.dropped_intersection_count != 0) {
            throw std::runtime_error("exact growth did not report a typed resource limit");
        }
    }

    // The same observed count must report a typed budget failure when the
    // resolved training budget cannot hold the dynamically sized buffers.
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_force_exact_for_testing(true);
    {
        InputData inputData = inputDataFromX(dataset);
        Camera &camera = inputData.cameras.front();
        Model model = makeModel(inputData);
        makeBroadSplats(model);
        enqueueStep(model, camera, 1, 0);
        msplat_gpu_sync_for_raster_replay();
        const MsplatRasterStats overflow = msplat_get_raster_stats();
        if (!overflow.capacity_exceeded || overflow.latest_intersection_count != intersections) {
            throw std::runtime_error("memory-limit probe changed the observed intersection count");
        }
        msplat_set_raster_memory_budget_for_testing(1);
        bool rejected = false;
        try {
            msplat_grow_exact_raster_capacity(intersections);
        } catch (const std::exception &) {
            rejected = true;
        }
        const MsplatRasterStats stats = msplat_get_raster_stats();
        if (!rejected || !stats.memory_budget_exceeded ||
            !msplat_raster_memory_budget_was_exceeded() ||
            stats.resource_limit_exceeded || stats.required_bytes <= stats.budget_bytes ||
            stats.latest_intersection_count != intersections ||
            stats.dropped_intersection_count != 0) {
            throw std::runtime_error("exact growth did not report a typed memory limit");
        }
    }

    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_raster_fallback_count(0);
    msplat_set_force_exact_for_testing(true);
    {
        InputData inputData = inputDataFromX(dataset);
        Camera &camera = inputData.cameras.front();
        Model model = makeModel(inputData);
        makeBroadSplats(model);
        enqueueStep(model, camera, 1, 0);
        msplat_gpu_sync_for_raster_replay();
        const MsplatRasterStats overflow = msplat_get_raster_stats();
        if (!overflow.capacity_exceeded || overflow.memory_budget_exceeded ||
            overflow.latest_intersection_count /
                    static_cast<std::uint64_t>(model.num_active) <= 32) {
            throw std::runtime_error(
                "broad-splat fixture did not exceed 32 tiles per Gaussian: actual=" +
                std::to_string(overflow.latest_intersection_count) + " points=" +
                std::to_string(model.num_active) + " failed=" +
                std::to_string(overflow.capacity_exceeded)
            );
        }
        model.adam_step_count = 0;
        model.schedulersStep(0);
        msplat_grow_exact_raster_capacity(overflow.latest_intersection_count);
        msplat_clear_raster_capacity_failure();
        enqueueStep(model, camera, 1, 0);
        msplat_gpu_sync();
        const MsplatRasterStats completed = msplat_get_raster_stats();
        if (completed.capacity_exceeded || completed.memory_budget_exceeded ||
            completed.dropped_intersection_count != 0 || completed.fallback_count != 1) {
            throw std::runtime_error("broad-splat exact growth did not finish losslessly");
        }
    }
    cleanup_msplat_metal();
    std::cout << "gpu_capacity_failure passed\n";
}

constexpr int curvatureWidth = 13;
constexpr int curvatureHeight = 11;
constexpr int curvaturePixelCount = curvatureWidth * curvatureHeight;
constexpr int curvaturePointCount = 5;
constexpr int curvatureShDegree = 3;
constexpr int curvatureShWidth = 48;
constexpr int curvatureRasterWidth = 17;
constexpr int curvatureGeometryWidth = 14;
constexpr std::array<float, 3> curvatureCamera = {0.07f, -0.11f, 0.04f};
constexpr std::array<float, 3> curvatureBackground = {0.16f, 0.27f, 0.09f};
constexpr float curvatureFx = 10.5f;
constexpr float curvatureFy = 9.75f;

using CurvatureRgb = std::array<double, 3>;

struct CurvatureSplat {
    std::array<double, 3> mean;
    std::array<double, 3> logScale;
    std::array<double, 4> quaternion;
    double logit;
    std::array<double, curvatureShWidth> coefficients {};
};

struct CurvatureProjectedSplat {
    std::array<double, 2> mean {};
    std::array<double, 3> conic {};
    CurvatureRgb rawColor {};
    double depth = 0;
    double opacity = 0;
    double sigmaOffset = 0;
    CurvatureRgb colorOffset {};
};

using CurvatureScene = std::array<CurvatureProjectedSplat, curvaturePointCount>;

std::array<double, 16> curvatureShBasis(const std::array<double, 3> &position) {
    const double dx = position[0] - curvatureCamera[0];
    const double dy = position[1] - curvatureCamera[1];
    const double dz = position[2] - curvatureCamera[2];
    const double norm = std::sqrt(dx * dx + dy * dy + dz * dz);
    const double x = dx / norm;
    const double y = dy / norm;
    const double z = dz / norm;
    const double xx = x * x, yy = y * y, zz = z * z;
    return {
        0.28209479177387814,
        -0.4886025119029199 * y, 0.4886025119029199 * z, -0.4886025119029199 * x,
        1.0925484305920792 * x * y, -1.0925484305920792 * y * z,
        0.31539156525252005 * (2 * zz - xx - yy),
        -1.0925484305920792 * x * z, 0.5462742152960396 * (xx - yy),
        -0.5900435899266435 * y * (3 * xx - yy), 2.890611442640554 * x * y * z,
        -0.4570457994644658 * y * (4 * zz - xx - yy),
        0.3731763325901154 * z * (2 * zz - 3 * xx - 3 * yy),
        -0.4570457994644658 * x * (4 * zz - xx - yy),
        1.445305721320277 * z * (xx - yy), -0.5900435899266435 * x * (xx - 3 * yy),
    };
}

CurvatureProjectedSplat projectCurvatureSplat(
    const CurvatureSplat &splat, const std::array<double, 3> &colorPosition,
    float cx, float cy
) {
    CurvatureProjectedSplat result;
    // A quarter-turn camera pose and the renderer's camera-axis convention.
    const double x = splat.mean[1] - curvatureCamera[1];
    const double y = splat.mean[0] - curvatureCamera[0];
    const double z = curvatureCamera[2] - splat.mean[2];
    result.depth = z;
    if (z <= 0.01) return result;
    result.mean = {
        curvatureFx * x / (z + 1e-6) + cx - 0.5,
        curvatureFy * y / (z + 1e-6) + cy - 0.5,
    };

    // Project each scaled principal axis directly with the perspective Jacobian,
    // then form a 2D covariance from the three resulting vectors.
    double rotation[9];
    quaternionRotation(splat.quaternion.data(), rotation);
    double xx = 0.3, xy = 0, yy = 0.3;
    for (int axis = 0; axis < 3; ++axis) {
        const double axisScale = std::exp(splat.logScale[axis]);
        const double vx = rotation[axis * 3 + 1] * axisScale;
        const double vy = rotation[axis * 3 + 0] * axisScale;
        const double vz = -rotation[axis * 3 + 2] * axisScale;
        const double px = curvatureFx * (vx - x * vz / z) / z;
        const double py = curvatureFy * (vy - y * vz / z) / z;
        xx += px * px;
        xy += px * py;
        yy += py * py;
    }
    const double det = xx * yy - xy * xy;
    result.conic = {yy / det, -xy / det, xx / det};
    result.opacity = 1 / (1 + std::exp(-splat.logit));
    const auto basis = curvatureShBasis(colorPosition);
    for (int b = 0; b < static_cast<int>(basis.size()); ++b) {
        for (int c = 0; c < 3; ++c) {
            result.rawColor[c] += basis[b] * splat.coefficients[b * 3 + c];
        }
    }
    return result;
}

double curvatureSigma(const CurvatureProjectedSplat &splat, int x, int y) {
    const double dx = splat.mean[0] - x;
    const double dy = splat.mean[1] - y;
    return 0.5 * (splat.conic[0] * dx * dx + splat.conic[2] * dy * dy) +
        splat.conic[1] * dx * dy + splat.sigmaOffset;
}

struct CurvaturePixel {
    CurvatureRgb rgb {};
    std::array<double, curvaturePointCount> alpha {};
    bool earlyStop = false;
};

CurvaturePixel compositeCurvaturePixel(const CurvatureScene &scene, int x, int y) {
    // The entire fixture is one tile. Its visible points are already depth sorted.
    CurvaturePixel pixel;
    double transmittance = 1;
    for (int point = 0; point < curvaturePointCount; ++point) {
        const auto &splat = scene[point];
        if (splat.depth <= 0.01) continue;
        const double sigma = curvatureSigma(splat, x, y);
        if (sigma < 0 || sigma >= 5.55) continue;
        const double alpha = std::min(0.999, splat.opacity * std::exp(-sigma));
        if (alpha < 1.0 / 255.0) continue;
        const double next = transmittance * (1 - alpha);
        if (next <= 1e-4) {
            pixel.earlyStop = true;
            break;
        }
        pixel.alpha[point] = alpha;
        for (int c = 0; c < 3; ++c) {
            const double color = std::max(splat.rawColor[c] + 0.5, 0.0) + splat.colorOffset[c];
            pixel.rgb[c] += color * alpha * transmittance;
        }
        transmittance = next;
    }
    for (int c = 0; c < 3; ++c) {
        pixel.rgb[c] = std::clamp(pixel.rgb[c] + transmittance * curvatureBackground[c], 0.0, 1.0);
    }
    return pixel;
}

// Differentiate the compositing recurrence in its forward direction. The GPU
// instead reconstructs the conditional color behind each splat during backward.
CurvatureRgb curvatureCompositeDerivative(
    const CurvatureScene &scene, const CurvaturePixel &pixel,
    int affected, double alphaDerivative, const CurvatureRgb &colorDerivative
) {
    CurvatureRgb derivative {};
    double transmittance = 1;
    double transmittanceDerivative = 0;
    for (int point = 0; point < curvaturePointCount; ++point) {
        const double alpha = pixel.alpha[point];
        const bool changed = point == affected && alpha > 0;
        const double dAlpha = changed ? alphaDerivative : 0;
        const double dWeight = transmittance * dAlpha + alpha * transmittanceDerivative;
        for (int c = 0; c < 3; ++c) {
            derivative[c] += std::max(scene[point].rawColor[c] + 0.5, 0.0) * dWeight;
            if (changed) derivative[c] += transmittance * alpha * colorDerivative[c];
        }
        transmittanceDerivative = (1 - alpha) * transmittanceDerivative - transmittance * dAlpha;
        transmittance *= 1 - alpha;
    }
    for (int c = 0; c < 3; ++c) {
        derivative[c] = pixel.rgb[c] > 0 && pixel.rgb[c] < 1
            ? derivative[c] + transmittanceDerivative * curvatureBackground[c] : 0;
    }
    return derivative;
}

enum CurvatureParameter {
    curvatureMean = 0,
    curvatureScale = 3,
    curvatureQuaternion = 6,
    curvatureLogit = 10,
    curvatureLinearOpacity,
    curvatureSigmaOffset,
    curvatureColor,
    curvatureProjectedMean = curvatureColor + 3,
    curvatureConic = curvatureProjectedMean + 2,
    curvatureCoefficients = curvatureConic + 3,
    curvatureParameterCount = curvatureCoefficients + curvatureShWidth,
};

CurvatureProjectedSplat perturbCurvatureSplat(
    CurvatureSplat splat, int parameter, double step, float cx, float cy
) {
    const auto colorPosition = splat.mean;
    if (parameter < curvatureScale) splat.mean[parameter - curvatureMean] += step;
    else if (parameter < curvatureQuaternion) splat.logScale[parameter - curvatureScale] += step;
    else if (parameter < curvatureLogit) splat.quaternion[parameter - curvatureQuaternion] += step;
    else if (parameter == curvatureLogit) splat.logit += step;
    else if (parameter >= curvatureCoefficients) splat.coefficients[parameter - curvatureCoefficients] += step;
    auto projected = projectCurvatureSplat(splat, colorPosition, cx, cy);
    if (projected.depth <= 0.01) return projected;
    if (parameter == curvatureLinearOpacity) projected.opacity += step;
    if (parameter == curvatureSigmaOffset) projected.sigmaOffset = step;
    if (parameter >= curvatureColor && parameter < curvatureProjectedMean) {
        projected.colorOffset[parameter - curvatureColor] = step;
    }
    if (parameter >= curvatureProjectedMean && parameter < curvatureConic) {
        projected.mean[parameter - curvatureProjectedMean] += step;
    }
    if (parameter >= curvatureConic && parameter < curvatureCoefficients) {
        projected.conic[parameter - curvatureConic] += step;
    }
    return projected;
}

using CurvatureJacobians = std::array<CurvatureRgb, curvatureParameterCount>;

struct CurvatureRows {
    std::array<double, curvaturePointCount * curvatureRasterWidth> raster {};
    std::array<double, curvaturePointCount * curvatureGeometryWidth> geometry {};
    std::array<double, curvaturePointCount * curvatureShWidth> sh {};
    std::array<double, curvaturePointCount * 3> projectedMean {};
    std::array<double, curvaturePointCount * 3> conic {};
};

void accumulateCurvatureRows(
    CurvatureRows &rows, int point, const CurvatureJacobians &jacobian,
    double weight, double dx, double dy
) {
    const auto product = [&](int left, int right) {
        return weight * std::inner_product(
            jacobian[left].begin(), jacobian[left].end(), jacobian[right].begin(), 0.0);
    };
    double *raster = rows.raster.data() + point * curvatureRasterWidth;
    const int colorSlots[] = {0, 15, 16};
    for (int c = 0; c < 3; ++c) raster[colorSlots[c]] += product(curvatureColor + c, curvatureColor + c);
    const double sigmaCurvature = product(curvatureSigmaOffset, curvatureSigmaOffset);
    raster[1] += sigmaCurvature;
    raster[2] += product(curvatureLinearOpacity, curvatureLinearOpacity);
    int word = 3;
    for (int degree = 2; degree <= 4; ++degree) {
        for (int yPower = 0; yPower <= degree; ++yPower) {
            raster[word++] += sigmaCurvature * std::pow(dx, degree - yPower) * std::pow(dy, yPower);
        }
    }

    double *geometry = rows.geometry.data() + point * curvatureGeometryWidth;
    word = 0;
    for (int a = 0; a < 3; ++a) {
        for (int b = a; b < 3; ++b) geometry[word++] += product(a, b);
    }
    for (int p = curvatureScale; p <= curvatureLogit; ++p) geometry[word++] += product(p, p);

    const int xy = curvatureProjectedMean;
    double *mean = rows.projectedMean.data() + point * 3;
    mean[0] += product(xy, xy);
    mean[1] += product(xy, xy + 1);
    mean[2] += product(xy + 1, xy + 1);
    for (int i = 0; i < 3; ++i) {
        rows.conic[point * 3 + i] += product(curvatureConic + i, curvatureConic + i);
    }

    double *sh = rows.sh.data() + point * curvatureShWidth;
    for (int i = 0; i < curvatureShWidth; ++i) {
        sh[i] += product(curvatureCoefficients + i, curvatureCoefficients + i);
    }
}

template <class Candidate, class Reference>
double checkCurvatureGroup(
    const std::string &label, const Reference &reference, const Candidate &candidate,
    int stride, int begin, int end, double referenceScale, double tolerance
) {
    double maximumRelative = 0;
    int worstPoint = 0, worstComponent = begin;
    bool exercised = false;
    for (int point = 0; point < curvaturePointCount; ++point) {
        for (int component = begin; component < end; ++component) {
            const auto index = point * stride + component;
            const double expected = reference[index] * referenceScale;
            exercised |= expected != 0;
            const double actual = candidate[index];
            if (!std::isfinite(actual) || !std::isfinite(expected) || (expected == 0 && actual != 0)) {
                std::ostringstream error;
                error << label << " at point " << point << ", component " << component
                      << " expected " << expected << ", got " << actual;
                throw std::runtime_error(error.str());
            }
            const double relative = expected == 0 ? 0 : std::abs((actual - expected) / expected);
            if (relative > maximumRelative) {
                maximumRelative = relative;
                worstPoint = point;
                worstComponent = component;
            }
        }
    }
    if (!exercised) throw std::runtime_error(label + " fixture has no nonzero terms");
    if (!(maximumRelative < tolerance)) {
        std::ostringstream error;
        error << label << " maximum relative error " << maximumRelative << " at point "
              << worstPoint << ", component " << worstComponent << " (limit " << tolerance << ')';
        throw std::runtime_error(error.str());
    }
    return maximumRelative;
}

template <class Raster, class Geometry, class SH>
void checkCurvature(
    const std::string &label, const CurvatureRows &reference, const Raster &raster,
    const Geometry &geometry, const SH &sh,
    const std::array<double, curvaturePointCount * 3> &projectedMean,
    const std::array<double, curvaturePointCount * 3> &conic,
    double referenceScale, double tolerance
) {
    const auto check = [&](const auto &expected, const auto &actual,
                           int stride, int first, int end, const char *group, double limit = 1.0) {
        const double relative = checkCurvatureGroup(
            label + " " + group, expected, actual, stride, first, end, referenceScale, std::min(tolerance, limit));
        std::cout << " " << group << '=' << relative;
    };
    std::cout << label << " relative_error";
    check(reference.raster, raster, curvatureRasterWidth, 0, 1, "red_curvature");
    check(reference.raster, raster, curvatureRasterWidth, 15, 17, "green_blue_curvature");
    check(reference.raster, raster, curvatureRasterWidth, 1, 2, "sum_sigma", 1e-5);
    check(reference.raster, raster, curvatureRasterWidth, 2, 3, "linear_opacity");
    check(reference.raster, raster, curvatureRasterWidth, 3, 6, "moment_degree2");
    check(reference.raster, raster, curvatureRasterWidth, 6, 10, "moment_degree3");
    check(reference.raster, raster, curvatureRasterWidth, 10, 15, "moment_degree4");
    check(reference.projectedMean, projectedMean, 3, 0, 3, "position_2d");
    check(reference.conic, conic, 3, 0, 3, "conic");
    check(reference.geometry, geometry, curvatureGeometryWidth, 0, 6, "position");
    check(reference.geometry, geometry, curvatureGeometryWidth, 6, 9, "scale");
    check(reference.geometry, geometry, curvatureGeometryWidth, 9, 13, "quaternion");
    check(reference.geometry, geometry, curvatureGeometryWidth, 13, 14, "pulled_logit", 1e-5);
    const char *bands[] = {"sh_degree0", "sh_degree1", "sh_degree2", "sh_degree3"};
    for (int degree = 0; degree <= curvatureShDegree; ++degree) {
        check(reference.sh, sh, curvatureShWidth, 3 * degree * degree,
              3 * (degree + 1) * (degree + 1), bands[degree]);
    }
    std::cout << '\n';
}

void verifyGaussNewtonCurvature(bool cpuOnly = false) {
    std::array<CurvatureSplat, curvaturePointCount> splats {{
        {{0.217f, -0.367f, -1.71f}, {-1.20f, -1.02f, -2.03f}, {1.1f, 0.17f, -0.39f, 0.33f}, 7.19f},
        {{0.270f, -0.359f, -2.01f}, {-0.91f, -1.22f, -1.83f}, {0.8f, 0.39f, 0.21f, -0.3f}, 4.6f},
        {{-0.23f, 0.25f, -2.48f}, {-1.20f, -0.83f, -1.33f}, {1.2f, -0.52f, 0.37f, 0.08f}, 0.66f},
        {{0.39f, -0.18f, -3.05f}, {-1.28f, -0.98f, -1.79f}, {0.62f, 0.31f, -0.25f, 0.40f}, -0.42f},
        {{0.13f, -0.12f, 0.80f}, {-1.39f, -1.09f, -1.79f}, {0.9f, 0.21f, 0.15f, 0.30f}, 0.50f},
    }};
    // The front splat saturates the framebuffer in red and clamps its raw green
    // to zero. The other splats give the masked channels independent coverage.
    const float dc[curvaturePointCount][3] = {
        {3.4f, -2.4f, 0.42f}, {-0.8f, 1.25f, -0.95f}, {0.6f, -0.7f, 0.9f},
        {-0.5f, 0.7f, -1.3f}, {0.3f, 0.2f, 0.5f},
    };
    const auto &firstMean = splats.front().mean;
    const double depth = curvatureCamera[2] - firstMean[2] + 1e-6;
    const float cx = 6.514 - curvatureFx * (firstMean[1] - curvatureCamera[1]) / depth;
    const float cy = 5.516 - curvatureFy * (firstMean[0] - curvatureCamera[0]) / depth;
    CurvatureScene scene;
    for (int point = 0; point < curvaturePointCount; ++point) {
        auto &splat = splats[point];
        for (int c = 0; c < 3; ++c) splat.coefficients[c] = dc[point][c];
        for (int coefficient = 3; coefficient < curvatureShWidth; ++coefficient) {
            splat.coefficients[coefficient] = 0.007f * ((13 * point + 17 * coefficient) % 23 - 11);
        }
        scene[point] = projectCurvatureSplat(splat, splat.mean, cx, cy);
    }

    const auto stepSize = [](int parameter) {
        // SH is linear between the color clamps. A larger step keeps low-energy
        // coefficients above the cancellation floor of two rendered RGB values.
        return parameter >= curvatureCoefficients ? 2e-4 : 2e-6;
    };
    std::array<std::array<CurvatureScene, curvatureParameterCount>, curvaturePointCount> plus, minus;
    for (int point = 0; point < curvaturePointCount; ++point) {
        for (int parameter = 0; parameter < curvatureParameterCount; ++parameter) {
            plus[point][parameter] = minus[point][parameter] = scene;
            const double step = stepSize(parameter);
            plus[point][parameter][point] = perturbCurvatureSplat(splats[point], parameter, step, cx, cy);
            minus[point][parameter][point] = perturbCurvatureSplat(splats[point], parameter, -step, cx, cy);
        }
    }

    std::array<float, 3 * curvaturePixelCount> target;
    CurvatureRows finiteDifference, recurrence, unweighted, unweightedRecurrence;
    int cappedPixels = 0, saturatedPixels = 0, overlappingPixels = 0, earlyStops = 0;
    for (int y = 0; y < curvatureHeight; ++y) {
        for (int x = 0; x < curvatureWidth; ++x) {
            const auto pixel = compositeCurvaturePixel(scene, x, y);
            if (pixel.earlyStop) ++earlyStops;
            if (std::count_if(pixel.alpha.begin(), pixel.alpha.end(), [](double a) { return a > 0; }) >= 2) {
                ++overlappingPixels;
            }
            if (std::find(pixel.alpha.begin(), pixel.alpha.end(), 0.999) != pixel.alpha.end()) ++cappedPixels;
            if (std::find(pixel.rgb.begin(), pixel.rgb.end(), 1.0) != pixel.rgb.end()) ++saturatedPixels;
            double residual2 = 0;
            for (int c = 0; c < 3; ++c) {
                const float desired = 0.07f + 0.02f * ((17 * x + 13 * y + 7 * c) % 41);
                target[(y * curvatureWidth + x) * 3 + c] = desired;
                const double residual = pixel.rgb[c] - desired;
                residual2 += residual * residual;
            }
            // Freeze the IRLS weight at the original rendered RGB for all perturbations.
            const double weight = 1.0 / std::sqrt(residual2 / 3 + 0.01 * 0.01);
            for (int point = 0; point < curvaturePointCount; ++point) {
                CurvatureJacobians fd, analytic;
                const auto &splat = scene[point];
                for (int parameter = 0; parameter < curvatureParameterCount; ++parameter) {
                    const double reciprocalStep = 0.5 / stepSize(parameter);
                    const auto &scenePlus = plus[point][parameter];
                    const auto &sceneMinus = minus[point][parameter];
                    const auto outerPlus = compositeCurvaturePixel(scenePlus, x, y);
                    const auto outerMinus = compositeCurvaturePixel(sceneMinus, x, y);
                    for (int c = 0; c < 3; ++c) {
                        fd[parameter][c] = (outerPlus.rgb[c] - outerMinus.rgb[c]) * reciprocalStep;
                    }
                    const auto &splatPlus = scenePlus[point];
                    const auto &splatMinus = sceneMinus[point];
                    const double alpha = pixel.alpha[point];
                    double alphaDerivative = 0;
                    if (alpha > 0 && alpha < 0.999) {
                        const double pdf = std::exp(-curvatureSigma(splat, x, y));
                        const double dOpacity = parameter == curvatureLogit
                            ? splat.opacity / (1 + std::exp(splats[point].logit))
                            : (splatPlus.opacity - splatMinus.opacity) * reciprocalStep;
                        const double dPower = (curvatureSigma(splatPlus, x, y) -
                                               curvatureSigma(splatMinus, x, y)) * reciprocalStep;
                        alphaDerivative = pdf * (dOpacity - splat.opacity * dPower);
                    }
                    CurvatureRgb colorDerivative {};
                    for (int c = 0; c < 3; ++c) {
                        double difference = splatPlus.colorOffset[c] - splatMinus.colorOffset[c];
                        if (splat.rawColor[c] > -0.5) difference += splatPlus.rawColor[c] - splatMinus.rawColor[c];
                        colorDerivative[c] = difference * reciprocalStep;
                    }
                    analytic[parameter] = curvatureCompositeDerivative(
                        scene, pixel, point, alphaDerivative, colorDerivative);
                }
                const double dx = splat.mean[0] - x;
                const double dy = splat.mean[1] - y;
                accumulateCurvatureRows(finiteDifference, point, fd, weight, dx, dy);
                accumulateCurvatureRows(recurrence, point, analytic, weight, dx, dy);
                accumulateCurvatureRows(unweighted, point, fd, 1, dx, dy);
                accumulateCurvatureRows(unweightedRecurrence, point, analytic, 1, dx, dy);
            }
        }
    }
    if (cappedPixels == 0 || saturatedPixels == 0 || overlappingPixels == 0 || earlyStops == 0 ||
        scene.front().rawColor[1] >= -0.5 || std::abs(scene.front().conic[1]) < 1e-3) {
        throw std::runtime_error("GN fixture lost alpha cap, output saturation, overlap, early stop, raw clamp or ellipse rotation");
    }
    std::cout << "gn_fixture overlapping_pixels=" << overlappingPixels << " capped_alpha_pixels=" << cappedPixels
              << " saturated_rgb_pixels=" << saturatedPixels << " early_stop_pixels=" << earlyStops << '\n';
    checkCurvature("gn_cpu_compositing", finiteDifference, recurrence.raster,
                   recurrence.geometry, recurrence.sh, recurrence.projectedMean,
                   recurrence.conic, 1, 1e-7);
    std::cout << std::flush;

    constexpr float invSampleCount = 1.0f / (curvaturePixelCount * 3);
    constexpr double metalTolerance = 1e-4;
    const char *cases[] = {"pixel_sum", "normalized", "normalized_irls"};
    if (cpuOnly) {
        for (int mode = 0; mode < 3; ++mode) {
            const float weight = mode == 0 ? 1.0f : invSampleCount;
            const CurvatureRows &reference = mode == 2 ? finiteDifference : unweighted;
            const CurvatureRows &analytic = mode == 2 ? recurrence : unweightedRecurrence;
            std::array<float, curvaturePointCount * curvatureRasterWidth> raster {};
            std::array<float, curvaturePointCount * curvatureGeometryWidth> geometry {};
            for (int point = 0; point < curvaturePointCount; ++point) {
                // Round the analytic sum to FP32 before the per-splat logit pullback.
                const int sigmaSlot = point * curvatureRasterWidth + 1;
                const int logitSlot = point * curvatureGeometryWidth + 13;
                raster[sigmaSlot] = static_cast<float>(analytic.raster[sigmaSlot] * weight);
                const float logit = static_cast<float>(splats[point].logit);
                const float z = std::exp(-std::abs(logit));
                const float complement = (logit >= 0.0f ? z : 1.0f) / (1.0f + z);
                geometry[logitSlot] = raster[sigmaSlot] * (complement * complement);
            }
            const std::string label = std::string("gn_cpu_fp32_") + cases[mode];
            const double sigmaError = checkCurvatureGroup(
                label + " sum_sigma", reference.raster, raster, curvatureRasterWidth,
                1, 2, weight, 1e-5);
            const double logitError = checkCurvatureGroup(
                label + " pulled_logit", reference.geometry, geometry, curvatureGeometryWidth,
                13, 14, weight, 1e-5);
            std::cout << label << " relative_error sum_sigma=" << sigmaError
                      << " pulled_logit=" << logitError << '\n';
        }
        std::cout << "gn_curvature_cpu passed\n";
        return;
    }

    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_geometry_adam_fusion_enabled_for_testing(true);
    {
        InputData input;
        input.points.count = curvaturePointCount;
        for (const auto &splat : splats) {
            input.points.xyz.insert(input.points.xyz.end(), splat.mean.begin(), splat.mean.end());
            input.points.rgb.insert(input.points.rgb.end(), 3, 128);
        }
        Camera &camera = input.cameras.emplace_back();
        camera.width = curvatureWidth;
        camera.height = curvatureHeight;
        camera.fx = curvatureFx;
        camera.fy = curvatureFy;
        camera.cx = cx;
        camera.cy = cy;
        const float pose[] = {
            0, -1, 0, curvatureCamera[0], 1, 0, 0, curvatureCamera[1],
            0, 0, 1, curvatureCamera[2], 0, 0, 0, 1,
        };
        std::copy(std::begin(pose), std::end(pose), camera.camToWorld);
        Model model = makeModel(input, 1);
        std::copy(curvatureBackground.begin(), curvatureBackground.end(), model.backgroundColor.data<float>());
        for (int point = 0; point < curvaturePointCount; ++point) {
            const auto &splat = splats[point];
            std::copy(splat.logScale.begin(), splat.logScale.end(), model.scales.data<float>() + 3 * point);
            std::copy(splat.quaternion.begin(), splat.quaternion.end(), model.quats.data<float>() + 4 * point);
            std::copy_n(splat.coefficients.data(), 3, model.featuresDc.data<float>() + 3 * point);
            std::copy_n(splat.coefficients.data() + 3, curvatureShWidth - 3,
                        model.featuresRest.data<float>() + (curvatureShWidth - 3) * point);
            model.opacities.data<float>()[point] = splat.logit;
        }
        auto cameraSetup = model.prepareCam(camera, curvatureShDegree);
        MTensor gt = gpu_empty({curvatureHeight, curvatureWidth, 3}, DType::Float32);
        std::copy(target.begin(), target.end(), gt.data<float>());
        const auto window = createSSIMWindow(11, 1.5f);
        MTensor window2d = gpu_empty({11, 11}, DType::Float32);
        std::copy(window.begin(), window.end(), window2d.data<float>());
        MTensor adamParams[] = {
            model.means, model.scales, model.quats, model.featuresDc, model.featuresRest, model.opacities,
        };
        float stepSizes[Model::N_ADAM_GROUPS] {};
        float bc2Sqrts[Model::N_ADAM_GROUPS];
        std::fill(std::begin(bc2Sqrts), std::end(bc2Sqrts), std::sqrt(1.0f - model.adam_beta2));
        for (int mode = 0; mode < 3; ++mode) {
            const bool normalize = mode != 0;
            const bool irls = mode == 2;
            hyperSplatOptionsForTesting().fisherIRLS = irls;
            auto geometry = gpu_zeros({curvaturePointCount, curvatureGeometryWidth}, DType::Float32);
            auto sh = gpu_zeros({curvaturePointCount, curvatureShWidth}, DType::Float32);
            MsplatFisherStep fisher {};
            fisher.captureGeometry = &geometry;
            fisher.captureSH = &sh;
            fisher.pixelWeight = normalize ? invSampleCount : 1.0f;
            msplat_train_step(
                curvaturePointCount, model.means, model.scales, 1.0f, model.quats,
                camera.cachedViewMat, camera.cachedProjViewMat,
                cameraSetup.fx, cameraSetup.fy, cameraSetup.cx, cameraSetup.cy,
                curvatureHeight, curvatureWidth, cameraSetup.tileBounds, 0.01f,
                cameraSetup.degree, cameraSetup.degreesToUse, cameraSetup.cam_pos,
                model.featuresDc, model.featuresRest, model.opacities, model.backgroundColor, gt,
                window2d, 0.2f, invSampleCount, curvatureShWidth / 3 - 1, Model::N_ADAM_GROUPS,
                adamParams, model.adam_exp_avg, model.adam_exp_avg_sq, stepSizes, bc2Sqrts,
                model.adam_beta1, model.adam_beta2, model.adam_eps,
                model.visCounts, model.xysGradNorm, model.max2DSize, 1.0f / curvatureWidth, false,
                nullptr, nullptr, curvatureShDegree, true, false, nullptr, nullptr, &fisher);
            msplat_commit();
            msplat_gpu_sync();
            const auto stats = msplat_get_raster_stats();
            if (stats.capacity_exceeded || stats.fallback_count != 0 || stats.dropped_intersection_count != 0) {
                throw std::runtime_error("GN fixture failed on the fast raster route");
            }
            std::array<float, curvaturePointCount * curvatureRasterWidth> raster;
            msplat_copy_last_fisher_raster_for_testing(raster.data(), curvaturePointCount);
            std::array<double, curvaturePointCount * 3> projectedMean {}, conic {};
            for (int point = 0; point < curvaturePointCount; ++point) {
                const auto &q = scene[point].conic;
                const float *h = raster.data() + point * curvatureRasterWidth;
                const int i = point * 3;
                projectedMean[i] = q[0] * q[0] * h[3] + 2 * q[0] * q[1] * h[4] + q[1] * q[1] * h[5];
                projectedMean[i + 1] = q[0] * q[1] * h[3] + (q[0] * q[2] + q[1] * q[1]) * h[4] +
                    q[1] * q[2] * h[5];
                projectedMean[i + 2] = q[1] * q[1] * h[3] + 2 * q[1] * q[2] * h[4] + q[2] * q[2] * h[5];
                conic[i] = 0.25 * h[10];
                conic[i + 1] = h[12];
                conic[i + 2] = 0.25 * h[14];
            }
            checkCurvature(std::string("gn_metal_") + cases[mode], irls ? finiteDifference : unweighted,
                           raster, copyTensor(geometry), copyTensor(sh), projectedMean, conic,
                           fisher.pixelWeight, metalTolerance);
        }
    }
    cleanup_msplat_metal();
    hyperSplatOptionsForTesting().fisherIRLS = false;
    std::cout << "gn_curvature_oracle passed\n";
}

using FisherJacobiVector = float __attribute__((ext_vector_type(3)));
using FisherJacobiBasis = std::array<FisherJacobiVector, 3>;

template <int P, int Q, int PQ, int PK, int QK>
void fisherJacobiRotate(FisherJacobiVector &diag, FisherJacobiVector &off, FisherJacobiBasis &basis) {
    const float pivot = off[PQ];
    if (std::abs(pivot) < 1.0e-12f) return;
    const float gap = diag[Q] - diag[P];
    const float twice = 2.0f * pivot;
    const float tangent = twice / (gap + std::copysign(std::sqrt(std::fma(gap, gap, twice * twice)), gap));
    const float cosine = 1.0f / std::sqrt(std::fma(tangent, tangent, 1.0f));
    const float sine = cosine * tangent;
    diag[P] = std::fma(-tangent, pivot, diag[P]);
    diag[Q] = std::fma(tangent, pivot, diag[Q]);
    off[PQ] = 0.0f;
    const float first = off[PK], second = off[QK];
    off[PK] = std::fma(-sine, second, cosine * first);
    off[QK] = std::fma(sine, first, cosine * second);
    const auto p = basis[P], q = basis[Q];
    for (int i = 0; i < 3; ++i) {
        basis[P][i] = std::fma(-sine, q[i], cosine * p[i]);
        basis[Q][i] = std::fma(sine, p[i], cosine * q[i]);
    }
}

void fisherJacobiSweep(FisherJacobiVector &diag, FisherJacobiVector &off, FisherJacobiBasis &basis) {
    fisherJacobiRotate<0, 1, 0, 1, 2>(diag, off, basis);
    fisherJacobiRotate<0, 2, 1, 0, 2>(diag, off, basis);
    fisherJacobiRotate<1, 2, 2, 0, 1>(diag, off, basis);
}

float fisherJacobiDot(FisherJacobiVector a, FisherJacobiVector b) {
    return std::fma(a.x, b.x, std::fma(a.y, b.y, a.z * b.z));
}

float fisherJacobiCompensatedDot(FisherJacobiVector a, FisherJacobiVector b) {
#pragma clang fp reassociate(off)
#pragma clang fp contract(off)
    const FisherJacobiVector product = a * b;
    const float sum01 = product.x + product.y;
    const float part1 = sum01 - product.x;
    const float error01 = (product.x - (sum01 - part1)) + (product.y - part1);
    const float sum = sum01 + product.z;
    const float part2 = sum - sum01;
    const float errorSum = (sum01 - (sum - part2)) + (product.z - part2);
    const float productX = std::fma(a.x, b.x, -product.x);
    const float productY = std::fma(a.y, b.y, -product.y);
    const float productZ = std::fma(a.z, b.z, -product.z);
    return sum + (error01 + errorSum + (productX + productY + productZ));
}

// CPU counterpart to fisher_position_inverse_sqrt in msplat_metal.metal.
FisherJacobiVector fisherJacobiInverseSqrt(
    FisherJacobiVector gradient, FisherJacobiVector diag, FisherJacobiVector off,
    float pixelWeight, float damping, float epsilon
) {
    const FisherJacobiVector magnitude {std::abs(off.x), std::abs(off.y), std::abs(off.z)};
    const int order = magnitude.x >= magnitude.y
        ? (magnitude.x >= magnitude.z ? 0 : 2)
        : (magnitude.y >= magnitude.z ? 1 : 2);
    if (order == 1) {
        diag = diag.xzy;
        off = off.yxz;
        gradient = gradient.xzy;
    } else if (order == 2) {
        diag = diag.yzx;
        off = off.zxy;
        gradient = gradient.yzx;
    }
    const float peak = std::max(diag.x, std::max(diag.y, diag.z));
    if (!(peak > 0.0f) || !std::isfinite(peak)) return {};
    int exponent = 0;
    std::frexp(peak, &exponent);
    const float scale = std::ldexp(1.0f, std::max(exponent - 1, -126));
    diag /= scale;
    off /= scale;
    const float shift = damping * ((diag.x + diag.y + diag.z) * (1.0f / 3.0f));
    const FisherJacobiBasis original {
        FisherJacobiVector {diag.x, off.x, off.y}, {off.x, diag.y, off.z}, {off.y, off.z, diag.z}
    };
    FisherJacobiBasis basis {FisherJacobiVector {1.0f, 0.0f, 0.0f}, {0.0f, 1.0f, 0.0f}, {0.0f, 0.0f, 1.0f}};
    fisherJacobiSweep(diag, off, basis);
    fisherJacobiSweep(diag, off, basis);
    const bool illConditioned = std::min(diag.x, std::min(diag.y, diag.z)) <
        0.0625f * std::max(diag.x, std::max(diag.y, diag.z));
    if (illConditioned) {
        FisherJacobiBasis h {};
        for (int i = 0; i < 3; ++i) {
            h[i] = {fisherJacobiCompensatedDot(original[0], basis[i]),
                    fisherJacobiCompensatedDot(original[1], basis[i]), fisherJacobiCompensatedDot(original[2], basis[i])};
            diag[i] = fisherJacobiDot(basis[i], h[i]);
        }
        off = {
            diag.x < diag.y ? fisherJacobiDot(basis[1], h[0]) : fisherJacobiDot(basis[0], h[1]),
            diag.x < diag.z ? fisherJacobiDot(basis[2], h[0]) : fisherJacobiDot(basis[0], h[2]),
            diag.y < diag.z ? fisherJacobiDot(basis[2], h[1]) : fisherJacobiDot(basis[1], h[2])
        };
    }
    fisherJacobiSweep(diag, off, basis);
    const auto dot = illConditioned ? fisherJacobiCompensatedDot : fisherJacobiDot;
    const FisherJacobiVector projections {dot(basis[0], gradient), dot(basis[1], gradient), dot(basis[2], gradient)};
    FisherJacobiVector corrected = projections;
    if (illConditioned) {
        const float peakEigenvalue = std::max(diag.x, std::max(diag.y, diag.z));
        const float smallProjection = 0.03f * std::sqrt(fisherJacobiDot(gradient, gradient));
        for (int i = 0; i < 3; ++i) {
            if (diag[i] >= 0.1f * peakEigenvalue || std::abs(projections[i]) >= smallProjection) continue;
            FisherJacobiVector residual;
            for (int row = 0; row < 3; ++row) {
                residual[row] = std::fma(-diag[i], basis[i][row], fisherJacobiCompensatedDot(original[row], basis[i]));
            }
            for (int k = 0; k < 3; ++k) {
                const float gap = diag[i] - diag[k];
                if (std::abs(gap) >= 0.001f * peakEigenvalue) {
                    corrected[i] = std::fma(fisherJacobiDot(basis[k], residual) / gap, projections[k], corrected[i]);
                }
            }
        }
    }
    FisherJacobiVector coefficients, result;
    for (int i = 0; i < 3; ++i) {
        const float eigenvalue = std::fma(std::max(diag[i], 0.0f) + shift, scale * pixelWeight, epsilon * epsilon);
        coefficients[i] = (1.0f / std::sqrt(eigenvalue)) * corrected[i];
    }
    for (int i = 0; i < 3; ++i) {
        result[i] = dot({basis[0][i], basis[1][i], basis[2][i]}, coefficients);
    }
    return order == 1 ? result.xzy : (order == 2 ? result.zxy : result);
}

void verifyFisherJacobiInverseSqrt() {
    constexpr float damping = 1e-4f, epsilon = 1e-8f;
    constexpr int trials = 12500;
    constexpr float pixelWeights[] = {1.0f / (3 * 1920 * 1080), 1.0f / (3 * 1024 * 768), 1.0f / (3 * 4096 * 3072)};
    constexpr const char *labels[] = {"random", "anisotropic", "near-singular", "two-weak-directions"};
    std::mt19937 sampler(42);
    std::uniform_real_distribution<double> unit(0.0, 1.0);
    for (int group = 0; group < 4; ++group) {
        double worstError = 0.0, leastCondition = std::numeric_limits<double>::infinity(), mostCondition = 0.0;
        int worstTrial = 0;
        for (int trial = 0; trial < trials; ++trial) {
            const double spectra[][3] = {
                {1.0, 0.25 + 0.5 * unit(sampler), 0.1 + 0.15 * unit(sampler)},
                {1.0, 0.03, 1e-4}, {1.0, 0.2, 1e-7}, {1.0, 3e-7, 1e-7},
            };
            const auto &spectrum = spectra[group];
            const double quaternion[] = {
                2 * unit(sampler) - 1, 2 * unit(sampler) - 1, 2 * unit(sampler) - 1, 2 * unit(sampler) - 1,
            };
            double rotation[9];
            quaternionRotation(quaternion, rotation);
            const float pixelWeight = pixelWeights[trial % 3];
            const double scale = std::pow(10.0, -9.5 + 15.5 * unit(sampler));
            float h[3][3] {};
            for (int i = 0; i < 3; ++i) {
                for (int j = i; j < 3; ++j) {
                    double entry = 0.0;
                    for (int k = 0; k < 3; ++k) {
                        entry += rotation[k * 3 + i] * spectrum[k] * rotation[k * 3 + j];
                    }
                    h[i][j] = h[j][i] = static_cast<float>(entry * scale);
                }
            }
            const FisherJacobiVector diag {h[0][0], h[1][1], h[2][2]}, off {h[0][1], h[0][2], h[1][2]};
            const FisherJacobiVector x {
                static_cast<float>(2 * unit(sampler) - 1), static_cast<float>(2 * unit(sampler) - 1),
                static_cast<float>(2 * unit(sampler) - 1)
            };
            const double shift = double(damping) * double(pixelWeight) * (double(diag.x) + diag.y + diag.z) / 3.0 +
                double(epsilon) * epsilon;
            const double condition = (scale * pixelWeight + shift) / (spectrum[2] * scale * pixelWeight + shift);
            leastCondition = std::min(leastCondition, condition);
            mostCondition = std::max(mostCondition, condition);

            // Solve the same regularized matrix by double-precision Cholesky.
            double lower[3][3] {};
            for (int i = 0; i < 3; ++i) {
                for (int j = 0; j <= i; ++j) {
                    double pivot = double(pixelWeight) * h[i][j] + (i == j ? shift : 0.0);
                    for (int k = 0; k < j; ++k) pivot -= lower[i][k] * lower[j][k];
                    lower[i][j] = i == j ? std::sqrt(pivot) : pivot / lower[j][j];
                }
            }
            double reference[3] {};
            for (int i = 0; i < 3; ++i) {
                double value = x[i];
                for (int j = 0; j < i; ++j) value -= lower[i][j] * reference[j];
                reference[i] = value / lower[i][i];
            }
            for (int i = 2; i >= 0; --i) {
                double value = reference[i];
                for (int j = i + 1; j < 3; ++j) value -= lower[j][i] * reference[j];
                reference[i] = value / lower[i][i];
            }
            const auto first = fisherJacobiInverseSqrt(x, diag, off, pixelWeight, damping, epsilon);
            const auto actual = fisherJacobiInverseSqrt(first, diag, off, pixelWeight, damping, epsilon);
            double error2 = 0.0, reference2 = 0.0;
            for (int i = 0; i < 3; ++i) {
                const double error = actual[i] - reference[i];
                error2 += error * error;
                reference2 += reference[i] * reference[i];
            }
            const double error = std::sqrt(error2 / reference2);
            if (!std::isfinite(error)) throw std::runtime_error("Fisher Jacobi produced a nonfinite relative error");
            if (error > worstError) {
                worstError = error;
                worstTrial = trial;
            }
        }
        std::cout << "fisher_jacobi_" << labels[group] << " trials=" << trials
                  << " approx_condition=[" << leastCondition << ", " << mostCondition << "]"
                  << " max_relative_error=" << worstError << " (trial " << worstTrial << ")\n";
        if (!(worstError < 1e-5)) {
            throw std::runtime_error(std::string("Fisher Jacobi relative error exceeded 1e-5 for ") + labels[group]);
        }
    }
}

InputData makeHyperFixture(bool overflow);

std::array<double, 3> cov3OracleDirection(
    const double *moment, const double *first, double bc2, double damping, double epsilon
) {
    double matrix[3][3] = {
        {moment[0], moment[1], moment[2]},
        {moment[1], moment[3], moment[4]},
        {moment[2], moment[4], moment[5]}
    };
    double basis[3][3] = {{1.0, 0.0, 0.0}, {0.0, 1.0, 0.0}, {0.0, 0.0, 1.0}};
    for (int sweep = 0; sweep < 8; ++sweep) {
        for (int p = 0; p < 2; ++p) {
            for (int q = p + 1; q < 3; ++q) {
                const double pivot = matrix[p][q];
                if (std::abs(pivot) < 1e-30) continue;
                const double angle = 0.5 * std::atan2(2.0 * pivot, matrix[q][q] - matrix[p][p]);
                const double c = std::cos(angle), s = std::sin(angle);
                const double a = matrix[p][p], d = matrix[q][q];
                matrix[p][p] = c * c * a - 2.0 * c * s * pivot + s * s * d;
                matrix[q][q] = s * s * a + 2.0 * c * s * pivot + c * c * d;
                matrix[p][q] = matrix[q][p] = 0.0;
                for (int k = 0; k < 3; ++k) {
                    if (k != p && k != q) {
                        const double left = matrix[k][p], right = matrix[k][q];
                        matrix[k][p] = matrix[p][k] = c * left - s * right;
                        matrix[k][q] = matrix[q][k] = s * left + c * right;
                    }
                    const double left = basis[k][p], right = basis[k][q];
                    basis[k][p] = c * left - s * right;
                    basis[k][q] = s * left + c * right;
                }
            }
        }
    }
    const double shift = damping * (moment[0] + moment[3] + moment[5]) / (3.0 * bc2) + epsilon * epsilon;
    std::array<double, 3> direction {};
    for (int k = 0; k < 3; ++k) {
        double projection = 0.0;
        for (int c = 0; c < 3; ++c) projection += basis[c][k] * first[c];
        const double coefficient = projection / std::sqrt(matrix[k][k] / bc2 + shift);
        for (int c = 0; c < 3; ++c) direction[c] += basis[c][k] * coefficient;
    }
    return direction;
}

void verifyCov3DCState(Model &model, const InputData &input) {
    auto &options = hyperSplatOptionsForTesting();
    const int n = model.num_active;
    const auto moments = copyTensor(model.fisherDcMoments);
    for (int i = 0; i < n; ++i) model.featuresDc.data<float>()[3 * i] = float(i);
    const auto colors = copyTensor(model.featuresDc);
    std::fill_n(model.means.data<float>(), 3, 1e6f);
    std::fill_n(model.means.data<float>() + 3 * (n - 1), 3, -1e6f);
    model.reorderMorton();
    if (!model.mortonTieRank.defined()) throw std::runtime_error("Cov3 DC fixture did not reorder");
    for (int row = 0; row < n; ++row) {
        const int source = model.mortonTieRank.data<int32_t>()[row];
        if (source < 0 || source >= n ||
            !std::equal(colors.begin() + 3 * source, colors.begin() + 3 * source + 3,
                        model.featuresDc.data<float>() + 3 * row) ||
            !std::equal(moments.begin() + 6 * source, moments.begin() + 6 * source + 6,
                        model.fisherDcMoments.data<float>() + 6 * row)) {
            throw std::runtime_error("Morton reorder detached the SH DC coefficients or covariance");
        }
    }

    const TemporaryCheckpoint checkpoint("easysplat-cov3-dc.XXXXXX");
    const auto path = checkpoint.path().string();
    model.saveCheckpoint(path, model.adam_step_count);
    options.fisherCov3DC = false;
    {
        Model incompatible = makeModel(input, model.shDegreeInterval);
        bool rejected = false;
        try {
            incompatible.loadCheckpoint(path);
        } catch (const std::runtime_error &e) {
            if (std::string(e.what()).find("policy") == std::string::npos) throw;
            rejected = true;
        }
        if (!rejected) throw std::runtime_error("Checkpoint accepted a different SH DC optimizer");
    }
    options.fisherCov3DC = true;
    Model resumed = makeModel(input, model.shDegreeInterval);
    if (resumed.loadCheckpoint(path) != model.adam_step_count ||
        copyTensor(resumed.featuresDc) != copyTensor(model.featuresDc) ||
        copyTensor(resumed.fisherDcMoments) != copyTensor(model.fisherDcMoments)) {
        throw std::runtime_error("Checkpoint changed SH DC coefficients or covariance");
    }
    resumed.ensureCapacity(resumed.buf_capacity + 1);
    if (resumed.fisherDcMomentsBuffer.size(0) != resumed.buf_capacity ||
        resumed.fisherDcMomentsBuffer.data_ptr() != resumed.fisherDcMoments.data_ptr() ||
        copyTensor(resumed.fisherDcMoments) != copyTensor(model.fisherDcMoments)) {
        throw std::runtime_error("Capacity growth detached or changed SH DC covariance");
    }
    // Dirty the unused backing rows so zero-initialized allocation cannot hide missing newborn resets.
    auto *buffer = resumed.fisherDcMomentsBuffer.data<float>();
    std::fill(buffer + 6 * n, buffer + resumed.fisherDcMomentsBuffer.numel(), 42.0f);
    primeForDensification(resumed);
    setUniformOpacity(resumed, 0.4f);
    std::fill_n(resumed.xysGradNorm.data<float>(), n, 0.0f);
    resumed.xysGradNorm.data<float>()[1] = resumed.xysGradNorm.data<float>()[2] = 1.0f;
    std::fill_n(resumed.scales.data<float>(), 3 * n, std::log(0.004f));
    std::fill_n(resumed.scales.data<float>() + 6, 3, std::log(0.05f));
    resumed.opacities.data<float>()[0] = -20.0f;
    resumed.afterTrain(600); // Cull row 0, duplicate row 1, and split row 2 into two children.
    const int survivors = resumed.densify_keep_prefix.data<int32_t>()[n - 1];
    if (survivors != n - 2 || resumed.num_active != survivors + 3) {
        throw std::runtime_error("Cov3 DC fixture missed the requested survivor and newborn rows");
    }
    int splits = 0, duplicates = 0;
    for (int row = 0; row < resumed.num_active; ++row) {
        const int source = int(resumed.featuresDc.data<float>()[3 * row]);
        if (source < 0 || source >= n) throw std::runtime_error("Corrupt densified SH DC row");
        const bool newborn = row >= survivors;
        if (newborn) {
            splits += source == int(model.featuresDc.data<float>()[6]);
            duplicates += source == int(model.featuresDc.data<float>()[3]);
        }
        for (int word = 0; word < 6; ++word) {
            const float expected = newborn ? 0.0f : moments[6 * source + word];
            if (resumed.fisherDcMoments.data<float>()[6 * row + word] != expected) {
                throw std::runtime_error("Densification lost survivor or newborn SH DC covariance");
            }
        }
    }
    if (splits != 2 || duplicates != 1) throw std::runtime_error("Unexpected SH DC child lineage");
}

void verifyFisherCov3DC() {
    auto &options = hyperSplatOptionsForTesting();
    const auto savedOptions = options;
    constexpr int trainStep = 4;
    constexpr float damping = 0.012f, beta2 = 0.82f, dcRate = 0.34f;
    const auto setup = [&](Model &model) {
        setUniformOpacity(model, 0.24f);
        model.means.data<float>()[2] = 2.0f; // Behind the camera, with nonzero optimizer history.
        std::fill_n(model.scales.data<float>(), model.scales.numel(), std::log(0.08f));
        for (int row = 0; row < model.num_active; ++row) {
            const float identity[] = {1, 0, 0, 0};
            std::copy_n(identity, 4, model.quats.data<float>() + 4 * row);
        }
        model.rewindTrainingCounters(trainStep - 1);
        model.adam_lr[3] = dcRate;
    };
    for (bool tiled : {false, true}) {
        options = HyperSplatOptions::legacyBaseline();
        options.shAdamTiled = tiled;
        options.fastShSchedule = tiled;
        options.fisherOpt = true;
        options.fisherMode = FisherMode::Cov3;
        options.fisherBeta2 = beta2;
        options.fisherDamp = damping;
        InputData input = makeHyperFixture(false);
        Model adam = makeModel(input, trainStep);
        setup(adam);
        enqueueStep(adam, input.cameras.front(), trainStep, 0);
        msplat_gpu_sync();
        auto route = msplat_last_fisher_routing_for_testing();
        if (adam.fisherDcMoments.defined() || adam.fisherDcMomentsBuffer.defined() ||
            route.cov3DcScalarDispatches || route.cov3DcTiledDispatches) {
            throw std::runtime_error("Opting out of Cov3 DC still allocated or dispatched it");
        }
        const auto adamRest = copyTensor(adam.featuresRest);
        if (std::none_of(adamRest.begin(), adamRest.end(), [](float value) { return value != 0.0f; }) ||
            adam.num_active != 65 || adam.radii.data<int>()[0] > 0 || adam.radii.data<int>()[64] <= 0) {
            throw std::runtime_error("Cov3 DC fixture missed SH-rest Adam, the culled row, or the partial tile");
        }

        options.fisherCov3DC = true;
        Model model = makeModel(input, trainStep);
        setup(model);
        const int n = model.num_active;
        if (!model.fisherDcMoments.defined() || model.fisherDcMoments.shape() != std::vector<int64_t>{n, 6}) {
            throw std::runtime_error("Cov3 DC requires six covariance words per splat");
        }
        const auto initial = copyTensor(model.featuresDc);
        constexpr float unusedSecond = 0.037f;
        std::fill_n(model.adam_exp_avg_sq[3].data<float>(), 3 * n, unusedSecond);
        for (int row = 0; row < n; ++row) {
            const float scale = 1e-4f * (1.0f + float(row) / n);
            const float first[] = {0.9f, -0.6f, 0.75f};
            const float covariance[] = {0.3f, 0.06f, -0.04f, 0.52f, 0.08f, 0.85f};
            for (int c = 0; c < 3; ++c) model.adam_exp_avg[3].data<float>()[3 * row + c] = first[c] * scale;
            for (int k = 0; k < 6; ++k) model.fisherDcMoments.data<float>()[6 * row + k] = covariance[k] * scale * scale;
        }
        const auto first = copyTensor(model.adam_exp_avg[3]);
        const auto covariance = copyTensor(model.fisherDcMoments);
        enqueueStep(model, input.cameras.front(), trainStep, 0);
        msplat_gpu_sync();
        route = msplat_last_fisher_routing_for_testing();
        if (route.cov3DcScalarDispatches != unsigned(!tiled) || route.cov3DcTiledDispatches != unsigned(tiled) ||
            !std::equal(adam.radii.data<int>(), adam.radii.data<int>() + n, model.radii.data<int>())) {
            throw std::runtime_error("Cov3 DC used the wrong training route or visibility");
        }
        requireNear("cov3_dc_sh_rest", adamRest, copyTensor(model.featuresRest), 1e-7f, 1e-5f);
        requireNear("cov3_dc_sh_rest_first", copyTensor(adam.adam_exp_avg[4]), copyTensor(model.adam_exp_avg[4]), 1e-8f, 1e-5f);
        requireNear("cov3_dc_sh_rest_second", copyTensor(adam.adam_exp_avg_sq[4]), copyTensor(model.adam_exp_avg_sq[4]), 1e-12f, 1e-5f);

        // Read the DC gradient from this dispatch, before any optimizer math.
        const int pixels = model.lastWidth * model.lastHeight;
        std::vector<float> rgb(3 * pixels), alpha(pixels), position(3 * n), gradient(3 * n), opacity(n);
        msplat_copy_last_raster_debug(rgb.data(), alpha.data(), pixels, position.data(), gradient.data(), opacity.data(), n);
        if (std::none_of(gradient.begin(), gradient.end(), [](float g) { return std::abs(g) > 1e-5f; })) {
            throw std::runtime_error("Cov3 DC fixture produced no measurable DC gradient");
        }
        const double beta1 = model.adam_beta1;
        const double bc2 = 1.0 - std::pow(double(beta2), trainStep);
        const double rate = dcRate / (1.0 - std::pow(beta1, trainStep));
        double maxError = 0;
        for (int row = 0; row < n; ++row) {
            const bool visible = model.radii.data<int>()[row] > 0;
            const float *g = gradient.data() + 3 * row;
            const auto checkMoment = [&](double actual, double expected, double scale) {
                if (!(std::abs(actual - expected) <= (visible ? 1e-5 * scale : 0.0))) {
                    throw std::runtime_error("SH DC first moment or covariance differs from its FP64 reference");
                }
            };
            double m[3], h[6];
            int k = 0;
            for (int c = 0; c < 3; ++c) {
                const int i = 3 * row + c;
                m[c] = visible ? beta1 * first[i] + (1.0 - beta1) * g[c] : first[i];
                checkMoment(model.adam_exp_avg[3].data<float>()[i], m[c], std::max(std::abs(first[i]), std::abs(g[c])));
                if (model.adam_exp_avg_sq[3].data<float>()[i] != unusedSecond) {
                    throw std::runtime_error("Cov3 DC updated the unused Adam second moment");
                }
                for (int other = c; other < 3; ++other, ++k) {
                    const double previous = covariance[6 * row + k];
                    const double outer = double(g[c]) * g[other];
                    h[k] = visible ? beta2 * previous + (1.0 - beta2) * outer : previous;
                    checkMoment(model.fisherDcMoments.data<float>()[6 * row + k], h[k],
                                std::max(std::abs(previous), std::abs(outer)));
                }
            }
            const auto direction = cov3OracleDirection(h, m, bc2, damping, model.adam_eps);
            double error = 0.0;
            for (int c = 0; c < 3; ++c) {
                const int i = 3 * row + c;
                const double expected = visible ? initial[i] - rate * direction[c] : initial[i];
                error = std::hypot(error, model.featuresDc.data<float>()[i] - expected);
            }
            const double length = rate * std::hypot(direction[0], direction[1], direction[2]);
            const double relativeError = visible ? error / length : error;
            if (!(visible ? relativeError < 1e-5 : error == 0.0)) {
                throw std::runtime_error("SH DC displacement differs from its FP64 reference");
            }
            maxError = std::max(maxError, relativeError);
        }
        if (tiled) verifyCov3DCState(model, input);
        std::cout << "fisher_cov3_dc layout=" << (tiled ? "tiled" : "scalar")
                  << " max_relative_displacement_error=" << maxError << " passed\n";
    }
    cleanup_msplat_metal();
    options = savedOptions;
}

void verifyFisherCov3() {
    constexpr float beta1 = 0.9f;
    constexpr float beta2 = 0.999f;
    constexpr float epsilon = 1e-8f;
    constexpr float rate = 0.016f;
    const auto correction = [](float beta, int step) { return 1.0f - std::pow(beta, step); };
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    double maxAdamError = 0.0;
    double maxEpsilonError = 0.0;
    double rotationError = 0.0;
    {
        MTensor means = gpu_zeros({2, 3}, DType::Float32);
        MTensor first = gpu_zeros({2, 3}, DType::Float32);
        MTensor moments = gpu_zeros({2, 7}, DType::Float32);
        MTensor gradient = gpu_zeros({2, 3}, DType::Float32);
        MTensor scales = gpu_zeros({2, 3}, DType::Float32);
        float expectedMeans[] = {0.1f, 0.2f, -0.15f, 0.0f, 0.0f, 0.0f};
        float expectedFirst[] = {0.016f, -0.004f, 0.06f, 3e-10f, -2e-11f, 1.2e-10f};
        float expectedSecond[] = {0.026f, 0.052f, 0.087f, 2e-21f, 7e-21f, 12e-21f};
        constexpr int diagonalSlots[] = {0, 3, 5};
        std::copy(std::begin(expectedMeans), std::end(expectedMeans), means.data<float>());
        std::copy(std::begin(expectedFirst), std::end(expectedFirst), first.data<float>());
        for (int i = 0; i < 6; ++i) {
            moments.data<float>()[7 * (i / 3) + diagonalSlots[i % 3]] = expectedSecond[i];
        }
        for (int step = 5; step <= 10; ++step) {
            const float bc2 = correction(beta2, step);
            const float stepSize = rate / correction(beta1, step);
            const int axis = (step - 5) % 3;
            gradient.zero();
            gradient.data<float>()[axis] = step % 2 ? -0.48f : 0.36f;
            gradient.data<float>()[3 + axis] = step % 2 ? 6e-10f : -2e-10f;
            msplat_cov3_update_for_testing(means, first, moments, gradient, scales,
                                           beta1, beta2, bc2, 0.0f, epsilon, stepSize);
            for (int i = 0; i < 6; ++i) {
                const float g = gradient.data<float>()[i];
                expectedFirst[i] = std::fma(beta1, expectedFirst[i], (1.0f - beta1) * g);
                expectedSecond[i] = std::fma(beta2, expectedSecond[i], (1.0f - beta2) * g * g);
                const float denominator = i < 3 ? std::sqrt(expectedSecond[i] / bc2) + epsilon :
                    std::sqrt(expectedSecond[i] / bc2 + epsilon * epsilon);
                expectedMeans[i] -= stepSize * expectedFirst[i] / denominator;
                const float actual = means.data<float>()[i];
                const float actualFirst = first.data<float>()[i];
                const float actualSecond = moments.data<float>()[7 * (i / 3) + diagonalSlots[i % 3]];
                if (!std::isfinite(actual) ||
                    !(std::abs(actualFirst - expectedFirst[i]) <= 1e-5f * std::abs(expectedFirst[i])) ||
                    !(std::abs(actualSecond - expectedSecond[i]) <= 1e-5f * expectedSecond[i])) {
                    throw std::runtime_error("Cov3 Metal diagonal case changed Adam moment updates");
                }
                const double error = std::abs(actual - expectedMeans[i]);
                double &maximum = i < 3 ? maxAdamError : maxEpsilonError;
                maximum = std::max(maximum, error);
            }
        }
        if (maxAdamError > 1e-6 || maxEpsilonError > 1e-6) {
            throw std::runtime_error("Cov3 Metal diagonal update differed from Adam");
        }

        // Rotate both the incoming gradient and existing optimizer state into a new basis.
        const double q[] = {0.77, 0.20, -0.45, 0.38};
        double rotation[9];
        quaternionRotation(q, rotation);
        const auto rotate = [&](const float *v, int row) {
            return rotation[row] * v[0] + rotation[3 + row] * v[1] + rotation[6 + row] * v[2];
        };
        const float initialFirst[] = {0.20f, -0.40f, 0.30f};
        const float g[] = {-0.90f, 0.10f, 0.70f};
        const float covariance[3][3] = {{0.26f, 0.07f, -0.03f},
                                         {0.07f, 0.52f, 0.08f},
                                         {-0.03f, 0.08f, 0.87f}};
        means.zero();
        moments.zero();
        int word = 0;
        for (int row = 0; row < 3; ++row) {
            first.data<float>()[row] = initialFirst[row];
            first.data<float>()[3 + row] = rotate(initialFirst, row);
            gradient.data<float>()[row] = g[row];
            gradient.data<float>()[3 + row] = rotate(g, row);
            for (int col = row; col < 3; ++col) {
                double rotated = 0.0;
                for (int i = 0; i < 3; ++i) {
                    for (int j = 0; j < 3; ++j) {
                        rotated += rotation[3 * i + row] * covariance[i][j] * rotation[3 * j + col];
                    }
                }
                moments.data<float>()[word] = covariance[row][col];
                moments.data<float>()[7 + word] = static_cast<float>(rotated);
                ++word;
            }
        }
        msplat_cov3_update_for_testing(means, first, moments, gradient, scales, beta1, beta2,
                                       correction(beta2, 100), 0.03f, epsilon,
                                       rate / correction(beta1, 100));
        double errorSq = 0.0, changeSq = 0.0;
        for (int i = 0; i < 3; ++i) {
            const double expected = rotate(means.data<float>(), i);
            const double error = means.data<float>()[3 + i] - expected;
            errorSq += error * error;
            changeSq += expected * expected;
        }
        rotationError = std::sqrt(errorSq / changeSq);
        if (!(changeSq > 1e-8 && rotationError <= 1e-5)) {
            throw std::runtime_error("Cov3 Metal SO(3) relative displacement error exceeded 1e-5");
        }
        const auto raster = msplat_get_raster_stats();
        if (raster.latest_intersection_count || raster.allocation_bytes) {
            throw std::runtime_error("Cov3 optimizer oracle used raster resources");
        }
    }
    std::cout << "fisher_cov3_optimizer adam_max_abs_error=" << maxAdamError
              << " epsilon_max_abs_error=" << maxEpsilonError
              << " so3_relative_error=" << rotationError << " raster_bytes=0 passed\n" << std::flush;

    auto &options = hyperSplatOptionsForTesting();
    const auto savedOptions = options;
    options.fisherOpt = true;
    options.fisherMode = FisherMode::Cov3;
    options.fisherBeta2 = beta2;
    options.fisherDamp = 0.0f;
    msplat_set_geometry_adam_fusion_enabled_for_testing(true);
    {
        InputData input = makeHyperFixture(false);
        Model model = makeModel(input);
        setUniformOpacity(model, 0.24f);
        std::fill_n(model.scales.data<float>(), model.scales.numel(), std::log(0.08f));
        const auto before = copyTensor(model.means);
        enqueueStep(model, input.cameras.front(), 1, 0);
        msplat_gpu_sync();
        const auto route = msplat_last_fisher_routing_for_testing();
        const auto after = copyTensor(model.means);
        if (route.lossGradientChannels != 3 || route.rasterFisherWords != 0 ||
            route.optimizerMode != 4 || route.refreshCurvature || route.maskedLossGradient ||
            route.fisherGeometryDispatches != 1 || route.fisherSHDispatches != 0 ||
            model.fisherUpdateCount != 0 || after == before ||
            !std::all_of(after.begin(), after.end(), [](float value) { return std::isfinite(value); })) {
            throw std::runtime_error("Production Cov3 did not update means through Metal without raster curvature");
        }
    }
    cleanup_msplat_metal();
    options = savedOptions;
    verifyFisherCov3DC();
    std::cout << "fisher_cov3_oracle train_raster_fisher_words=0 passed\n";
}

void verifyFisherSmoke(const std::string &dataset) {
    constexpr int steps = 500;
    constexpr int sampleEvery = HyperSplatOptions::lossSyncBatch;
    constexpr std::uint64_t seed = 42;
    constexpr float background[] = {0, 0, 0};
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_geometry_adam_fusion_enabled_for_testing(true);
    auto &options = hyperSplatOptionsForTesting();
    std::array<double, 1 + steps / sampleEvery> samples {};
    int firstNonfiniteState = -1;
    {
        InputData input = inputDataFromX(dataset);
        if (input.cameras.size() != 4 || input.points.count < 4) {
            throw std::runtime_error("Fisher smoke requires four training cameras and at least four points");
        }
        for (auto &camera : input.cameras) {
            camera.loadImage(1.0f);
            if (camera.image.empty()) throw std::runtime_error("Fisher smoke could not decode " + camera.filePath);
        }
        Model model(input, static_cast<int>(input.cameras.size()), 0, 3000, 3, 1000,
                    sampleEvery, 500, 30, 0.0002f, 0.01f, 200, 0.05f, steps, true, background);
        model.densitySeed = seed;
        std::vector<std::size_t> ids(input.cameras.size());
        std::iota(ids.begin(), ids.end(), 0);
        InfiniteRandomIterator<std::size_t> cameraOrder(ids, seed);
        std::cout << "fisher_smoke seed=" << seed << " training_views=" << ids.size()
                  << " fisher_opt=" << options.fisherOpt
                  << " fisher_mode=" << static_cast<int>(options.fisherMode)
                  << " fisher_cov3_dc=" << options.usesCov3DC()
                  << " fisher_stride=" << options.fisherStride
                  << " fisher_irls=" << options.fisherIRLS
                  << " fisher_obd_prune=" << options.fisherOBDPrune
                  << " fisher_newton_densify=" << options.fisherNewtonDensify
                  << " ctf_steps=" << options.ctfSteps << std::endl;

        const auto finiteTensor = [](const MTensor &tensor) {
            if (!tensor.defined() || tensor.numel() == 0) return true;
            const float *values = tensor.data<float>();
            return std::all_of(values, values + tensor.numel(), [](float value) { return std::isfinite(value); });
        };
        const auto checkState = [&](int step) {
            if (firstNonfiniteState >= 0) return;
            const MTensor *tensors[] = {
                &model.means, &model.scales, &model.quats, &model.featuresDc,
                &model.featuresRest, &model.opacities, &model.fisherMoments,
                &model.fisherDcMoments, &model.fisherEpochOpacity, &model.completedFisherEpochOpacity,
            };
            for (const auto *tensor : tensors) {
                if (!finiteTensor(*tensor)) firstNonfiniteState = step;
            }
            for (int group = 0; group < Model::N_ADAM_GROUPS; ++group) {
                if (!finiteTensor(model.adam_exp_avg[group]) || !finiteTensor(model.adam_exp_avg_sq[group])) {
                    firstNonfiniteState = step;
                }
            }
        };
        const auto evaluate = [&](int step) {
            // Keep every evaluation at full resolution even during a half-resolution curriculum.
            const int ctfSteps = options.ctfSteps;
            const int hyperResUntil = options.hyperResUntil;
            options.ctfSteps = options.hyperResUntil = 0;
            std::array<double, 4> perView {};
            for (std::size_t i = 0; i < input.cameras.size(); ++i) {
                Camera &camera = input.cameras[i];
                MTensor rendered = model.render(camera, step);
                msplat_commit();
                msplat_gpu_sync();
                const MTensor &target = camera.getGPUImage(1);
                if (rendered.shape() != target.shape()) {
                    throw std::runtime_error("Fisher smoke rendered the wrong evaluation resolution");
                }
                perView[i] = psnr(rendered, target);
            }
            options.ctfSteps = ctfSteps;
            options.hyperResUntil = hyperResUntil;
            const double mean = std::accumulate(perView.begin(), perView.end(), 0.0) / perView.size();
            samples[step / sampleEvery] = mean;
            std::cout << "step=" << step << " mean_training_view_psnr_db=" << mean << " per_view_db=";
            for (std::size_t i = 0; i < perView.size(); ++i) {
                if (i != 0) std::cout << ',';
                std::cout << perView[i];
            }
            std::cout << std::endl;
        };

        checkState(0);
        evaluate(0);
        std::size_t cameraIndex = 0;
        for (int step = 1; step <= steps; ++step) {
            // The training CLI uses each shuffled camera for two consecutive steps.
            if (step % 2 == 1) cameraIndex = cameraOrder.next();
            enqueueStep(model, input.cameras[cameraIndex], step, cameraIndex);
            msplat_gpu_sync();
            const bool sample = step % sampleEvery == 0;
            const bool windowComplete = sample || step == options.halfResolutionUntil() ||
                model.mortonSortDue(step) || (options.trackEpochs() &&
                    (model.epochComplete() || step == model.epochCollectionEnd() ||
                     model.getDownscaleFactor(step) != model.getDownscaleFactor(step + 1)));
            if (windowComplete) {
                model.scoreFastGS(input.cameras, step, seed);
                model.afterTrain(step);
                msplat_gpu_sync();
            }
            checkState(step);
            if (sample) evaluate(step);
        }
        if (options.fisherOpt && options.fisherMode != FisherMode::Cov3 && options.fisherStride > 1) {
            if (model.fisherUpdateCount != options.expectedFisherUpdateCount(steps, model.stopSplitAt)) {
                throw std::runtime_error("Strided Fisher smoke ended with the wrong refresh count");
            }
            std::cout << "fisher_update_count=" << model.fisherUpdateCount << std::endl;
        }
    }
    cleanup_msplat_metal();
    if (firstNonfiniteState >= 0) {
        throw std::runtime_error("Fisher smoke found a nonfinite parameter or optimizer state at step " +
                                 std::to_string(firstNonfiniteState));
    }
    const bool finite = std::all_of(samples.begin(), samples.end(), [](double v) { return std::isfinite(v); });
    if (!finite || !std::is_sorted(samples.begin(), samples.end()) || samples.back() <= samples.front()) {
        throw std::runtime_error("Fisher smoke training-view PSNR did not improve monotonically");
    }
    std::cout << "fisher_smoke passed\n";
}

void verifyStageTiming(const std::string &dataset) {
    verifyTimestampMath();
    cleanup_msplat_metal();
    msplat_set_geometry_adam_fusion_enabled_for_testing(true);
    msplat_enable_gpu_timing(true);
    msplat_enable_stage_profiling_for_testing();

    const MsplatStageProfilingStatus profilingStatus =
        msplat_stage_profiling_status_for_testing();
    if (profilingStatus == MSPLAT_STAGE_PROFILING_UNAVAILABLE) {
        cleanup_msplat_metal();
        std::cout << "msplat stage timing skipped: Metal timestamp counters unavailable\n";
        return;
    }
    if (profilingStatus != MSPLAT_STAGE_PROFILING_AVAILABLE) {
        throw std::runtime_error("runtime GPU stage profiler initialization failed");
    }

    const MsplatGpuTimestampCalibration calibration =
        msplat_gpu_timestamp_calibration_for_testing();
    if (!std::isfinite(calibration.frequency_hz) || calibration.frequency_hz <= 0 ||
        !std::isfinite(calibration.reference_frequency_hz) ||
        calibration.reference_frequency_hz <= 0 ||
        calibration.sample_count == 0 || calibration.method == 0) {
        throw std::runtime_error("runtime GPU timestamp calibration is invalid");
    }

    std::vector<double> discardedGpuTimes;
    msplat_drain_gpu_times(discardedGpuTimes);
    std::vector<double> discardedStageTimes[8];
    const char *discardedStageNames[8] {};
    int discardedStageCount = 0;
    msplat_drain_stage_times(
        discardedStageTimes,
        8,
        discardedStageCount,
        discardedStageNames
    );

    double wallMilliseconds = 0;
    {
        InputData inputData = inputDataFromX(dataset);
        if (inputData.cameras.empty() || inputData.points.count <= 0) {
            throw std::runtime_error("stage timing fixture has no camera or sparse points");
        }
        Camera &camera = inputData.cameras.front();
        camera.loadImage(1.0f);
        if (camera.image.empty()) {
            throw std::runtime_error("stage timing fixture image did not decode");
        }
        Model model = makeModel(inputData);
        MTensor target = camera.getGPUImage(1);
        msplat_commit();
        msplat_gpu_sync();
        msplat_drain_gpu_times(discardedGpuTimes);

        const auto started = std::chrono::steady_clock::now();
        for (int step = 1; step <= stageTimingIterations; ++step) {
            model.fullIteration(camera, step, target, 0.2f, 0);
            model.schedulersStep(step);
            msplat_commit();
            // The profiler reuses one counter-sample buffer. Synchronizing each
            // iteration keeps every resolve paired with the command buffer that
            // wrote it, which makes this an absolute-timing validation rather
            // than a throughput benchmark.
            msplat_gpu_sync();
        }
        wallMilliseconds = std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - started
        ).count();
    }

    std::vector<double> gpuTimes;
    msplat_drain_gpu_times(gpuTimes);
    if (gpuTimes.size() != stageTimingIterations) {
        throw std::runtime_error(
            "stage timing fixture expected " + std::to_string(stageTimingIterations) +
            " command-buffer samples, got " + std::to_string(gpuTimes.size())
        );
    }

    std::vector<double> stageTimes[8];
    const char *stageNames[8] {};
    int stageCount = 0;
    msplat_drain_stage_times(stageTimes, 8, stageCount, stageNames);
    if (stageCount != 8 || !stageTimes[0].empty()) {
        throw std::runtime_error("stage timing fixture reported an invalid stage layout");
    }

    double stageMilliseconds = 0;
    double maximumStageMilliseconds = 0;
    for (int stage = 1; stage < stageCount; ++stage) {
        if (stageNames[stage] == nullptr || stageTimes[stage].size() != stageTimingIterations) {
            throw std::runtime_error(
                "stage timing fixture did not report every iteration for stage " +
                std::to_string(stage)
            );
        }
        double individualStageMilliseconds = 0;
        for (double duration : stageTimes[stage]) {
            if (!std::isfinite(duration) || duration <= 0) {
                throw std::runtime_error("stage timing fixture reported an invalid duration");
            }
            stageMilliseconds += duration;
            individualStageMilliseconds += duration;
        }
        maximumStageMilliseconds = std::max(maximumStageMilliseconds, individualStageMilliseconds);
    }
    double gpuMilliseconds = 0;
    for (double duration : gpuTimes) {
        if (!std::isfinite(duration) || duration < 0) {
            throw std::runtime_error("command-buffer timing reported an invalid duration");
        }
        gpuMilliseconds += duration;
    }
    if (stageMilliseconds <= 0 || gpuMilliseconds <= 0 || wallMilliseconds <= 0) {
        throw std::runtime_error("stage timing fixture reported an empty duration");
    }

    // Independent encoders can overlap. Bound each stage's aggregate while
    // preserving the minimum summed coverage; production validates every span.
    constexpr double aggregationTolerance = 1.05;
    if (!msplat_stage_timing_sample_valid_for_testing(
            maximumStageMilliseconds,
            gpuMilliseconds
        ) ||
        !msplat_stage_timing_aggregate_coherent_for_testing(
            stageMilliseconds,
            gpuMilliseconds
        ) ||
        maximumStageMilliseconds > wallMilliseconds * aggregationTolerance ||
        gpuMilliseconds > wallMilliseconds * aggregationTolerance) {
        throw std::runtime_error(
            "stage timing is incoherent: stages=" + std::to_string(stageMilliseconds) +
            "ms gpu=" + std::to_string(gpuMilliseconds) +
            "ms wall=" + std::to_string(wallMilliseconds) + "ms"
        );
    }

    std::cout << "gpu_timestamp_frequency_hz=" << calibration.frequency_hz
              << " reference_frequency_hz=" << calibration.reference_frequency_hz
              << " calibration_method=" << calibration.method
              << " calibration_samples=" << calibration.sample_count << '\n';
    std::cout << "stage_profile_iterations=" << stageTimingIterations
              << " stage_ms=" << stageMilliseconds
              << " gpu_ms=" << gpuMilliseconds
              << " wall_ms=" << wallMilliseconds
              << " gpu_median_ms=" << median(gpuTimes) << '\n';
    const auto &options = hyperSplatOptions();
    std::cout << "fisher_opt=" << options.fisherOpt
              << " fisher_cov3_dc=" << options.usesCov3DC()
              << " fisher_irls=" << options.fisherIRLS
              << " fisher_obd_prune=" << options.fisherOBDPrune
              << " fisher_newton_densify=" << options.fisherNewtonDensify << '\n';
    for (int stage = 1; stage < stageCount; ++stage) {
        std::cout << "stage=" << stageNames[stage] << " median_ms=" << median(stageTimes[stage]) << '\n';
    }
    cleanup_msplat_metal();
    std::cout << "msplat stage timing passed\n";
}

void requireHyperNear(
    const std::string &label,
    const std::vector<float> &reference,
    const std::vector<float> &candidate,
    float tolerance = 1.0e-5f
) {
    requireNear(label, reference, candidate, std::nextafter(tolerance, 0.0f), 0.0f);
}

void verifyLocalHorizontalSsim() {
    auto &options = hyperSplatOptionsForTesting();
    const auto localBytes = msplat_ssim_static_threadgroup_bytes_for_testing(false);
    const auto fastBytes = msplat_ssim_static_threadgroup_bytes_for_testing(true);
    std::cout << "ssim_static_threadgroup_bytes local=" << localBytes
              << " fast=" << fastBytes << '\n';
    if (localBytes != 22032) {
        throw std::runtime_error("Local-horizontal SSIM did not use 22032 bytes of static threadgroup memory");
    }
    if (fastBytes == 0 || fastBytes > 16 * 1024 || fastBytes >= localBytes) {
        throw std::runtime_error("fast SSIM exceeds the static threadgroup memory budget");
    }
    struct ImageCase { const char *name; unsigned width, height; };
    constexpr ImageCase cases[] = {{"flat", 16, 16}, {"checkerboard", 32, 16}, {"edge", 16, 32},
        {"tiny", 1, 3}, {"odd_wide", 17, 15}, {"odd_tall", 15, 17}, {"near_match", 17, 15}};
    for (const auto &image : cases) {
        const std::string pattern = image.name;
        const unsigned width = image.width, height = image.height;
        std::vector<float> target(width * height * 3), rendered(target.size());
        for (unsigned y = 0; y < height; ++y) {
            for (unsigned x = 0; x < width; ++x) {
                for (unsigned c = 0; c < 3; ++c) {
                    const unsigned index = (y * width + x) * 3 + c;
                    if (pattern == "flat") {
                        target[index] = 0.25f + 0.1f * c;
                        rendered[index] = 0.75f - 0.1f * c;
                    } else if (pattern == "checkerboard") {
                        target[index] = static_cast<float>((x + y + c) % 2);
                        rendered[index] = 1.0f - target[index];
                    } else if (pattern == "edge") {
                        target[index] = x == 0 || y == height - 1 ? 1.0f : 0.0f;
                        rendered[index] = x == 1 || y == height - 2 ? 0.8f : 0.0f;
                    } else {
                        target[index] = static_cast<float>((3 * x + 7 * y + 11 * c) % 23) / 22.0f;
                        rendered[index] = static_cast<float>((13 * x + 5 * y + c) % 29) / 28.0f;
                        if (pattern == "near_match") {
                            rendered[index] = 0.999f * target[index] + 0.001f * rendered[index];
                        }
                    }
                }
            }
        }
        std::vector<float> legacyGradient(target.size()), localGradient(target.size());
        std::vector<float> fastGradient(target.size());
        options.ssimLocalH = false;
        const float legacyLoss = msplat_ssim_for_testing(
            width, height, rendered.data(), target.data(), legacyGradient.data());
        options.ssimLocalH = true;
        const float localLoss = msplat_ssim_for_testing(
            width, height, rendered.data(), target.data(), localGradient.data());
        if (!(legacyLoss > 0.0f)) {
            throw std::runtime_error("SSIM fixture did not exercise a nonzero loss");
        }
        // At most two groups keep FP32 loss_sum independent of atomic arrival order.
        requireHyperNear("ssim_" + pattern + "_loss_sum", {legacyLoss}, {localLoss});
        requireHyperNear("ssim_" + pattern + "_gradient", legacyGradient, localGradient);

        options.fastSsim = true;
        const float fastLoss = msplat_ssim_for_testing(
            width, height, rendered.data(), target.data(), fastGradient.data());
        options.ssimLocalH = false;
        std::vector<float> fastStandaloneGradient(target.size());
        const float fastStandaloneLoss = msplat_ssim_for_testing(
            width, height, rendered.data(), target.data(), fastStandaloneGradient.data());
        options.fastSsim = false;
        requireHyperNear("ssim_fast_standalone_" + pattern + "_loss", {fastLoss}, {fastStandaloneLoss});
        requireHyperNear("ssim_fast_standalone_" + pattern + "_gradient",
                         fastGradient, fastStandaloneGradient);
        const float lossAbs = std::abs(fastLoss - legacyLoss) / float(width * height);
        const float lossRel = std::abs(fastLoss - legacyLoss) / std::abs(legacyLoss);
        float gradientAbs = 0.0f;
        float gradientPeak = 0.0f;
        for (size_t i = 0; i < legacyGradient.size(); ++i) {
            if (!std::isfinite(fastGradient[i])) {
                throw std::runtime_error("fast SSIM returned a nonfinite gradient for " + pattern);
            }
            gradientAbs = std::max(gradientAbs, std::abs(fastGradient[i] - legacyGradient[i]));
            gradientPeak = std::max(gradientPeak, std::abs(legacyGradient[i]));
        }
        const float gradientRel = gradientAbs / gradientPeak;
        std::cout << "fast_ssim " << pattern
                  << " loss_mean_abs=" << lossAbs << " loss_rel=" << lossRel
                  << " grad_max_abs=" << gradientAbs << " grad_peak_rel=" << gradientRel << '\n';
        if (!(lossAbs < 1e-3f && lossRel < 1e-4f &&
              gradientAbs < 1e-3f && gradientRel < 1e-4f)) {
            throw std::runtime_error("fast SSIM exceeded parity tolerance for " + pattern);
        }
    }
    options.ssimLocalH = false;
}

InputData makeHyperFixture(bool overflow = false) {
    InputData input;
    const int points = overflow ? 2200 : 65;
    input.points.count = points;
    for (int i = 0; i < points; ++i) {
        const float x = 0.047f * (i % 59 - 29);
        const float y = 0.052f * (i / 59 - 3);
        const float z = overflow ? -2.0f : -2.0f - 0.003f * i;
        input.points.xyz.insert(input.points.xyz.end(), {x, y, z});
        for (int c = 0; c < 3; ++c) {
            input.points.rgb.push_back(static_cast<uint8_t>(120 + (37 * i + 53 * c) % 120));
        }
    }
    Camera &camera = input.cameras.emplace_back();
    camera.width = overflow ? 32 : 33;
    camera.height = overflow ? 16 : 19;
    camera.fx = camera.fy = 24.0f;
    camera.cx = 0.5f * camera.width;
    camera.cy = 0.5f * camera.height;
    for (int i = 0; i < 4; ++i) camera.camToWorld[5 * i] = 1.0f;
    camera.image.width = camera.width;
    camera.image.height = camera.height;
    for (int y = 0; y < camera.height; ++y) {
        for (int x = 0; x < camera.width; ++x) {
            for (int c = 0; c < 3; ++c) {
                camera.image.data.push_back(0.01f * ((x * 13 + y * 27 + c * 31) % 66));
            }
        }
    }
    return input;
}

struct HyperTrainingResult {
    ModelSnapshot model;
    RasterResult raster;
    RasterReferenceInputs projection;
    std::vector<float> absoluteGradNorm;
    std::vector<uint32_t> utilityStats;
    std::vector<uint32_t> ids;
    std::vector<int32_t> bins;
    std::vector<float> conicGradients;
    uint64_t packedCapacity = 0;
};

enum class HyperRasterFixture { standard, packedGrow, packedHalf };

HyperTrainingResult runHyperTraining(
    int degree, HyperRasterFixture fixture = HyperRasterFixture::standard,
    bool forceExact = false, bool runtimeBackwardStats = false
) {
    constexpr float seededFirstMoment = 0.02f;
    constexpr float seededSecondMoment = 0.005f;
    auto &options = hyperSplatOptionsForTesting();
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_geometry_adam_fusion_enabled_for_testing(true);
    msplat_set_force_exact_for_testing(forceExact);
    msplat_set_runtime_backward_stats_for_testing(runtimeBackwardStats);

    const bool packedProbe = fixture == HyperRasterFixture::packedGrow;
    HyperTrainingResult result;
    {
        InputData input = makeHyperFixture(packedProbe);
        Camera &camera = input.cameras.front();
        Model model = makeModel(input, 1);
        if (packedProbe) {
            configureOverflowReferenceModel(model);
            // Cross both tiles while making every emitted depth key exactly equal.
            for (int i = 0; i < model.num_active; ++i) {
                model.means.data<float>()[3 * i] = 0.001f * (i % 3 - 1);
                model.means.data<float>()[3 * i + 1] = 0.001f * (i % 5 - 2);
            }
        } else {
            const int visibleBlackPoint = model.num_active - 1;
            const int invisiblePoint = model.num_active - 2;
            model.means.data<float>()[3 * invisiblePoint + 2] = 2.0f;
            for (int64_t i = 0; i < model.featuresRest.numel(); ++i) {
                model.featuresRest.data<float>()[i] = 0.002f * (i % 17 - 8);
            }
            constexpr float scale = 0.09f;
            std::fill_n(model.scales.data<float>(), model.scales.numel(), std::log(scale));
            for (int i = 0; i < model.num_active; ++i) {
                float alpha = i % 2 == 0 && i != visibleBlackPoint ? 0.005f : 0.18f;
                if (i < 2 && fixture == HyperRasterFixture::standard) {
                    float *mean = model.means.data<float>() + 3 * i;
                    mean[0] = mean[1] = 0.0f;
                    const float projectedScale = camera.fx * scale / std::abs(mean[2]);
                    const float sigma = 0.5f / (projectedScale * projectedScale + 0.3f);
                    // One pixel from the center, one alpha lies on each side of 1/255.
                    const float offset = i == 0 ? -2.5e-5f : 2.5e-5f;
                    alpha = std::exp(sigma + offset) / 255.0f;
                }
                model.opacities.data<float>()[i] = std::log(alpha / (1.0f - alpha));
            }
            // A visible splat with clamped RGB receives exactly zero SH gradients.
            std::fill_n(model.featuresDc.data<float>() + visibleBlackPoint * 3, 3, -4.0f);
            for (int group : {3, 4}) {
                auto &first = model.adam_exp_avg[group];
                auto &second = model.adam_exp_avg_sq[group];
                const int stride = static_cast<int>(first.stride0());
                std::fill_n(first.data<float>() + invisiblePoint * stride, 2 * stride,
                            seededFirstMoment);
                std::fill_n(second.data<float>() + invisiblePoint * stride, 2 * stride,
                            seededSecondMoment);
            }
        }

        result.projection.opacityLogits = copyTensor(model.opacities);
        const int step = std::max(1, degree);
        model.shDegreeInterval = degree == 0 ? 2 : 1;
        const uint32_t pairCount = packedProbe ? 2 * model.num_active : 0;
        if (packedProbe) {
            enqueueStep(model, camera, step, 0);
            msplat_gpu_sync_for_raster_replay();
            const auto requested = msplat_get_raster_stats();
            if (!requested.capacity_exceeded || requested.memory_budget_exceeded ||
                requested.latest_intersection_count != pairCount ||
                requested.dropped_intersection_count != 0) {
                throw std::runtime_error("packed-grow fixture did not reach its expected overflow");
            }
            model.adam_step_count = 0;
            model.schedulersStep(0);
            const bool grewPacked = msplat_grow_exact_raster_capacity(requested.latest_intersection_count);
            msplat_clear_raster_capacity_failure();
            if (grewPacked != options.packedGrow ||
                (grewPacked && msplat_packed_capacity_for_testing() < pairCount)) {
                throw std::runtime_error("packed-grow fixture did not use the intended recovery mode");
            }
        }
        enqueueStep(model, camera, step, 0);
        msplat_gpu_sync();

        const int pointCount = model.num_active;
        const int pixelCount = camera.width * camera.height;
        auto &raster = result.raster;
        raster.rgb.resize(pixelCount * 3);
        raster.alpha.resize(pixelCount);
        raster.positionGradients.resize(pointCount * 3);
        raster.colorGradients.resize(pointCount * 3);
        raster.opacityGradients.resize(pointCount);
        msplat_copy_last_raster_debug(
            raster.rgb.data(), raster.alpha.data(), pixelCount, raster.positionGradients.data(),
            raster.colorGradients.data(), raster.opacityGradients.data(), pointCount);
        result.conicGradients.resize(pointCount * 3);
        msplat_copy_last_raster_conic_gradients_for_testing(result.conicGradients.data(), pointCount);

        auto &projection = result.projection;
        projection.xys.resize(pointCount * 2);
        projection.depths.resize(pointCount);
        projection.radii.resize(pointCount);
        projection.aabb.resize(pointCount * 2);
        projection.conics.resize(pointCount * 3);
        projection.rawColors.resize(pointCount * 3);
        projection.renderGradients.resize(pixelCount * 3);
        projection.projectedPositionGradients.resize(pointCount * 2);
        projection.rasterColorGradients.resize(pointCount * 3);
        projection.opacityGradients.resize(pointCount);
        projection.width = camera.width;
        projection.height = camera.height;
        msplat_copy_last_raster_reference_debug(
            projection.xys.data(), projection.depths.data(), projection.radii.data(),
            projection.aabb.data(), projection.conics.data(), projection.rawColors.data(),
            projection.renderGradients.data(), projection.projectedPositionGradients.data(),
            projection.rasterColorGradients.data(), projection.opacityGradients.data(),
            pointCount, pixelCount);

        raster.stats = msplat_get_raster_stats();
        result.packedCapacity = msplat_packed_capacity_for_testing();
        if (raster.stats.fallback_count != static_cast<uint64_t>(forceExact) ||
            raster.stats.capacity_exceeded || raster.stats.dropped_intersection_count != 0) {
            throw std::runtime_error("HyperSplat fixture did not finish on its intended sort route");
        }
        if (packedProbe) {
            result.ids.resize(pairCount);
            result.bins.resize(4);
            msplat_copy_last_sorted_pairs_for_testing(
                result.ids.data(), result.bins.data(), pairCount, 2);
        }
        if (model.absGradNorm.defined()) result.absoluteGradNorm = copyTensor(model.absGradNorm);
        if (model.mvStats.defined()) {
            const auto *words = model.mvStats.data<uint32_t>();
            result.utilityStats.assign(words, words + model.mvStats.numel());
        }
        result.model = snapshotModel(model);
    }
    cleanup_msplat_metal();
    return result;
}

void verifyTiledShAdam() {
    auto &options = hyperSplatOptionsForTesting();
    for (int degree = 0; degree <= 3; ++degree) {
        options.shAdamTiled = false;
        const auto reference = runHyperTraining(degree);
        options.shAdamTiled = true;
        const auto tiled = runHyperTraining(degree);
        const auto &legacy = reference.model;
        const auto &candidate = tiled.model;
        const std::string label = "tiled_sh" + std::to_string(degree);
        requireHyperNear(label + "_dc", legacy.colorsDc, candidate.colorsDc);
        requireHyperNear(label + "_rest", legacy.colorsRest, candidate.colorsRest);
        requireHyperNear(label + "_dc_first_moment", legacy.colorDcFirstMoment, candidate.colorDcFirstMoment);
        requireHyperNear(label + "_dc_second_moment", legacy.colorDcSecondMoment, candidate.colorDcSecondMoment);
        requireHyperNear(label + "_rest_first_moment", legacy.colorRestFirstMoment, candidate.colorRestFirstMoment);
        requireHyperNear(label + "_rest_second_moment", legacy.colorRestSecondMoment, candidate.colorRestSecondMoment);

        constexpr float seededM = 0.02f, seededV = 0.005f;
        constexpr int restStride = 45;
        const int activeRest = (numShBases(degree) - 1) * 3;
        const auto endM = candidate.colorRestFirstMoment.end();
        const auto endV = candidate.colorRestSecondMoment.end();
        const auto lastM = endM - restStride;
        const auto lastV = endV - restStride;
        const auto hiddenM = lastM - restStride;
        const auto hiddenV = lastV - restStride;
        const auto &radii = tiled.projection.radii;
        if (radii.back() <= 0 || radii[radii.size() - 2] != 0) {
            throw std::runtime_error(label + " did not cover the visible and invisible seed points");
        }
        requireHyperNear(label + "_zero_gradient_dc", {seededM * 0.9f, seededV * 0.999f},
                         {candidate.colorDcFirstMoment.back(), candidate.colorDcSecondMoment.back()});
        for (int i = 0; i < restStride; ++i) {
            const float expectedM = i < activeRest ? 0.9f * seededM : seededM;
            const float expectedV = i < activeRest ? 0.999f * seededV : seededV;
            if (std::abs(lastM[i] - expectedM) > 1.0e-7f ||
                std::abs(lastV[i] - expectedV) > 1.0e-7f ||
                hiddenM[i] != seededM || hiddenV[i] != seededV) {
                throw std::runtime_error(label + " changed inactive SH state or skipped Adam decay");
            }
        }
        if (degree == 3) requireSphericalHarmonicStateExercised(label, legacy);
    }
    options.shAdamTiled = false;
}

void requireHyperRasterNear(const std::string &label, const HyperTrainingResult &reference,
                            const HyperTrainingResult &candidate, float tolerance = 1.0e-5f) {
    requireHyperNear(label + "_rgb", reference.raster.rgb, candidate.raster.rgb, tolerance);
    requireHyperNear(label + "_alpha", reference.raster.alpha, candidate.raster.alpha, tolerance);
    requireHyperNear(label + "_signed_xy", reference.projection.projectedPositionGradients,
                     candidate.projection.projectedPositionGradients, tolerance);
    requireHyperNear(label + "_color_gradient", reference.projection.rasterColorGradients,
                     candidate.projection.rasterColorGradients, tolerance);
    requireHyperNear(label + "_opacity_gradient", reference.raster.opacityGradients,
                     candidate.raster.opacityGradients, tolerance);
}

void verifyFastShSchedule() {
    auto &options = hyperSplatOptionsForTesting();
    for (const bool tiled : {false, true}) {
        options.shAdamTiled = tiled;
        for (int degree = 0; degree <= 3; ++degree) {
            options.fastShSchedule = false;
            const auto reference = runHyperTraining(degree);
            options.fastShSchedule = true;
            const auto fast = runHyperTraining(degree);
            const std::string label = std::string(tiled ? "fast_sh_tiled_" : "fast_sh_") +
                std::to_string(degree);
            requireHyperRasterNear(label, reference, fast, 1.0e-6f);
            requireHyperNear(label + "_raw_colors", reference.projection.rawColors,
                             fast.projection.rawColors, 1.0e-6f);
            requireModelNear(label, reference.model, fast.model);
        }
    }
    options.fastShSchedule = options.shAdamTiled = false;
    std::cout << "Fast SH schedule parity passed (degrees 0-3, scalar and tiled Adam)\n";
}

void verifyRasterPowerSkip(const HyperTrainingResult &reference) {
    auto &options = hyperSplatOptionsForTesting();
    options.rasterPowerSkip = true;
    const auto skipped = runHyperTraining(3);
    options.rasterPowerSkip = false;
    requireHyperRasterNear("raster_power_skip", reference, skipped, 1.0e-6f);
    const auto &projection = reference.projection;
    bool aboveCutoff = false;
    bool belowCutoff = false;
    bool pastGuard = false;
    for (std::size_t i = 0; i < projection.radii.size(); ++i) {
        if (projection.radii[i] <= 0) continue;
        const float alpha = 1.0f / (1.0f + std::exp(-projection.opacityLogits[i]));
        const float limit = std::log(255.0f * alpha);
        for (int y = 0; y < projection.height; ++y) {
            for (int x = 0; x < projection.width; ++x) {
                const float dx = projection.xys[2 * i] - x, dy = projection.xys[2 * i + 1] - y;
                if (std::abs(dx) >= projection.aabb[2 * i] ||
                    std::abs(dy) >= projection.aabb[2 * i + 1]) continue;
                const float sigma = 0.5f * (projection.conics[3 * i] * dx * dx +
                    projection.conics[3 * i + 2] * dy * dy) + projection.conics[3 * i + 1] * dx * dy;
                const float delta = sigma - limit;
                aboveCutoff |= delta < 0.0f && delta > -8.0e-5f;
                belowCutoff |= delta > 0.0f && delta < 8.0e-5f;
                pastGuard |= delta > 0.01f && sigma < 5.55f;
            }
        }
    }
    if (!aboveCutoff || !belowCutoff || !pastGuard) {
        throw std::runtime_error("raster power fixture missed the alpha cutoff or its skip region");
    }
}

void verifyPackedGrowTies() {
    auto &options = hyperSplatOptionsForTesting();
    const auto exact = runHyperTraining(0, HyperRasterFixture::packedGrow, true);
    options.packedGrow = true;
    const auto grown = runHyperTraining(0, HyperRasterFixture::packedGrow);
    options.packedGrow = false;
    if (grown.bins != std::vector<int32_t>{0, 2200, 2200, 4400} ||
        exact.bins != grown.bins || exact.ids != grown.ids) {
        throw std::runtime_error("packed grow changed the exact tile ranges or depth-tie order");
    }
    for (std::size_t i = 0; i < grown.ids.size(); ++i) {
        if (grown.ids[i] != i % 2200) {
            throw std::runtime_error("packed grow did not order tied depth by ascending Gaussian ID");
        }
    }
    requireHyperRasterNear("packed_grow", exact, grown);
}

void verifyPackedHalfRaster() {
    auto &options = hyperSplatOptionsForTesting();
    const auto compare = [&](const std::string &label, HyperRasterFixture fixture, bool forceExact) {
        const int degree = fixture == HyperRasterFixture::packedGrow ? 0 : 3;
        const auto reference = runHyperTraining(degree, fixture, forceExact);
        options.packedHalf = true;
        const auto packed = runHyperTraining(degree, fixture, forceExact);
        options.packedHalf = false;

        requireHyperNear(label + "_rgb", reference.raster.rgb, packed.raster.rgb, 5e-3f);
        requireHyperNear(label + "_alpha", reference.raster.alpha, packed.raster.alpha, 5e-3f);
        requireHyperNear(label + "_v_xy", reference.projection.projectedPositionGradients,
                         packed.projection.projectedPositionGradients, 1e-2f);
        requireHyperNear(label + "_v_conic", reference.conicGradients, packed.conicGradients, 1e-2f);
        requireHyperNear(label + "_v_color", reference.projection.rasterColorGradients,
                         packed.projection.rasterColorGradients, 1e-2f);
        requireHyperNear(label + "_v_opacity", reference.projection.opacityGradients,
                         packed.projection.opacityGradients, 1e-2f);
        const auto covered = [](float alpha) { return alpha > 0.0f; };
        const auto referenceCount = std::count_if(reference.raster.alpha.begin(),
                                                  reference.raster.alpha.end(), covered);
        const auto packedCount = std::count_if(packed.raster.alpha.begin(), packed.raster.alpha.end(), covered);
        if (referenceCount == 0 || referenceCount != packedCount ||
            reference.ids != packed.ids || reference.bins != packed.bins) {
            throw std::runtime_error(label + " changed covered pixel count or intersection order");
        }
        const uint64_t savedBytes = packed.packedCapacity * 8;
        if (packed.packedCapacity == 0 || packed.packedCapacity != reference.packedCapacity ||
            reference.raster.stats.allocation_bytes != packed.raster.stats.allocation_bytes + savedBytes) {
            throw std::runtime_error(label + " did not save 8 bytes per packed intersection slot");
        }
        std::cout << label << " covered_pixels=" << packedCount << " raster_bytes_saved="
                  << savedBytes << '\n';
    };
    compare("packed_half", HyperRasterFixture::packedHalf, false);
    compare("packed_half_exact", HyperRasterFixture::packedGrow, true);
    options.packedGrow = true;
    compare("packed_half_grown", HyperRasterFixture::packedGrow, false);
    options.packedGrow = false;
}

void verifyAbsGsIsolation(const HyperTrainingResult &reference) {
    auto &options = hyperSplatOptionsForTesting();
    options.absGS = true;
    const auto absolute = runHyperTraining(3);
    options.absGS = false;
    requireHyperRasterNear("absgs", reference, absolute);
    requireHyperNear("absgs_adam_means", reference.model.positions, absolute.model.positions);
    requireHyperNear("absgs_adam_mean_first_moment", reference.model.positionFirstMoment,
                     absolute.model.positionFirstMoment);
    requireHyperNear("absgs_adam_mean_second_moment", reference.model.positionSecondMoment,
                     absolute.model.positionSecondMoment);
    if (!reference.absoluteGradNorm.empty() || absolute.absoluteGradNorm.empty() ||
        std::none_of(absolute.absoluteGradNorm.begin(), absolute.absoluteGradNorm.end(),
                    [](float value) { return std::isfinite(value) && value > 0.0f; })) {
        throw std::runtime_error("AbsGS fixture did not produce a separate absolute statistic");
    }
}

void verifyBackwardStatsSpecialization() {
    auto &options = hyperSplatOptionsForTesting();
    const auto savedOptions = options;
    options.rasterPowerSkip = true;
    for (const int words : {0, Model::legacyMVWords, Model::epochMVWords}) {
        const bool epoch = words == Model::epochMVWords;
        options.hyperFreeStats = words == Model::legacyMVWords;
        options.epochHyper = options.absGS = epoch;
        const auto reference = runHyperTraining(3, HyperRasterFixture::standard, false, true);
        const auto specialized = runHyperTraining(3);
        const std::string label = "backward_stats_" + std::string(epoch ? "epoch_abs" :
            (words ? "legacy" : "none"));
        requireHyperRasterNear(label, reference, specialized);
        requireHyperNear(label + "_scale_first_moment", reference.model.scaleFirstMoment,
                         specialized.model.scaleFirstMoment);
        if (epoch) {
            requireHyperNear(label + "_abs_xy", reference.absoluteGradNorm, specialized.absoluteGradNorm);
        }

        const auto &expected = reference.utilityStats;
        const auto &actual = specialized.utilityStats;
        if (expected.size() != reference.raster.opacityGradients.size() * words ||
            actual.size() != expected.size()) {
            throw std::runtime_error(label + " utility shape mismatch");
        }
        if (!words) continue;
        std::vector<float> expectedValues, actualValues;
        for (size_t i = 0; i < expected.size(); ++i) {
            const size_t field = i % words;
            if (field == 0 || field == 1 || (epoch && field == 6)) {
                float expectedValue, actualValue;
                std::memcpy(&expectedValue, &expected[i], sizeof(float));
                std::memcpy(&actualValue, &actual[i], sizeof(float));
                expectedValues.push_back(expectedValue);
                actualValues.push_back(actualValue);
            } else if (expected[i] != actual[i]) {
                throw std::runtime_error(label + " utility word differs at index " + std::to_string(i));
            }
        }
        if (std::none_of(expectedValues.begin(), expectedValues.end(), [](float value) { return value > 0.0f; })) {
            throw std::runtime_error(label + " fixture did not collect utility");
        }
        requireNear(label + "_utility", expectedValues, actualValues, 1.0e-6f, 1.0e-6f);
    }
    options = savedOptions;
    std::cout << "Raster backward specialization matches runtime stats branches\n";
}

void verifyHyperOpacitySplit() {
    auto &options = hyperSplatOptionsForTesting();
    options.hyperFreeStats = options.hyperDensity = options.hyperOpacitySplit = true;
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    {
        InputData input = makeHyperFixture();
        Model model = makeModel(input);
        primeForDensification(model);
        constexpr float parentAlphas[] = {0.01f, 0.4f, 0.95f, 0.9999f};
        constexpr int parents = sizeof(parentAlphas) / sizeof(parentAlphas[0]);
        constexpr float majorScale = 0.08f;
        const int initialPoints = model.num_active;
        std::fill_n(model.xysGradNorm.data<float>(), initialPoints, 0.0f);
        model.mvStatsSteps = model.refineEvery;
        model.mvStats = gpu_zeros({initialPoints, 6}, DType::Int32);
        float peak = 0.5f;
        for (int i = 0; i < initialPoints; ++i) {
            auto *stats = model.mvStats.data<uint32_t>() + 6 * i;
            std::memcpy(stats, &peak, sizeof(peak));
            stats[2] = 2;
            stats[3] = i < parents ? 2 : 1;
        }
        for (int i = 0; i <= parents; ++i) {
            model.xysGradNorm.data<float>()[i] = 1.0f;
            const float alpha = i < parents ? parentAlphas[i] : 0.4f;
            model.opacities.data<float>()[i] = std::log(alpha / (1.0f - alpha));
            auto *scales = model.scales.data<float>() + 3 * i;
            scales[0] = std::log(majorScale);
            scales[1] = std::log(0.04f);
            scales[2] = std::log(0.02f);
            // A quarter turn about Z puts the major local X axis along world Y.
            auto *quats = model.quats.data<float>() + 4 * i;
            quats[0] = quats[3] = std::sqrt(0.5f);
            quats[1] = quats[2] = 0.0f;
            model.adam_exp_avg[5].data<float>()[i] = 0.03f;
        }
        model.afterTrain(600);
        if (model.num_active != initialPoints + parents) {
            throw std::runtime_error("HyperSplat split did not replace exactly the eligible parents");
        }
        std::vector<float> expected, actual;
        for (int i = 0; i < parents; ++i) {
            const float alpha = parentAlphas[i];
            const float childAlpha = -std::expm1(0.5f * std::log1p(-alpha));
            const int first = initialPoints - parents + 2 * i;
            float combinedT = 1.0f;
            float centerY = 0.0f;
            for (int child = first; child < first + 2; ++child) {
                const float logit = model.opacities.data<float>()[child];
                const float observed = 1.0f / (1.0f + std::exp(-logit));
                combinedT *= 1.0f - observed;
                expected.push_back(childAlpha);
                actual.push_back(observed);
                const auto *position = model.means.data<float>() + child * 3;
                const auto *parent = input.points.xyz.data() + i * 3;
                centerY += 0.5f * position[1];
                expected.insert(expected.end(), {parent[0], 0.5f * majorScale, parent[2]});
                actual.insert(actual.end(), {position[0], std::abs(position[1] - parent[1]), position[2]});
                const auto *scale = model.scales.data<float>() + child * 3;
                expected.insert(expected.end(), {0.75f * majorScale * majorScale, 0.04f, 0.02f, 0.0f});
                actual.insert(actual.end(), {std::exp(2.0f * scale[0]), std::exp(scale[1]), std::exp(scale[2]),
                                               model.adam_exp_avg[5].data<float>()[child]});
            }
            expected.insert(expected.end(), {1.0f - alpha, input.points.xyz[3 * i + 1]});
            actual.insert(actual.end(), {combinedT, centerY});
        }
        requireHyperNear("hyper_opacity_split_transmittance_and_geometry", expected, actual);
    }
    cleanup_msplat_metal();
    options.hyperFreeStats = options.hyperDensity = options.hyperOpacitySplit = false;
}

void verifyMortonReorder() {
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    {
        InputData input = makeHyperFixture();
        Camera &camera = input.cameras.front();
        Model model = makeModel(input, 1);
        const int pointCount = model.num_active;
        const int initialCapacity = model.buf_capacity;
        float *positions = model.means.data<float>();
        for (int i = 0; i < pointCount; ++i) positions[3 * i + 1] = 0.0f;
        // The percentile clamp puts both x outliers in the same cell.
        positions[0] = -1.0e6f;
        positions[3] = -2.0e6f;
        positions[5] = positions[2];
        // Morton reverses these overlapping rows, which have exactly the same view depth.
        positions[3 * 20] = 0.025f;
        positions[3 * 21] = -0.025f;
        positions[3 * 21 + 2] = positions[3 * 20 + 2];

        for (int i = 0; i < pointCount; ++i) {
            model.opacities.data<float>()[i] = -1.5f + 0.01f * i;
            for (int axis = 0; axis < 3; ++axis) {
                model.scales.data<float>()[3 * i + axis] = std::log(0.07f + 0.0005f * (i + axis));
            }
        }
        const auto seed = [](MTensor &tensor, float offset) {
            for (int64_t i = 0; i < tensor.numel(); ++i) {
                tensor.data<float>()[i] = offset + 0.001f * i;
            }
        };
        seed(model.featuresRest, -0.1f);
        const float tiedColors[] = {1.0f, -1.0f, -1.0f, -1.0f, 1.0f, -1.0f};
        std::copy_n(tiedColors, 6, model.featuresDc.data<float>() + 3 * 20);
        const int64_t restStride = model.featuresRest.stride0();
        std::fill_n(model.featuresRest.data<float>() + restStride * 20, 2 * restStride, 0.0f);
        model.opacities.data<float>()[20] = 1.2f;
        model.opacities.data<float>()[21] = 0.5f;

        std::vector<const MTensor *> tensors {&model.means, &model.scales, &model.quats,
            &model.featuresDc, &model.featuresRest, &model.opacities};
        for (int group = 0; group < Model::N_ADAM_GROUPS; ++group) {
            seed(model.adam_exp_avg[group], 0.01f * (group + 1));
            seed(model.adam_exp_avg_sq[group], 0.02f * (group + 1));
            tensors.push_back(&model.adam_exp_avg[group]);
            tensors.push_back(&model.adam_exp_avg_sq[group]);
        }
        for (auto *tensor : {&model.xysGradNorm, &model.visCounts, &model.max2DSize, &model.absGradNorm}) {
            *tensor = gpu_empty({pointCount}, DType::Float32);
            seed(*tensor, static_cast<float>(tensors.size()));
            tensors.push_back(tensor);
        }
        for (auto *tensor : {&model.mvStats, &model.completedEpochStats}) {
            *tensor = gpu_empty({pointCount, Model::epochMVWords}, DType::Int32);
            std::iota(tensor->data<uint32_t>(), tensor->data<uint32_t>() + tensor->numel(),
                      uint32_t(tensors.size() * pointCount));
            tensors.push_back(tensor);
        }
        model.birthEpoch.resize(pointCount);
        std::iota(model.birthEpoch.begin(), model.birthEpoch.end(), 0);
        for (int i = 0; i < pointCount; ++i) {
            model.fastGSScores.push_back({uint32_t(i + 1), 0.01f * i});
        }
        std::vector<MTensor> originalRows;
        for (const auto *tensor : tensors) originalRows.push_back(tensor->cpu());
        const auto render = [&](bool forceExact) {
            cleanup_msplat_metal();
            msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
            msplat_set_force_exact_for_testing(forceExact);
            if (forceExact) {
                const auto setup = model.prepareCam(camera, 3);
                msplat_grow_exact_raster_capacity(uint64_t(pointCount) * std::get<0>(setup.tileBounds) *
                                                 std::get<1>(setup.tileBounds));
            }
            const auto previousFallbacks = msplat_get_raster_stats().fallback_count;
            MTensor image = model.render(camera, 3);
            msplat_commit();
            msplat_gpu_sync();
            if (msplat_get_raster_stats().fallback_count != previousFallbacks + uint64_t(forceExact)) {
                throw std::runtime_error("Morton reorder fixture missed its requested raster route");
            }
            return copyTensor(image);
        };
        const auto originalImage = render(false);
        if (originalImage.empty() || *std::max_element(originalImage.begin(), originalImage.end()) < 0.1f) {
            throw std::runtime_error("Morton reorder fixture did not render visible Gaussians");
        }
        const auto exactOriginal = render(true);

        model.reorderMorton();
        if (model.num_active != pointCount || model.buf_capacity != initialCapacity ||
            model.birthEpoch.size() != size_t(pointCount) || model.fastGSScores.size() != size_t(pointCount) ||
            std::is_sorted(model.birthEpoch.begin(), model.birthEpoch.end())) {
            throw std::runtime_error("Morton reorder did not permute the existing Gaussian rows");
        }
        std::vector<bool> seen(pointCount);
        for (int i = 0; i < pointCount; ++i) {
            const int original = model.birthEpoch[i];
            if (original < 0 || original >= pointCount || seen[original]) {
                throw std::runtime_error("Morton reorder did not preserve every Gaussian");
            }
            seen[original] = true;
            const auto &score = model.fastGSScores[i];
            if (score.meanCount != uint32_t(original + 1) || score.importance != 0.01f * original) {
                throw std::runtime_error("Morton reorder detached a FastGS score");
            }
            for (size_t field = 0; field < tensors.size(); ++field) {
                const auto &source = originalRows[field];
                const size_t bytes = source.stride0() * source.elementSize();
                if (std::memcmp(tensors[field]->data<uint8_t>() + i * bytes,
                                source.data<uint8_t>() + original * bytes, bytes) != 0) {
                    throw std::runtime_error("Morton reorder detached a Gaussian tensor row");
                }
            }
        }
        const auto row = [&](int original) {
            return std::find(model.birthEpoch.begin(), model.birthEpoch.end(), original);
        };
        if (row(0) + 1 != row(1) || row(21) >= row(20)) {
            throw std::runtime_error("Morton reorder fixture missed a Morton key tie or raster depth tie");
        }
        requireHyperNear("morton_reorder_packed_rgb", originalImage, render(false), 1.0e-6f);
        requireHyperNear("morton_reorder_exact_rgb", exactOriginal, render(true), 1.0e-6f);
    }
    cleanup_msplat_metal();
}

void verifyEpochCheckpoint() {
    auto &options = hyperSplatOptionsForTesting();
    const auto savedOptions = options;
    options = HyperSplatOptions::legacyBaseline();
    options.epochHyper = true;
    options.hyperResUntil = 7;
    options.shRestStride = 2;
    options.mortonSortEvery = 6;
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    {
        const TemporaryCheckpoint checkpoint("easysplat-epoch-parity.XXXXXX");
        const auto path = checkpoint.path().string();
        InputData input = makeHyperFixture();
        const Camera secondCamera = input.cameras.front();
        input.cameras.push_back(secondCamera);
        input.cameras.back().camToWorld[3] = 0.05f;
        Model model = makeModel(input, 1);
        Model resumed = makeModel(input, 1);
        for (auto *candidate : {&model, &resumed}) {
            candidate->warmupLength = 0;
            candidate->refineEvery = 4;
            candidate->stopSplitAt = 4;
        }
        setUniformOpacity(model, 0.24f);
        std::fill_n(model.scales.data<float>(), model.scales.numel(), std::log(0.08f));
        model.means.data<float>()[3 * (model.num_active - 1) + 2] = 2.0f; // A row invisible to both views.

        const auto train = [&](Model &candidate, int step, int cameraIndex) {
            auto &camera = input.cameras[cameraIndex];
            auto &target = camera.getGPUImage(candidate.getDownscaleFactor(step));
            msplat_set_raster_iteration_context(step, cameraIndex);
            candidate.fullIteration(camera, step, target, 0.2f, cameraIndex);
            candidate.schedulersStep(step);
            msplat_commit();
            msplat_gpu_sync();
            candidate.afterTrain(step);
        };
        train(model, 1, 0);
        train(model, 2, 0);
        if (model.epochCamerasCovered != 1 || model.mvStatsSteps != 2 || model.epochStartStep != 1 ||
            model.currentEpoch != 0 || model.completedEpochStats.defined() ||
            model.epochCameraSeen != std::vector<uint8_t>{1, 0}) {
            throw std::runtime_error("Repeated camera visits closed a partial epoch");
        }
        train(model, 3, 1);
        if (model.currentEpoch != 1 || model.completedEpochId != 0 || model.completedEpochSteps != 3 ||
            model.mvStats.defined() || model.epochCamerasCovered != 0 || !model.completedEpochStats.defined()) {
            throw std::runtime_error("Visiting every camera did not stage a complete epoch");
        }
        const auto *completed = model.completedEpochStats.data<uint32_t>();
        bool contributed = false;
        for (int i = 0; i < model.num_active; ++i) {
            const auto *row = completed + Model::epochMVWords * size_t(i);
            contributed |= row[0] > 0 && row[2] > 0 && row[6] > 0 && row[7] > 0;
        }
        if (!contributed) throw std::runtime_error("Epoch fixture missed raster contribution and tile counts");

        train(model, 4, 1);
        if (model.postGrowthEpochPrunes != 1 || model.completedEpochStats.defined() ||
            model.epochStartStep != 4 || model.mvStatsSteps != 1 || model.epochCamerasCovered != 1) {
            throw std::runtime_error("Refinement did not consume the completed epoch and keep the partial one");
        }
        model.birthEpoch.back() = model.currentEpoch; // Treat the invisible row as a child born at refinement.
        train(model, 5, 0);
        train(model, 6, 0);
        const auto *rest = model.featuresRest.data<float>();
        if (std::none_of(rest, rest + model.featuresRest.numel(), [](float value) { return value != 0.0f; })) {
            throw std::runtime_error("Epoch checkpoint fixture did not update SH-rest coefficients");
        }
        model.saveCheckpoint(path, 6);
        {
            std::ifstream header(path, std::ios::binary);
            uint32_t words[2] {};
            header.read(reinterpret_cast<char *>(words), sizeof(words));
            if (!header || words[1] != 4) throw std::runtime_error("Epoch checkpoint is not v4");
        }

        if (resumed.loadCheckpoint(path) != 6 || resumed.adam_step_count != 6 ||
            resumed.currentEpoch != 2 || resumed.epochStartStep != 6 || resumed.epochDownscale != 2 ||
            resumed.epochCamerasCovered != 1 || resumed.epochCameraSeen != std::vector<uint8_t>{1, 0} ||
            resumed.epochCameraFirstStep != std::vector<int32_t>{6, 0} ||
            resumed.completedEpochId != 1 || resumed.completedEpochSteps != 2 || resumed.mvStatsSteps != 1 ||
            resumed.postGrowthEpochPrunes != 1 || resumed.shRestStepCount != 3 ||
            resumed.birthEpoch != model.birthEpoch ||
            std::count(resumed.birthEpoch.begin(), resumed.birthEpoch.end(), 1) != 1) {
            throw std::runtime_error("V4 checkpoint did not restore the epoch or SH-rest counters");
        }
        const auto sameTensor = [](const MTensor &a, const MTensor &b) {
            return a.defined() && b.defined() && a.shape() == b.shape() && a.dtype() == b.dtype() &&
                std::memcmp(a.data_ptr(), b.data_ptr(), a.nbytes()) == 0;
        };
        if (!sameTensor(model.mvStats, resumed.mvStats) ||
            !sameTensor(model.completedEpochStats, resumed.completedEpochStats) ||
            !sameTensor(model.featuresRest, resumed.featuresRest) ||
            !sameTensor(model.adam_exp_avg[4], resumed.adam_exp_avg[4]) ||
            !sameTensor(model.adam_exp_avg_sq[4], resumed.adam_exp_avg_sq[4])) {
            throw std::runtime_error("V4 checkpoint changed epoch statistics or SH-rest state");
        }
        if (!sameTensor(model.mortonTieRank, resumed.mortonTieRank) ||
            !sameTensor(model.mortonPhysicalOrder, resumed.mortonPhysicalOrder)) {
            throw std::runtime_error("V4 checkpoint changed Morton draw order");
        }
        const auto finish = [&](Model &candidate) {
            train(candidate, 7, 1);
            if (candidate.currentEpoch != 3 || candidate.completedEpochId != 2 ||
                candidate.completedEpochSteps != 2 || candidate.mvStats.defined()) {
                throw std::runtime_error("Training did not finish the resumed partial epoch");
            }
            train(candidate, 8, 0);
            if (candidate.currentEpoch != 4 || candidate.epochDownscale != 1 || candidate.epochStartStep != 8 ||
                candidate.completedEpochStats.defined() || candidate.mvStatsSteps != 1 ||
                candidate.epochCamerasCovered != 1 || candidate.postGrowthEpochPrunes != 1 ||
                candidate.shRestStepCount != 4) {
                throw std::runtime_error("Resolution change reused an epoch or reset the SH-rest clock");
            }
            return copyTensor(candidate.featuresRest);
        };
        const auto uninterrupted = finish(model);
        requireHyperNear("epoch_checkpoint_resume_sh_rest", uninterrupted, finish(resumed));
    }
    cleanup_msplat_metal();
    options = savedOptions;
}

void verifySparseEpochCollection() {
    auto &options = hyperSplatOptionsForTesting();
    const auto savedOptions = options;
    options = HyperSplatOptions::legacyBaseline();
    options.epochHyper = true;
    options.epochSparseCollect = true;
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    {
        const TemporaryCheckpoint checkpoint("easysplat-sparse-epoch.XXXXXX");
        const auto path = checkpoint.path().string();
        InputData input = makeHyperFixture();
        const Camera secondCamera = input.cameras.front();
        input.cameras.push_back(secondCamera);
        input.cameras.back().camToWorld[3] = 0.05f;
        Model model = makeModel(input);
        Model resumed = makeModel(input);
        for (auto *candidate : {&model, &resumed}) {
            candidate->warmupLength = 0;
            candidate->refineEvery = 4;
            candidate->stopSplitAt = 4;
            candidate->maxSteps = 3002;
        }
        if (model.epochCollectionEnd() != 500) {
            throw std::runtime_error("Sparse epoch utility extended beyond the last eligible refinement");
        }
        setUniformOpacity(model, 0.24f);
        std::fill_n(model.scales.data<float>(), model.scales.numel(), std::log(0.08f));
        const auto train = [&](Model &candidate, int step, int cameraIndex) {
            auto &camera = input.cameras[cameraIndex];
            auto &target = camera.getGPUImage(candidate.getDownscaleFactor(step));
            msplat_set_raster_iteration_context(step, cameraIndex);
            candidate.fullIteration(camera, step, target, 0.2f, cameraIndex);
            candidate.schedulersStep(step);
            msplat_commit();
            msplat_gpu_sync();
            candidate.afterTrain(step);
        };
        train(model, 1, 0);
        const auto *utility = model.mvStats.data<uint32_t>();
        std::vector<uint32_t> firstPass(utility, utility + model.mvStats.numel());
        if (std::none_of(firstPass.begin(), firstPass.end(), [](uint32_t value) { return value != 0; })) {
            throw std::runtime_error("Sparse epoch fixture did not supply utility for the first camera");
        }
        train(model, 2, 0);
        if (model.mvStatsSteps != 1 || model.epochCamerasCovered != 1 ||
            model.epochCameraFirstStep != std::vector<int32_t>{1, 0} ||
            std::memcmp(model.mvStats.data_ptr(), firstPass.data(), model.mvStats.nbytes()) != 0) {
            throw std::runtime_error("A duplicate camera changed sparse epoch utility");
        }
        model.saveCheckpoint(path, 2);
        if (resumed.loadCheckpoint(path) != 2 || resumed.mvStatsSteps != 1 ||
            resumed.epochCameraSeen != std::vector<uint8_t>{1, 0} ||
            resumed.epochCameraFirstStep != std::vector<int32_t>{1, 0} ||
            std::memcmp(resumed.mvStats.data_ptr(), firstPass.data(), resumed.mvStats.nbytes()) != 0) {
            throw std::runtime_error("Sparse checkpoint did not restore unique-camera utility");
        }

        // A rejected raster step has updated CPU coverage but leaves GPU utility untouched.
        resumed.epochCameraSeen[1] = 1;
        resumed.epochCameraFirstStep[1] = 3;
        ++resumed.epochCamerasCovered;
        ++resumed.mvStatsSteps;
        resumed.rewindTrainingCounters(2);
        if (resumed.mvStatsSteps != 1 || resumed.epochCamerasCovered != 1 ||
            resumed.epochCameraSeen != std::vector<uint8_t>{1, 0} ||
            resumed.epochCameraFirstStep != std::vector<int32_t>{1, 0}) {
            throw std::runtime_error("Sparse rewind did not restore accepted camera coverage");
        }
        train(resumed, 3, 1);
        if (resumed.completedEpochSteps != 2 || !resumed.completedEpochStats.defined() || resumed.mvStats.defined()) {
            throw std::runtime_error("The last unique camera did not complete the sparse epoch");
        }
        train(resumed, 4, 1);
        train(resumed, 5, 0);
        if (resumed.postGrowthEpochPrunes != 1 || resumed.mvStats.defined() || resumed.completedEpochStats.defined() ||
            resumed.mvStatsSteps != 0 || resumed.epochCamerasCovered != 0 || resumed.currentEpoch != 1) {
            throw std::runtime_error("Sparse utility was not retired after the post-growth prune");
        }
        resumed.saveCheckpoint(path, 5);
        if (model.loadCheckpoint(path) != 5 || model.postGrowthEpochPrunes != 1 || model.mvStats.defined()) {
            throw std::runtime_error("Sparse checkpoint reopened retired utility");
        }
        train(model, 6, 1);
        if (model.mvStats.defined() || model.completedEpochStats.defined()) {
            throw std::runtime_error("Resuming after the post-growth prune reallocated sparse utility");
        }
    }
    cleanup_msplat_metal();
    options = savedOptions;
    std::cout << "Sparse epoch collection, rewind and retirement passed\n";
}

void verifyEpochPruning() {
    auto &options = hyperSplatOptionsForTesting();
    const auto savedOptions = options;
    options = HyperSplatOptions::legacyBaseline();
    options.epochHyper = true;
    options.epochProtect = 0.125f;
    options.epochPruneFrac = 0.0f;
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    {
        const InputData input = makeHyperFixture();
        Model model = makeModel(input);
        model.completedEpochId = 1;
        model.completedEpochSteps = 1;
        model.currentEpoch = 2;
        model.completedEpochStats = gpu_zeros({model.num_active, Model::epochMVWords}, DType::Int32);
        const auto setStats = [&](int point, float peak, float contribution, uint32_t tiles) {
            auto *row = model.completedEpochStats.data<uint32_t>() + Model::epochMVWords * point;
            std::memcpy(row, &peak, sizeof(peak));
            std::memcpy(row + 6, &contribution, sizeof(contribution));
            row[7] = tiles;
        };
        for (int i = 0; i < model.num_active; ++i) setStats(i, 0.25f, 1.0f, 1);
        setStats(0, 0.001f, 0.001f, 1);          // Mature and below the dead threshold.
        setStats(1, 0.0f, 0.0f, 0);              // Born during the completed epoch.
        model.birthEpoch[1] = model.completedEpochId;
        setStats(2, options.epochProtect, 1.0f, 1);
        setStats(3, 0.078125f, 1.0f, 1);
        setStats(4, 0.09375f, 1.0f, 4);           // Higher peak, lower score after tile cost.
        const auto expectPruned = [&](int rankedRow) {
            const MTensor mask = model.epochPruneMask(600);
            if (!mask.defined() || mask.numel() != model.num_active) {
                throw std::runtime_error("Epoch pruning did not produce an aligned mask");
            }
            for (int i = 0; i < model.num_active; ++i) {
                if (mask.data<uint8_t>()[i] != uint8_t(i == 0 || i == rankedRow)) {
                    throw std::runtime_error("Epoch pruning selected the wrong row " + std::to_string(i));
                }
            }
        };
        expectPruned(-1);
        options.epochPruneFrac = 1.5f / model.num_active;
        expectPruned(4);
    }
    cleanup_msplat_metal();
    options = savedOptions;
}

void verifyFisherTopology() {
    auto &options = hyperSplatOptionsForTesting();
    const auto savedOptions = options;
    options = HyperSplatOptions::legacyBaseline();
    options.fisherOpt = options.fisherOBDPrune = options.fisherNewtonDensify = true;
    options.ctfSteps = 5;
    options.mortonSortEvery = 50;
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    {
        InputData input = makeHyperFixture();
        const Camera secondCamera = input.cameras.front();
        input.cameras.push_back(secondCamera);
        input.cameras.back().camToWorld[3] = 0.05f;
        Model model = makeModel(input);
        Model resumed = makeModel(input);
        setUniformOpacity(model, 0.24f);
        std::fill_n(model.scales.data<float>(), model.scales.numel(), std::log(0.08f));
        const auto train = [&](Model &candidate, int step, int camera) {
            enqueueStep(candidate, input.cameras[camera], step, camera);
            msplat_gpu_sync();
            candidate.afterTrain(step);
        };
        train(model, 1, 0);
        if (!model.fisherEpochOpacity.defined() || model.getDownscaleFactor(1) != 2) {
            throw std::runtime_error("Fisher did not start a half-resolution epoch");
        }
        const auto firstView = copyTensor(model.fisherEpochOpacity);
        if (*std::max_element(firstView.begin(), firstView.end()) <= 0.0f) {
            throw std::runtime_error("First camera recorded no opacity curvature");
        }
        train(model, 2, 0);
        if (model.epochCamerasCovered != 1 || !model.fisherEpochOpacity.defined() ||
            copyTensor(model.fisherEpochOpacity) != firstView) {
            throw std::runtime_error("Repeated camera changed Fisher epoch curvature");
        }
        train(model, 3, 1);
        if (!model.completedFisherEpochOpacity.defined() || model.fisherEpochOpacityBuffer.defined() ||
            model.completedEpochSteps != 2) {
            throw std::runtime_error("Fisher did not complete its unique-camera epoch");
        }
        const auto completed = copyTensor(model.completedFisherEpochOpacity);
        if (completed == firstView) throw std::runtime_error("Second camera recorded no opacity curvature");
        train(model, 4, 0);

        const MTensor *tensors[] = {&model.fisherMoments, &model.fisherEpochOpacity, &model.completedFisherEpochOpacity};
        const MTensor *restored[] = {&resumed.fisherMoments, &resumed.fisherEpochOpacity, &resumed.completedFisherEpochOpacity};
        std::vector<MTensor> original;
        for (const auto *tensor : tensors) original.push_back(tensor->cpu());
        // Force at least one change in physical order without altering the Fisher rows.
        std::fill_n(model.means.data<float>(), 3, 1.0e6f);
        std::fill_n(model.means.data<float>() + 3 * (model.num_active - 1), 3, -1.0e6f);
        model.reorderMorton();
        if (!model.mortonTieRank.defined()) throw std::runtime_error("Fisher Morton fixture did not reorder");
        const auto *originalIndex = model.mortonTieRank.data<int32_t>();
        for (size_t field = 0; field < original.size(); ++field) {
            const size_t bytes = original[field].stride0() * sizeof(float);
            for (int row = 0; row < model.num_active; ++row) {
                if (std::memcmp(tensors[field]->data<uint8_t>() + row * bytes,
                                original[field].data<uint8_t>() + originalIndex[row] * bytes, bytes) != 0) {
                    throw std::runtime_error("Morton sort detached a Fisher row");
                }
            }
        }

        const TemporaryCheckpoint checkpoint("easysplat-fisher.XXXXXX");
        model.saveCheckpoint(checkpoint.path().string(), 4);
        if (resumed.loadCheckpoint(checkpoint.path().string()) != 4 || resumed.epochStartStep != 4 ||
            resumed.epochCamerasCovered != 1 || resumed.completedEpochId != 0 ||
            !resumed.fisherEpochOpacityBuffer.defined() ||
            resumed.fisherEpochOpacityBuffer.size(0) != resumed.buf_capacity) {
            throw std::runtime_error("Fisher checkpoint did not restore both epoch windows");
        }
        for (size_t field = 0; field < original.size(); ++field) {
            if (restored[field]->shape() != tensors[field]->shape() ||
                std::memcmp(restored[field]->data_ptr(), tensors[field]->data_ptr(), tensors[field]->nbytes()) != 0) {
                throw std::runtime_error("Fisher checkpoint changed saved moment or epoch rows");
            }
        }
        train(resumed, 5, 0);
        if (resumed.fisherEpochOpacity.defined() || resumed.completedFisherEpochOpacity.defined()) {
            throw std::runtime_error("Half-resolution epoch curvature leaked into full resolution");
        }
        for (int row = 0; row < resumed.num_active; ++row) {
            if (resumed.fisherMoments.data<float>()[row * Model::fisherWords + Model::fisherEnergy] != 0.0f) {
                throw std::runtime_error("Resolution change did not clear Newton energy");
            }
        }
        train(resumed, 6, 0);
        if (!resumed.fisherEpochOpacity.defined() || resumed.epochDownscale != 1 || resumed.epochStartStep != 6) {
            throw std::runtime_error("Fisher did not start a fresh full-resolution epoch after resume");
        }
    }
    {
        // The dead row is free. The live OBD-Pareto cull uses the single ranked slot.
        options.mortonSortEvery = 0;
        options.softBudget = 10000;
        InputData input = makeHyperFixture();
        const Camera camera = input.cameras.front();
        input.cameras.push_back(camera);
        input.cameras.push_back(camera);
        // Degree zero has no SH-rest rows, so the Fisher rows set the scratch stride.
        Model model(input, 3, 0, 3000, 0, 1000, 100, 500, 30, 0.0002f, 0.01f, 4000, 0.05f, 3000, false);
        const int n = model.num_active;
        options.maxBirthFrac = 3.5f / n;
        options.epochPruneFrac = 1.5f / n;
        primeForDensification(model);
        setUniformOpacity(model, 0.4f);
        model.opacities.data<float>()[5] = -10.0f;
        std::fill_n(model.scales.data<float>(), model.scales.numel(), std::log(0.004f));
        std::fill_n(model.scales.data<float>() + 3 * 2, 3, std::log(0.05f));
        model.epochCamerasCovered = 2;
        model.currentEpoch = 2;
        model.completedEpochId = 1;
        model.completedEpochSteps = 3;
        model.birthEpoch[9] = 1;
        model.mvStats = gpu_zeros({n, Model::epochMVWords}, DType::Int32);
        model.completedEpochStats = gpu_zeros({n, Model::epochMVWords}, DType::Int32);
        model.fisherEpochOpacityBuffer = gpu_zeros({model.buf_capacity, 1}, DType::Float32);
        model.refreshViews();
        model.completedFisherEpochOpacity = gpu_zeros({n, 1}, DType::Float32);
        for (int row = 0; row < n; ++row) {
            auto *stats = model.completedEpochStats.data<uint32_t>() + row * Model::epochMVWords;
            const float peak = row == 6 ? 0.001f : (row == 7 || row == 8) ? 0.05f : row == 9 ? 0.0f : 0.25f;
            std::memcpy(stats, &peak, sizeof(peak));
            stats[3] = row == 0 ? 1 : row < 4 ? 2 : 0;
            stats[7] = row == 8 ? 4 : 1;
            model.completedFisherEpochOpacity.data<float>()[row] =
                row == 6 ? 100.0f : row == 8 ? 1.5f : 1.0f;
            model.featuresDc.data<float>()[3 * row] = float(row);
            model.fisherEpochOpacity.data<float>()[row] = 11.0f + row;
            auto *moment = model.fisherMoments.data<float>() + row * Model::fisherWords;
            for (int word = 0; word < Model::fisherEnergy; ++word) moment[word] = 1.0f + row + word;
        }
        const float energies[] = {200.0f, 40.0f, 30.0f, 100.0f};
        for (int row = 0; row < 4; ++row) {
            model.fisherMoments.data<float>()[row * Model::fisherWords + Model::fisherEnergy] = energies[row];
        }
        model.visCounts.data<float>()[1] = 2.0f;
        model.visCounts.data<float>()[3] = 10.0f;
        model.ensureCapacity(model.buf_capacity + 1);
        for (auto *tensor : {&model.fisherMomentsBuffer, &model.fisherEpochOpacityBuffer}) {
            auto *tail = tensor->data<float>() + n * tensor->stride0();
            std::fill(tail, tensor->data<float>() + tensor->numel(), 42.0f);
        }

        options.epochCostBeta = 0.0f;
        const auto pureOBD = model.epochPruneMask(600);
        if (!pureOBD.defined() || !pureOBD.data<uint8_t>()[6] || !pureOBD.data<uint8_t>()[7] ||
            pureOBD.data<uint8_t>()[8] || pureOBD.data<uint8_t>()[9]) {
            throw std::runtime_error("Pure OBD did not cull the dead row and the lowest live removal cost");
        }
        options.epochCostBeta = 0.5f;
        model.afterTrain(600);
        const auto *keep = model.densify_keep_flag.data<int32_t>();
        const int survivors = model.densify_keep_prefix.data<int32_t>()[n - 1];
        if (model.num_active != n - 1 || survivors != n - 4 || keep[2] || keep[5] || keep[6] ||
            !keep[7] || keep[8] || !keep[9] ||
            model.completedFisherEpochOpacity.defined()) {
            throw std::runtime_error("Fisher refinement chose the wrong native, split or OBD culls");
        }
        int clones = 0, splits = 0;
        for (int row = 0; row < model.num_active; ++row) {
            const int source = int(model.featuresDc.data<float>()[3 * row]);
            const bool newborn = row >= survivors;
            const auto *moment = model.fisherMoments.data<float>() + row * Model::fisherWords;
            if (newborn) {
                clones += source == 1;
                splits += source == 2;
            }
            for (int word = 0; word < Model::fisherEnergy; ++word) {
                if (moment[word] != (newborn ? 0.0f : 1.0f + source + word)) {
                    throw std::runtime_error("Compaction detached survivor curvature or inherited it in a child");
                }
            }
            if (moment[Model::fisherEnergy] != 0.0f ||
                model.fisherEpochOpacity.data<float>()[row] != (newborn ? 0.0f : 11.0f + source)) {
                throw std::runtime_error("Compaction lost active epoch curvature or retained stale energy");
            }
        }
        if (clones != 1 || splits != 2) throw std::runtime_error("Newton ranking did not respect the birth budget");
    }
    cleanup_msplat_metal();
    options = savedOptions;
    std::cout << "Fisher epoch, checkpoint, resolution and topology validation passed\n";
}

void verifyFisherOBDRouting() {
    auto &options = hyperSplatOptionsForTesting();
    const auto savedOptions = options;
    options = HyperSplatOptions::legacyBaseline();
    options.epochSparseCollect = true;
    options.retireTailStats = true;
    const auto run = [&](bool obd) {
        options.fisherOBDPrune = obd;
        cleanup_msplat_metal();
        msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
        msplat_set_geometry_adam_fusion_enabled_for_testing(true);
        InputData input = makeHyperFixture();
        const Camera second = input.cameras.front();
        input.cameras.push_back(second);
        input.cameras.back().camToWorld[3] = 0.05f;
        Model model = makeModel(input, 1);
        model.maxSteps = 8;
        model.stopSplitAt = model.stopScreenSizeAt = 4;
        setUniformOpacity(model, 0.24f);
        std::fill_n(model.scales.data<float>(), model.scales.numel(), std::log(0.08f));
        std::vector<float> firstView;
        for (int step = 1; step <= 4; ++step) {
            const int cameraIndex = step == 3 ? 1 : 0;
            const bool collectOpacity = obd && (step == 1 || step == 3);
            enqueueStep(model, input.cameras[cameraIndex], step, cameraIndex);
            msplat_gpu_sync();
            const auto route = msplat_last_fisher_routing_for_testing();
            if (route.lossGradientChannels != (collectOpacity ? 4u : 3u) ||
                route.rasterFisherWords != unsigned(collectOpacity) ||
                route.fisherGeometryDispatches != unsigned(collectOpacity) ||
                route.fisherSHDispatches != 0 || route.optimizerMode != 0 ||
                route.refreshCurvature || route.maskedLossGradient ||
                model.fisherUpdateCount != 0 || model.fisherMoments.defined()) {
                throw std::runtime_error("OBD-only selected the wrong Metal route at step " + std::to_string(step));
            }
            if (obd && step == 1) {
                firstView = copyTensor(model.fisherEpochOpacity);
                if (*std::max_element(firstView.begin(), firstView.end()) <= 0.0f) {
                    throw std::runtime_error("OBD-only first visit recorded no opacity curvature");
                }
            } else if (obd && step == 2) {
                if (model.epochCamerasCovered != 1 || copyTensor(model.fisherEpochOpacity) != firstView) {
                    throw std::runtime_error("OBD-only repeat visit changed opacity curvature");
                }
            } else if (obd && step == 3) {
                if (!model.epochComplete() || copyTensor(model.fisherEpochOpacity) == firstView) {
                    throw std::runtime_error("OBD-only second camera did not complete the epoch");
                }
            } else if (obd && (model.collectDensityStats(step) || model.fisherEpochOpacity.defined() ||
                               model.completedFisherEpochOpacity.defined())) {
                throw std::runtime_error("OBD-only tail retained retired epoch state");
            }
            model.afterTrain(step);
        }
        return snapshotModel(model);
    };
    const auto adam = run(false);
    const auto obd = run(true);
    requireSphericalHarmonicStateExercised("fisher_obd", obd);
    requireModelNear("fisher_obd_adam", adam, obd);
    cleanup_msplat_metal();
    options = savedOptions;
    std::cout << "fisher_obd_oracle raster_words=1,0,1,0 loss_channels=4,3,4,3 adam_parity=passed\n";
}

void verifyFisherStrided() {
    auto &options = hyperSplatOptionsForTesting();
    const auto savedOptions = options;
    options = HyperSplatOptions::legacyBaseline();
    options.fisherOpt = options.fisherOBDPrune = true;
    options.fisherMode = FisherMode::Hybrid;
    options.fisherStride = 8;
    const auto checkSchedule = [&](const std::array<int, 6> &counts) {
        constexpr std::array<int, 6> steps {32, 33, 34, 40, 41, 49};
        for (size_t i = 0; i < steps.size(); ++i) {
            if (options.expectedFisherUpdateCount(steps[i], 40) != counts[i]) {
                throw std::runtime_error("Strided Fisher host count diverged at step " + std::to_string(steps[i]));
            }
        }
    };
    checkSchedule({32, 33, 33, 33, 34, 35});
    options.fisherNewtonDensify = true;
    checkSchedule({32, 33, 34, 39, 40, 41});
    options.fisherNewtonDensify = false;
    std::cout << "fisher_strided_host_schedule passed\n" << std::flush;
    cleanup_msplat_metal();
    msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
    msplat_set_geometry_adam_fusion_enabled_for_testing(true);
    int refreshes = 0, cachedSteps = 0, epochOnlySteps = 0;
    double cachedDisplacement = 0.0, newbornDisplacement = 0.0;
    {
        InputData input = makeHyperFixture();
        const Camera second = input.cameras.front();
        input.cameras.push_back(second);
        input.cameras.back().camToWorld[3] = 0.05f;
        Model model = makeModel(input);
        Model resumed = makeModel(input);
        setUniformOpacity(model, 0.24f);
        std::fill_n(model.scales.data<float>(), model.scales.numel(), std::log(0.08f));

        const auto train = [&](Model &candidate, int step, int cameraIndex, bool refresh) {
            const bool epochOpacity = !candidate.epochCameraSeen[cameraIndex];
            enqueueStep(candidate, input.cameras[cameraIndex], step, cameraIndex);
            msplat_gpu_sync();
            const auto route = msplat_last_fisher_routing_for_testing();
            const unsigned words = refresh ? 17 : epochOpacity ? 1 : 0;
            const unsigned lossChannels = words ? 4 : 3;
            if (route.lossGradientChannels != lossChannels || route.rasterFisherWords != words ||
                route.refreshCurvature != refresh || route.optimizerMode != 3 ||
                route.fisherGeometryDispatches != 1 || route.fisherSHDispatches != 0 ||
                (!words && !route.maskedLossGradient)) {
                throw std::runtime_error("Strided Fisher selected the wrong Metal route at step " +
                                         std::to_string(step));
            }
            if (candidate.fisherUpdateCount != refreshes ||
                options.expectedFisherUpdateCount(step, candidate.stopSplitAt) != refreshes) {
                throw std::runtime_error("Strided Fisher update count diverged at step " + std::to_string(step));
            }
            return words;
        };

        constexpr int checkpointStep = 38;
        int newborn = -1;
        for (int step = 1; step <= 49; ++step) {
            const bool refresh = step <= 32 || step == 33 || step == 41 || step == 49;
            const int cameraIndex = step == 35 ? 1 : 0;
            refreshes += refresh;
            const auto beforeCache = refresh ? std::vector<float>{} : copyTensor(model.fisherMoments);
            const auto beforeMeans = step == 34 ? copyTensor(model.means) : std::vector<float>{};
            const auto beforeOpacity = step == 35 ? copyTensor(model.fisherEpochOpacity) : std::vector<float>{};
            const float rate = model.adam_lr[0];
            const unsigned words = train(model, step, cameraIndex, refresh);
            cachedSteps += words == 0;
            epochOnlySteps += words == 1;
            if (!refresh && copyTensor(model.fisherMoments) != beforeCache) {
                throw std::runtime_error("A skipped Fisher refresh changed the cached EMA");
            }
            if (step == 33) {
                // Clone one visible point between a refresh and the first cached update.
                constexpr int parent = 29;
                newborn = model.num_active;
                const int warmup = model.warmupLength;
                const int refine = model.refineEvery;
                model.warmupLength = 0;
                model.refineEvery = 11;
                primeForDensification(model);
                model.xysGradNorm.zero();
                model.xysGradNorm.data<float>()[parent] = 1.0f;
                std::fill_n(model.scales.data<float>() + 3 * parent, 3, std::log(0.008f));
                model.afterTrain(step);
                model.warmupLength = warmup;
                model.refineEvery = refine;
                if (model.num_active != newborn + 1 ||
                    !std::equal(model.means.data<float>() + 3 * parent,
                                model.means.data<float>() + 3 * parent + 3,
                                model.means.data<float>() + 3 * newborn)) {
                    throw std::runtime_error("Strided Fisher fixture did not clone its visible parent");
                }
                const float *cache = model.fisherMoments.data<float>() + Model::fisherWords * newborn;
                if (std::any_of(cache, cache + Model::fisherWords, [](float value) { return value != 0.0f; })) {
                    throw std::runtime_error("Newborn inherited a nonzero Fisher cache");
                }
                continue;
            }
            if (step == 34) {
                const auto *means = model.means.data<float>();
                const auto *secondMoment = model.adam_exp_avg_sq[0].data<float>();
                for (int row = 0; row < newborn; ++row) {
                    const float *cache = beforeCache.data() + row * Model::fisherWords;
                    for (int axis = 0; axis < 3; ++axis) {
                        const int i = 3 * row + axis;
                        if (!std::isfinite(means[i])) {
                            throw std::runtime_error("Cached Fisher produced a nonfinite position");
                        }
                        if ((cache[0] > 0 || cache[3] > 0 || cache[5] > 0) && secondMoment[i] == 0.0f) {
                            cachedDisplacement = std::max(cachedDisplacement, double(std::abs(means[i] - beforeMeans[i])));
                        }
                    }
                }
                const float beta1 = model.adam_beta1, beta2 = model.adam_beta2;
                const float bc1 = 1.0f - std::pow(beta1, step);
                const float bc2Sqrt = std::sqrt(1.0f - std::pow(beta2, step));
                for (int axis = 0; axis < 3; ++axis) {
                    const int i = 3 * newborn + axis;
                    const float first = model.adam_exp_avg[0].data<float>()[i];
                    const float gradient = first / (1.0f - beta1);
                    const float expectedSecond = (1.0f - beta2) * gradient * gradient;
                    const float expectedMean = beforeMeans[i] - rate / bc1 * first /
                        (std::sqrt(expectedSecond) / bc2Sqrt + model.adam_eps);
                    if (!(std::abs(secondMoment[i] - expectedSecond) <= 1e-5f * expectedSecond) ||
                        !(std::abs(means[i] - expectedMean) <= 3e-7f)) {
                        throw std::runtime_error("Zero-cache newborn did not use standard Adam");
                    }
                    newbornDisplacement = std::max(newbornDisplacement, double(std::abs(means[i] - beforeMeans[i])));
                }
            }
            if (step == 35 && std::equal(beforeOpacity.begin(), beforeOpacity.end(),
                                         model.fisherEpochOpacity.data<float>())) {
                throw std::runtime_error("The epoch-only Metal pass recorded no new opacity curvature");
            }
            model.afterTrain(step);
            if (step > checkpointStep) {
                train(resumed, step, cameraIndex, refresh);
                resumed.afterTrain(step);
                if (step == 49) {
                    requireHyperNear("fisher_strided_checkpoint_means", copyTensor(model.means),
                                     copyTensor(resumed.means), 2e-6f);
                    requireNear("fisher_strided_checkpoint_curvature", copyTensor(model.fisherMoments),
                                copyTensor(resumed.fisherMoments), 1e-8f, 1e-5f);
                }
            } else if (step == checkpointStep) {
                const TemporaryCheckpoint checkpoint("easysplat-fisher-strided.XXXXXX");
                model.saveCheckpoint(checkpoint.path().string(), step);
                if (resumed.loadCheckpoint(checkpoint.path().string()) != step ||
                    resumed.fisherUpdateCount != 33 || resumed.adam_step_count != step ||
                    copyTensor(resumed.fisherMoments) != copyTensor(model.fisherMoments)) {
                    throw std::runtime_error("Strided Fisher checkpoint lost its refresh clock or cache");
                }
            }
        }
        resumed.rewindTrainingCounters(40);
        if (resumed.fisherUpdateCount != 33 || resumed.adam_step_count != 40) {
            throw std::runtime_error("Training replay did not rewind the independent Fisher clock");
        }
    }
    cleanup_msplat_metal();
    options = savedOptions;
    if (refreshes != 35 || cachedSteps != 12 || epochOnlySteps != 2 ||
        !(cachedDisplacement > 0 && newbornDisplacement > 0)) {
        throw std::runtime_error("Strided Fisher fixture did not exercise all refresh, cached and newborn updates");
    }
    std::cout << "fisher_strided_oracle stride=8 steps=49 refreshes=" << refreshes
              << " cached_mode0=" << cachedSteps << " epoch_mode1=" << epochOnlySteps
              << " cached_displacement=" << cachedDisplacement
              << " newborn_adam_displacement=" << newbornDisplacement << " checkpoint_and_rewind=passed\n";
}

void verifyOursGroupedRelocation() {
    OursV2Options policy;
    policy.capMax = 65;
    policy.explore = OursExplore::None;
    configureOursV2(policy);
    for (int members : {2, 6, 65}) {
        auto input = makeHyperFixture();
        Model model = makeModel(input);
        constexpr double opacity = 0.87;
        constexpr double donorRadii[] = {0.34, 0.09, 0.17};
        constexpr simd_double3 center = {0.12, -0.21, -2.0};
        const auto rotation = simd_quaternion(0.65, simd_normalize(simd_double3{1, 2, 3}));
        for (int i = 0; i < 3; ++i) {
            model.means.data<float>()[i] = center[i];
            model.scales.data<float>()[i] = std::log(donorRadii[i]);
            model.quats.data<float>()[i + 1] = rotation.vector[i];
        }
        model.quats.data<float>()[0] = rotation.vector.w;
        setUniformOpacity(model, opacity);
        for (int row = 1; row < members; ++row) model.opacities.data<float>()[row] = -8.0f;
        model.absGradNorm = gpu_zeros({model.num_active}, DType::Float32);
        model.absGradNorm.data<float>()[0] = 1.0f;
        model.visCounts = gpu_empty({model.num_active}, DType::Float32);
        std::fill_n(model.visCounts.data<float>(), model.num_active, 1.0f);
        model.currentEpoch = 3;
        model.completedEpochId = model.oursConsumedEpoch = 2;
        model.oursActiveEpoch = gpu_zeros({model.num_active, OursEpochRow::words}, DType::Int32);
        model.oursCompletedEpoch = gpu_zeros({model.num_active, OursEpochRow::words}, DType::Int32);
        model.oursActiveEpoch.data<OursEpochRow>()[0].hessian = 2.0f;
        model.oursCompletedEpoch.data<OursEpochRow>()[0].hessian = 3.0f;
        model.adam_exp_avg[0].data<float>()[0] = 2.0f;
        model.fisherMoments.data<float>()[0] = 3.0f;
        model.fisherDcMoments.data<float>()[0] = 4.0f;
        for (int row = 1; row < members; ++row) {
            model.oursActiveEpoch.data<OursEpochRow>()[row].tiles = 8;
            model.oursCompletedEpoch.data<OursEpochRow>()[row].tiles = 8;
            model.adam_exp_avg[0].data<float>()[3 * row] = 9.0f;
            model.fisherMoments.data<float>()[Model::fisherWords * row] = 9.0f;
            model.fisherDcMoments.data<float>()[6 * row] = 9.0f;
        }
        model.refineOursV2(500);
        if (model.num_active != 65 || model.absGradNorm.defined() ||
            model.adam_exp_avg[0].data<float>()[0] != 2.0f ||
            model.fisherMoments.data<float>()[0] != 3.0f || model.fisherDcMoments.data<float>()[0] != 4.0f ||
            model.oursActiveEpoch.data<OursEpochRow>()[0].hessian != 2.0f ||
            model.oursCompletedEpoch.data<OursEpochRow>()[0].hessian != 3.0f) {
            throw std::runtime_error("ours_v2 changed the donor optimizer or statistics");
        }

        const double alpha = 1.0 / (1.0 + std::exp(-double(model.opacities.data<float>()[0])));
        // High-resolution quadrature is independent of the production binomial/Simpson branches.
        double integral = 0;
        for (int j = 0; j < 16384; ++j) {
            const double x = (j + 0.5) * (12.0 / 16384);
            integral -= std::expm1(members * std::log1p(-alpha * std::exp(-0.5 * x * x)));
        }
        integral *= (12.0 / 16384) / std::sqrt(std::acos(-1.0) / 2);
        const double radius = opacity / integral;
        if (std::abs(-std::expm1(members * std::log1p(-alpha)) - opacity) > 2e-7) {
            throw std::runtime_error("ours_v2 relocation did not preserve center transmittance");
        }

        const auto donorFrame = simd_matrix3x3(rotation);
        simd_double3 mean = {};
        simd_double3x3 covariance = {};
        for (int row = 0; row < members; ++row) {
            const auto *xyz = model.means.data<float>() + 3 * row;
            const auto *logs = model.scales.data<float>() + 3 * row;
            const auto *q = model.quats.data<float>() + 4 * row;
            const simd_double3 offset = simd_double3{xyz[0], xyz[1], xyz[2]} - center;
            mean += offset / members;
            const auto frame = simd_matrix3x3(simd_normalize(simd_quatd{{q[1], q[2], q[3], q[0]}}));
            for (int axis = 0; axis < 3; ++axis) {
                const auto basis = frame.columns[axis];
                const auto variance = std::exp(2.0 * logs[axis]);
                for (int col = 0; col < 3; ++col) covariance.columns[col] += variance * basis[col] * basis / members;
            }
            for (int col = 0; col < 3; ++col) covariance.columns[col] += offset[col] * offset / members;
            if (members == 2 && simd_length(offset - (row == 0 ? 1.0 : -1.0) *
                    (policy.splitGamma * radius * donorRadii[0]) * donorFrame.columns[0]) > 2e-7) {
                throw std::runtime_error("ours_v2 pair missed the exact largest-axis displacement");
            }
            if (row > 0 && (model.birthEpoch[row] != model.currentEpoch ||
                model.oursActiveEpoch.data<OursEpochRow>()[row].tiles ||
                model.oursCompletedEpoch.data<OursEpochRow>()[row].tiles ||
                model.adam_exp_avg[0].data<float>()[3 * row] != 0.0f ||
                model.fisherMoments.data<float>()[Model::fisherWords * row] != 0.0f ||
                model.fisherDcMoments.data<float>()[6 * row] != 0.0f)) {
                throw std::runtime_error("ours_v2 relocation retained destination statistics or moments");
            }
        }
        simd_double3x3 expected = {};
        for (int axis = 0; axis < 3; ++axis) {
            const auto v = donorFrame.columns[axis];
            const double variance = std::pow(donorRadii[axis] * radius, 2);
            for (int col = 0; col < 3; ++col) expected.columns[col] += variance * v[col] * v;
        }
        if (simd_length(mean) > 2e-7) throw std::runtime_error("ours_v2 relocation did not preserve the group mean");
        for (int col = 0; col < 3; ++col) {
            if (simd_length(covariance.columns[col] - expected.columns[col]) > 2e-7) {
                throw std::runtime_error("ours_v2 relocation did not preserve the corrected group covariance");
            }
        }
    }
    policy.capMax = 68;
    configureOursV2(policy);
    {
        auto input = makeHyperFixture();
        Model model = makeModel(input);
        model.maxCapacity = 67; // The memory ceiling admits two of the three requested appends.
        model.currentEpoch = 5;
        setUniformOpacity(model, 0.1f);
        model.opacities.data<float>()[1] = -8.0f;
        model.oursActiveEpoch = gpu_zeros({65, OursEpochRow::words}, DType::Int32);
        model.absGradNorm = gpu_zeros({65}, DType::Float32);
        model.visCounts = gpu_empty({65}, DType::Float32);
        std::fill_n(model.visCounts.data<float>(), 65, 1.0f);
        model.absGradNorm.data<float>()[0] = 1.0f;
        for (int row = 0; row < 65; ++row) {
            model.featuresDc.data<float>()[3 * row] = float(row + 1);
            model.oursActiveEpoch.data<OursEpochRow>()[row].tiles = row + 1;
        }
        model.reorderMorton();
        if (!model.mortonTieRank.defined()) throw std::runtime_error("ours_v2 append fixture did not reorder");
        model.refineOursV2(500);
        model.reorderMorton();
        if (model.num_active != 67 || std::count(model.birthEpoch.begin(), model.birthEpoch.end(), 5) != 3) {
            throw std::runtime_error("ours_v2 did not respect append capacity");
        }
        for (int row = 0; row < model.num_active; ++row) {
            const int label = int(model.featuresDc.data<float>()[3 * row]);
            const bool newborn = model.birthEpoch[row] == 5;
            const auto rank = model.mortonTieRank.data<int32_t>()[row];
            if (label == 2 || (newborn && label != 1) ||
                model.oursActiveEpoch.data<OursEpochRow>()[row].tiles != uint64_t(newborn ? 0 : label) ||
                model.mortonPhysicalOrder.data<int32_t>()[rank] != row) {
                throw std::runtime_error("ours_v2 lost aligned rows after replacement, append, or Morton reorder");
            }
        }
    }
    std::cout << "ours_v2_grouped_relocation passed (2, 6, 65 members)\n";
    std::cout << "ours_v2_append_capacity_and_morton passed\n";
}

void verifyOursPeakTileGate() {
    OursV2Options policy;
    policy.capMax = 65;
    policy.obdFrac = 0.02; // One scored victim in this 65-row fixture.
    policy.explore = OursExplore::None;
    configureOursV2(policy);
    auto input = makeHyperFixture();
    input.cameras.resize(3, input.cameras.front());
    Model model = makeModel(input);
    std::fill(std::begin(model.adam_lr), std::end(model.adam_lr), 0.0f);
    auto &camera = input.cameras.front();
    auto target = camera.getGPUImage(1);
    const auto observe = [&](int step, int view) {
        msplat_set_raster_iteration_context(step, view);
        model.fullIteration(camera, step, target, 0.2f, view);
        msplat_gpu_sync();
    };
    observe(1, 0);
    const auto *active = model.oursActiveEpoch.data<OursEpochRow>();
    int visible = 0;
    while (visible < model.num_active &&
           !(active[visible].peak[0] > 0 && active[visible].hessian > 0 && active[visible].tiles > 0)) ++visible;
    if (visible >= model.num_active) throw std::runtime_error("ours_v2 raster did not produce usable epoch stats");
    const auto first = active[visible];
    observe(2, 0);
    if (active[visible].peak[1] != 0 || active[visible].hessian != first.hessian ||
        active[visible].tiles != first.tiles || model.epochCamerasCovered != 1) {
        throw std::runtime_error("ours_v2 counted the same camera twice in an epoch");
    }
    observe(3, 1);
    if (active[visible].peak[1] != first.peak[0] || active[visible].peak[2] != 0) {
        throw std::runtime_error("ours_v2 lost a two-camera peak tie");
    }
    observe(4, 2);
    model.afterTrain(4);
    const auto triple = model.oursCompletedEpoch.data<OursEpochRow>()[visible];
    if (triple.peak[2] != first.peak[0] || std::abs(triple.hessian - 3 * first.hessian) > 1e-5f * triple.hessian ||
        triple.tiles != 3 * first.tiles || model.completedEpochId != 0 || model.epochCamerasCovered != 0) {
        throw std::runtime_error("ours_v2 did not publish the three-camera epoch");
    }

    auto *rows = model.oursCompletedEpoch.data<OursEpochRow>();
    std::fill_n(rows, model.num_active, OursEpochRow{1.0f, {0.2f, 0.2f, 0.0f}, 0});
    rows[0] = {0.0f, {0.2f, 0.1f, 0.0f}, 1}; // Cheapest, rejected by tile gate.
    rows[1] = {2.0f, {0.2f, 0.1f, 0.0f}, 2}; // Lower median, ties the next rows.
    rows[2] = {4.0f, {0.2f, 0.1f, 0.0f}, 4};
    rows[3] = {8.0f, {0.2f, 0.1f, 0.0f}, 8};
    rows[4] = {1.0f, {0.2f, 0.1f, 0.0f}, 0}; // Zero tiles remain eligible.
    rows[5] = {0.0f, {0.2f, 0.12f, 0.0f}, 2}; // Threshold equality protects the row.
    rows[6] = {0.0f, {0.2f, 0.1f, 0.0f}, 2}; // Birth in the completed epoch protects it.
    setUniformOpacity(model, 0.1f);
    model.currentEpoch = 2;
    model.completedEpochId = 1;
    model.birthEpoch[6] = 1;
    model.refineOursV2(500);
    if (model.birthEpoch[1] != 2 || model.oursConsumedEpoch != 1 ||
        std::count(model.birthEpoch.begin(), model.birthEpoch.end(), 2) != 1) {
        throw std::runtime_error("ours_v2 lower median, peak, birth, or tie ordering picked the wrong victim");
    }
    model.refineOursV2(600);
    if (std::count(model.birthEpoch.begin(), model.birthEpoch.end(), 2) != 1) {
        throw std::runtime_error("ours_v2 reused an already consumed epoch");
    }
    std::cout << "ours_v2_cross_camera_peaks_and_lower_median passed\n";
}

void verifyOursPriorRegularization() {
    auto &options = hyperSplatOptionsForTesting();
    const auto saved = options;
    OursV2Options policy;
    policy.explore = OursExplore::None;
    policy.refineStop = 1; // Priors must remain active after density refinement stops.
    auto input = makeHyperFixture();
    std::vector<float> legacyScales;
    {
        const Model legacy = makeModel(input);
        if (legacy.adam_eps != 1e-8f || legacy.opacities.data<float>()[0] != std::log(0.1f / 0.9f)) {
            throw std::runtime_error("ours_v2 changed legacy initialization");
        }
        legacyScales = copyTensor(legacy.scales);
    }
    constexpr double paramTolerance = 2e-6;
    constexpr double momentTolerance = 2e-5;
    constexpr double firstFloor = 1e-25, secondFloor = 1e-38;
    struct Route { const char *name; bool fisher; FisherMode mode; FisherGroups groups; };
    const Route routes[] = {
        {"adam", false, FisherMode::Cov3, FisherGroups::Means},
        {"cov3", true, FisherMode::Cov3, FisherGroups::Means},
        {"fisher_geom", true, FisherMode::Hybrid, FisherGroups::Geom},
    };
    for (const auto &route : routes) {
        cleanup_msplat_metal();
        msplat_set_geometry_adam_fusion_enabled_for_testing(true);
        options = saved;
        options.fisherOpt = route.fisher;
        options.fisherMode = route.mode;
        options.fisherGroups = route.groups;
        configureOursV2(policy);
        Model model = makeModel(input);
        const auto initialScales = copyTensor(model.scales);
        if (model.adam_eps != 1e-15f || model.opacities.data<float>()[0] != 0.0f) {
            throw std::runtime_error("ours_v2 initial opacity or Adam epsilon differs from the defaults");
        }
        for (size_t i = 0; i < initialScales.size(); ++i) {
            if (std::abs(initialScales[i] - (legacyScales[i] + std::log(0.1))) > paramTolerance) {
                throw std::runtime_error("ours_v2 initial scale multiplier differs from the default");
            }
        }
        if (route.fisher && route.mode == FisherMode::Cov3) {
            // A rank-one block with no damping exercises the epsilon floor in its null space.
            options.fisherDamp = 0.0f;
            model.fisherMoments.data<float>()[Model::fisherWords] = 1.0f;
        }
        const float logits[] = {0.0f, -2.0f, 3.0f, -80.0f, 80.0f, -40.0f, 40.0f};
        const float logs[][3] = {
            {-17.0f, -2.0f, -24.6f}, {-2.0f, -24.6f, -17.0f}, {-24.6f, -17.0f, -2.0f},
            {10.0f, 12.0f, -30.0f}, {12.0f, 9.0f, 10.0f}, {-30.0f, -2.0f, -17.0f}, {9.0f, -24.6f, -30.0f},
        };
        const auto cases = int(std::size(logits));
        for (int row = 0; row < model.num_active; ++row) {
            const int sample = row % cases;
            model.opacities.data<float>()[row] = logits[sample];
            // Boundary scales and logits are behind the camera. Leave the first three rows visible.
            if (sample >= 3) model.means.data<float>()[3 * row + 2] = 2.0f;
            for (int c = 0; c < 3; ++c) model.scales.data<float>()[3 * row + c] = logs[sample][c];
        }
        // Black splats over black with a black target isolate the priors from the image loss.
        std::fill_n(model.featuresDc.data<float>(), model.featuresDc.numel(), -4.0f);
        auto &camera = input.cameras.front();
        auto target = gpu_zeros({camera.height, camera.width, 3}, DType::Float32);
        const auto means = copyTensor(model.means);
        const auto quats = copyTensor(model.quats);
        model.fullIteration(camera, 1, target, 0.0f, 0);
        msplat_gpu_sync();
        const auto routing = msplat_last_fisher_routing_for_testing();
        if (routing.fisherGeometryDispatches != unsigned(route.fisher) ||
            copyTensor(model.means) != means || copyTensor(model.quats) != quats) {
            throw std::runtime_error("ours_v2 prior oracle did not isolate the requested geometry kernel");
        }

        double maxParamError = 0.0, maxMomentRelativeError = 0.0;
        const auto check = [&](int group, int i, float before, double g, const MTensor &params) {
            const double m = (1.0 - model.adam_beta1) * g;
            const double v = (1.0 - model.adam_beta2) * g * g;
            const double expected = before - model.adam_lr[group] * g / (std::abs(g) + policy.adamEps);
            const double paramError = std::abs(params.data<float>()[i] - expected);
            const double mError = std::abs(model.adam_exp_avg[group].data<float>()[i] - m);
            const double vError = std::abs(model.adam_exp_avg_sq[group].data<float>()[i] - v);
            if (!(paramError <= paramTolerance && mError <= firstFloor + momentTolerance * std::abs(m) &&
                  vError <= secondFloor + momentTolerance * std::abs(v))) {
                throw std::runtime_error(std::string("ours_v2 prior oracle ") + route.name +
                    " differs from FP64 at group " + std::to_string(group) + " element " + std::to_string(i));
            }
            maxParamError = std::max(maxParamError, paramError);
            if (std::abs(m) > firstFloor) maxMomentRelativeError = std::max(maxMomentRelativeError, mError / std::abs(m));
            if (std::abs(v) > secondFloor) maxMomentRelativeError = std::max(maxMomentRelativeError, vError / std::abs(v));
        };
        const double n = model.num_active;
        for (int row = 0; row < model.num_active; ++row) {
            const int sample = row % cases;
            const int radius = model.radii.data<int32_t>()[row];
            if ((sample < 3 && radius <= 0) || (sample >= 3 && radius != 0)) {
                throw std::runtime_error("ours_v2 prior oracle visibility differs from the fixture");
            }
            const double alpha = 1.0 / (1.0 + std::exp(-std::clamp(double(logits[sample]), -40.0, 40.0)));
            check(5, row, logits[sample], policy.lambdaOpac * alpha * (1.0 - alpha) / n, model.opacities);
            for (int c = 0; c < 3; ++c) {
                const float logScale = logs[sample][c];
                check(1, 3 * row + c, logScale, policy.lambdaScale * std::exp(std::min(double(logScale), 10.0)) / (3 * n),
                      model.scales);
            }
        }
        std::cout << "ours_v2_prior_regularization_oracle " << route.name << " passed max_param_abs="
                  << maxParamError << " max_moment_rel=" << maxMomentRelativeError << '\n';
    }
    cleanup_msplat_metal();
    options = saved;
}

void verifyOursCheckpointReplay() {
    OursV2Options policy;
    policy.refineStop = 9;
    configureOursV2(policy);
    struct Result {
        ModelSnapshot model;
        std::vector<float> cov3, dc, gradients;
        std::vector<OursEpochRow> active, completed;
        std::vector<int32_t> birth, firstSteps;
        std::vector<uint8_t> cameraMask;
        int current, completedId, consumed, covered;
    };
    const auto run = [&](bool resumeWithReplay) -> Result {
        cleanup_msplat_metal();
        msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
        msplat_set_raster_fallback_count(0);
        msplat_set_force_exact_for_testing(true);
        auto input = makeHyperFixture(true);
        input.cameras.resize(3, input.cameras.front());
        auto &camera = input.cameras.front();
        Model model = makeModel(input);
        configureOverflowReferenceModel(model);
        // Keep the synthetic, tile-overflow fixture stable while making exploration measurable.
        model.adam_lr[0] = model.means_lr_init = model.means_lr_final = 1e-9f;
        model.densitySeed = 0x9b009f8a0251072dULL;
        auto *moments = model.fisherMoments.data<float>();
        for (int row = 0; row < model.num_active; ++row) {
            moments[7 * row] = 1.0f;
            moments[7 * row + 1] = 0.2f;
            moments[7 * row + 3] = 2.0f;
            moments[7 * row + 5] = 4.0f;
        }
        const auto startingMeans = copyTensor(model.means);
        primeExactWorkspace(model, camera, 1, 0);
        model.rewindTrainingCounters(0);
        const int views[] = {0, 0, 1, 2, 0, 0, 1, 2, 0};
        const auto train = [&](Model &state, int step) { enqueueStep(state, camera, step, views[step]); };
        for (int step = 1; step <= 3; ++step) train(model, step);
        msplat_gpu_sync();
        model.afterTrain(3);
        if (startingMeans == copyTensor(model.means) || model.completedEpochId != 0) {
            throw std::runtime_error("ours_v2 replay fixture missed exploration or epoch completion");
        }
        model.oursConsumedEpoch = 0;
        train(model, 4);
        train(model, 5);
        msplat_gpu_sync();

        const TemporaryCheckpoint checkpoint("easysplat-ours-v2.XXXXXX");
        Model resumed = makeModel(input);
        if (resumeWithReplay) {
            model.saveCheckpoint(checkpoint.path().string(), 5);
            double OursV2Options::* const fields[] = {
                &OursV2Options::lambdaOpac, &OursV2Options::lambdaScale, &OursV2Options::initOpacity,
                &OursV2Options::initScaleMult, &OursV2Options::adamEps,
            };
            for (auto field : fields) {
                auto mismatch = policy;
                mismatch.*field *= 0.5;
                configureOursV2(mismatch);
                try {
                    resumed.loadCheckpoint(checkpoint.path().string());
                    throw std::runtime_error("ours_v2 checkpoint accepted a changed prior or initialization setting");
                } catch (const std::runtime_error &error) {
                    if (std::string(error.what()) != "Checkpoint HyperSplat policy does not match the current flags") throw;
                }
            }
            configureOursV2(policy);
            resumed.adam_eps = 1e-8f;
            if (resumed.loadCheckpoint(checkpoint.path().string()) != 5 || resumed.densitySeed != model.densitySeed ||
                resumed.epochCameraSeen != model.epochCameraSeen || resumed.oursConsumedEpoch != 0 ||
                resumed.adam_eps != 1e-15f || copyTensor(resumed.scales) != copyTensor(model.scales) ||
                copyTensor(resumed.opacities) != copyTensor(model.opacities)) {
                throw std::runtime_error("ours_v2 checkpoint did not restore exact optimizer or mid-epoch state");
            }
        }
        Model &state = resumeWithReplay ? resumed : model;
        if (resumeWithReplay) msplat_set_exact_execution_capacity_for_testing(2048);
        train(state, 6);
        train(state, 7);
        msplat_gpu_sync_for_raster_replay();
        if (resumeWithReplay) {
            const auto failure = msplat_get_raster_stats();
            if (!failure.capacity_exceeded || failure.first_overflow_iteration != 6 ||
                failure.first_overflow_camera != 1 || failure.dropped_intersection_count) {
                throw std::runtime_error("ours_v2 test did not force a guarded exact-raster replay");
            }
            state.rewindTrainingCounters(5);
            state.schedulersStep(5);
            msplat_grow_exact_raster_capacity(failure.latest_intersection_count);
            msplat_clear_raster_capacity_failure();
            train(state, 6);
            train(state, 7);
            msplat_gpu_sync_for_raster_replay();
        }
        if (msplat_get_raster_stats().capacity_exceeded || !state.epochComplete()) {
            throw std::runtime_error("ours_v2 replay did not commit its full camera window");
        }
        // Publish the epoch at its successful boundary, then capture another partial epoch.
        state.afterTrain(7);
        train(state, 8);
        msplat_gpu_sync();
        const auto *rows = state.oursCompletedEpoch.data<OursEpochRow>();
        const auto *active = state.oursActiveEpoch.data<OursEpochRow>();
        return {snapshotModel(state), copyTensor(state.fisherMoments), copyTensor(state.fisherDcMoments),
                copyTensor(state.absGradNorm), {active, active + state.num_active},
                {rows, rows + state.num_active}, state.birthEpoch,
                state.epochCameraFirstStep, state.epochCameraSeen, state.currentEpoch, state.completedEpochId,
                state.oursConsumedEpoch, state.epochCamerasCovered};
    };
    const auto uninterrupted = run(false);
    const auto replayed = run(true);
    requireModelNear("ours_v2_checkpoint_exact_replay", uninterrupted.model, replayed.model);
    requireHyperNear("ours_v2_replay_cov3", uninterrupted.cov3, replayed.cov3, 2e-6f);
    requireHyperNear("ours_v2_replay_dc", uninterrupted.dc, replayed.dc, 2e-6f);
    requireHyperNear("ours_v2_replay_absgrad", uninterrupted.gradients, replayed.gradients, 2e-6f);
    if (uninterrupted.birth != replayed.birth || uninterrupted.firstSteps != replayed.firstSteps ||
        uninterrupted.cameraMask != replayed.cameraMask || uninterrupted.current != replayed.current ||
        uninterrupted.completedId != replayed.completedId || uninterrupted.consumed != replayed.consumed ||
        uninterrupted.covered != replayed.covered) {
        throw std::runtime_error("ours_v2 checkpoint replay changed epoch state");
    }
    const auto requireEpoch = [](const std::vector<OursEpochRow> &expected,
                                 const std::vector<OursEpochRow> &actual) {
        for (size_t row = 0; row < expected.size(); ++row) {
            const auto &a = expected[row], &b = actual[row];
            if (a.tiles != b.tiles || std::abs(a.hessian - b.hessian) > 2e-6f * std::max(1.0f, a.hessian)) {
                throw std::runtime_error("ours_v2 checkpoint replay changed curvature or tiles");
            }
            for (int i = 0; i < 3; ++i) {
                if (std::abs(a.peak[i] - b.peak[i]) > 2e-6f) {
                    throw std::runtime_error("ours_v2 checkpoint replay changed camera peaks");
                }
            }
        }
    };
    requireEpoch(uninterrupted.active, replayed.active);
    requireEpoch(uninterrupted.completed, replayed.completed);
    cleanup_msplat_metal();
    std::cout << "ours_v2_checkpoint_exact_raster_replay passed\n";
}

void verifyOursExploration() {
    const auto run = [](OursExplore mode) {
        OursV2Options policy;
        policy.explore = mode;
        policy.refineStop = 2;
        configureOursV2(policy);
        auto input = makeHyperFixture();
        Model model = makeModel(input);
        auto &camera = input.cameras.front();
        auto target = camera.getGPUImage(1);
        setUniformOpacity(model, overflowReferenceOpacity);
        model.adam_lr[0] = 0.5f;
        // Hold the noise gate and radius fixed while comparing the exploration modes.
        model.adam_lr[1] = model.adam_lr[5] = 0.0f;
        for (int row = 0; row < model.num_active; ++row) {
            // Invisible rows still explore, with an unchanged optimizer and known geometry.
            model.means.data<float>()[3 * row + 2] = 2.0f;
            const float radii[] = {0.05f, 0.1f, 0.2f};
            for (int axis = 0; axis < 3; ++axis) model.scales.data<float>()[3 * row + axis] = std::log(radii[axis]);
            auto *cov = model.fisherMoments.data<float>() + Model::fisherWords * row;
            cov[0] = 1.0f;
            cov[3] = 5.0f;
            cov[5] = 25.0f;
        }
        const auto start = copyTensor(model.means);
        msplat_set_raster_iteration_context(1, 0);
        model.fullIteration(camera, 1, target, 0.2f, 0);
        msplat_gpu_sync();
        const auto centers = copyTensor(model.means);
        double largest = 0;
        for (int row = 0; row < model.num_active; ++row) {
            double lengthSquared = 0;
            for (int axis = 0; axis < 3; ++axis) {
                const auto i = 3 * row + axis;
                lengthSquared += std::pow(centers[i] - start[i], 2);
            }
            largest = std::max(largest, std::sqrt(lengthSquared));
        }
        if (mode == OursExplore::None ? largest != 0 : std::abs(largest - 0.1) > 2e-7) {
            throw std::runtime_error("ours_v2 exploration missed its radius cap or none mode");
        }
        model.afterTrain(1);
        msplat_set_raster_iteration_context(2, 0);
        model.fullIteration(camera, 2, target, 0.2f, 0);
        msplat_gpu_sync();
        model.afterTrain(2);
        if (copyTensor(model.means) != centers || model.oursActiveEpoch.defined() ||
            model.oursCompletedEpoch.defined() || model.absGradNorm.defined()) {
            throw std::runtime_error("ours_v2 retained exploration or epoch stats at refine_stop");
        }
        return centers;
    };
    const auto cov3 = run(OursExplore::Cov3Sgld);
    const auto mcmc = run(OursExplore::Mcmc);
    (void)run(OursExplore::None);
    if (cov3 == mcmc) throw std::runtime_error("ours_v2 did not shape exploration with Cov3");
    std::cout << "ours_v2_exploration_modes_and_cutoff passed\n";
}


void verifyOursLatePriorsAndTileCost() {
    auto &options = hyperSplatOptionsForTesting();
    const auto saved = options;
    OursV2Options policy;
    policy.explore = OursExplore::None;
    policy.refineStop = 2;
    policy.gradAccumLate = 2;
    policy.postRefineRegScale = 0.0;
    configureOursV2(policy);
    {
        auto input = makeHyperFixture();
        Model model = makeModel(input);
        std::fill_n(model.featuresDc.data<float>(), model.featuresDc.numel(), -4.0f);
        auto &camera = input.cameras.front();
        auto target = gpu_zeros({camera.height, camera.width, 3}, DType::Float32);
        model.fullIteration(camera, 1, target, 0.0f, 0);
        msplat_gpu_sync();
        const float opacity = model.adam_exp_avg[5].data<float>()[0];
        const float scale = model.adam_exp_avg[1].data<float>()[0];
        if (!(opacity > 0 && scale > 0)) throw std::runtime_error("ours prior cutoff fixture missed both priors");
        for (int step = 2; step <= 4; ++step) {
            model.fullIteration(camera, step, target, 0.0f, 0);
            msplat_gpu_sync();
            const int decayCount = step == 4 ? 2 : 1;
            const float decay = std::pow(model.adam_beta1, decayCount);
            if (std::abs(model.adam_exp_avg[5].data<float>()[0] - decay * opacity) > 1e-10f ||
                std::abs(model.adam_exp_avg[1].data<float>()[0] - decay * scale) > 1e-10f) {
                throw std::runtime_error("ours priors did not stop at the exclusive refinement cutoff");
            }
        }
    }
    policy.refineStop = 0;
    policy.capMax = 65;
    policy.obdFrac = 0.02;
    policy.medianTileGate = false;
    for (auto cost : {OursObdTileCost::Power, OursObdTileCost::Log1p}) {
        policy.obdTileCost = cost;
        configureOursV2(policy);
        auto input = makeHyperFixture();
        Model model = makeModel(input);
        model.oursCompletedEpoch = gpu_zeros({65, OursEpochRow::words}, DType::Int32);
        auto *rows = model.oursCompletedEpoch.data<OursEpochRow>();
        std::fill_n(rows, 65, OursEpochRow{1.0f, {0.2f, 0.2f, 0.0f}, 0});
        // Power: 1/1 > 5/15. Log: 1/log(2) < 5/log(16).
        rows[1] = {1.0f, {0.1f, 0.0f, 0.0f}, 0};
        rows[2] = {5.0f, {0.1f, 0.0f, 0.0f}, 15};
        model.currentEpoch = 2;
        model.completedEpochId = 1;
        setUniformOpacity(model, 0.1f);
        model.refineOursV2(500);
        const int victim = cost == OursObdTileCost::Power ? 2 : 1;
        if (model.birthEpoch[victim] != 2 ||
            std::count(model.birthEpoch.begin(), model.birthEpoch.end(), 2) != 1) {
            throw std::runtime_error("ours OBD tile transform chose the wrong victim");
        }
    }
    options = saved;
    std::cout << "ours_late_priors_and_obd_tile_cost passed\n";
}

void verifyOursLateGradientMean(int views, int period) {
    auto &options = hyperSplatOptionsForTesting();
    const auto saved = options;
    cleanup_msplat_metal();
    msplat_set_geometry_adam_fusion_enabled_for_testing(true);
    OursV2Options policy;
    policy.explore = OursExplore::None;
    policy.refineStop = 1;
    policy.postRefineRegScale = 0;
    options.fisherOpt = false;
    configureOursV2(policy);

    auto input = makeHyperFixture();
    input.cameras.resize(3, input.cameras.front());
    for (float &v : input.cameras[1].image.data) v = 0.7f - v;
    input.cameras[2].camToWorld[0] = input.cameras[2].camToWorld[10] = -1.0f;
    const auto prepare = [](Model &model) {
        for (int row = 0; row < model.num_active; ++row) {
            for (int c = 0; c < 3; ++c) model.scales.data<float>()[3 * row + c] = std::log(0.08f + 0.04f * c);
        }
        model.rewindTrainingCounters(1);
    };
    const auto view = [&](Model &model, int index) {
        auto &camera = input.cameras[index == views - 1 ? 2 : index];
        auto target = camera.getGPUImage(1);
        model.fullIteration(camera, 2 + index, target, 0.2f, index);
        msplat_commit();
    };
    std::array<std::vector<float>, Model::N_ADAM_GROUPS> meanGradient;
    std::vector<uint8_t> seen(input.points.count);
    for (int index = 0; index < views; ++index) {
        Model reference = makeModel(input, 1);
        prepare(reference);
        view(reference, index);
        msplat_gpu_sync();
        for (int row = 0; row < reference.num_active; ++row) {
            const bool visible = reference.radii.data<int32_t>()[row] > 0;
            if (index == views - 1 && visible) throw std::runtime_error("ours final accumulation view should be empty");
            seen[row] |= visible;
        }
        for (int group = 0; group < Model::N_ADAM_GROUPS; ++group) {
            const MTensor &first = reference.adam_exp_avg[group];
            auto &mean = meanGradient[group];
            mean.resize(first.numel());
            for (size_t i = 0; i < mean.size(); ++i) {
                mean[i] += first.data<float>()[i] / (float(views) * (1.0f - reference.adam_beta1));
            }
        }
    }

    for (bool cov3 : {false, true}) {
        options.fisherOpt = cov3;
        options.fisherCov3DC = cov3;
        policy.gradAccumLate = period;
        configureOursV2(policy);
        Model model = makeModel(input, 1);
        model.maxSteps = 1 + views;
        prepare(model);
        const MTensor *params[] = {&model.means, &model.scales, &model.quats, &model.featuresDc,
                                   &model.featuresRest, &model.opacities};
        std::array<std::vector<float>, Model::N_ADAM_GROUPS> initial;
        for (int group = 0; group < Model::N_ADAM_GROUPS; ++group) initial[group] = copyTensor(*params[group]);

        for (int index = 0; index < views - 1; ++index) view(model, index);
        msplat_gpu_sync();
        if (model.adam_step_count != 1) throw std::runtime_error("ours accumulation advanced Adam before flush");
        for (int group = 0; group < Model::N_ADAM_GROUPS; ++group) {
            const float *first = model.adam_exp_avg[group].data<float>();
            if (copyTensor(*params[group]) != initial[group] ||
                std::any_of(first, first + model.adam_exp_avg[group].numel(), [](float x) { return x != 0; })) {
                throw std::runtime_error("ours accumulation changed optimizer state before flush");
            }
        }
        view(model, views - 1);
        msplat_gpu_sync();
        if (model.adam_step_count != 2) throw std::runtime_error("ours accumulation did not advance Adam once");
        const float bc1 = 1.0f - std::pow(model.adam_beta1, 2);
        const float bc2 = 1.0f - std::pow(model.adam_beta2, 2);
        for (int group = 0; group < Model::N_ADAM_GROUPS; ++group) {
            const auto &gradient = meanGradient[group];
            bool exercised = false;
            for (size_t i = 0; i < gradient.size(); ++i) {
                const float g = gradient[i];
                exercised |= std::abs(g) > 1e-8f;
                const float m = (1.0f - model.adam_beta1) * g;
                const float v = (1.0f - model.adam_beta2) * g * g;
                const float actualM = model.adam_exp_avg[group].data<float>()[i];
                if (!(std::abs(actualM - m) <= 3e-9f + std::abs(m) * 3e-3f)) {
                    throw std::runtime_error("ours gradient mean first moment mismatch in group " + std::to_string(group));
                }
                if (cov3 && (group == 0 || group == 3)) continue;
                const float actualV = model.adam_exp_avg_sq[group].data<float>()[i];
                const float expected = initial[group][i] -
                    model.adam_lr[group] / bc1 * m / (std::sqrt(v / bc2) + model.adam_eps);
                if (!(std::abs(actualV - v) <= 1e-13f + std::abs(v) * 6e-3f) ||
                    (std::abs(g) > 1e-7f && !(std::abs(params[group]->data<float>()[i] - expected) < 2e-5f))) {
                    throw std::runtime_error("ours accumulated Adam moment or correction mismatch");
                }
            }
            if (!exercised) throw std::runtime_error("ours accumulation fixture missed a trainable group");
        }
        if (cov3) {
            const float covarianceCorrection = 1.0f - std::pow(options.fisherBeta2, 2);
            for (int group : {0, 3}) {
                const size_t row = std::distance(seen.begin(), std::find(seen.begin(), seen.end(), uint8_t(1)));
                MTensor p = gpu_empty({1, 3}, DType::Float32);
                MTensor first = gpu_zeros({1, 3}, DType::Float32);
                MTensor covariance = gpu_zeros({1, 7}, DType::Float32);
                MTensor gradient = gpu_empty({1, 3}, DType::Float32);
                MTensor scales = gpu_zeros({1, 3}, DType::Float32);
                std::copy_n(initial[group].data() + 3 * row, 3, p.data<float>());
                std::copy_n(meanGradient[group].data() + 3 * row, 3, gradient.data<float>());
                const float lrScale = group == 0 ? options.fisherLRScale : 1.0f;
                msplat_cov3_update_for_testing(p, first, covariance, gradient, scales,
                    model.adam_beta1, options.fisherBeta2, covarianceCorrection, options.fisherDamp,
                    model.adam_eps, model.adam_lr[group] * lrScale / bc1);
                const float *actual = params[group]->data<float>() + 3 * row;
                const int stride = group == 0 ? 7 : 6;
                const float *moment = (group == 0 ? model.fisherMoments : model.fisherDcMoments).data<float>();
                requireHyperNear("ours accumulated Cov3 bias correction", copyTensor(p), {actual, actual + 3}, 2e-5f);
                requireHyperNear("ours accumulated Cov3 outer product",
                    {covariance.data<float>(), covariance.data<float>() + 6},
                    {moment + row * stride, moment + row * stride + 6}, 1e-8f);
            }
        }
    }
    cleanup_msplat_metal();
    options = saved;
    std::cout << "ours_late_gradient_mean_and_bias_correction passed for "
              << views << " of " << period << " views\n";
}

void verifyOursLateCheckpointReplay() {
    auto &options = hyperSplatOptionsForTesting();
    const auto saved = options;
    OursV2Options policy;
    policy.explore = OursExplore::None;
    policy.refineStop = 1;
    policy.gradAccumLate = 3;
    policy.postRefineRegScale = 0;
    configureOursV2(policy);
    const auto run = [&](bool replay) {
        cleanup_msplat_metal();
        msplat_set_raster_memory_budget_bytes(memoryBudgetBytes);
        msplat_set_force_exact_for_testing(true);
        auto input = makeHyperFixture(true);
        auto &camera = input.cameras.front();
        Model model = makeModel(input, 1);
        model.maxSteps = 6;
        configureOverflowReferenceModel(model);
        primeExactWorkspace(model, camera, 1, 0);
        const auto enqueue = [&](Model &state, int step) {
            enqueueStep(state, camera, step, 0);
            msplat_commit();
        };
        enqueue(model, 1);
        enqueue(model, 2);
        msplat_gpu_sync_for_raster_replay();
        const TemporaryCheckpoint checkpoint("easysplat-ours-late.XXXXXX");
        if (replay) {
            for (int step : {1, 2}) {
                try {
                    model.saveCheckpoint(checkpoint.path().string(), step);
                    throw std::runtime_error("ours saved a partial optimizer window");
                } catch (const std::runtime_error &error) {
                    if (std::string(error.what()) != "Cannot save inconsistent checkpoint state") throw;
                }
            }
            msplat_set_exact_execution_capacity_for_testing(2048);
        }
        enqueue(model, 3);
        enqueue(model, 4);
        msplat_gpu_sync_for_raster_replay();
        if (replay) {
            const auto failure = msplat_get_raster_stats();
            if (!failure.capacity_exceeded || failure.first_overflow_iteration != 3 ||
                failure.dropped_intersection_count != 0) {
                throw std::runtime_error("ours late replay fixture missed a mid-window overflow");
            }
            model.rewindTrainingCounters(2);
            model.schedulersStep(2);
            msplat_grow_exact_raster_capacity(failure.latest_intersection_count);
            msplat_clear_raster_capacity_failure();
            enqueue(model, 3);
            enqueue(model, 4);
            msplat_gpu_sync_for_raster_replay();
        }
        if (msplat_get_raster_stats().capacity_exceeded || model.adam_step_count != 2)
            throw std::runtime_error("ours late replay did not finish the first optimizer window");

        Model resumed = makeModel(input, 1);
        resumed.maxSteps = model.maxSteps;
        if (replay) {
            model.afterTrain(4);
            model.saveCheckpoint(checkpoint.path().string(), 4);
            auto incompatible = policy;
            incompatible.gradAccumLate = 4;
            configureOursV2(incompatible);
            try {
                resumed.loadCheckpoint(checkpoint.path().string());
                throw std::runtime_error("ours resumed with a different accumulation period");
            } catch (const std::runtime_error &error) {
                if (std::string(error.what()) != "Checkpoint HyperSplat policy does not match the current flags") throw;
            }
            configureOursV2(policy);
            if (resumed.loadCheckpoint(checkpoint.path().string()) != 4 || resumed.adam_step_count != 2)
                throw std::runtime_error("ours late checkpoint did not restore its optimizer clock");
        }
        Model &state = replay ? resumed : model;
        enqueue(state, 5);
        enqueue(state, 6); // Only two views remain.
        msplat_gpu_sync_for_raster_replay();
        if (msplat_get_raster_stats().capacity_exceeded || state.adam_step_count != 3)
            throw std::runtime_error("ours truncated final optimizer window did not flush");
        return std::make_tuple(snapshotModel(state), copyTensor(state.fisherMoments), copyTensor(state.fisherDcMoments));
    };
    const auto [model, meansCov, dcCov] = run(false);
    const auto [resumed, resumedMeansCov, resumedDcCov] = run(true);
    requireModelNear("ours_late_replay_and_resume", model, resumed);
    requireHyperNear("ours_late_replay_cov3_means", meansCov, resumedMeansCov, 2e-6f);
    requireHyperNear("ours_late_replay_cov3_dc", dcCov, resumedDcCov, 2e-6f);
    cleanup_msplat_metal();
    options = saved;
    std::cout << "ours_late_checkpoint_and_mid_window_replay passed\n";
}

void verifyOursV2() {
    auto &options = hyperSplatOptionsForTesting();
    const auto saved = options;
    options = HyperSplatOptions{};
    options.sfmFisherInit = SfmFisherInit::Off;
    verifyOursPriorRegularization();
    verifyOursGroupedRelocation();
    verifyOursPeakTileGate();
    verifyOursExploration();
    verifyOursCheckpointReplay();
    verifyOursLatePriorsAndTileCost();
    verifyOursLateGradientMean(3, 3);
    verifyOursLateGradientMean(2, 8);
    verifyOursLateCheckpointReplay();
    options = saved;
}

void verifyLateCosineSchedule() {
    auto &options = hyperSplatOptionsForTesting();
    const auto saved = options;

    auto input = makeHyperFixture();
    Model model = makeModel(input);
    model.maxSteps = 100;
    model.stopSplitAt = 50;

    const float baseLr[Model::N_ADAM_GROUPS] = {
        model.means_lr_init, 0.005f, 0.001f, 0.0025f, 0.000125f, 0.05f
    };
    auto checkScale = [&](int step, float expectedScale) {
        model.schedulersStep(step);
        const float t = std::clamp(static_cast<float>(step) / static_cast<float>(model.maxSteps), 0.0f, 1.0f);
        const float baseMeans = std::exp(
            std::log(model.means_lr_init) * (1.0f - t) + std::log(model.means_lr_final) * t
        );
        if (std::abs(model.adam_lr[0] - baseMeans * expectedScale) > 1e-8f) {
            throw std::runtime_error("late cosine means LR mismatch at step " + std::to_string(step));
        }
        for (int g = 1; g < Model::N_ADAM_GROUPS; ++g) {
            if (std::abs(model.adam_lr[g] - baseLr[g] * expectedScale) > 1e-8f) {
                throw std::runtime_error("late cosine group LR mismatch at step " + std::to_string(step));
            }
        }
    };

    options = HyperSplatOptions{};
    checkScale(0, 1.0f);
    checkScale(79, 1.0f);
    checkScale(80, 1.0f);
    checkScale(90, 0.525f);
    checkScale(100, 0.05f);

    options.lateCosineMin = 1.0f;
    checkScale(100, 1.0f);

    OursV2Options policy;
    policy.refineStop = 80;
    policy.gradAccumLate = 8;
    options = HyperSplatOptions{};
    configureOursV2(policy);
    checkScale(100, 1.0f);

    policy.gradAccumLate = 1;
    options = HyperSplatOptions{};
    configureOursV2(policy);
    checkScale(90, 0.525f);
    checkScale(100, 0.05f);

    options = saved;
    std::cout << "late_cosine_schedule passed\n";
}

void verifyHyperSplatParity(const HyperSplatOptions &productionOptions) {
    auto &options = hyperSplatOptionsForTesting();
    const auto savedOptions = options;
    verifyLateCosineSchedule();
    options = HyperSplatOptions::legacyBaseline();
    verifyLocalHorizontalSsim();
    verifyTiledShAdam();
    verifyFastShSchedule();
    const auto reference = runHyperTraining(3);
    options = productionOptions;
    // Keep the same optimizer and initialization for kernel parity. Fisher has separate oracles.
    options.fisherOpt = false;
    options.fisherOBDPrune = false;
    options.sfmFisherInit = SfmFisherInit::Off;
    options.lateCosineMin = 1.0f;
    const auto production = runHyperTraining(3);
    requireHyperRasterNear("hypersplat_defaults", reference, production);
    requireModelNear("hypersplat_defaults", reference.model, production.model);
    if (!reference.utilityStats.empty() ||
        production.utilityStats.size() != reference.raster.opacityGradients.size() * Model::epochMVWords ||
        std::none_of(production.utilityStats.begin(), production.utilityStats.end(),
                    [](uint32_t value) { return value != 0; }) ||
        std::none_of(production.absoluteGradNorm.begin(), production.absoluteGradNorm.end(),
                    [](float value) { return std::isfinite(value) && value > 0.0f; })) {
        throw std::runtime_error("HyperSplat defaults did not exercise epoch and absolute-gradient statistics");
    }
    options = HyperSplatOptions::legacyBaseline();
    verifyRasterPowerSkip(reference);
    verifyPackedGrowTies();
    verifyPackedHalfRaster();
    verifyAbsGsIsolation(reference);
    verifyBackwardStatsSpecialization();
    verifyHyperOpacitySplit();
    verifyMortonReorder();
    verifyEpochCheckpoint();
    verifySparseEpochCollection();
    verifyEpochPruning();
    options = savedOptions;
    std::cout << "HyperSplat parity passed\n";
}

} // namespace

int main(int argc, char **argv) {
    try {
        if (argc == 4 && std::string(argv[1]) == "--fisher-smoke") {
            const std::string variant = argv[3];
            if (variant != "cov3" && variant != "strided8") {
                throw std::invalid_argument("Fisher smoke variant must be cov3 or strided8");
            }
            if (::setenv("EASYSPLAT_FISHER_OPT", "1", 1) ||
                ::setenv("EASYSPLAT_FISHER_GROUPS", "means", 1) ||
                ::setenv("EASYSPLAT_FISHER_MODE", variant == "cov3" ? "cov3" : "hybrid", 1) ||
                ::setenv("EASYSPLAT_FISHER_STRIDE", variant == "cov3" ? "1" : "8", 1)) {
                throw std::runtime_error("Could not set Fisher smoke variant");
            }
        }
        const HyperSplatOptions productionOptions {};
        hyperSplatOptionsForTesting() = HyperSplatOptions::legacyBaseline();
        verifyExactRadixPassPlanning();
        if (argc == 2 && std::string(argv[1]) == "--ours-v2-oracle") {
            verifyOursV2();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--hypersplat-parity") {
            verifyHyperSplatParity(productionOptions);
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--prefix-oracle") {
            verifyExactPrefixOracle();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--radix-oracle") {
            verifyExactRadixOracle();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--quaternion-vjp") {
            verifyQuaternionVJP();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--projection-vjp") {
            verifyProjectionVJP();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--fisher-jacobi-oracle") {
            verifyFisherJacobiInverseSqrt();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--fisher-cov3-oracle") {
            verifyFisherCov3();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--fisher-strided-oracle") {
            verifyFisherStrided();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--fisher-obd-oracle") {
            verifyFisherOBDRouting();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--geofisher-oracle") {
            verifyGeoFisherInitialization();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--geofisher-cpu") {
            verifyGeoFisherInitialization(true);
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--gn-curvature-oracle") {
            verifyGaussNewtonCurvature();
            verifyFisherTopology();
            return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--gn-curvature-cpu") {
            verifyGaussNewtonCurvature(true);
            return 0;
        }
        if (argc == 3 && std::string(argv[1]) == "--geometry-adam-benchmark") {
            benchmarkGeometryAdamFusion(argv[2]);
            return 0;
        }
        if (argc == 3 && std::string(argv[1]) == "--stage-timing") {
            hyperSplatOptionsForTesting() = HyperSplatOptions::fromEnv();
            verifyStageTiming(argv[2]);
            return 0;
        }
        if ((argc == 3 || argc == 4) && std::string(argv[1]) == "--fisher-smoke") {
            hyperSplatOptionsForTesting() = HyperSplatOptions::fromEnv();
            verifyFisherSmoke(argv[2]);
            return 0;
        }
        if (argc == 3 && std::string(argv[1]) == "--overflow-cpu-reference") {
            verifyOverflowCPUReference(argv[2]);
            return 0;
        }
        if (argc != 7) {
            throw std::runtime_error(
                "usage: msplat-raster-tests <parity dataset> <mixed-resolution dataset> "
                "<overflow dataset> <broad-overflow dataset> "
                "<increasing-overflow dataset> <exact-budget dataset>\n"
                "       msplat-raster-tests --ours-v2-oracle\n"
                "       msplat-raster-tests --prefix-oracle\n"
                "       msplat-raster-tests --radix-oracle\n"
                "       msplat-raster-tests --quaternion-vjp\n"
                "       msplat-raster-tests --projection-vjp\n"
                "       msplat-raster-tests --fisher-jacobi-oracle\n"
                "       msplat-raster-tests --fisher-cov3-oracle\n"
                "       msplat-raster-tests --fisher-strided-oracle\n"
                "       msplat-raster-tests --fisher-obd-oracle\n"
                "       msplat-raster-tests --geofisher-oracle\n"
                "       msplat-raster-tests --geofisher-cpu\n"
                "       msplat-raster-tests --gn-curvature-oracle\n"
                "       msplat-raster-tests --gn-curvature-cpu\n"
                "       msplat-raster-tests --hypersplat-parity\n"
                "       msplat-raster-tests --overflow-cpu-reference <overflow dataset>\n"
                "       msplat-raster-tests --stage-timing <profile dataset>\n"
                "       msplat-raster-tests --fisher-smoke <dataset> [cov3|strided8]\n"
                "       msplat-raster-tests --geometry-adam-benchmark <dataset>"
            );
        }
        verifyHyperSplatParity(productionOptions);
        const std::string dataset = argv[1];
        const RasterResult fast = runSingleStep(dataset, false);
        const RasterResult exact = runSingleStep(dataset, true);
        if (fast.stats.fallback_count != 0 || exact.stats.fallback_count != 1 ||
            fast.stats.dropped_intersection_count != 0 ||
            exact.stats.dropped_intersection_count != 0) {
            throw std::runtime_error("forced-exact test did not exercise the intended routes");
        }

        requireNear("forward_rgb", fast.rgb, exact.rgb);
        requireNear("forward_alpha", fast.alpha, exact.alpha);
        requireNear("position_gradients", fast.positionGradients, exact.positionGradients);
        requireNear("color_gradients", fast.colorGradients, exact.colorGradients);
        requireNear("opacity_gradients", fast.opacityGradients, exact.opacityGradients);
        requireNear("position_parameters", fast.positions, exact.positions);
        requireNear("color_parameters", fast.colors, exact.colors);
        requireNear("opacity_parameters", fast.opacities, exact.opacities);
        requireNear("position_first_moment", fast.positionFirstMoment, exact.positionFirstMoment);
        requireNear("position_second_moment", fast.positionSecondMoment, exact.positionSecondMoment);
        requireNear("color_first_moment", fast.colorFirstMoment, exact.colorFirstMoment);
        requireNear("color_second_moment", fast.colorSecondMoment, exact.colorSecondMoment);
        requireNear("opacity_first_moment", fast.opacityFirstMoment, exact.opacityFirstMoment);
        requireNear("opacity_second_moment", fast.opacitySecondMoment, exact.opacitySecondMoment);

        verifyIsolationLiftOracle(dataset);
        verifyPartialThreadgroupLossAccounting(dataset);

        const RasterResult culledFast = runSingleStep(dataset, false, true);
        const RasterResult culledExact = runSingleStep(dataset, true, true);
        if (culledFast.stats.fallback_count != 0 ||
            culledExact.stats.fallback_count != 1 ||
            culledFast.stats.dropped_intersection_count != 0 ||
            culledExact.stats.dropped_intersection_count != 0) {
            throw std::runtime_error(
                "tile-span test did not exercise both raster routes"
            );
        }
        requireNear("culled_fast_exact_rgb", culledFast.rgb, culledExact.rgb);
        requireNear("culled_fast_exact_alpha", culledFast.alpha, culledExact.alpha);
        requireNear(
            "culled_fast_exact_position_gradients",
            culledFast.positionGradients,
            culledExact.positionGradients
        );
        requireNear(
            "culled_fast_exact_color_gradients",
            culledFast.colorGradients,
            culledExact.colorGradients
        );
        requireNear(
            "culled_fast_exact_opacity_gradients",
            culledFast.opacityGradients,
            culledExact.opacityGradients
        );
        requireNear("culled_baseline_rgb", fast.rgb, culledFast.rgb);
        requireNear("culled_baseline_alpha", fast.alpha, culledFast.alpha);
        requireNear("culled_baseline_positions", fast.positions, culledFast.positions);
        requireNear("culled_baseline_colors", fast.colors, culledFast.colors);
        requireNear("culled_baseline_opacities", fast.opacities, culledFast.opacities);
        if (exact.stats.latest_intersection_count == 0 ||
            culledExact.stats.latest_intersection_count == 0 ||
            culledExact.stats.latest_intersection_count * 100 >=
                exact.stats.latest_intersection_count * 95) {
            throw std::runtime_error(
                "tile-span culling did not reduce exact intersections by five percent: baseline=" +
                std::to_string(exact.stats.latest_intersection_count) +
                " candidate=" +
                std::to_string(culledExact.stats.latest_intersection_count)
            );
        }
        std::cout << "tile_span_intersections baseline="
                  << exact.stats.latest_intersection_count
                  << " candidate=" << culledExact.stats.latest_intersection_count
                  << '\n';

        verifyOverflowCPUReference(argv[3]);

        std::vector<double> disabledSamples;
        std::vector<double> enabledSamples;
        for (int sample = 0; sample < 3; ++sample) {
            disabledSamples.push_back(benchmarkCommonPath(dataset, false));
            enabledSamples.push_back(benchmarkCommonPath(dataset, true));
        }
        const double disabledMedian = median(disabledSamples);
        const double enabledMedian = median(enabledSamples);
        const double allowed = disabledMedian * 1.10 + 0.010;
        std::cout << "common_path_disabled_seconds=" << disabledMedian
                  << " enabled_seconds=" << enabledMedian
                  << " allowed_seconds=" << allowed << '\n';
        if (enabledMedian > allowed) {
            throw std::runtime_error("zero-group exact dispatch materially slowed the common path");
        }
        verifyGeometryAdamFusionParity(argv[2]);
        verifyGeometryAdamMultiSIMDParity(dataset);
        verifyDensificationScratchLifecycle(dataset);
        verifyCapacityCeilingBoundsGrowth(dataset);
        verifyCeilingCullKeepsOrdinaryGeometry(dataset);
        verifyTailCullRemovesOversizedOnShortRuns(dataset);
        verifyMixedResolutionGrowth(argv[2]);
        verifyExactOnlyBudgetEvidence(argv[6]);
        verifySharedAllocationBudget(argv[3]);
        verifyRepeatedExactFallbackMetrics(argv[3]);
        verifyRestoredExactCapacity(argv[3]);
        verifyQueuedExactFallbackTiming(argv[3]);
        verifySyncFailureDrainsTimingHandlers(argv[3]);
        verifyWindowReplayNumericalParity(argv[3]);
        verifyGPUCapacityFailure(argv[4]);
        verifyIncreasingWindowReplay(argv[5]);
        verifyOursV2();
        std::cout << "msplat raster parity passed\n";
        return 0;
    } catch (const std::exception &error) {
        std::cerr << "msplat-raster-tests: " << error.what() << '\n';
        return 1;
    }
}
