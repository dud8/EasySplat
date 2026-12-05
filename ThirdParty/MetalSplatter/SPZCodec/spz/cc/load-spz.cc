/*
MIT License

Copyright (c) 2025 Niantic Labs
Copyright (c) 2025 Adobe Inc.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
*/

#include "load-spz.h"
#include "splat-utils.h"
#include "splat-types.h"
#ifdef SPZ_BUILD_EXTENSIONS
#include "splat-extensions.h"
#endif

#include <zlib.h>
#include <zstd.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <fstream>
#include <future>
#include <iostream>
#include <limits>
#include <sstream>
#include <unordered_map>
#include <vector>

namespace spz {

namespace {

uint8_t toUint8(float x) { return static_cast<uint8_t>(std::clamp(std::round(x), 0.0f, 255.0f)); }

// Quantizes to 8 bits, then rounds to nearest bucket center. 0 always maps to a bucket center.
uint8_t quantizeSH(float x, int32_t bucketSize) {
  int32_t q = static_cast<int>(std::round(x * 128.0f) + 128.0f);
  q = (q + bucketSize / 2) / bucketSize * bucketSize;
  return static_cast<uint8_t>(std::clamp(q, 0, 255));
}

float sigmoid(float x) { return 1 / (1 + std::exp(-x)); }

template <typename T>
size_t countBytes(const std::vector<T> &vec) {
  return vec.size() * sizeof(vec[0]);
}

#define CHECK(x)                                                              \
  {                                                                           \
    if (!(x)) {                                                               \
      SpzLog("[SPZ: ERROR] Check failed: %s:%d: %s", __FILE__, __LINE__, #x); \
      return false;                                                           \
    }                                                                         \
  }

#define CHECK_GE(x, y) CHECK((x) >= (y))
#define CHECK_LE(x, y) CHECK((x) <= (y))
#define CHECK_EQ(x, y) CHECK((x) == (y))

bool checkSizes(const GaussianCloud &g) {
  CHECK_GE(g.numPoints, 0);
  CHECK_GE(g.shDegree, 0);
  CHECK_LE(g.shDegree, SH_MAX_DEGREE);
  CHECK_EQ(g.positions.size(), g.numPoints * 3);
  CHECK_EQ(g.scales.size(), g.numPoints * 3);
  CHECK_EQ(g.rotations.size(), g.numPoints * 4);
  CHECK_EQ(g.alphas.size(), g.numPoints);
  CHECK_EQ(g.colors.size(), g.numPoints * 3);
  CHECK_EQ(g.sh.size(), g.numPoints * dimForDegree(g.shDegree) * 3);
  return true;
}

bool checkSizes(const PackedGaussians &packed, int32_t numPoints, int32_t shDim, bool usesFloat16) {
  CHECK_EQ(packed.positions.size(), numPoints * 3 * (usesFloat16 ? 2 : 3));
  CHECK_EQ(packed.scales.size(), numPoints * 3);
  CHECK_EQ(packed.rotations.size(), numPoints * (packed.usesQuaternionSmallestThree ? 4 : 3));
  CHECK_EQ(packed.alphas.size(), numPoints);
  CHECK_EQ(packed.colors.size(), numPoints * 3);
  CHECK_EQ(packed.sh.size(), numPoints * shDim * 3);
  return true;
}

constexpr uint8_t FlagAntialiased = 0x1;
constexpr uint8_t FlagHasExtensions = 0x2;

struct NgspFileHeader {
  uint32_t magic          = NGSP_MAGIC;
  uint32_t version        = LATEST_SPZ_HEADER_VERSION;
  uint32_t numPoints      = 0;
  uint8_t  shDegree       = 0;
  uint8_t  fractionalBits = 0;
  uint8_t  flags          = 0;
  uint8_t  numStreams     = 0;       // number of ZSTD-compressed attribute streams
  uint32_t tocByteOffset  = 0;       // byte offset from file start to the TOC (table of contents)
  uint8_t  reserved[12]   = {};
};
static_assert(sizeof(NgspFileHeader) == 32, "NgspFileHeader must be 32 bytes");

// TODO: After v4 is released, move legacy logic to separate files.
// Legacy 16-byte header used in gzip single-stream files (pre-v4). Read-only path.
struct LegacyPackedGaussiansHeader {
  uint32_t magic = NGSP_MAGIC;
  uint32_t version = 0;
  uint32_t numPoints = 0;
  uint8_t shDegree = 0;
  uint8_t fractionalBits = 0;
  uint8_t flags = 0;
  uint8_t reserved = 0;
};

bool reject(DecodeError *error, DecodeError reason) {
  if (error) *error = reason;
  return false;
}

bool cancelled(const DecodeLimits &limits, DecodeError *error = nullptr) {
  if (!limits.shouldCancel || !limits.shouldCancel()) return false;
  if (error) *error = DecodeError::Cancelled;
  return true;
}

bool admit(const DecodeLimits &limits, uint32_t count, size_t packedBytes, DecodeError *error) {
  if (cancelled(limits, error)) return false;
  const bool accepted = !limits.onHeader || limits.onHeader(count, packedBytes);
  if (cancelled(limits, error)) return false;
  return accepted || reject(error, DecodeError::AdmissionDenied);
}

bool validDecodeHeader(uint32_t version, uint32_t count, uint8_t degree,
                       uint8_t fractionalBits, uint8_t flags, const DecodeLimits &limits, DecodeError *error) {
  if (version < 1 || version > LATEST_SPZ_HEADER_VERSION || count == 0 || degree > SH_MAX_DEGREE ||
      degree > limits.maxShDegree || fractionalBits > 30 ||
      (flags & ~(FlagAntialiased | FlagHasExtensions)) != 0 || (flags & ~limits.allowedFlags) != 0) return false;
  if (count > std::min(limits.maxPoints, MAX_DECODE_POINTS)) return reject(error, DecodeError::LimitExceeded);
#ifndef SPZ_BUILD_EXTENSIONS
  if (flags & FlagHasExtensions) return false;
#endif
  return !cancelled(limits, error);
}

std::array<size_t, 6> attributeSizes(uint32_t count, uint32_t version, uint8_t degree) {
  const size_t n = count;
  return {n * (version == 1 ? 6u : 9u), n, n * 3, n * 3,
          n * (version >= MIN_SMALLEST_THREE_QUATERNIONS_VERSION ? 4u : 3u),
          n * static_cast<size_t>(dimForDegree(degree)) * 3};
}

size_t packedByteCount(const std::array<size_t, 6> &sizes) {
  size_t total = 0;
  for (size_t size : sizes) total += size;
  return total;
}

bool validLegacyHeader(const LegacyPackedGaussiansHeader &header, const DecodeLimits &limits, DecodeError *error) {
  return header.magic == NGSP_MAGIC && header.version < MIN_ZSTD_SPZ_HEADER_VERSION &&
    header.reserved == 0 && validDecodeHeader(header.version, header.numPoints, header.shDegree,
                                            header.fractionalBits, header.flags, limits, error);
}

bool decompressGzipped(const uint8_t *compressed, size_t size, std::vector<uint8_t> *out,
                      const DecodeLimits &limits, DecodeError *error) {
  std::array<uint8_t, 8192> buffer;
  z_stream stream = {};
  if (inflateInit2(&stream, 16 | MAX_WBITS) != Z_OK) return false;
  struct InflateEnd {
    z_stream *stream;
    ~InflateEnd() { inflateEnd(stream); }
  } cleanup{&stream};
  out->clear();
  size_t fed = 0;
  size_t outputLimit = sizeof(LegacyPackedGaussiansHeader);
  size_t expectedSize = 0;
  bool hasHeader = false;
  bool hasExtensions = false;
  while (!cancelled(limits, error)) {
    if (stream.avail_in == 0 && fed < size) {
      const size_t chunk = std::min(size - fed, buffer.size());
      stream.next_in = const_cast<Bytef *>(compressed + fed);
      stream.avail_in = static_cast<uInt>(chunk);
      fed += chunk;
    }
    // One extra byte detects payload overflow without growing the output buffer.
    const size_t remaining = outputLimit - out->size();
    const size_t capacity = remaining < buffer.size() ? remaining + 1 : buffer.size();
    stream.next_out = buffer.data();
    stream.avail_out = static_cast<uInt>(capacity);
    // Until the header is available, stop at exactly its 16 bytes.
    if (!hasHeader) stream.avail_out = static_cast<uInt>(remaining);
    const uInt available = stream.avail_out;
    const int res = inflate(&stream, Z_NO_FLUSH);
    const size_t produced = available - stream.avail_out;
    if ((res != Z_OK && res != Z_STREAM_END) || produced > remaining) return false;
    out->insert(out->end(), buffer.data(), buffer.data() + produced);
    if (!hasHeader && out->size() == sizeof(LegacyPackedGaussiansHeader)) {
      LegacyPackedGaussiansHeader header;
      std::memcpy(&header, out->data(), sizeof(header));
      if (!validLegacyHeader(header, limits, error)) return false;
      const size_t packedBytes = packedByteCount(attributeSizes(header.numPoints, header.version, header.shDegree));
      if (packedBytes > limits.maxPackedBytes) return reject(error, DecodeError::LimitExceeded);
      if (!admit(limits, header.numPoints, packedBytes, error)) return false;
      expectedSize = sizeof(header) + packedBytes;
      hasExtensions = (header.flags & FlagHasExtensions) != 0;
      outputLimit = hasExtensions
        ? sizeof(header) + std::min(limits.maxPackedBytes,
            static_cast<size_t>(std::numeric_limits<std::ptrdiff_t>::max()) - sizeof(header))
        : expectedSize;
      out->reserve(expectedSize);
      hasHeader = true;
    }
    if (res == Z_STREAM_END) {
      return hasHeader && out->size() >= expectedSize &&
        (hasExtensions || out->size() == expectedSize) && fed == size && stream.avail_in == 0 &&
        !cancelled(limits, error);
    }
  }
  return false;
}

// A read-only streambuf over a contiguous byte range, avoiding any copy.
struct membuf : std::streambuf {
  membuf(const uint8_t *data, size_t size) {
    auto *p = reinterpret_cast<char *>(const_cast<uint8_t *>(data));
    setg(p, p, p + size);
  }
};

}  // namespace

bool compressGzipped(const uint8_t *data, size_t size, std::vector<uint8_t> *out) {
  std::vector<uint8_t> buffer(8192);
  z_stream stream = {};
  if (deflateInit2(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 16 + MAX_WBITS, 9, Z_DEFAULT_STRATEGY)
      != Z_OK) {
    return false;
  }
  out->clear();
  out->reserve(size / 4);
  stream.next_in = const_cast<Bytef *>(reinterpret_cast<const Bytef *>(data));
  stream.avail_in = static_cast<uInt>(size);
  bool success = false;
  while (true) {
    stream.next_out = buffer.data();
    stream.avail_out = static_cast<uInt>(buffer.size());
    int32_t res = deflate(&stream, Z_FINISH);
    if (res != Z_OK && res != Z_STREAM_END) {
      break;
    }
    out->insert(out->end(), buffer.data(), buffer.data() + buffer.size() - stream.avail_out);
    if (res == Z_STREAM_END) {
      success = true;
      break;
    }
  }
  deflateEnd(&stream);
  return success;
}

bool compressZstd(const uint8_t *data, size_t size, std::vector<uint8_t> *out,
                  int compressionLevel = 12) {
  size_t const bound = ZSTD_compressBound(size);
  out->resize(bound);

  ZSTD_CCtx *cctx = ZSTD_createCCtx();
  if (!cctx) return false;
  ZSTD_CCtx_setParameter(cctx, ZSTD_c_compressionLevel, compressionLevel);

  size_t const compressedSize = ZSTD_compress2(cctx, out->data(), bound, data, size);
  ZSTD_freeCCtx(cctx);

  if (ZSTD_isError(compressedSize)) return false;
  out->resize(compressedSize);
  return true;
}

// Backward compatibility function for version 2. In version 2, rotations are represented as the
// (x, y, z) components of the normalized rotation quaternion, with each component encoded as an
// 8-bit signed integer. Version 3+ uses packQuaternionSmallestThree for better accuracy.
void packQuaternionFirstThree(uint8_t r[3], const float rotation[4], const CoordinateConverter& c) {
    // Normalize the quaternion, make w positive, then store xyz. w can be derived from xyz.
    // NOTE: These are already in xyzw order.
    Quat4f q = normalized(quat4f(rotation));
    if (c.rotFlipQFunc) {
      c.rotFlipQFunc(q.data());
    } else {
      q[0] *= c.flipQ[0];
      q[1] *= c.flipQ[1];
      q[2] *= c.flipQ[2];
    }
    q = times(q, (q[3] < 0 ? -127.5f : 127.5f));
    q = plus(q, Quat4f{127.5f, 127.5f, 127.5f, 127.5f});
    r[0] = toUint8(q[0]);
    r[1] = toUint8(q[1]);
    r[2] = toUint8(q[2]);
}

void packQuaternionSmallestThree(uint8_t r[4], const float rotation[4], const CoordinateConverter& c) {
  // Normalize the quaternion
  Quat4f q = normalized(quat4f(&rotation[0]));
  if (c.rotFlipQFunc) { c.rotFlipQFunc(q.data()); }
  else { q[0] *= c.flipQ[0]; q[1] *= c.flipQ[1]; q[2] *= c.flipQ[2]; }
  // Find largest component
  unsigned iLargest = 0;
  for (unsigned i = 1; i < 4; ++i)
  {
    if (std::abs(q[i]) > std::abs(q[iLargest]))
    {
      iLargest = i;
    }
  }

  // since -q represents the same rotation as q, transform the quaternion so the largest element
  // is positive. This avoids having to send its sign bit.
  unsigned negate = q[iLargest] < 0;

  // Do compression using sign bit and 9-bit precision per element.
  uint32_t comp = iLargest;
  for (unsigned i = 0; i < 4; ++i)
  {
      if (i != iLargest)
      {
          uint32_t negbit = (q[i] < 0) ^ negate;
          uint32_t mag =
              (uint32_t)(float((1u << 9u) - 1u) * (std::fabs(q[i]) / sqrt1_2) + 0.5f);
          comp = (comp << 10u) | (negbit << 9u) | mag;
      }
  }

  // Ensure little-endianness on all platforms
  r[0] = comp & 0xff;
  r[1] = (comp >> 8) & 0xff;
  r[2] = (comp >> 16) & 0xff;
  r[3] = (comp >> 24) & 0xff;
}

PackedGaussians packGaussians(const GaussianCloud &g, const PackOptions &o) {
  if (!checkSizes(g)) {
    return {};
  }

  // Validate SH quantization bit parameters
  if (o.sh1Bits > 8 || o.shRestBits > 8 || o.sh1Bits < 1 || o.shRestBits < 1) {
    SpzLog("[SPZ ERROR] SH quantization bits cannot exceed 8 or be less than 1 (sh1Bits=%d, shRestBits=%d)",
           o.sh1Bits, o.shRestBits);
    return {};
  }

  const int32_t numPoints = g.numPoints;
  const int32_t shDim = dimForDegree(g.shDegree);
  if (o.version < 3 && g.shDegree > 3) {
    SpzLog("[SPZ WARNING] SPZ with SH degrees %d will not be loadable in a legacy loader of version %d",
        g.shDegree, o.version);
  }
#ifdef SPZ_BUILD_EXTENSIONS
  // If the cloud carries a coordinate-system extension, use its value as the storage target
  // instead of RUB so that callers can persist data in any coordinate system they choose.
  CoordinateSystem packToCoord = getPackedCoordinateSystem(g.extensions);
  CoordinateConverter c = coordinateConverter(o.from, packToCoord, g.shDegree);
#else
  CoordinateConverter c = coordinateConverter(o.from, CoordinateSystem::RUB, g.shDegree);
#endif

  // Use 12 bits for the fractional part of coordinates (~0.25 millimeter resolution). In the future
  // we can use different values on a per-splat basis and still be compatible with the decoder.
  PackedGaussians packed;
  packed.version = o.version;
  packed.numPoints = g.numPoints;
  packed.shDegree = g.shDegree;
  packed.fractionalBits = 12;
  packed.antialiased = g.antialiased;
  // Turn off quaternion-smallest-three for backward compatibility, since version 2 does not
  // support it.
  packed.usesQuaternionSmallestThree = o.version >= MIN_SMALLEST_THREE_QUATERNIONS_VERSION;

  packed.rotations.resize(numPoints * (packed.usesQuaternionSmallestThree ? 4 : 3));
  packed.positions.resize(numPoints * 3 * 3);
  packed.scales.resize(numPoints * 3);
  packed.alphas.resize(numPoints);
  packed.colors.resize(numPoints * 3);
  packed.sh.resize(numPoints * shDim * 3);

#ifdef SPZ_BUILD_EXTENSIONS
  packed.extensions = g.extensions;
#endif

  // Store coordinates as 24-bit fixed point values.
  const float scale = (1 << packed.fractionalBits);
  std::array<float, 3> bufPos = {};
  for (int32_t pi = 0; pi < numPoints; ++pi) {
    const size_t base = static_cast<size_t>(pi) * 3;
    bufPos[0] = g.positions[base + 0] * scale;
    bufPos[1] = g.positions[base + 1] * scale;
    bufPos[2] = g.positions[base + 2] * scale;
    if (c.rotFlipPFunc) { c.rotFlipPFunc(bufPos.data()); }
    else { bufPos[0] *= c.flipP[0]; bufPos[1] *= c.flipP[1]; bufPos[2] *= c.flipP[2]; }
    for (size_t j = 0; j < 3; ++j) {
      const int32_t fixed32 =
          static_cast<int32_t>(std::round(bufPos[j]));
      packed.positions[(base + j) * 3 + 0] = fixed32 & 0xff;
      packed.positions[(base + j) * 3 + 1] = (fixed32 >> 8) & 0xff;
      packed.positions[(base + j) * 3 + 2] = (fixed32 >> 16) & 0xff;
    }
  }

  for (size_t i = 0; i < numPoints * 3; i++) {
    packed.scales[i] = toUint8((g.scales[i] + 10.0f) * 16.0f);
  }

  if (packed.usesQuaternionSmallestThree) {
    for (size_t i = 0; i < numPoints; i++)
    {
      packQuaternionSmallestThree(&packed.rotations[4 * i], &g.rotations[4 * i], c);
    }
  } else {
    for (size_t i = 0; i < numPoints; i++)
    {
      packQuaternionFirstThree(&packed.rotations[3 * i], &g.rotations[4 * i], c);
    }
  }

  for (size_t i = 0; i < numPoints; i++) {
    // Apply sigmoid activation to alpha
    packed.alphas[i] = toUint8(sigmoid(g.alphas[i]) * 255.0f);
  }

  for (size_t i = 0; i < numPoints * 3; i++) {
    // Convert SH DC component to wide RGB (allowing values that are a bit above 1 and below 0).
    packed.colors[i] = toUint8(g.colors[i] * (colorScale * 255.0f) + (0.5f * 255.0f));
  }

  if (g.shDegree > 0) {
    // Use configurable spherical harmonics quantization parameters from PackOptions.
    // Quantization reduces information entropy for better g-zipping compression.
    // Note: Unpacking doesn't need these bits since g-unzipping fills zero bits automatically.
    const uint8_t sh1Bits = o.sh1Bits;
    const uint8_t shRestBits = o.shRestBits;
    const int32_t shPerPoint = dimForDegree(g.shDegree) * 3;
    std::array<float, 24> bufSh = {};
    for (size_t i = 0; i < numPoints * shPerPoint; i += shPerPoint) {
      for (size_t channel = 0; channel < 3; channel++) {
        for (size_t k = 0; k < static_cast<size_t>(shDim); ++k) {
          bufSh[k] = g.sh[i + k * 3 + channel];
        }
        for (size_t band = 0; band < static_cast<size_t>(g.shDegree) && band < static_cast<size_t>(SH_MAX_DEGREE); ++band) {
          if (c.rotFlipShFuncs[band]) { c.rotFlipShFuncs[band](bufSh.data() + band * (band + 2)); }
        }
        for (size_t k = 0; k < static_cast<size_t>(shDim); ++k) { bufSh[k] *= c.flipSh[k]; }
        size_t j = 0, k = 0;
        for (; j < 9; j += 3, k++) {  // degree-1: 3 coefficients × 3 RGB channels = 9 slots
          packed.sh[i + j + channel] = quantizeSH(bufSh[k], 1 << (8 - sh1Bits));
        }
        for (; j < shPerPoint; j += 3, k++) {
          packed.sh[i + j + channel] = quantizeSH(bufSh[k], 1 << (8 - shRestBits));
        }
      }
    }
  }

  return packed;
}

UnpackedGaussian PackedGaussian::unpack(
  bool usesFloat16, bool usesQuaternionSmallestThree, int32_t fractionalBits, const CoordinateConverter &c) const {
  UnpackedGaussian result;
  if (usesFloat16) {
    // Decode legacy float16 format. We can remove this at some point as it was never released.
    for (size_t i = 0; i < 3; i++) {
      Half half;
      std::memcpy(&half, position.data() + i * sizeof(Half), sizeof(half));
      result.position[i] = halfToFloat(half);
    }
  } else {
    // Decode 24-bit fixed point coordinates
    float scale = 1.0 / (1 << fractionalBits);
    for (size_t i = 0; i < 3; i++) {
      int32_t fixed32 = position[i * 3 + 0];
      fixed32 |= position[i * 3 + 1] << 8;
      fixed32 |= position[i * 3 + 2] << 16;
      fixed32 |= (fixed32 & 0x800000) ? 0xff000000 : 0;  // sign extension
      result.position[i] = static_cast<float>(fixed32) * scale;
    }
  }
  if (c.rotFlipPFunc) { c.rotFlipPFunc(result.position.data()); }
  else { for (size_t i = 0; i < 3; i++) result.position[i] *= c.flipP[i]; }

  for (size_t i = 0; i < 3; i++) {
    result.scale[i] = (scale[i] / 16.0f - 10.0f);
  }

  if (usesQuaternionSmallestThree)
  {
      unpackQuaternionSmallestThree(&result.rotation[0], &rotation[0], c);
  }
  else
  {
      unpackQuaternionFirstThree(&result.rotation[0], &rotation[0], c);
  }

  result.alpha = invSigmoid(alpha / 255.0f);

  for (size_t i = 0; i < 3; i++) {
    result.color[i] = ((color[i] / 255.0f) - 0.5f) / colorScale;
  }

  for (size_t i = 0; i < SH_MAX_COEFFS; i++) {
    result.shR[i] = unquantizeSH(shR[i]);
    result.shG[i] = unquantizeSH(shG[i]);
    result.shB[i] = unquantizeSH(shB[i]);
  }

  if (c.rotFlipShFuncs[0]) {
    for (size_t i = 0; i < SH_MAX_DEGREE; i++) {
      if (!c.rotFlipShFuncs[i]) { break; }
      const size_t baseIndex = i * (i + 2);
      c.rotFlipShFuncs[i](result.shR.data() + baseIndex);
      c.rotFlipShFuncs[i](result.shG.data() + baseIndex);
      c.rotFlipShFuncs[i](result.shB.data() + baseIndex);
    }
  } else {
    for (size_t i = 0; i < SH_MAX_COEFFS; i++) {
      result.shR[i] *= c.flipSh[i];
      result.shG[i] *= c.flipSh[i];
      result.shB[i] *= c.flipSh[i];
    }
  }

  return result;
}

PackedGaussian PackedGaussians::at(int32_t i) const {
  PackedGaussian result;
  int32_t positionBytes = usesFloat16() ? 6 : 9;
  int32_t start3 = i * 3;
  const auto *p = &positions[i * positionBytes];
  std::copy(p, p + positionBytes, result.position.data());
  std::copy(&scales[start3], &scales[start3] + 3, result.scale.data());
  int32_t rotationBytes = usesQuaternionSmallestThree ? 4 : 3;
  const auto& r = &rotations[i * rotationBytes];
  std::copy(r, r + rotationBytes, result.rotation.data());
  std::copy(&colors[start3], &colors[start3] + 3, result.color.data());
  result.alpha = alphas[i];

  int32_t shDim = dimForDegree(shDegree);
  const auto *sh = shDim > 0 ? &this->sh[i * shDim * 3] : nullptr;
  for (int32_t j = 0; j < shDim; ++j, sh += 3) {
    result.shR[j] = sh[0];
    result.shG[j] = sh[1];
    result.shB[j] = sh[2];
  }
  for (int32_t j = shDim; j < SH_MAX_COEFFS; ++j) {
    result.shR[j] = 128;
    result.shG[j] = 128;
    result.shB[j] = 128;
  }

  return result;
}

UnpackedGaussian PackedGaussians::unpack(int32_t i, const CoordinateConverter &c) const {
  return at(i).unpack(usesFloat16(), usesQuaternionSmallestThree, fractionalBits, c);
}

bool PackedGaussians::usesFloat16() const { return positions.size() == numPoints * 3 * 2; }

GaussianCloud unpackGaussians(const PackedGaussians &packed, const UnpackOptions &o) {
  if (packed.numPoints <= 0 || packed.numPoints > std::min(o.limits.maxPoints, MAX_DECODE_POINTS) ||
      packed.shDegree < 0 || packed.shDegree > SH_MAX_DEGREE ||
      packed.fractionalBits < 0 || packed.fractionalBits > 30 || cancelled(o.limits)) return {};
  const int32_t numPoints = packed.numPoints;
  const int32_t shDim = dimForDegree(packed.shDegree);
  const bool usesFloat16 = packed.usesFloat16();
  const bool usesQuaternionSmallestThree = packed.usesQuaternionSmallestThree;
  if (!checkSizes(packed, numPoints, shDim, usesFloat16)) {
    return {};
  }

  GaussianCloud result;
  result.numPoints = packed.numPoints;
  result.shDegree = packed.shDegree;
  result.antialiased = packed.antialiased;

#ifdef SPZ_BUILD_EXTENSIONS
  // Copy all extensions from PackedGaussians to GaussianCloud.
  // Note: Some extensions (like SH quantization) are only used during packing and may not
  // be needed in the unpacked cloud, but we preserve them for metadata completeness
  // and future extensibility.
  result.extensions = packed.extensions;
#endif

  result.positions.resize(numPoints * 3);
  result.scales.resize(numPoints * 3);
  result.rotations.resize(numPoints * 4);
  result.alphas.resize(numPoints);
  result.colors.resize(numPoints * 3);
  result.sh.resize(numPoints * shDim * 3);

  if (usesFloat16) {
    // Decode legacy float16 format. We can remove this at some point as it was never released.
    for (size_t i = 0; i < numPoints * 3; i++) {
      if ((i & 4095u) == 0 && cancelled(o.limits)) return {};
      Half half;
      std::memcpy(&half, packed.positions.data() + i * sizeof(Half), sizeof(half));
      result.positions[i] = halfToFloat(half);
    }
  } else {
    // Decode 24-bit fixed point coordinates
    float scale = 1.0 / (1 << packed.fractionalBits);
    for (size_t i = 0; i < numPoints * 3; i++) {
      if ((i & 4095u) == 0 && cancelled(o.limits)) return {};
      int32_t fixed32 = packed.positions[i * 3 + 0];
      fixed32 |= packed.positions[i * 3 + 1] << 8;
      fixed32 |= packed.positions[i * 3 + 2] << 16;
      fixed32 |= (fixed32 & 0x800000) ? 0xff000000 : 0;  // sign extension
      result.positions[i] = static_cast<float>(fixed32) * scale;
    }
  }

  for (size_t i = 0; i < numPoints * 3; i++) {
    if ((i & 4095u) == 0 && cancelled(o.limits)) return {};
    result.scales[i] = packed.scales[i] / 16.0f - 10.0f;
  }

  for (size_t i = 0; i < numPoints; i++) {
    if ((i & 4095u) == 0 && cancelled(o.limits)) return {};
    if (usesQuaternionSmallestThree) {
      unpackQuaternionSmallestThree(&result.rotations[4 * i], &packed.rotations[4 * i]);
    } else {
      unpackQuaternionFirstThree(&result.rotations[4 * i], &packed.rotations[3 * i]);
    }
  }

  for (size_t i = 0; i < numPoints; i++) {
    if ((i & 4095u) == 0 && cancelled(o.limits)) return {};
    result.alphas[i] = invSigmoid(packed.alphas[i] / 255.0f);
  }

  for (size_t i = 0; i < numPoints * 3; i++) {
    if ((i & 4095u) == 0 && cancelled(o.limits)) return {};
    result.colors[i] = ((packed.colors[i] / 255.0f) - 0.5f) / colorScale;
  }

  for (size_t i = 0; i < packed.sh.size(); i++) {
    if ((i & 4095u) == 0 && cancelled(o.limits)) return {};
    result.sh[i] = unquantizeSH(packed.sh[i]);
  }

#ifdef SPZ_BUILD_EXTENSIONS
  {
    CoordinateSystem fromCoord = getPackedCoordinateSystem(result.extensions);
    result.convertCoordinates(fromCoord, o.to);
  }
#else
  if (packed.hadSkippedExtensions) {
    SpzLog("[SPZ WARNING] unpackGaussians: extensions were skipped at load time — "
           "unpacked data may be incorrect due to unknown packing behavior; "
           "build with SPZ_BUILD_EXTENSIONS to ensure correct results");
  }
  result.convertCoordinates(CoordinateSystem::RUB, o.to);
#endif
  if (cancelled(o.limits)) return {};
  return result;
}

void serializePackedGaussians(const PackedGaussians &packed, std::ostream *out) {
  LegacyPackedGaussiansHeader header;
  header.version = packed.version;
  header.numPoints = static_cast<uint32_t>(packed.numPoints);
  header.shDegree = static_cast<uint8_t>(packed.shDegree);
  header.fractionalBits = static_cast<uint8_t>(packed.fractionalBits);
  header.flags = static_cast<uint8_t>(packed.antialiased ? FlagAntialiased : 0)
#ifdef SPZ_BUILD_EXTENSIONS
    | static_cast<uint8_t>(packed.extensions.empty() ? 0 : FlagHasExtensions)
#endif
    ;
  out->write(reinterpret_cast<const char *>(&header), sizeof(header));

  out->write(reinterpret_cast<const char *>(packed.positions.data()), countBytes(packed.positions));
  out->write(reinterpret_cast<const char *>(packed.alphas.data()), countBytes(packed.alphas));
  out->write(reinterpret_cast<const char *>(packed.colors.data()), countBytes(packed.colors));
  out->write(reinterpret_cast<const char *>(packed.scales.data()), countBytes(packed.scales));
  out->write(reinterpret_cast<const char *>(packed.rotations.data()), countBytes(packed.rotations));
  out->write(reinterpret_cast<const char *>(packed.sh.data()), countBytes(packed.sh));

  // Write extensions at the end
#ifdef SPZ_BUILD_EXTENSIONS
  writeAllExtensions(packed.extensions, *out);
#endif
}

struct NgspStreamInfo {
  size_t compressedSize;
  size_t compressedOffset;
};

// Validate the entire layout before any attribute allocation.
bool readNgspStreams(const uint8_t *data, size_t size, const NgspFileHeader &header,
                     const std::array<size_t, 6> &sizes, std::vector<NgspStreamInfo> *infos) {
  const size_t tocOffset = header.tocByteOffset;
  const size_t tocSize = size_t{header.numStreams} * 16;
  if (tocOffset < sizeof(header) || tocOffset > size || tocSize > size - tocOffset ||
      (!(header.flags & FlagHasExtensions) && tocOffset != sizeof(header))) return false;
  size_t offset = tocOffset + tocSize;
  for (size_t expected : sizes) {
    if (expected == 0) continue;
    const size_t i = infos->size();
    if (i >= header.numStreams) return false;
    const size_t e = tocOffset + i * 16;
    uint64_t compressed, uncompressed;
    std::memcpy(&compressed, data + e, sizeof(compressed));
    std::memcpy(&uncompressed, data + e + 8, sizeof(uncompressed));
    // Nonempty Zstd blocks produce at most 128 KiB from at least 4 bytes (header + RLE byte).
    constexpr size_t maxBlockExpansion = 32768;
    if (compressed == 0 || compressed > size - offset || uncompressed != expected ||
        compressed < (expected + maxBlockExpansion - 1) / maxBlockExpansion) return false;
    infos->push_back({static_cast<size_t>(compressed), offset});
    offset += static_cast<size_t>(compressed);
  }
  return infos->size() == header.numStreams && offset == size;
}

bool decompressNgspStreams(const uint8_t *data, const std::vector<NgspStreamInfo> &infos,
                           const std::vector<std::pair<uint8_t *, size_t>> &dests,
                           const DecodeLimits &limits, DecodeError *error) {
  if (cancelled(limits, error)) return false;
#if defined(__EMSCRIPTEN__)
  for (size_t i = 0; i < infos.size(); i++) {
    if (cancelled(limits, error)) return false;
    const size_t ret = ZSTD_decompress(dests[i].first, dests[i].second,
                                     data + infos[i].compressedOffset, infos[i].compressedSize);
    if (ZSTD_isError(ret) || ret != dests[i].second) return false;
  }
#else
  // async futures join on destruction, including early returns and exception unwinding.
  // Keep them inside this scope so buffers and captured inputs outlive every worker.
  std::vector<std::future<bool>> futures;
  futures.reserve(infos.size());
  for (size_t i = 0; i < infos.size(); i++) {
    if (cancelled(limits, error)) return false;
    const auto info = infos[i];
    const auto dest = dests[i];
    futures.push_back(std::async(std::launch::async, [data, info, dest]() -> bool {
      const size_t ret = ZSTD_decompress(dest.first, dest.second,
                                       data + info.compressedOffset, info.compressedSize);
      return !ZSTD_isError(ret) && ret == dest.second;
    }));
  }
  for (auto &f : futures) {
    if (!f.get() || cancelled(limits, error)) return false;
  }
#endif
  return !cancelled(limits, error);
}

bool compressNgspStreams(const std::vector<std::pair<const uint8_t *, size_t>> &srcs,
                         std::vector<std::vector<uint8_t>> *chunks,
                         std::vector<uint64_t> *uncompressedSizes) {
#if defined(__EMSCRIPTEN__)
  // TODO: Add support for parallel compression on WASM.
  for (const auto &s : srcs) {
    if (s.second == 0) continue;
    uncompressedSizes->push_back(s.second);
    std::vector<uint8_t> chunk;
    if (!compressZstd(s.first, s.second, &chunk)) {
      SpzLog("[SPZ ERROR] compressNgspStreams: ZSTD compression failed");
      return false;
    }
    chunks->push_back(std::move(chunk));
  }
#else
  std::vector<std::future<std::vector<uint8_t>>> futures;
  for (const auto &s : srcs) {
    if (s.second == 0) continue;
    uncompressedSizes->push_back(s.second);
    futures.push_back(std::async(std::launch::async, [s]() -> std::vector<uint8_t> {
      std::vector<uint8_t> chunk;
      if (!compressZstd(s.first, s.second, &chunk)) {
        SpzLog("[SPZ ERROR] compressNgspStreams: ZSTD compression failed");
        return {};
      }
      return chunk;
    }));
  }
  for (auto &f : futures) {
    chunks->push_back(f.get());
    if (chunks->back().empty()) {
      SpzLog("[SPZ ERROR] compressNgspStreams: compression failed");
      return false;
    }
  }
#endif
  return true;
}

PackedGaussians loadPackedGaussiansFromNgsp(const uint8_t *data, size_t size,
                                            const NgspFileHeader &header, const DecodeLimits &limits, DecodeError *error) {
  const auto sizes = attributeSizes(header.numPoints, header.version, header.shDegree);
  const size_t packedBytes = packedByteCount(sizes);
  const size_t extensionBytes = header.tocByteOffset >= sizeof(header)
    ? header.tocByteOffset - sizeof(header) : 0;
  std::vector<NgspStreamInfo> infos;
  if (packedBytes > limits.maxPackedBytes || extensionBytes > limits.maxPackedBytes - packedBytes) {
    reject(error, DecodeError::LimitExceeded);
    return {};
  }
  if (!readNgspStreams(data, size, header, sizes, &infos) ||
      !admit(limits, header.numPoints, packedBytes, error)) return {};
  const int32_t numPoints = header.numPoints;
  const int32_t shDim = dimForDegree(header.shDegree);
  const bool usesQuaternionSmallestThree = header.version >= MIN_SMALLEST_THREE_QUATERNIONS_VERSION;

  PackedGaussians result;
  result.version = header.version;
  result.numPoints = numPoints;
  result.shDegree = header.shDegree;
  result.fractionalBits = header.fractionalBits;
  result.antialiased = (header.flags & FlagAntialiased) != 0;
  result.usesQuaternionSmallestThree = usesQuaternionSmallestThree;

  // Pre-size attribute vectors so decompressNgspStreams can write directly into them,
  // avoiding both the intermediate combined buffer and the readChunk copies.
  result.positions.resize(static_cast<size_t>(numPoints) * 9);
  result.alphas.resize(static_cast<size_t>(numPoints));
  result.colors.resize(static_cast<size_t>(numPoints) * 3);
  result.scales.resize(static_cast<size_t>(numPoints) * 3);
  result.rotations.resize(static_cast<size_t>(numPoints) * (usesQuaternionSmallestThree ? 4u : 3u));
  result.sh.resize(static_cast<size_t>(numPoints) * shDim * 3);

  // Build destination list in the same order saveSpz writes streams, skipping zero-size buffers.
  std::vector<std::pair<uint8_t *, size_t>> dests;
  for (auto attr : kAllSplatAttributes) {
    auto &v = packedBuffer(result, attr);
    if (!v.empty()) dests.push_back({v.data(), v.size()});
  }

  if (!decompressNgspStreams(data, infos, dests, limits, error)) {
    SpzLog("[SPZ ERROR] loadSpzPacked: NGSP stream decompression failed");
    return {};
  }

  if ((header.flags & FlagHasExtensions) != 0) {
    const size_t extStart = sizeof(NgspFileHeader);
    const size_t extEnd = header.tocByteOffset;
    if (extStart < extEnd && extEnd <= size) {
#ifdef SPZ_BUILD_EXTENSIONS
      std::string extStr(reinterpret_cast<const char *>(data + extStart), extEnd - extStart);
      std::istringstream extStream(std::move(extStr));
      readAllExtensions(extStream, result.extensions);
#endif
    }
  }

  if (cancelled(limits, error)) return {};
  return result;
}

PackedGaussians deserializePackedGaussians(std::istream &in, const DecodeLimits &limits, DecodeError *error) {
  LegacyPackedGaussiansHeader header;
  in.read(reinterpret_cast<char *>(&header), sizeof(header));
  if (!in || !validLegacyHeader(header, limits, error) ||
      packedByteCount(attributeSizes(header.numPoints, header.version, header.shDegree)) > limits.maxPackedBytes) return {};
  SpzLog(
    "[SPZ] deserializePackedGaussians: version=%d, numPoints=%d, shDegree=%d, fractionalBits=%d, antialiased=%d, hasExtensions=%d",
    header.version,
    header.numPoints,
    header.shDegree,
    header.fractionalBits,
    int((header.flags & FlagAntialiased) != 0),
    int((header.flags & FlagHasExtensions) != 0)
  );

  const int32_t numPoints = header.numPoints;
  const int32_t shDim = dimForDegree(header.shDegree);
  const bool usesFloat16 = header.version == 1;
  const bool usesQuaternionSmallestThree = header.version >= MIN_SMALLEST_THREE_QUATERNIONS_VERSION;
  const bool hasExtensions = (header.flags & FlagHasExtensions) != 0;

  PackedGaussians result;
  result.version = header.version;
  result.numPoints = numPoints;
  result.shDegree = header.shDegree;
  result.fractionalBits = header.fractionalBits;
  result.antialiased = (header.flags & FlagAntialiased) != 0;
  result.positions.resize(numPoints * 3 * (usesFloat16 ? 2 : 3));
  result.scales.resize(numPoints * 3);
  result.usesQuaternionSmallestThree = usesQuaternionSmallestThree;
  result.rotations.resize(numPoints * (usesQuaternionSmallestThree ? 4 : 3));
  result.alphas.resize(numPoints);
  result.colors.resize(numPoints * 3);
  result.sh.resize(numPoints * shDim * 3);
  in.read(reinterpret_cast<char *>(result.positions.data()), countBytes(result.positions));
  in.read(reinterpret_cast<char *>(result.alphas.data()), countBytes(result.alphas));
  in.read(reinterpret_cast<char *>(result.colors.data()), countBytes(result.colors));
  in.read(reinterpret_cast<char *>(result.scales.data()), countBytes(result.scales));
  in.read(reinterpret_cast<char *>(result.rotations.data()), countBytes(result.rotations));
  in.read(reinterpret_cast<char *>(result.sh.data()), countBytes(result.sh));

  // Read extensions at the end
  if (hasExtensions) {
#ifdef SPZ_BUILD_EXTENSIONS
    readAllExtensions(in, result.extensions);
#endif
  }

  if (!in) {
    SpzLog("[SPZ ERROR] deserializePackedGaussians: read error");
    return {};
  }

  if (cancelled(limits, error)) return {};
  return result;
}

bool saveSpz(const GaussianCloud &g, const PackOptions &o, std::vector<uint8_t> *out) {
  PackedGaussians packed = packGaussians(g, o);

  if (g.numPoints > 0 && packed.numPoints == 0) {
    return false;
  }

  if (o.version < MIN_ZSTD_SPZ_HEADER_VERSION) {
    // Legacy gzip path for versions 1–3.
    std::stringstream ss;
    serializePackedGaussians(packed, &ss);
    const std::string data = ss.str();
    return compressGzipped(reinterpret_cast<const uint8_t *>(data.data()), data.size(), out);
  }

  std::vector<uint8_t> extensionData;
#ifdef SPZ_BUILD_EXTENSIONS
  if (!packed.extensions.empty()) {
    std::ostringstream extStream;
    writeAllExtensions(packed.extensions, extStream);
    const std::string &s = extStream.str();
    extensionData.assign(s.begin(), s.end());
  }
#endif

  const std::vector<std::pair<const uint8_t *, size_t>> srcs = {
    {packed.positions.data(), packed.positions.size()},
    {packed.alphas.data(),    packed.alphas.size()},
    {packed.colors.data(),    packed.colors.size()},
    {packed.scales.data(),    packed.scales.size()},
    {packed.rotations.data(), packed.rotations.size()},
    {packed.sh.data(),        packed.sh.size()},
  };

  std::vector<std::vector<uint8_t>> chunks;
  std::vector<uint64_t> uncompressedSizes;
  if (!compressNgspStreams(srcs, &chunks, &uncompressedSizes)) {
    return false;
  }

  const uint8_t numStreams = static_cast<uint8_t>(chunks.size());
  const uint32_t tocByteOffset = static_cast<uint32_t>(sizeof(NgspFileHeader) + extensionData.size());
  NgspFileHeader header;
  header.version        = o.version;
  header.numPoints      = packed.numPoints;
  header.shDegree       = packed.shDegree;
  header.fractionalBits = packed.fractionalBits;
  header.flags          = static_cast<uint8_t>(packed.antialiased ? FlagAntialiased : 0)
#ifdef SPZ_BUILD_EXTENSIONS
      | static_cast<uint8_t>(extensionData.empty() ? 0 : FlagHasExtensions)
#endif
      ;
  header.numStreams     = numStreams;
  header.tocByteOffset  = tocByteOffset;

  // Write plaintext zone: [header][extensions][TOC]
  out->resize(tocByteOffset + numStreams * 2 * sizeof(uint64_t));
  uint8_t *buf = out->data();
  std::memcpy(buf, &header, sizeof(header));
  if (!extensionData.empty()) {
    std::memcpy(buf + sizeof(NgspFileHeader), extensionData.data(), extensionData.size());
  }
  for (uint8_t i = 0; i < numStreams; i++) {
    const uint64_t cs = static_cast<uint64_t>(chunks[i].size());
    const uint64_t us = uncompressedSizes[i];
    const size_t e = tocByteOffset + i * 2 * sizeof(uint64_t);
    std::memcpy(buf + e,     &cs, sizeof(cs));
    std::memcpy(buf + e + 8, &us, sizeof(us));
  }
  for (const auto &chunk : chunks) {
    out->insert(out->end(), chunk.begin(), chunk.end());
  }
  return true;
}

PackedGaussians loadSpzPacked(const uint8_t *data, size_t size, const DecodeLimits &limits, DecodeError *error) {
  if (error) *error = DecodeError::InvalidOrUnsupported;
  if (cancelled(limits, error) || !data || size == 0) return {};
  if (size > limits.maxInputBytes || size > static_cast<size_t>(std::numeric_limits<std::ptrdiff_t>::max())) {
    reject(error, DecodeError::LimitExceeded);
    return {};
  }
  uint32_t magic = 0;
  if (size >= sizeof(magic)) std::memcpy(&magic, data, sizeof(magic));
  if (magic == NGSP_MAGIC) {
    if (size < sizeof(NgspFileHeader)) return {};
    NgspFileHeader header;
    std::memcpy(&header, data, sizeof(header));
    if (header.version < MIN_ZSTD_SPZ_HEADER_VERSION ||
        !validDecodeHeader(header.version, header.numPoints, header.shDegree,
                           header.fractionalBits, header.flags, limits, error) ||
        std::any_of(header.reserved, header.reserved + sizeof(header.reserved), [](uint8_t b) { return b != 0; })) return {};
    auto result = loadPackedGaussiansFromNgsp(data, size, header, limits, error);
    if (result.numPoints > 0 && error) *error = DecodeError::None;
    return result;
  }
  if (size >= 2 && data[0] == 0x1f && data[1] == 0x8b) {
    std::vector<uint8_t> decompressed;
    if (!decompressGzipped(data, size, &decompressed, limits, error)) return {};
    membuf buf(decompressed.data(), decompressed.size());
    std::istream stream(&buf);
    auto result = deserializePackedGaussians(stream, limits, error);
    if (result.numPoints > 0 && error) *error = DecodeError::None;
    return result;
  }
  return {};
}

PackedGaussians loadSpzPacked(const std::vector<uint8_t> &data, const DecodeLimits &limits, DecodeError *error) {
  return loadSpzPacked(data.data(), data.size(), limits, error);
}

PackedGaussians loadSpzPacked(const std::string &filename, const DecodeLimits &limits, DecodeError *error) {
  if (error) *error = DecodeError::IOError;
  if (cancelled(limits, error)) return {};
  std::ifstream in(filename, std::ios::binary | std::ios::ate);
  if (!in.good()) return {};
  const auto length = in.tellg();
  if (length <= 0) return {};
  if (static_cast<uint64_t>(length) > limits.maxInputBytes ||
      static_cast<uint64_t>(length) > static_cast<uint64_t>(std::numeric_limits<std::streamsize>::max()) ||
      static_cast<uint64_t>(length) > static_cast<uint64_t>(std::numeric_limits<std::ptrdiff_t>::max())) {
    reject(error, DecodeError::LimitExceeded);
    return {};
  }
  if (cancelled(limits, error)) return {};
  std::vector<uint8_t> data(static_cast<size_t>(length));
  in.seekg(0, std::ios::beg);
  in.read(reinterpret_cast<char *>(data.data()), static_cast<std::streamsize>(data.size()));
  if (!in.good() || cancelled(limits, error)) return {};
  return loadSpzPacked(data, limits, error);
}

GaussianCloud loadSpz(const std::vector<uint8_t> &data, const UnpackOptions &o) {
  return unpackGaussians(loadSpzPacked(data, o.limits), o);
}

GaussianCloud loadSpz(const uint8_t *data, size_t size, const UnpackOptions &o) {
  return unpackGaussians(loadSpzPacked(data, size, o.limits), o);
}

bool saveSpz(const GaussianCloud &g, const PackOptions &o, const std::string &filename) {
  std::vector<uint8_t> data;
  if (!saveSpz(g, o, &data)) {
    return false;
  }
  std::ofstream out(filename, std::ios::binary | std::ios::out);
  out.write(reinterpret_cast<const char *>(data.data()), data.size());
  out.close();
  return out.good();
}

GaussianCloud loadSpz(const std::string &filename, const UnpackOptions &o) {
  return unpackGaussians(loadSpzPacked(filename, o.limits), o);
}

bool getNextHeaderLine(std::ifstream &in, std::string &line) {
  while (std::getline(in, line)) {
    // Find the first non-whitespace character
    size_t start = line.find_first_not_of(" \t\n\r\f\v");
    // If line is empty or whitespace-only, skip it and continue reading.
    if (std::string::npos == start) {
      continue;
    }
    // Trim leading whitespace and check for 'comment'
    std::string trimmed_line = line.substr(start);
    if (trimmed_line.rfind("comment", 0) == 0) {
      continue; // Skip comment line
    }
    // Found a valid non-comment, non-empty line
    line = trimmed_line; // Update the reference string with the trimmed line
    return true;
  }
  // Failed to read a line (EOF or error)
  return false;
}

GaussianCloud loadSplatFromPly(const std::string &filename, const UnpackOptions &o) {
  SpzLog("[SPZ] Loading: %s", filename.c_str());
  std::ifstream in(filename, std::ios::binary);
  if (!in.good()) {
    SpzLog("[SPZ ERROR] Unable to open: %s", filename.c_str());
    in.close();
    return {};
  }
  std::string line;
  std::getline(in, line);
  if (line != "ply") {
    SpzLog("[SPZ ERROR] %s: not a .ply file", filename.c_str());
    in.close();
    return {};
  }
  if (!getNextHeaderLine(in, line) || line != "format binary_little_endian 1.0") {
    SpzLog("[SPZ ERROR] %s: unsupported .ply format", filename.c_str());
    in.close();
    return {};
  }
  if (!getNextHeaderLine(in, line) || line.find("element vertex ") != 0) {
    SpzLog("[SPZ ERROR] %s: missing vertex count", filename.c_str());
    in.close();
    return {};
  }
  int32_t numPoints = std::stoi(line.substr(std::strlen("element vertex ")));
  if (numPoints <= 0) {
    SpzLog("[SPZ ERROR] %s: invalid vertex count: %d", filename.c_str(), numPoints);
    in.close();
    return {};
  }

  SpzLog("[SPZ] Loading %d points", numPoints);
  std::unordered_map<std::string, int> fields;  // name -> index

  // Helper function to get property size from PLY type string
  auto getPropertySize = [](const std::string& line) -> size_t {
    if (line.find("property float ") == 0 || line.find("property int ") == 0 ||
        line.find("property uint ") == 0) {
      return 4;
    } else if (line.find("property double ") == 0) {
      return 8;
    } else if (line.find("property char ") == 0 || line.find("property uchar ") == 0) {
      return 1;
    } else if (line.find("property short ") == 0 || line.find("property ushort ") == 0) {
      return 2;
    }
    return 4;  // Default assumption
  };

  // Track extra elements (non-vertex) to handle their data
  std::vector<PlyExtraElement> extraElements;

  // State machine for parsing header
  enum class ParseState { IN_VERTEX, IN_EXTRA_ELEMENT };
  ParseState state = ParseState::IN_VERTEX;
  std::string currentElementName;
  int32_t currentElementCount = 0;
  size_t currentElementBytes = 0;
  bool currentElementIsKnown = false;

  for (int32_t i = 0;; i++) {
    if (!getNextHeaderLine(in, line)) {
      SpzLog("[SPZ ERROR] %s: unexpected EOF while reading header properties.", filename.c_str());
      in.close();
      return {};
    }
    if (line == "end_header") {
      // Finalize any pending extra element
      if (state == ParseState::IN_EXTRA_ELEMENT && currentElementCount > 0) {
        extraElements.push_back({currentElementName, currentElementCount, currentElementBytes, currentElementIsKnown});
      }
      break;
    }

    // Check for new element definitions (non-vertex)
    if (line.find("element ") == 0 && line.find("element vertex ") != 0) {
      // Finalize previous extra element if any
      if (state == ParseState::IN_EXTRA_ELEMENT && currentElementCount > 0) {
        extraElements.push_back({currentElementName, currentElementCount, currentElementBytes, currentElementIsKnown});
      }

      // Parse element name and count
      size_t spacePos = line.find(' ', 8);  // After "element "
      if (spacePos != std::string::npos) {
        currentElementName = line.substr(8, spacePos - 8);
        currentElementCount = std::stoi(line.substr(spacePos + 1));
        currentElementBytes = 0;

        // Check if this is a known element we handle specially (via extensions)
#ifdef SPZ_BUILD_EXTENSIONS
        currentElementIsKnown = isKnownPlyExtensionElement(currentElementName);
#else
        currentElementIsKnown = false;
#endif

        state = ParseState::IN_EXTRA_ELEMENT;
        if (!currentElementIsKnown) {
          SpzLog("[SPZ] Found extra element: %s (%d items)", currentElementName.c_str(), currentElementCount);
        }
      }
      continue;
    }

    // Handle properties based on current state
    if (state == ParseState::IN_EXTRA_ELEMENT) {
      if (line.find("property ") == 0) {
        currentElementBytes += getPropertySize(line);
      }
      continue;
    }

    // We're in vertex element - only accept float properties
    if (line.find("property float ") != 0) {
      SpzLog("[SPZ ERROR] %s: unsupported vertex property type: %s", filename.c_str(), line.c_str());
      in.close();
      return {};
    }
    std::string name = line.substr(std::strlen("property float "));
    fields[name] = i;
  }

  // Returns the index for a given field name, ensuring the name exists.
  const auto index = [&fields](const std::string &name) {
    const auto &itr = fields.find(name);
    if (itr == fields.end()) {
      SpzLog("[SPZ ERROR] Missing field: %s", name.c_str());
      return -1;
    }
    return itr->second;
  };

  const std::vector<int> positionIdx = {index("x"), index("y"), index("z")};
  const std::vector<int> scaleIdx = {index("scale_0"), index("scale_1"), index("scale_2")};
  const std::vector<int> rotIdx = {index("rot_1"), index("rot_2"), index("rot_3"), index("rot_0")};
  const std::vector<int> alphaIdx = {index("opacity")};
  const std::vector<int> colorIdx = {index("f_dc_0"), index("f_dc_1"), index("f_dc_2")};

  // Check that only valid indices were returned.
  for (auto idx : positionIdx) {
    if (idx < 0) {
      in.close();
      return {};
    }
  }
  for (auto idx : scaleIdx) {
    if (idx < 0) {
      in.close();
      return {};
    }
  }
  for (auto idx : rotIdx) {
    if (idx < 0) {
      in.close();
      return {};
    }
  }
  for (auto idx : alphaIdx) {
    if (idx < 0) {
      in.close();
      return {};
    }
  }
  for (auto idx : colorIdx) {
    if (idx < 0) {
      in.close();
      return {};
    }
  }

  // Spherical harmonics are optional and variable in size (depending on degree)
  std::vector<int> shIdx;
  const int32_t shMaxCoeffsRGB = SH_MAX_COEFFS * 3;
  for (int32_t i = 0; i < shMaxCoeffsRGB; i++) {
    const auto &itr = fields.find("f_rest_" + std::to_string(i));
    if (itr == fields.end())
      break;
    shIdx.push_back(itr->second);
  }
  const int32_t shDim = static_cast<int>(shIdx.size() / 3);

  std::vector<float> values(numPoints * fields.size());
  in.read(reinterpret_cast<char *>(values.data()), values.size() * sizeof(float));
  if (!in.good()) {
    SpzLog("[SPZ ERROR] Unable to load data from: %s", filename.c_str());
    in.close();
    return {};
  }

  GaussianCloud result;
#ifdef SPZ_BUILD_EXTENSIONS
  readExtensionsFromPly(in, extraElements, result.extensions);
#endif

  // Skip data for extra elements (they appear after vertex and safe orbit data in the file)
  for (const auto& elem : extraElements) {
    if (elem.isKnown) continue;  // Already handled above
    size_t bytesToSkip = elem.count * elem.bytesPerElement;
    if (bytesToSkip > 0) {
      in.seekg(bytesToSkip, std::ios::cur);
      SpzLog("[SPZ] Skipped %zu bytes for element '%s'", bytesToSkip, elem.name.c_str());
    }
  }

  in.close();

  result.numPoints = numPoints;
  result.shDegree = degreeForDim(shDim);
  result.positions.reserve(numPoints * 3);
  result.scales.reserve(numPoints * 3);
  result.rotations.reserve(numPoints * 4);
  result.alphas.reserve(numPoints * 1);
  result.colors.reserve(numPoints * 3);
  for (size_t i = 0; i < values.size(); i += fields.size()) {
    for (int32_t j = 0; j < positionIdx.size(); j++) {
      result.positions.push_back(values[i + positionIdx[j]]);
    }
    for (int32_t j = 0; j < scaleIdx.size(); j++) {
      result.scales.push_back(values[i + scaleIdx[j]]);
    }
    for (int32_t j = 0; j < rotIdx.size(); j++) {
      result.rotations.push_back(values[i + rotIdx[j]]);
    }
    for (int32_t j = 0; j < alphaIdx.size(); j++) {
      result.alphas.push_back(values[i + alphaIdx[j]]);
    }
    for (int32_t j = 0; j < colorIdx.size(); j++) {
      result.colors.push_back(values[i + colorIdx[j]]);
    }
    // Convert from [N,C,S] to [N,S,C] (where C is color channel, S is SH coeff).
    for (int32_t j = 0; j < shDim; j++) {
      result.sh.push_back(values[i + shIdx[j]]);
      result.sh.push_back(values[i + shIdx[j + shDim]]);
      result.sh.push_back(values[i + shIdx[j + 2 * shDim]]);
    }
  }

  result.convertCoordinates(CoordinateSystem::RDF, o.to);
  return result;
}

bool saveSplatToPly(const GaussianCloud &data, const PackOptions &o, const std::string &filename) {
  // Use int64_t for N so that N*D never overflows int32_t for clouds with >35M gaussians.
  const int64_t N = data.numPoints;
  CHECK_EQ(data.positions.size(), N * 3);
  CHECK_EQ(data.scales.size(), N * 3);
  CHECK_EQ(data.rotations.size(), N * 4);
  CHECK_EQ(data.alphas.size(), N);
  CHECK_EQ(data.colors.size(), N * 3);
  const int64_t shDim = (N > 0) ? static_cast<int64_t>(data.sh.size() / N / 3) : 0;
  const int64_t D = 17 + shDim * 3;

  CoordinateConverter c = coordinateConverter(o.from, CoordinateSystem::RDF, data.shDegree);

  std::ofstream out(filename, std::ios::binary);
  if (!out.good()) {
    SpzLog("[SPZ ERROR] Unable to open for writing: %s", filename.c_str());
    return false;
  }
  out << "ply\n";
  out << "format binary_little_endian 1.0\n";
  out << "element vertex " << N << "\n";
  out << "property float x\n";
  out << "property float y\n";
  out << "property float z\n";
  out << "property float nx\n";
  out << "property float ny\n";
  out << "property float nz\n";
  out << "property float f_dc_0\n";
  out << "property float f_dc_1\n";
  out << "property float f_dc_2\n";
  for (int64_t i = 0; i < shDim * 3; i++) {
    out << "property float f_rest_" << i << "\n";
  }
  out << "property float opacity\n";
  out << "property float scale_0\n";
  out << "property float scale_1\n";
  out << "property float scale_2\n";
  out << "property float rot_0\n";
  out << "property float rot_1\n";
  out << "property float rot_2\n";
  out << "property float rot_3\n";

#ifdef SPZ_BUILD_EXTENSIONS
  writeExtensionsToPlyHeader(data.extensions, out);
#endif

  out << "end_header\n";

  // Write in chunks of 1M points to bound peak memory regardless of cloud size.
  const int64_t kChunkSize = 1'000'000;
  std::vector<float> values(std::min(kChunkSize, N) * D);
  std::array<float, 4> bufQuat = {};
  for (int64_t start = 0; start < N; start += kChunkSize) {
    const int64_t end = std::min(start + kChunkSize, N);
    const int64_t rowCount = end - start;
    if (rowCount * D != static_cast<int64_t>(values.size())) {
      values.resize(rowCount * D);
    }
    int64_t outIdx = 0;
    for (int64_t i = start; i < end; i++) {
      const int64_t i3 = i * 3;
      const int64_t i4 = i * 4;
      // Position (x, y, z)
      for (size_t j = 0; j < 3; j++) { values[outIdx + j] = data.positions[i3 + j]; }
      if (c.rotFlipPFunc) {
        c.rotFlipPFunc(values.data() + outIdx);
      } else {
        for (size_t j = 0; j < 3; j++) { values[outIdx + j] *= c.flipP[j]; }
      }
      outIdx += 3;
      // Normals (nx, ny, nz): always zero, but some viewers expect them present
      values[outIdx] = 0.0f; values[outIdx + 1] = 0.0f; values[outIdx + 2] = 0.0f;
      outIdx += 3;
      // Color (r, g, b): DC component for spherical harmonics
      values[outIdx++] = data.colors[i3 + 0];
      values[outIdx++] = data.colors[i3 + 1];
      values[outIdx++] = data.colors[i3 + 2];
      // Spherical harmonics: Interleave so the coefficients are the fastest-changing axis and
      // the channel (r, g, b) is slower-changing axis.
      for (int64_t k = 0; k < 3; k++) {
        for (int64_t j = 0; j < shDim; j++) {
          values[outIdx + j] = data.sh[(i * shDim + j) * 3 + k];
        }
        for (int32_t band = 0; band < data.shDegree && band < SH_MAX_DEGREE; ++band) {
          if (c.rotFlipShFuncs[static_cast<size_t>(band)]) {
            c.rotFlipShFuncs[static_cast<size_t>(band)](values.data() + outIdx + static_cast<size_t>(band * (band + 2)));
          }
        }
        for (int64_t j = 0; j < shDim; j++) { values[outIdx + j] *= c.flipSh[j]; }
        outIdx += shDim;
      }
      // Alpha
      values[outIdx++] = data.alphas[i];
      // Scale (sx, sy, sz)
      values[outIdx++] = data.scales[i3 + 0];
      values[outIdx++] = data.scales[i3 + 1];
      values[outIdx++] = data.scales[i3 + 2];
      // Rotation (qw, qx, qy, qz)
      for (int32_t j = 0; j < 4; j++) { bufQuat[j] = data.rotations[i4 + j]; }
      if (c.rotFlipQFunc) {
        c.rotFlipQFunc(bufQuat.data());
      } else {
        for (int32_t j = 0; j < 3; j++) { bufQuat[j] *= c.flipQ[j]; }
      }
      // data.rotations are x,y,z,w per point; PLY expects w then x,y,z (see property order below).
      values[outIdx++] = bufQuat[3];
      values[outIdx++] = bufQuat[0];
      values[outIdx++] = bufQuat[1];
      values[outIdx++] = bufQuat[2];
    }
    CHECK_EQ(outIdx, rowCount * D);
    out.write(reinterpret_cast<char *>(values.data()), rowCount * D * sizeof(float));
  }

#ifdef SPZ_BUILD_EXTENSIONS
  writeExtensionsToPlyData(data.extensions, out);
#endif

  out.close();
  if (!out.good()) {
    SpzLog("[SPZ ERROR] Failed to write to: %s", filename.c_str());
    return false;
  }
  return true;
}

bool hasExtensionSupport() {
#ifdef SPZ_BUILD_EXTENSIONS
  return true;
#else
  return false;
#endif
}

}  // namespace spz
