#include "ESSpzExport.h"
#include "cc/load-spz.h"
#include "cc/splat-utils.h"

#include <zstd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cmath>
#include <cstring>
#include <memory>
#include <new>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace spz {
// Defined in load-spz.cc; the encoder saveSpz uses for version 3 and later.
void packQuaternionSmallestThree(uint8_t r[4], const float rotation[4], const CoordinateConverter &c);
}  // namespace spz

namespace {
// The version 4 file header, as load-spz.cc reads it.
struct Header {
  uint32_t magic = spz::NGSP_MAGIC;
  uint32_t version = 4;
  uint32_t numPoints = 0;
  uint8_t shDegree = 0;
  uint8_t fractionalBits = 12;
  uint8_t flags = 0;
  uint8_t numStreams = 0;
  uint32_t tocByteOffset = 32;
  uint8_t reserved[12] = {};
};
static_assert(sizeof(Header) == 32, "SPZ v4 header must be 32 bytes");

constexpr int kFractionalBits = 12;
constexpr int kCompressionLevel = 12;  // saveSpz's level.
constexpr int32_t kMaxFixed = (1 << 23) - 1;

uint8_t toUint8(float x) { return static_cast<uint8_t>(std::clamp(std::round(x), 0.0f, 255.0f)); }

// Same buckets as saveSpz: 8-bit, then to the nearest bucket centre; 0 stays exact.
uint8_t quantizeSH(float x, int32_t bucketSize) {
  int32_t q = static_cast<int32_t>(std::clamp(std::round(x * 128.0f) + 128.0f, -1024.0f, 1024.0f));
  q = (q + bucketSize / 2) / bucketSize * bucketSize;
  return static_cast<uint8_t>(std::clamp(q, 0, 255));
}

float sigmoid(float x) { return 1 / (1 + std::exp(-x)); }

float at(const uint8_t *row, uint32_t offset) {
  float value;
  std::memcpy(&value, row + offset, sizeof(value));
  return value;
}

bool pwriteAll(int fd, const uint8_t *data, size_t size, uint64_t offset) {
  while (size > 0) {
    const ssize_t n = pwrite(fd, data, size, static_cast<off_t>(offset));
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return false;
    data += n;
    size -= static_cast<size_t>(n);
    offset += static_cast<uint64_t>(n);
  }
  return true;
}
}  // namespace

struct ES_SpzWriter {
  int fd = -1;
  uint32_t count = 0;
  int32_t degree = 0;
  int32_t dim = 0;
  uint32_t streams = 0;
  spz::CoordinateConverter toRUB;
  ZSTD_CCtx *cctx = nullptr;
  uint32_t stream = 0;          // Index of the stream being written.
  uint32_t rowsInStream = 0;
  uint64_t compressedInStream = 0;
  uint64_t offset = 0;          // Next byte of the file to write.
  bool failed = false;
  bool finished = false;
  std::array<uint64_t, 6> compressed{};
  std::vector<uint8_t> packed;
  std::vector<uint8_t> out;

  ~ES_SpzWriter() { ZSTD_freeCCtx(cctx); }

  size_t bytesPerPoint(uint32_t s) const {
    static constexpr size_t fixed[] = {9, 1, 3, 3, 4};
    return s < 5 ? fixed[s] : static_cast<size_t>(dim) * 3;
  }

  bool beginStream() {
    if (ZSTD_isError(ZSTD_CCtx_reset(cctx, ZSTD_reset_session_and_parameters)) ||
        ZSTD_isError(ZSTD_CCtx_setParameter(cctx, ZSTD_c_compressionLevel, kCompressionLevel)) ||
        ZSTD_isError(ZSTD_CCtx_setPledgedSrcSize(cctx, uint64_t{count} * bytesPerPoint(stream)))) return false;
    rowsInStream = 0;
    compressedInStream = 0;
    return true;
  }

  bool compress(const uint8_t *data, size_t size, ZSTD_EndDirective mode) {
    ZSTD_inBuffer input{data, size, 0};
    while (true) {
      ZSTD_outBuffer output{out.data(), out.size(), 0};
      const size_t remaining = ZSTD_compressStream2(cctx, &output, &input, mode);
      if (ZSTD_isError(remaining)) return false;
      if (output.pos > 0) {
        if (!pwriteAll(fd, out.data(), output.pos, offset)) return false;
        offset += output.pos;
        compressedInStream += output.pos;
      }
      const bool drained = mode == ZSTD_e_end ? remaining == 0 : input.pos == input.size;
      if (drained) return true;
    }
  }

