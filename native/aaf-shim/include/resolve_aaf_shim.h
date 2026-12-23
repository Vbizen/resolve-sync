#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum RsaafStatus {
    RSAAF_OK = 0,
    RSAAF_ERR_INVALID_ARG = 1,
    RSAAF_ERR_VALIDATION = 2,
    RSAAF_ERR_SDK_NOT_LINKED = 3,
    RSAAF_ERR_SDK_FAILURE = 4
} RsaafStatus;

typedef enum RsaafSegmentKind {
    RSAAF_SEG_FILLER = 0,
    RSAAF_SEG_CLIP = 1
} RsaafSegmentKind;

typedef struct RsaafEditRate {
    int32_t numerator;
    int32_t denominator;
} RsaafEditRate;

typedef struct RsaafSegment {
    RsaafSegmentKind kind;
    int64_t length_units;
    int64_t source_start_units;
    const char* clip_name;     /* NULL for filler */
    const char* media_uri;     /* RFC 8089 file:// URI; NULL for filler */
    const char* umid_hex;      /* 64 hex chars (32-byte SMPTE UMID); NULL for filler */
    uint32_t sample_rate;
    uint16_t channels;
    uint8_t muted;
} RsaafSegment;

typedef struct RsaafTrack {
    uint32_t slot_id;
    const char* name;
    uint8_t is_video;          /* 1 = Picture, 0 = Sound */
    RsaafEditRate edit_rate;
    const RsaafSegment* segments;
    size_t segment_count;
} RsaafTrack;

typedef struct RsaafTimeline {
    const char* name;
    RsaafEditRate edit_rate;
    int64_t start_tc_frames;
    uint8_t drop_frame;
    const RsaafTrack* tracks;
    size_t track_count;
} RsaafTimeline;

/* Returns 1 if built with AMWA AAF SDK support, 0 if stubbed. */
int rsaaf_has_amwa_sdk(void);

/* Validates timeline structure, edit rates, UMIDs, and media URIs. */
RsaafStatus rsaaf_validate_timeline(
    const RsaafTimeline* timeline,
    char* err_buf,
    size_t err_cap);

/* Exports a Resolve-compatible linked-media AAF file using AMWA AAF SDK. */
RsaafStatus rsaaf_export_linked_aaf(
    const RsaafTimeline* timeline,
    const char* out_path,
    char* err_buf,
    size_t err_cap);

#ifdef __cplusplus
}
#endif
