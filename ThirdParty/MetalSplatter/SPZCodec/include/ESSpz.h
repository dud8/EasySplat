#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ES_SpzCloud ES_SpzCloud;

typedef enum ES_SpzStatus {
  ES_SPZ_OK = 0,
  ES_SPZ_INVALID_ARGUMENT,
  ES_SPZ_INVALID_OR_UNSUPPORTED,
  ES_SPZ_IO_ERROR,
  ES_SPZ_LIMIT_EXCEEDED,
  ES_SPZ_CANCELLED,
  ES_SPZ_ADMISSION_DENIED,
  ES_SPZ_INTERNAL_ERROR,
  ES_SPZ_WORKING_SET_EXCEEDED
} ES_SpzStatus;

static const uint64_t ES_SPZ_MAX_INPUT_BYTES = UINT64_C(1073741824);
static const uint64_t ES_SPZ_MAX_PACKED_BYTES = UINT64_C(1073741824);
static const uint32_t ES_SPZ_MAX_POINTS = UINT32_C(16777216);
static const uint64_t ES_SPZ_DECODE_RESERVE_BYTES = UINT64_C(16777216);
static const uint64_t ES_SPZ_MAX_WORKING_BYTES = UINT64_C(3238002704);
static const uint32_t ES_SPZ_MAX_BATCH_POINTS = UINT32_C(4096);

typedef int (*ES_SpzShouldCancel)(void *context);
typedef int (*ES_SpzAdmitHeader)(void *context, uint32_t pointCount, uint64_t modeledPeakBytes);

typedef struct ES_SpzImportOptions {
  uint64_t maxInputBytes;
  uint64_t maxPackedBytes;
  uint64_t maxWorkingSetBytes;
  uint32_t maxPoints;
  ES_SpzShouldCancel shouldCancel;  // Nonzero cancels; called on the calling thread.
  ES_SpzAdmitHeader onHeader;      // Nonzero admits; called once before large decode allocations.
  void *context;
} ES_SpzImportOptions;

typedef struct ES_SpzInfo {
  uint32_t pointCount;
  uint32_t shDegree;
  uint64_t packedBytes;
  uint64_t modeledPeakBytes;
} ES_SpzInfo;

// Same RDF values as native loadSpz(to=RDF) -> PLY; no extra viewer-axis flip.
typedef struct ES_SpzSplat {
  float position[3];
  float logScale[3];
  float rotationXYZW[4];
  float dc[3];
  float opacity;  // Linear byte / 255, including finite 0 and 1. Not a logit.
  // R[dim], G[dim], B[dim], dim=(degree+1)^2-1; unused trailing entries are zero.
  float sh[45];
} ES_SpzSplat;

// NULL options uses the hard defaults above. Non-NULL options applies every field,
// including zero caps. Larger caps cannot raise hard limits. SH4, antialiasing and
// all extensions are unsupported. outCloud/outInfo are zeroed on every failure.
// Opens a regular file, follows symlinks, and pins its descriptor through the read.
// Reads in 64 KiB slices. The header admission model is:
//   fileBytes + packedBytes + 16 MiB                         (v4)
//   fileBytes + 2*packedBytes + 16-byte header + 16 MiB       (v1..3)
// maxWorkingSetBytes is checked before input allocation and before decode allocation.
// The reserve is a budget for codec/runtime overhead, not a measured RSS guarantee;
// allocator metadata/caching, thread stacks and the caller's memory are not controlled.
ES_SpzStatus es_spz_import_open(const char *path, const ES_SpzImportOptions *options,
                              ES_SpzCloud **outCloud, ES_SpzInfo *outInfo);

// No allocation or whole-cloud float copy. count must be <=4096 and capacity>=count.
// On failure *written=0 and records must be ignored. On success exactly count are valid.
// Caller owns records. Callback context must outlive the handle. Calls on one handle,
// including release, must be serialized; no use after release or concurrent release.
ES_SpzStatus es_spz_import_read_batch(const ES_SpzCloud *cloud, uint32_t first, uint32_t count,
                                    ES_SpzSplat *records, uint32_t capacity, uint32_t *written);
ES_SpzStatus es_spz_import_release(ES_SpzCloud *cloud);  // NULL is safe.

#ifdef __cplusplus
}
#endif
