pub mod drift;
pub mod envelope;
pub mod fingerprint;
pub mod gcc_phat;
pub mod ltc;
pub mod multiband;
pub mod resample;

pub use drift::{
    correct_drift_pcm, find_quietest_split_time, measure_clock_drift, DriftMeasurement,
};
pub use envelope::{find_envelope_offsets, EnvelopeMatch, PrecomputedEnvelope};
pub use fingerprint::{
    extract_fingerprint, CandidatePair, ClipFingerprint, FingerprintIndex, Landmark, FP_FFT_SIZE,
    FP_HOP_SIZE,
};
pub use gcc_phat::{
    fine_align_pair, fine_align_pair_with_options, gcc_phat_window, GccPhatResult,
};
pub use ltc::{analyze_multichannel_audio, decode_ltc_channel, ChannelAnalysis, LtcDecodeResult};
pub use multiband::{
    align_multiband_envelope, extract_coarse_multiband_envelope, find_multiband_offsets,
    CoarseMultiBandEnvelope, MultiBandResult,
};
pub use resample::{mixdown_and_resample, resample_mono, StreamingMonoResampler};