  // Packs one row's bytes for the current stream into dst. False on a non-finite value.
  bool pack(const uint8_t *row, const ES_SpzRowLayout &l, uint8_t *dst) const {
    switch (stream) {
      case 0: {
        float p[3];
        for (int i = 0; i < 3; ++i) {
          p[i] = at(row, l.position[i]);
          if (!std::isfinite(p[i])) return false;
          p[i] *= static_cast<float>(1 << kFractionalBits);
        }
        if (toRUB.rotFlipPFunc) toRUB.rotFlipPFunc(p);
        else for (int i = 0; i < 3; ++i) p[i] *= toRUB.flipP[i];
        for (int i = 0; i < 3; ++i) {
          const int32_t fixed = static_cast<int32_t>(
            std::clamp(std::round(p[i]), static_cast<float>(-kMaxFixed), static_cast<float>(kMaxFixed)));
          dst[i * 3 + 0] = fixed & 0xff;
          dst[i * 3 + 1] = (fixed >> 8) & 0xff;
          dst[i * 3 + 2] = (fixed >> 16) & 0xff;
        }
        return true;
      }
      case 1: {
        const float logit = at(row, l.opacityLogit);
        if (std::isnan(logit)) return false;
        dst[0] = toUint8(sigmoid(logit) * 255.0f);
        return true;
      }
      case 2:
        for (int i = 0; i < 3; ++i) {
          const float dc = at(row, l.dc[i]);
          if (!std::isfinite(dc)) return false;
          dst[i] = toUint8(dc * (spz::colorScale * 255.0f) + (0.5f * 255.0f));
        }
        return true;
      case 3:
        for (int i = 0; i < 3; ++i) {
          const float s = at(row, l.logScale[i]);
          if (std::isnan(s)) return false;
          dst[i] = toUint8((s + 10.0f) * 16.0f);
        }
        return true;
      case 4: {
        const float xyzw[4] = {at(row, l.rotationWXYZ[1]), at(row, l.rotationWXYZ[2]),
                               at(row, l.rotationWXYZ[3]), at(row, l.rotationWXYZ[0])};
        float squared = 0;
        for (float v : xyzw) {
          if (!std::isfinite(v)) return false;
          squared += v * v;
        }
        static const float identity[4] = {0, 0, 0, 1};
        spz::packQuaternionSmallestThree(dst, squared > 0 && std::isfinite(squared) ? xyzw : identity, toRUB);
        return true;
      }
      default: {
        std::array<float, spz::SH_MAX_COEFFS> sh{};
        for (int channel = 0; channel < 3; ++channel) {
          for (int k = 0; k < dim; ++k) {
            sh[k] = at(row, l.shRest[channel * dim + k]);
            if (!std::isfinite(sh[k])) return false;
          }
          for (int band = 0; band < degree; ++band) {
            if (toRUB.rotFlipShFuncs[band]) toRUB.rotFlipShFuncs[band](sh.data() + band * (band + 2));
          }
          for (int k = 0; k < dim; ++k) sh[k] *= toRUB.flipSh[k];
          for (int k = 0; k < dim; ++k) {
            const int32_t bits = k < 3 ? spz::DEFAULT_SH1_BITS : spz::DEFAULT_SH_REST_BITS;
            dst[k * 3 + channel] = quantizeSH(sh[k], 1 << (8 - bits));
          }
        }
        return true;
      }
    }
  }
};

namespace {
ES_SpzStatus fail(ES_SpzWriter *w, ES_SpzStatus status) {
  w->failed = true;
  return status;
}

bool validLayout(const ES_SpzRowLayout &l, int32_t dim) {
  if (l.stride == 0) return false;
  auto fits = [&](uint32_t offset) { return offset <= l.stride && l.stride - offset >= 4; };
  for (uint32_t o : l.position) if (!fits(o)) return false;
  for (uint32_t o : l.logScale) if (!fits(o)) return false;
  for (uint32_t o : l.rotationWXYZ) if (!fits(o)) return false;
  for (uint32_t o : l.dc) if (!fits(o)) return false;
  if (!fits(l.opacityLogit)) return false;
  for (int32_t i = 0; i < dim * 3; ++i) if (!fits(l.shRest[i])) return false;
  return true;
}
}  // namespace

extern "C" ES_SpzStatus es_spz_export_open(int fd, uint32_t pointCount, uint32_t shDegree,
                                           ES_SpzWriter **outWriter) {
  if (outWriter) *outWriter = nullptr;
  if (fd < 0 || !outWriter || pointCount == 0 || shDegree > 3) return ES_SPZ_INVALID_ARGUMENT;
  if (pointCount > ES_SPZ_MAX_POINTS) return ES_SPZ_LIMIT_EXCEEDED;
  struct stat status{};
  if (fstat(fd, &status) != 0 || !S_ISREG(status.st_mode)) return ES_SPZ_IO_ERROR;
  try {
    auto w = std::make_unique<ES_SpzWriter>();
    w->fd = fd;
    w->count = pointCount;
    w->degree = static_cast<int32_t>(shDegree);
    w->dim = spz::dimForDegree(w->degree);
    w->streams = shDegree > 0 ? 6 : 5;
    w->toRUB = spz::coordinateConverter(spz::CoordinateSystem::RDF, spz::CoordinateSystem::RUB, w->degree);
    w->cctx = ZSTD_createCCtx();
    if (!w->cctx) return ES_SPZ_WORKING_SET_EXCEEDED;
    w->out.resize(ZSTD_CStreamOutSize());
    w->offset = sizeof(Header) + uint64_t{w->streams} * 16;
    if (!w->beginStream()) return ES_SPZ_INTERNAL_ERROR;
    *outWriter = w.release();
    return ES_SPZ_OK;
  } catch (const std::bad_alloc &) {
    return ES_SPZ_WORKING_SET_EXCEEDED;
  } catch (...) {
    return ES_SPZ_INTERNAL_ERROR;
  }
}

