#include "ESSpz.h"
#include "cc/load-spz.h"
#include "cc/splat-utils.h"

#include <algorithm>
#include <cerrno>
#include <cmath>
#include <fcntl.h>
#include <memory>
#include <new>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

static_assert(sizeof(float) == 4 && sizeof(ES_SpzSplat) == 236, "Unexpected C splat record layout");

struct ES_SpzCloud {
  spz::PackedGaussians packed;
  spz::CoordinateConverter toRDF;
  ES_SpzShouldCancel shouldCancel = nullptr;
  void *context = nullptr;
};

namespace {
struct FileDescriptor {
  int value;
  ~FileDescriptor() { if (value >= 0) close(value); }
};

bool cancelled(const ES_SpzImportOptions &options) {
  return options.shouldCancel && options.shouldCancel(options.context);
}

ES_SpzStatus statusFor(spz::DecodeError error) {
  switch (error) {
    case spz::DecodeError::None: return ES_SPZ_OK;
    case spz::DecodeError::LimitExceeded: return ES_SPZ_LIMIT_EXCEEDED;
    case spz::DecodeError::Cancelled: return ES_SPZ_CANCELLED;
    case spz::DecodeError::AdmissionDenied: return ES_SPZ_ADMISSION_DENIED;
    case spz::DecodeError::IOError: return ES_SPZ_IO_ERROR;
    case spz::DecodeError::InvalidOrUnsupported: return ES_SPZ_INVALID_OR_UNSUPPORTED;
  }
  return ES_SPZ_INTERNAL_ERROR;
}

ES_SpzStatus openCloud(const char *path, const ES_SpzImportOptions *supplied,
                      ES_SpzCloud **outCloud, ES_SpzInfo *outInfo) {
  ES_SpzImportOptions options{ES_SPZ_MAX_INPUT_BYTES, ES_SPZ_MAX_PACKED_BYTES,
    ES_SPZ_MAX_WORKING_BYTES, ES_SPZ_MAX_POINTS, nullptr, nullptr, nullptr};
  if (supplied) options = *supplied;
  options.maxInputBytes = std::min(options.maxInputBytes, ES_SPZ_MAX_INPUT_BYTES);
  options.maxPackedBytes = std::min(options.maxPackedBytes, ES_SPZ_MAX_PACKED_BYTES);
  options.maxWorkingSetBytes = std::min(options.maxWorkingSetBytes, ES_SPZ_MAX_WORKING_BYTES);
  options.maxPoints = std::min(options.maxPoints, ES_SPZ_MAX_POINTS);
  if (cancelled(options)) return ES_SPZ_CANCELLED;

  // Nonblocking open prevents FIFO paths from hanging before fstat rejects them.
  FileDescriptor fd{open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)};
  struct stat before{};
  if (fd.value < 0 || fstat(fd.value, &before) != 0) return ES_SPZ_IO_ERROR;
  if (!S_ISREG(before.st_mode)) return ES_SPZ_INVALID_OR_UNSUPPORTED;
  if (before.st_size <= 0) return ES_SPZ_INVALID_OR_UNSUPPORTED;
  const uint64_t inputBytes = static_cast<uint64_t>(before.st_size);
  if (inputBytes > options.maxInputBytes) return ES_SPZ_LIMIT_EXCEEDED;
  if (options.maxWorkingSetBytes < ES_SPZ_DECODE_RESERVE_BYTES ||
      inputBytes > options.maxWorkingSetBytes - ES_SPZ_DECODE_RESERVE_BYTES) return ES_SPZ_WORKING_SET_EXCEEDED;
  if (cancelled(options)) return ES_SPZ_CANCELLED;
  std::vector<uint8_t> input(static_cast<size_t>(inputBytes));
  size_t offset = 0;
  while (offset < input.size()) {
    if (cancelled(options)) return ES_SPZ_CANCELLED;
    const size_t count = std::min(size_t{65536}, input.size() - offset);
    const ssize_t n = read(fd.value, input.data() + offset, count);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return ES_SPZ_IO_ERROR;
    offset += static_cast<size_t>(n);
  }
  struct stat after{};
  if (fstat(fd.value, &after) != 0 || after.st_size != before.st_size ||
      after.st_mtimespec.tv_sec != before.st_mtimespec.tv_sec ||
      after.st_mtimespec.tv_nsec != before.st_mtimespec.tv_nsec ||
      after.st_ctimespec.tv_sec != before.st_ctimespec.tv_sec ||
      after.st_ctimespec.tv_nsec != before.st_ctimespec.tv_nsec) return ES_SPZ_IO_ERROR;
  if (cancelled(options)) return ES_SPZ_CANCELLED;

