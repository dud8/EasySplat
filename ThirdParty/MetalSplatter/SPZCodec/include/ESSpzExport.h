#pragma once

#include <stdint.h>

#include "ESSpz.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ES_SpzWriter ES_SpzWriter;

// Where each value sits in one input row, as byte offsets of little-endian float32s.
// Rows are in the splat PLY convention: RDF axes (x right, y down, z forward),
// log scales, rotation as w, x, y, z (rot_0 is w), opacity as a logit, and higher
// SH as f_rest order (all red coefficients, then green, then blue).
typedef struct ES_SpzRowLayout {
  uint32_t stride;
  uint32_t position[3];
  uint32_t logScale[3];
  uint32_t rotationWXYZ[4];
  uint32_t opacityLogit;
  uint32_t dc[3];
  uint32_t shRest[45];  // The first 3*((degree+1)^2-1) entries are used.
} ES_SpzRowLayout;

// Writes SPZ version 4: a 32-byte header and stream table, then one Zstd stream per
// attribute in the order positions, alphas, colors, scales, rotations, SH (SH only
// when shDegree > 0). Values are stored in RUB, the SPZ convention, so readers that
// convert to their own frame place the splat as the PLY does. Quantisation is the
// codec's default: 12 fractional position bits, 5-bit SH1 and 4-bit SH2+ buckets.
//
// The caller feeds every row once per stream, in the same order each time:
//   for each of es_spz_export_stream_count streams:
//     es_spz_export_write_rows(...) until pointCount rows; es_spz_export_end_stream
//   es_spz_export_finish
// Compressed output goes straight to fd (pwrite, starting after the header), so the
// writer holds one Zstd context and one batch, never the whole cloud. The header is
// written last; a file abandoned before finish has no valid header.
// fd must be a regular file opened for writing; the writer never closes it.
ES_SpzStatus es_spz_export_open(int fd, uint32_t pointCount, uint32_t shDegree,
                                ES_SpzWriter **outWriter);
uint32_t es_spz_export_stream_count(const ES_SpzWriter *writer);

// Encodes count rows into the current stream. Non-finite values are rejected with
// ES_SPZ_INVALID_ARGUMENT. Positions beyond the 24-bit range (about 2048 units from
// the origin) are clamped to it; other values clamp to their byte range.
ES_SpzStatus es_spz_export_write_rows(ES_SpzWriter *writer, const void *rows, uint32_t count,
                                      const ES_SpzRowLayout *layout);
ES_SpzStatus es_spz_export_end_stream(ES_SpzWriter *writer);
// Writes the header and stream table. *outBytes is the file's final length.
ES_SpzStatus es_spz_export_finish(ES_SpzWriter *writer, uint64_t *outBytes);
ES_SpzStatus es_spz_export_release(ES_SpzWriter *writer);  // NULL is safe.

#ifdef __cplusplus
}
#endif
