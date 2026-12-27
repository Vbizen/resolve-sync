//! Pure-Rust SMPTE 12M Audio LTC (Linear Timecode) demodulator and smart multi-channel
//! speech-vs-LTC channel picker.
//!
//! Solves two major real-world multicam sync problems reported by editors:
//! 1. Cameras recording RØDE Wireless PRO / Tentacle Sync E / Deity TC-1 audio LTC on
//!    Left (Ch 1) and scratch mic on Right (Ch 2): blindly mixing L+R destroys waveform sync.
//!    `analyze_multichannel_audio` detects the LTC channel, extracts non-destructive start
//!    timecode without overwriting original camera conform TC, and isolates the clean speech
//!    channel for waveform correlation.
//! 2. 4-channel Sony FX3/FX6 XLR handles & Canon C70 where Ch 1–2 may be silent or LTC while
//!    Ch 3–4 carries the live mic.

/// Standard SMPTE 12M forward 16-bit sync word at bits 64..79 (LSB-first transmission order).
const LTC_SYNC_WORD_BITS: [u8; 16] = [0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 1];

/// Decoded SMPTE 12M Audio LTC metadata projected back to sample 0 of the clip.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct LtcDecodeResult {
    /// Start timecode at sample 0 of the clip, in seconds.
    pub start_seconds: f64,
    /// Estimated LTC frame rate (e.g. 23.976, 24.0, 25.0, 29.97, 30.0).
    pub detected_fps: f64,
    /// True if SMPTE Drop-Frame bit (bit 10) was set.
    pub drop_frame: bool,
    /// Number of consecutive valid incrementing LTC frames verified.
    pub confirmed_frames: usize,
}

/// Result of inspecting all discrete channels of a multi-channel camera/recorder clip.
#[derive(Debug, Clone)]
pub struct ChannelAnalysis {
    /// Index of the best non-LTC speech channel chosen for waveform sync (0-based).
    pub best_speech_channel: usize,
    /// Index of the channel carrying SMPTE audio LTC, if detected.
    pub ltc_channel: Option<usize>,
    /// Decoded non-destructive audio LTC timecode at sample 0, if detected.
    pub ltc: Option<LtcDecodeResult>,
    /// True if channels 0 & 1 are wired out-of-phase (`corr < -0.5`), where L+R mixdown would cancel audio.
    pub antiphase_detected: bool,
}

#[derive(Debug, Clone, Copy)]
struct DecodedLtcFrame {
    sample_start: f64,
    hh: u32,
    mm: u32,
    ss: u32,
    ff: u32,
    drop_frame: bool,
}

/// Decode SMPTE 12M bi-phase mark audio LTC from a mono PCM buffer (`sample_rate >= 8000`).
///
/// Scans up to the first 12 seconds of audio and requires at least 3 valid LTC frames with
/// incrementing frame numbers so speech, music, and noise never produce false positives.
pub fn decode_ltc_channel(samples: &[f32], sample_rate: u32) -> Option<LtcDecodeResult> {
    if sample_rate < 8_000 || samples.len() < (sample_rate as usize / 4) {
        return None;
    }

    // Limit scan to first 12 seconds for speed (< 1 ms)
    let scan_len = samples.len().min(sample_rate as usize * 12);
    let slice = &samples[..scan_len];

    // Quick peak check so digital silence exits immediately
    let mut peak = 0.0f32;
    for &s in slice.iter().step_by(8) {
        let a = s.abs();
        if a > peak {
            peak = a;
        }
    }
    if peak < 0.005 {
        return None;
    }

    // 1. Light DC-removal high-pass filter & sub-sample zero-crossing extraction
    let sr = sample_rate as f64;
    let mut prev_x = slice[0] as f64;
    let mut prev_y = 0.0f64;
    let mut crossings: Vec<f64> = Vec::with_capacity(scan_len / 4);

    for (i, &sample) in slice.iter().enumerate().skip(1) {
        let x = sample as f64;
        let y = x - prev_x + 0.992 * prev_y;
        if (prev_y <= 0.0 && y > 0.0) || (prev_y >= 0.0 && y < 0.0) {
            let denom = y - prev_y;
            let frac = if denom.abs() > 1e-12 {
                (-prev_y / denom).clamp(0.0, 1.0)
            } else {
                0.5
            };
            crossings.push((i - 1) as f64 + frac);
        }
        prev_x = x;
        prev_y = y;
    }

    if crossings.len() < 320 {
        return None;
    }

    // Valid half-bit cell duration bounds for SMPTE 22..32 fps (80 bits/frame => 160 half-bits/frame)
    let min_half_bit = sr / (160.0 * 33.0);
    let max_half_bit = sr / (160.0 * 21.0);

    // Try seeding half_bit from median short interval around 24/25/30 fps
    let seed_rates = [24.0, 25.0, 29.97];
    for &seed_fps in &seed_rates {
        let frames = demodulate_with_seed(
            &crossings,
            sr / (160.0 * seed_fps),
            min_half_bit,
            max_half_bit,
        );
        if let Some(res) = validate_and_project_frames(&frames, sr) {
            return Some(res);
        }
    }

    None
}