extern "C" uint32_t es_spz_export_stream_count(const ES_SpzWriter *writer) {
  return writer ? writer->streams : 0;
}

extern "C" ES_SpzStatus es_spz_export_write_rows(ES_SpzWriter *w, const void *rows, uint32_t count,
                                                 const ES_SpzRowLayout *layout) {
  if (!w || !layout || (count && !rows)) return ES_SPZ_INVALID_ARGUMENT;
  if (w->failed || w->finished || w->stream >= w->streams) return ES_SPZ_INVALID_ARGUMENT;
  if (count > w->count - w->rowsInStream || !validLayout(*layout, w->dim)) {
    return fail(w, ES_SPZ_INVALID_ARGUMENT);
  }
  try {
    const size_t width = w->bytesPerPoint(w->stream);
    const auto *bytes = static_cast<const uint8_t *>(rows);
    constexpr uint32_t batch = ES_SPZ_MAX_BATCH_POINTS;
    w->packed.resize(width * batch);
    for (uint32_t first = 0; first < count; first += batch) {
      const uint32_t n = std::min(batch, count - first);
      for (uint32_t j = 0; j < n; ++j) {
        const uint8_t *row = bytes + size_t{first + j} * layout->stride;
        if (!w->pack(row, *layout, w->packed.data() + size_t{j} * width)) {
          return fail(w, ES_SPZ_INVALID_ARGUMENT);
        }
      }
      if (!w->compress(w->packed.data(), size_t{n} * width, ZSTD_e_continue)) {
        return fail(w, ES_SPZ_IO_ERROR);
      }
    }
    w->rowsInStream += count;
    return ES_SPZ_OK;
  } catch (const std::bad_alloc &) {
    return fail(w, ES_SPZ_WORKING_SET_EXCEEDED);
  } catch (...) {
    return fail(w, ES_SPZ_INTERNAL_ERROR);
  }
}

extern "C" ES_SpzStatus es_spz_export_end_stream(ES_SpzWriter *w) {
  if (!w || w->failed || w->finished || w->stream >= w->streams) return ES_SPZ_INVALID_ARGUMENT;
  if (w->rowsInStream != w->count) return fail(w, ES_SPZ_INVALID_ARGUMENT);
  if (!w->compress(nullptr, 0, ZSTD_e_end)) return fail(w, ES_SPZ_IO_ERROR);
  w->compressed[w->stream] = w->compressedInStream;
  ++w->stream;
  if (w->stream < w->streams && !w->beginStream()) return fail(w, ES_SPZ_INTERNAL_ERROR);
  return ES_SPZ_OK;
}

extern "C" ES_SpzStatus es_spz_export_finish(ES_SpzWriter *w, uint64_t *outBytes) {
  if (outBytes) *outBytes = 0;
  if (!w || w->failed || w->finished || w->stream != w->streams) return ES_SPZ_INVALID_ARGUMENT;
  Header header;
  header.numPoints = w->count;
  header.shDegree = static_cast<uint8_t>(w->degree);
  header.fractionalBits = kFractionalBits;
  header.numStreams = static_cast<uint8_t>(w->streams);
  std::vector<uint8_t> prefix(sizeof(Header) + size_t{w->streams} * 16);
  std::memcpy(prefix.data(), &header, sizeof(header));
  for (uint32_t s = 0; s < w->streams; ++s) {
    const uint64_t uncompressed = uint64_t{w->count} * w->bytesPerPoint(s);
    std::memcpy(prefix.data() + sizeof(Header) + s * 16, &w->compressed[s], 8);
    std::memcpy(prefix.data() + sizeof(Header) + s * 16 + 8, &uncompressed, 8);
  }
  if (!pwriteAll(w->fd, prefix.data(), prefix.size(), 0) || ftruncate(w->fd, static_cast<off_t>(w->offset)) != 0) {
    return fail(w, ES_SPZ_IO_ERROR);
  }
  w->finished = true;
  if (outBytes) *outBytes = w->offset;
  return ES_SPZ_OK;
}

extern "C" ES_SpzStatus es_spz_export_release(ES_SpzWriter *writer) {
  try {
    delete writer;
    return ES_SPZ_OK;
  } catch (...) {
    return ES_SPZ_INTERNAL_ERROR;
  }
}
