#include "resolve_aaf_shim.h"

#include <cassert>
#include <cstdio>
#include <cstring>

int main() {
    RsaafSegment segs[2]{};
    segs[0].kind = RSAAF_SEG_FILLER;
    segs[0].length_units = 120;

    segs[1].kind = RSAAF_SEG_CLIP;
    segs[1].length_units = 720;
    segs[1].source_start_units = 0;
    segs[1].clip_name = "C0001.MP4";
    segs[1].media_uri = "file:///Volumes/CardA/C0001.MP4";
    segs[1].umid_hex = "060A2B340101010501010D43130000000123456789ABCDEF0123456789ABCDEF";
    segs[1].sample_rate = 48000;
    segs[1].channels = 2;
    segs[1].muted = 0;

    RsaafTrack track{};
    track.slot_id = 1;
    track.name = "V1 - Cam A";
    track.is_video = 1;
    track.edit_rate = RsaafEditRate{24000, 1001};
    track.segments = segs;
    track.segment_count = 2;

    RsaafTimeline tl{};
    tl.name = "Wedding Sync";
    tl.edit_rate = RsaafEditRate{24000, 1001};
    tl.start_tc_frames = 86400;
    tl.drop_frame = 0;
    tl.tracks = &track;
    tl.track_count = 1;

    char err[256]{};
    RsaafStatus st = rsaaf_validate_timeline(&tl, err, sizeof(err));
    assert(st == RSAAF_OK);

    // Negative test: invalid UMID should fail validation cleanly
    segs[1].umid_hex = "short";
    st = rsaaf_validate_timeline(&tl, err, sizeof(err));
    assert(st == RSAAF_ERR_VALIDATION);

    std::printf("aaf_shim_smoke_test passed (has_amwa_sdk=%d)\n", rsaaf_has_amwa_sdk());
    return 0;
}