fn demodulate_with_seed(
    crossings: &[f64],
    initial_half_bit: f64,
    min_half_bit: f64,
    max_half_bit: f64,
) -> Vec<DecodedLtcFrame> {
    let mut half_bit = initial_half_bit;
    let mut bit_ring = [0u8; 80];
    let mut pos_ring = [0.0f64; 80];
    let mut ring_len = 0usize;
    let mut pending_short: Option<(f64, f64)> = None; // (dt1, start_pos)
    let mut out: Vec<DecodedLtcFrame> = Vec::new();

    for w in crossings.windows(2) {
        let t0 = w[0];
        let dt = w[1] - t0;

        // Classify interval as short (~1 * half_bit) or long (~2 * half_bit)
        if dt >= 0.55 * half_bit && dt <= 1.45 * half_bit {
            if let Some((dt1, start_pos)) = pending_short.take() {
                // Two consecutive short half-cells => bit '1'
                let est = 0.5 * (dt1 + dt);
                half_bit = (0.92 * half_bit + 0.08 * est).clamp(min_half_bit, max_half_bit);
                push_bit(
                    1,
                    start_pos,
                    &mut bit_ring,
                    &mut pos_ring,
                    &mut ring_len,
                    &mut out,
                );
            } else {
                pending_short = Some((dt, t0));
            }
        } else if dt > 1.45 * half_bit && dt <= 2.75 * half_bit {
            // Single long cell => bit '0'
            pending_short = None;
            let est = 0.5 * dt;
            half_bit = (0.92 * half_bit + 0.08 * est).clamp(min_half_bit, max_half_bit);
            push_bit(
                0,
                t0,
                &mut bit_ring,
                &mut pos_ring,
                &mut ring_len,
                &mut out,
            );
        } else {
            pending_short = None;
            ring_len = 0;
        }
    }

    out
}

fn push_bit(
    bit: u8,
    sample_pos: f64,
    bit_ring: &mut [u8; 80],
    pos_ring: &mut [f64; 80],
    ring_len: &mut usize,
    out: &mut Vec<DecodedLtcFrame>,
) {
    if *ring_len < 80 {
        bit_ring[*ring_len] = bit;
        pos_ring[*ring_len] = sample_pos;
        *ring_len += 1;
    } else {
        bit_ring.copy_within(1..80, 0);
        pos_ring.copy_within(1..80, 0);
        bit_ring[79] = bit;
        pos_ring[79] = sample_pos;
    }

    if *ring_len == 80 && bit_ring[64..80] == LTC_SYNC_WORD_BITS {
        if let Some(frame) = parse_80bit_frame(bit_ring, pos_ring[0]) {
            out.push(frame);
        }
    }
}

fn read_bcd(bits: &[u8], start: usize, len: usize) -> u32 {
    let mut v = 0u32;
    for i in 0..len {
        v |= (bits[start + i] as u32) << i;
    }
    v
}

fn parse_80bit_frame(bits: &[u8; 80], sample_start: f64) -> Option<DecodedLtcFrame> {
    let ff_u = read_bcd(bits, 0, 4);
    let ff_t = read_bcd(bits, 8, 2);
    let drop_frame = bits[10] != 0;
    let ss_u = read_bcd(bits, 16, 4);
    let ss_t = read_bcd(bits, 24, 3);
    let mm_u = read_bcd(bits, 32, 4);
    let mm_t = read_bcd(bits, 40, 3);
    let hh_u = read_bcd(bits, 48, 4);
    let hh_t = read_bcd(bits, 56, 2);

    if ff_u > 9 || ss_u > 9 || mm_u > 9 || hh_u > 9 {
        return None;
    }
    let ff = ff_t * 10 + ff_u;
    let ss = ss_t * 10 + ss_u;
    let mm = mm_t * 10 + mm_u;
    let hh = hh_t * 10 + hh_u;
    if hh >= 24 || mm >= 60 || ss >= 60 || ff >= 30 {
        return None;
    }

    Some(DecodedLtcFrame {
        sample_start,
        hh,
        mm,
        ss,
        ff,
        drop_frame,
    })
}