  const bool legacy = input.size() >= 2 && input[0] == 0x1f && input[1] == 0x8b;
  ES_SpzInfo info{};
  bool workingLimitExceeded = false;
  spz::DecodeLimits limits;
  limits.maxInputBytes = static_cast<size_t>(options.maxInputBytes);
  limits.maxPackedBytes = static_cast<size_t>(options.maxPackedBytes);
  limits.maxPoints = options.maxPoints;
  limits.maxShDegree = 3;
  limits.allowedFlags = 0;
  limits.shouldCancel = [&] { return cancelled(options); };
  limits.onHeader = [&](uint32_t count, size_t packedBytes) {
    // All terms have already been capped at <=1 GiB; these uint64 sums cannot overflow.
    const uint64_t peak = inputBytes + uint64_t{packedBytes} * (legacy ? 2u : 1u) +
      (legacy ? 16u : 0u) + ES_SPZ_DECODE_RESERVE_BYTES;
    if (peak > options.maxWorkingSetBytes) {
      workingLimitExceeded = true;
      return false;
    }
    info.pointCount = count;
    info.packedBytes = packedBytes;
    info.modeledPeakBytes = peak;
    return !options.onHeader || options.onHeader(options.context, count, peak);
  };
  spz::DecodeError decodeError;
  auto packed = spz::loadSpzPacked(input.data(), input.size(), limits, &decodeError);
  if (packed.numPoints == 0) {
    if (decodeError == spz::DecodeError::Cancelled) return ES_SPZ_CANCELLED;
    if (workingLimitExceeded) return ES_SPZ_WORKING_SET_EXCEEDED;
    return statusFor(decodeError);
  }
  if (cancelled(options)) return ES_SPZ_CANCELLED;
  auto result = std::make_unique<ES_SpzCloud>();
  result->toRDF = spz::coordinateConverter(spz::CoordinateSystem::RUB, spz::CoordinateSystem::RDF,
                                         packed.shDegree);
  result->packed = std::move(packed);
  result->shouldCancel = options.shouldCancel;
  result->context = options.context;
  info.shDegree = static_cast<uint32_t>(result->packed.shDegree);
  *outInfo = info;
  *outCloud = result.release();
  return ES_SPZ_OK;
}
}  // namespace

extern "C" ES_SpzStatus es_spz_import_open(const char *path, const ES_SpzImportOptions *options,
                                           ES_SpzCloud **outCloud, ES_SpzInfo *outInfo) {
  if (outCloud) *outCloud = nullptr;
  if (outInfo) *outInfo = {};
  if (!path || !*path || !outCloud || !outInfo) return ES_SPZ_INVALID_ARGUMENT;
  try {
    return openCloud(path, options, outCloud, outInfo);
  } catch (const std::bad_alloc &) {
    return ES_SPZ_WORKING_SET_EXCEEDED;
  } catch (...) {
    return ES_SPZ_INTERNAL_ERROR;
  }
}

extern "C" ES_SpzStatus es_spz_import_read_batch(const ES_SpzCloud *cloud, uint32_t first,
    uint32_t count, ES_SpzSplat *records, uint32_t capacity, uint32_t *written) {
  if (written) *written = 0;
  if (!cloud || !written || (count && !records) || capacity < count) return ES_SPZ_INVALID_ARGUMENT;
  if (count > ES_SPZ_MAX_BATCH_POINTS) return ES_SPZ_LIMIT_EXCEEDED;
  try {
    const uint32_t total = static_cast<uint32_t>(cloud->packed.numPoints);
    if (first > total || count > total - first) return ES_SPZ_INVALID_ARGUMENT;
    const int dim = spz::dimForDegree(cloud->packed.shDegree);
    for (uint32_t j = 0; j < count; ++j) {
      if ((j & 63u) == 0 && cloud->shouldCancel && cloud->shouldCancel(cloud->context)) return ES_SPZ_CANCELLED;
      const uint32_t i = first + j;
      const auto point = cloud->packed.unpack(static_cast<int32_t>(i), cloud->toRDF);
      ES_SpzSplat record{};
      std::copy(point.position.begin(), point.position.end(), record.position);
      std::copy(point.scale.begin(), point.scale.end(), record.logScale);
      std::copy(point.rotation.begin(), point.rotation.end(), record.rotationXYZW);
      std::copy(point.color.begin(), point.color.end(), record.dc);
      record.opacity = cloud->packed.alphas[i] / 255.0f;
      for (int k = 0; k < dim; ++k) {
        record.sh[k] = point.shR[k];
        record.sh[dim + k] = point.shG[k];
        record.sh[2 * dim + k] = point.shB[k];
      }
      for (float v : record.position) if (!std::isfinite(v)) return ES_SPZ_INVALID_OR_UNSUPPORTED;
      for (float v : record.rotationXYZW) if (!std::isfinite(v)) return ES_SPZ_INVALID_OR_UNSUPPORTED;
      records[j] = record;
    }
    if (cloud->shouldCancel && cloud->shouldCancel(cloud->context)) return ES_SPZ_CANCELLED;
    *written = count;
    return ES_SPZ_OK;
  } catch (const std::bad_alloc &) {
    return ES_SPZ_WORKING_SET_EXCEEDED;
  } catch (...) {
    return ES_SPZ_INTERNAL_ERROR;
  }
}

extern "C" ES_SpzStatus es_spz_import_release(ES_SpzCloud *cloud) {
  try {
    delete cloud;
    return ES_SPZ_OK;
  } catch (...) {
    return ES_SPZ_INTERNAL_ERROR;
  }
}