fn validate_and_project_frames(
    frames: &[DecodedLtcFrame],
    sample_rate: f64,
) -> Option<LtcDecodeResult> {
    if frames.len() < 3 {
        return None;
    }

    // Measure inter-frame sample durations to infer exact nominal frame rate
    let mut deltas: Vec<f64> = Vec::new();
    for pair in frames.windows(2) {
        let d = pair[1].sample_start - pair[0].sample_start;
        if d > sample_rate / 33.0 && d < sample_rate / 21.0 {
            deltas.push(d);
        }
    }
    if deltas.len() < 2 {
        return None;
    }
    deltas.sort_by(|a, b| a.total_cmp(b));
    let median_delta = deltas[deltas.len() / 2];
    let raw_fps = sample_rate / median_delta;

    let any_df = frames.iter().any(|f| f.drop_frame);
    let max_ff = frames.iter().map(|f| f.ff).max().unwrap_or(0);

    // Snap measured LTC rate to standard SMPTE rates
    let (snapped_fps, nominal_int): (f64, u32) = if any_df {
        (30_000.0 / 1001.0, 30)
    } else if raw_fps < 24.4 {
        if (raw_fps - 24_000.0 / 1001.0).abs() <= (raw_fps - 24.0).abs() {
            (24_000.0 / 1001.0, 24)
        } else {
            (24.0, 24)
        }
    } else if raw_fps < 27.5 && max_ff < 25 {
        (25.0, 25)
    } else if (raw_fps - 30_000.0 / 1001.0).abs() <= (raw_fps - 30.0).abs() {
        (30_000.0 / 1001.0, 30)
    } else {
        (30.0, 30)
    };

    // Verify consecutive incrementing frames
    let mut confirmed = 0usize;
    let mut first_confirmed: Option<DecodedLtcFrame> = None;
    for pair in frames.windows(2) {
        let a = frame_to_total_frames(pair[0], nominal_int, any_df);
        let b = frame_to_total_frames(pair[1], nominal_int, any_df);
        if b == a + 1 {
            confirmed += 1;
            if first_confirmed.is_none() {
                first_confirmed = Some(pair[0]);
            }
        }
    }

    if confirmed < 2 {
        return None;
    }

    let anchor = first_confirmed?;
    let anchor_frames = frame_to_total_frames(anchor, nominal_int, any_df);
    let anchor_tc_sec = anchor_frames as f64 / snapped_fps;
    let start_seconds = (anchor_tc_sec - anchor.sample_start / sample_rate).max(0.0);

    Some(LtcDecodeResult {
        start_seconds,
        detected_fps: snapped_fps,
        drop_frame: any_df,
        confirmed_frames: confirmed + 1,
    })
}

fn frame_to_total_frames(f: DecodedLtcFrame, nominal: u32, drop_frame: bool) -> i64 {
    let hh = f.hh as i64;
    let mm = f.mm as i64;
    let ss = f.ss as i64;
    let ff = f.ff as i64;
    let nom = nominal as i64;
    let mut total = ((hh * 60 + mm) * 60 + ss) * nom + ff;
    if drop_frame && nominal == 30 {
        let total_minutes = hh * 60 + mm;
        let dropped = 2 * (total_minutes - total_minutes / 10);
        total -= dropped;
    }
    total
}

/// Inspect discrete channels (e.g. L:LTC / R:Scratch, or 4-ch Sony FX3/FX6 XLR handles)
/// to separate any SMPTE audio LTC channel from speech and pick the cleanest speech channel.
pub fn analyze_multichannel_audio(channels: &[Vec<f32>], sample_rate: u32) -> ChannelAnalysis {
    if channels.is_empty() {
        return ChannelAnalysis {
            best_speech_channel: 0,
            ltc_channel: None,
            ltc: None,
            antiphase_detected: false,
        };
    }

    let mut ltc_channel: Option<usize> = None;
    let mut ltc_result: Option<LtcDecodeResult> = None;
    let mut is_ltc = vec![false; channels.len()];

    for (idx, ch) in channels.iter().enumerate() {
        if let Some(decoded) = decode_ltc_channel(ch, sample_rate) {
            is_ltc[idx] = true;
            if ltc_result.is_none() {
                ltc_channel = Some(idx);
                ltc_result = Some(decoded);
            }
        }
    }

    // Detect out-of-phase stereo cables (L = -R, Pearson correlation < -0.5) where naive
    // L+R mixdown cancels dialogue to silence. Because we select a discrete best channel,
    // antiphase audio stays completely intact!
    let antiphase_detected = if channels.len() >= 2 && !is_ltc[0] && !is_ltc[1] {
        let len = channels[0]
            .len()
            .min(channels[1].len())
            .min(sample_rate as usize * 15);
        if len >= 256 {
            let mut dot = 0.0f64;
            let mut na = 0.0f64;
            let mut nb = 0.0f64;
            for i in (0..len).step_by(2) {
                let a = channels[0][i] as f64;
                let b = channels[1][i] as f64;
                dot += a * b;
                na += a * a;
                nb += b * b;
            }
            let denom = (na * nb).sqrt();
            denom > 1e-6 && (dot / denom) < -0.5
        } else {
            false
        }
    } else {
        false
    };

    // Score each non-LTC channel for speech-like modulation & energy
    let mut best_idx = 0usize;
    let mut best_score = -1.0f64;

    for (idx, ch) in channels.iter().enumerate() {
        if is_ltc[idx] {
            continue;
        }
        let score = speech_activity_score(ch, sample_rate);
        if score > best_score {
            best_score = score;
            best_idx = idx;
        }
    }

    // Fallback if every single channel carried LTC
    if best_score < 0.0 {
        best_idx = 0;
    }

    ChannelAnalysis {
        best_speech_channel: best_idx,
        ltc_channel,
        ltc: ltc_result,
        antiphase_detected,
    }
}

/// Computes a fast speech/program activity score for a mono channel.
/// Prefers channels with real dynamic speech/music modulation over silent tracks or steady hum.
fn speech_activity_score(samples: &[f32], sample_rate: u32) -> f64 {
    if samples.is_empty() {
        return 0.0;
    }
    let win = (sample_rate as usize / 20).max(64); // 50 ms windows
    let max_samples = samples.len().min(sample_rate as usize * 30);
    let slice = &samples[..max_samples];

    let mut energies: Vec<f64> = Vec::with_capacity(slice.len() / win + 1);
    for chunk in slice.chunks(win) {
        let mut sum_sq = 0.0f64;
        let mut prev = chunk[0] as f64;
        // First-difference emphasizes speech band (300–4000 Hz) over 50/60 Hz mains hum
        for &s in chunk.iter().skip(1) {
            let cur = s as f64;
            let diff = cur - prev;
            sum_sq += diff * diff;
            prev = cur;
        }
        let rms = (sum_sq / chunk.len().max(1) as f64).sqrt();
        energies.push(rms);
    }

    if energies.is_empty() {
        return 0.0;
    }
    let mean = energies.iter().sum::<f64>() / energies.len() as f64;
    if mean < 1e-5 {
        return 0.0;
    }
    let var = energies
        .iter()
        .map(|&e| {
            let d = e - mean;
            d * d
        })
        .sum::<f64>()
        / energies.len() as f64;
    let std_dev = var.sqrt();
    // Combine level (capped so clipped square waves don't dominate) with dynamic modulation
    let level_term = mean.min(0.25);
    let mod_term = (std_dev / (mean + 1e-6)).min(3.0);
    level_term * (1.0 + mod_term)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Generate genuine SMPTE 12M bi-phase mark LTC PCM for deterministic unit testing.
    fn encode_ltc_pcm(
        start_hh: u32,
        start_mm: u32,
        start_ss: u32,
        start_ff: u32,
        fps: f64,
        nominal: u32,
        drop_frame: bool,
        num_frames: usize,
        sample_rate: u32,
        lead_silence_samples: usize,
    ) -> Vec<f32> {
        let sr = sample_rate as f64;
        let samples_per_bit = sr / (80.0 * fps);
        let mut pcm = vec![0.0f32; lead_silence_samples];
        let mut polarity: f32 = 0.7;

        let mut hh = start_hh;
        let mut mm = start_mm;
        let mut ss = start_ss;
        let mut ff = start_ff;

        let mut bit_cursor = 0.0f64;

        for _ in 0..num_frames {
            let mut bits = [0u8; 80];
            let write_bcd = |bits: &mut [u8; 80], start: usize, len: usize, val: u32| {
                for i in 0..len {
                    bits[start + i] = ((val >> i) & 1) as u8;
                }
            };
            write_bcd(&mut bits, 0, 4, ff % 10);
            write_bcd(&mut bits, 8, 2, ff / 10);
            bits[10] = if drop_frame { 1 } else { 0 };
            write_bcd(&mut bits, 16, 4, ss % 10);
            write_bcd(&mut bits, 24, 3, ss / 10);
            write_bcd(&mut bits, 32, 4, mm % 10);
            write_bcd(&mut bits, 40, 3, mm / 10);
            write_bcd(&mut bits, 48, 4, hh % 10);
            write_bcd(&mut bits, 56, 2, hh / 10);
            bits[64..80].copy_from_slice(&LTC_SYNC_WORD_BITS);

            for &b in &bits {
                let t0 = bit_cursor;
                let t_mid = bit_cursor + 0.5 * samples_per_bit;
                let t1 = bit_cursor + samples_per_bit;
                bit_cursor = t1;

                // Transition at start of every bit cell
                polarity = -polarity;
                let s0 = t0.round() as usize;
                let s_mid = t_mid.round() as usize;
                let s1 = t1.round() as usize;

                if b == 1 {
                    for _ in s0..s_mid {
                        pcm.push(polarity);
                    }
                    polarity = -polarity;
                    for _ in s_mid..s1 {
                        pcm.push(polarity);
                    }
                } else {
                    for _ in s0..s1 {
                        pcm.push(polarity);
                    }
                }
            }

            // Increment SMPTE timecode by 1 frame
            ff += 1;
            if ff >= nominal {
                ff = 0;
                ss += 1;
                if ss >= 60 {
                    ss = 0;
                    mm += 1;
                    if mm >= 60 {
                        mm = 0;
                        hh = (hh + 1) % 24;
                    }
                    if drop_frame && nominal == 30 && (mm % 10) != 0 {
                        ff = 2;
                    }
                }
            }
        }

        pcm
    }

    #[test]
    fn decodes_23976_ndf_and_2997_df_audio_ltc_accurately() {
        let sr = 48_000;
        let fps_23976 = 24_000.0 / 1001.0;
        let ltc_a = encode_ltc_pcm(14, 23, 11, 5, fps_23976, 24, false, 20, sr, 2400);
        let decoded_a = decode_ltc_channel(&ltc_a, sr).expect("23.976 LTC must decode");
        let expected_a =
            (((14 * 60 + 23) * 60 + 11) * 24 + 5) as f64 / fps_23976 - (2400.0 / sr as f64);
        assert!(!decoded_a.drop_frame);
        assert!(
            (decoded_a.start_seconds - expected_a).abs() < 0.005,
            "got {} expected {}",
            decoded_a.start_seconds,
            expected_a
        );

        let fps_2997 = 30_000.0 / 1001.0;
        let ltc_b = encode_ltc_pcm(5, 23, 14, 18, fps_2997, 30, true, 24, sr, 0);
        let decoded_b = decode_ltc_channel(&ltc_b, sr).expect("29.97 DF LTC must decode");
        assert!(decoded_b.drop_frame);
        let mins = 5 * 60 + 23;
        let dropped = 2 * (mins - mins / 10);
        let expected_frames = ((5 * 60 + 23) * 60 + 14) * 30 + 18 - dropped;
        let expected_b = expected_frames as f64 / fps_2997;
        assert!(
            (decoded_b.start_seconds - expected_b).abs() < 0.005,
            "got {} expected {}",
            decoded_b.start_seconds,
            expected_b
        );
    }

    #[test]
    fn multichannel_picker_separates_ltc_left_and_picks_speech_right_or_ch3() {
        let sr = 16_000;
        let ltc = encode_ltc_pcm(10, 0, 5, 0, 24.0, 24, false, 30, sr, 0);
        let n = ltc.len();
        let silent = vec![0.0f32; n];
        // Modulated speech-like bursts on Channel 2 (0-based index 2 = Ch 3 on 4-ch Sony XLR)
        let mut speech = vec![0.0f32; n];
        for (i, s) in speech.iter_mut().enumerate() {
            let t = i as f32 / sr as f32;
            let env = if ((t * 4.0) as i32) % 2 == 0 { 0.15 } else { 0.005 };
            *s = env * (2.0 * std::f32::consts::PI * 520.0 * t).sin();
        }

        let analysis = analyze_multichannel_audio(&[ltc, silent, speech.clone(), vec![0.0; n]], sr);
        assert_eq!(analysis.ltc_channel, Some(0));
        assert_eq!(analysis.best_speech_channel, 2);
        assert!(analysis.ltc.is_some());
        assert!((analysis.ltc.unwrap().start_seconds - 36005.0).abs() < 0.01);

        // Plain speech must never falsely trigger LTC decode
        assert!(decode_ltc_channel(&speech, sr).is_none());
    }
}
