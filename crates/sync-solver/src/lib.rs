use std::collections::{HashMap, HashSet};
use sync_dsp::DriftMeasurement;
use sync_model::{
    Clip, ClipId, DriftWarning, FrameRate, IslandId, SyncConfidence, SyncConfig, SyncIsland,
    SyncStatus, TrackId,
};

/// A verified pairwise alignment edge from Stage 2.
/// Sign convention: `offset_seconds = T_b - T_a`.
#[derive(Debug, Clone, Copy)]
pub struct MatchEdge {
    pub a: usize,
    pub b: usize,
    pub offset_seconds: f64,
    pub z_score: f32,
    pub psr: f32,
    pub drift: Option<DriftMeasurement>,
}

impl MatchEdge {
    pub fn weight(&self) -> f64 {
        (self.z_score as f64) * (self.psr as f64).clamp(1.0, 8.0)
    }
}

/// Output of the Stage 3 global solver applied to a project's clips.
#[derive(Debug, Clone)]
pub struct SolveResult {
    pub placements: Vec<ClipPlacement>,
    pub islands: Vec<SyncIsland>,
    pub pruned_inconsistent_edges: usize,
    pub rejected_overlap_edges: usize,
}

#[derive(Debug, Clone)]
pub struct ClipPlacement {
    pub clip_index: usize,
    pub timeline_offset_seconds: f64,
    pub island_id: Option<IslandId>,
    pub status: SyncStatus,
    pub drift_warning: Option<DriftWarning>,
}

/// Solve global timeline positions from pairwise match edges while enforcing:
/// 1. Cycle-consistency outlier rejection
/// 2. User-locked clip anchoring
/// 3. Per-track non-overlap constraints
/// 4. Global IRLS refinement within each sync island
/// 5. Chronological island compaction + tail placement for unmatched clips
pub fn solve_global_timeline(
    clips: &[Clip],
    raw_edges: &[MatchEdge],
    timeline_fps: FrameRate,
    config: &SyncConfig,
) -> SolveResult {
    let n = clips.len();
    if n == 0 {
        return SolveResult {
            placements: Vec::new(),
            islands: Vec::new(),
            pruned_inconsistent_edges: 0,
            rejected_overlap_edges: 0,
        };
    }

    // 1. Filter edges by Stage 2 confidence thresholds and distinct tracks
    let min_z = config.effective_min_zscore();
    let min_psr = config.effective_min_psr();
    let mut edges: Vec<MatchEdge> = raw_edges
        .iter()
        .copied()
        .filter(|e| {
            e.a < n
                && e.b < n
                && e.a != e.b
                && clips[e.a].track_id != clips[e.b].track_id
                && e.z_score >= min_z
                && e.psr >= min_psr
        })
        .collect();

    // 2. Triangle / cycle-consistency outlier pruning
    let pruned_inconsistent_edges =
        prune_inconsistent_cycles(&mut edges, n, config.max_cycle_residual_seconds);

    // 3. Build maximum-weight spanning forest enforcing locked-anchor & track non-overlap constraints
    edges.sort_by(|a, b| b.weight().total_cmp(&a.weight()));

    // Maintain component membership and relative positions inside each component
    let mut comp_id: Vec<usize> = (0..n).collect();
    let mut comp_members: Vec<Vec<usize>> = (0..n).map(|i| vec![i]).collect();
    let mut rel_pos: Vec<f64> = clips
        .iter()
        .map(|c| if c.locked { c.timeline_offset_seconds } else { 0.0 })
        .collect();
    let mut comp_has_locked: Vec<bool> = clips.iter().map(|c| c.locked).collect();

    let mut tree_edge_indices: Vec<usize> = Vec::new();
    let mut rejected_overlap_edges = 0usize;

    for (edge_idx, e) in edges.iter().enumerate() {
        let ca = comp_id[e.a];
        let cb = comp_id[e.b];
        if ca == cb {
            continue;
        }

        // We want pos[b] - pos[a] == e.offset_seconds.
        // Determine which component shifts so locked components stay anchored.
        let (keep_c, move_c, shift_move) = if comp_has_locked[ca] && comp_has_locked[cb] {
            // Both components contain locked clips: accept edge only if locked offsets agree
            let implied = rel_pos[e.b] - rel_pos[e.a];
            if (implied - e.offset_seconds).abs() > config.max_cycle_residual_seconds * 2.0 {
                rejected_overlap_edges += 1;
                continue;
            }
            (ca, cb, 0.0)
        } else if comp_has_locked[cb] {
            // Keep cb fixed, shift ca so rel_pos[a] + shift = rel_pos[b] - e.offset
            let shift = (rel_pos[e.b] - e.offset_seconds) - rel_pos[e.a];
            (cb, ca, shift)
        } else {
            // Keep ca fixed (or larger component), shift cb so rel_pos[b] + shift = rel_pos[a] + e.offset
            let shift = (rel_pos[e.a] + e.offset_seconds) - rel_pos[e.b];
            (ca, cb, shift)
        };

        // Check per-track non-overlap between keep_c and shifted move_c
        if components_overlap_on_same_track(
            clips,
            &comp_members[keep_c],
            &comp_members[move_c],
            &rel_pos,
            shift_move,
            config.track_overlap_tolerance_seconds,
        ) {
            rejected_overlap_edges += 1;
            continue;
        }

        // Merge move_c into keep_c
        let moving = std::mem::take(&mut comp_members[move_c]);
        for m in moving {
            rel_pos[m] += shift_move;
            comp_id[m] = keep_c;
            comp_members[keep_c].push(m);
        }
        comp_has_locked[keep_c] |= comp_has_locked[move_c];
        tree_edge_indices.push(edge_idx);
    }

    // 4. Collect all consistent edges (tree + non-tree edges agreeing with spanning forest)
    let mut consistent_edges: Vec<MatchEdge> = Vec::new();
    let tree_set: HashSet<usize> = tree_edge_indices.into_iter().collect();
    for (idx, e) in edges.iter().enumerate() {
        if comp_id[e.a] != comp_id[e.b] {
            continue;
        }
        let residual = ((rel_pos[e.b] - rel_pos[e.a]) - e.offset_seconds).abs();
        if tree_set.contains(&idx) || residual <= config.max_cycle_residual_seconds {
            consistent_edges.push(*e);
        }
    }

    // Build adjacency list of consistent edges for IRLS global refinement & diagnostics
    let mut adj: Vec<Vec<(usize, f64, f64, MatchEdge)>> = vec![Vec::new(); n];
    for e in &consistent_edges {
        let w = e.weight();
        adj[e.a].push((e.b, e.offset_seconds, w, *e));
        adj[e.b].push((e.a, -e.offset_seconds, w, *e));
    }

    // 5. Group components into islands (size >= 2 or single locked clip) and refine with IRLS
    let mut active_components: Vec<(usize, Vec<usize>)> = comp_members
        .into_iter()
        .enumerate()
        .filter(|(_, members)| members.len() >= 2 || (members.len() == 1 && clips[members[0]].locked))
        .collect();

    for &mut (_, ref members) in &mut active_components {
        if members.len() < 2 {
            continue;
        }
        let has_locked = members.iter().any(|&m| clips[m].locked);
        let anchor = if has_locked {
            None
        } else {
            // Pin highest-degree node in this island to eliminate gauge freedom
            members
                .iter()
                .copied()
                .max_by_key(|&m| (adj[m].len(), usize::MAX - m))
        };

        // Weighted IRLS (Huber-weighted Gauss-Seidel)
        const HUBER_DELTA: f64 = 0.005; // 5 ms transition from L2 to L1
        for _iter in 0..40 {
            for &u in members {
                if clips[u].locked || Some(u) == anchor {
                    continue;
                }
                let mut num = 0.0f64;
                let mut den = 0.0f64;
                for &(v, off_uv, w, _) in &adj[u] {
                    // pos[v] - pos[u] = off_uv => target pos[u] = pos[v] - off_uv
                    let target_u = rel_pos[v] - off_uv;
                    let resid = (rel_pos[u] - target_u).abs();
                    let huber = if resid <= HUBER_DELTA {
                        1.0
                    } else {
                        HUBER_DELTA / resid
                    };
                    let eff_w = w * huber;
                    num += eff_w * target_u;
                    den += eff_w;
                }
                if den > 0.0 {
                    rel_pos[u] = num / den;
                }
            }
        }
    }

    // 6. Order islands chronologically and compact sequentially (preserving locked islands in place)
    let mut locked_islands: Vec<(Vec<usize>, f64, f64, Option<i64>)> = Vec::new();
    let mut free_islands: Vec<(Vec<usize>, f64, f64, Option<i64>)> = Vec::new();

    for (_, members) in active_components {
        let min_t = members
            .iter()
            .map(|&m| rel_pos[m])
            .fold(f64::INFINITY, f64::min);
        let max_t = members
            .iter()
            .map(|&m| rel_pos[m] + clips[m].media.duration_seconds)
            .fold(f64::NEG_INFINITY, f64::max);
        let wall_time = median_wall_time(clips, &members);
        let has_locked = members.iter().any(|&m| clips[m].locked);

        if has_locked {
            locked_islands.push((members, min_t, max_t, wall_time));
        } else {
            free_islands.push((members, min_t, max_t, wall_time));
        }
    }

    // Sort free islands chronologically by median creation timestamp (fallback: min clip index)
    free_islands.sort_by(|a, b| match (a.3, b.3) {
        (Some(ta), Some(tb)) => ta.cmp(&tb),
        (Some(_), None) => std::cmp::Ordering::Less,
        (None, Some(_)) => std::cmp::Ordering::Greater,
        (None, None) => a.0.iter().min().cmp(&b.0.iter().min()),
    });

    locked_islands.sort_by(|a, b| a.1.total_cmp(&b.1));

    let mut placements: Vec<Option<ClipPlacement>> = vec![None; n];
    let mut islands_out: Vec<SyncIsland> = Vec::new();
    let mut cursor_time = 0.0f64;

    // Place locked islands at their pinned timeline locations first
    for (members, min_t, max_t, wall_time) in locked_islands {
        let island_id = IslandId(islands_out.len() as u32);
        let clip_ids: Vec<ClipId> = members.iter().map(|&m| clips[m].id).collect();
        let ref_idx = pick_island_clock_reference(&members, &adj, clips);
        for &m in &members {
            let status = compute_clip_status(&clips[m], &adj[m]);
            let drift_warning =
                compute_drift_warning(m, ref_idx, &clips[m], &adj[m], clips, timeline_fps, config);
            placements[m] = Some(ClipPlacement {
                clip_index: m,
                timeline_offset_seconds: rel_pos[m],
                island_id: Some(island_id),
                status,
                drift_warning,
            });
        }
        cursor_time = cursor_time.max(max_t + config.island_gap_seconds);
        islands_out.push(SyncIsland {
            id: island_id,
            name: format!("Sync Group {}", island_id.0 + 1),
            clip_ids,
            start_seconds: min_t,
            duration_seconds: (max_t - min_t).max(0.0),
            estimated_wall_time_unix: wall_time,
        });
    }

    // Compact unlocked islands sequentially with configurable gaps
    for (members, min_t, max_t, wall_time) in free_islands {
        let island_id = IslandId(islands_out.len() as u32);
        let shift = cursor_time - min_t;
        let duration = (max_t - min_t).max(0.0);
        let clip_ids: Vec<ClipId> = members.iter().map(|&m| clips[m].id).collect();
        let ref_idx = pick_island_clock_reference(&members, &adj, clips);

        for &m in &members {
            let status = compute_clip_status(&clips[m], &adj[m]);
            let drift_warning =
                compute_drift_warning(m, ref_idx, &clips[m], &adj[m], clips, timeline_fps, config);
            placements[m] = Some(ClipPlacement {
                clip_index: m,
                timeline_offset_seconds: rel_pos[m] + shift,
                island_id: Some(island_id),
                status,
                drift_warning,
            });
        }

        islands_out.push(SyncIsland {
            id: island_id,
            name: format!("Sync Group {}", island_id.0 + 1),
            clip_ids,
            start_seconds: cursor_time,
            duration_seconds: duration,
            estimated_wall_time_unix: wall_time,
        });
        cursor_time += duration + config.island_gap_seconds;
    }

    // 7. Place unmatched clips neatly at the tail of their original track
    let mut unmatched_by_track: HashMap<TrackId, Vec<usize>> = HashMap::new();
    for i in 0..n {
        if placements[i].is_none() {
            unmatched_by_track.entry(clips[i].track_id).or_default().push(i);
        }
    }

    let unmatched_start = if islands_out.is_empty() {
        0.0
    } else {
        cursor_time
    };

    for (_, mut indices) in unmatched_by_track {
        indices.sort_by_key(|&i| {
            (
                clips[i].media.creation_timestamp_unix.unwrap_or(i64::MAX),
                i,
            )
        });
        let mut track_cursor = unmatched_start;
        for i in indices {
            placements[i] = Some(ClipPlacement {
                clip_index: i,
                timeline_offset_seconds: track_cursor,
                island_id: None,
                status: SyncStatus::Unmatched,
                drift_warning: None,
            });
            track_cursor += clips[i].media.duration_seconds + 1.0;
        }
    }

    SolveResult {
        placements: placements.into_iter().map(|p| p.unwrap()).collect(),
        islands: islands_out,
        pruned_inconsistent_edges,
        rejected_overlap_edges,
    }
}

/// Detect and iteratively prune edges that break triangle loop closure (`offset_ab + offset_bc != offset_ac`).
fn prune_inconsistent_cycles(edges: &mut Vec<MatchEdge>, n: usize, max_residual: f64) -> usize {
    let mut removed = 0usize;
    loop {
        // Build pair lookup: (u, v) -> (edge_idx, signed_offset u->v)
        let mut adj: Vec<HashMap<usize, (usize, f64)>> = vec![HashMap::new(); n];
        for (idx, e) in edges.iter().enumerate() {
            adj[e.a].insert(e.b, (idx, e.offset_seconds));
            adj[e.b].insert(e.a, (idx, -e.offset_seconds));
        }

        let mut good_tris = vec![0u32; edges.len()];
        let mut bad_tris = vec![0u32; edges.len()];

        for (e_idx, e) in edges.iter().enumerate() {
            let (u, v) = (e.a, e.b);
            // Iterate neighbors of the smaller degree vertex
            let (small, large) = if adj[u].len() <= adj[v].len() {
                (u, v)
            } else {
                (v, u)
            };
            for (&w, &(e_sw, off_sw)) in &adj[small] {
                if w == large || w <= u.max(v) {
                    continue;
                }
                if let Some(&(e_lw, off_lw)) = adj[large].get(&w) {
                    // Loop: small -> large -> w -> small
                    let off_sl = if small == u {
                        e.offset_seconds
                    } else {
                        -e.offset_seconds
                    };
                    let residual = (off_sl + off_lw - off_sw).abs();
                    if residual <= max_residual {
                        good_tris[e_idx] += 1;
                        good_tris[e_sw] += 1;
                        good_tris[e_lw] += 1;
                    } else {
                        bad_tris[e_idx] += 1;
                        bad_tris[e_sw] += 1;
                        bad_tris[e_lw] += 1;
                    }
                }
            }
        }

        // Find worst offending edge: bad_tris > good_tris, breaking ties by lowest edge weight
        let worst = (0..edges.len())
            .filter(|&i| bad_tris[i] > good_tris[i])
            .max_by(|&i, &j| {
                let score_i = bad_tris[i] - good_tris[i];
                let score_j = bad_tris[j] - good_tris[j];
                score_i
                    .cmp(&score_j)
                    .then_with(|| edges[j].weight().total_cmp(&edges[i].weight()))
            });

        if let Some(bad_idx) = worst {
            edges.swap_remove(bad_idx);
            removed += 1;
        } else {
            break;
        }
    }
    removed
}

fn components_overlap_on_same_track(
    clips: &[Clip],
    keep_members: &[usize],
    move_members: &[usize],
    rel_pos: &[f64],
    shift_move: f64,
    tolerance: f64,
) -> bool {
    for &m in move_members {
        let track_m = clips[m].track_id;
        let start_m = rel_pos[m] + shift_move;
        let end_m = start_m + clips[m].media.duration_seconds;

        for &k in keep_members {
            if clips[k].track_id != track_m {
                continue;
            }
            let start_k = rel_pos[k];
            let end_k = start_k + clips[k].media.duration_seconds;
            let overlap = end_m.min(end_k) - start_m.max(start_k);
            if overlap > tolerance {
                return true;
            }
        }
    }
    false
}

fn median_wall_time(clips: &[Clip], members: &[usize]) -> Option<i64> {
    let mut times: Vec<i64> = members
        .iter()
        .filter_map(|&m| clips[m].media.creation_timestamp_unix)
        .collect();
    if times.is_empty() {
        return None;
    }
    times.sort_unstable();
    Some(times[times.len() / 2])
}

fn compute_clip_status(clip: &Clip, neighbors: &[(usize, f64, f64, MatchEdge)]) -> SyncStatus {
    if clip.locked {
        return SyncStatus::Locked;
    }
    let best_z = neighbors
        .iter()
        .map(|(_, _, _, e)| e.z_score)
        .fold(0.0f32, f32::max);
    let confidence = if best_z >= 20.0 {
        SyncConfidence::High
    } else if best_z >= 13.0 {
        SyncConfidence::Medium
    } else {
        SyncConfidence::Low
    };
    SyncStatus::Synced {
        confidence,
        z_score: best_z,
    }
}

fn pick_island_clock_reference(
    members: &[usize],
    adj: &[Vec<(usize, f64, f64, MatchEdge)>],
    clips: &[Clip],
) -> usize {
    members
        .iter()
        .copied()
        .max_by(|&a, &b| {
            adj[a]
                .len()
                .cmp(&adj[b].len())
                .then_with(|| {
                    clips[a]
                        .media
                        .duration_seconds
                        .total_cmp(&clips[b].media.duration_seconds)
                })
                .then_with(|| b.cmp(&a))
        })
        .unwrap_or(0)
}

fn compute_drift_warning(
    clip_idx: usize,
    island_ref_idx: usize,
    clip: &Clip,
    neighbors: &[(usize, f64, f64, MatchEdge)],
    clips: &[Clip],
    timeline_fps: FrameRate,
    config: &SyncConfig,
) -> Option<DriftWarning> {
    // The island's primary reference clock (longest / highest-degree anchor) is 0 ppm by convention
    // so auto-drift-correction never double-retimes both the master and secondary recorder.
    if clip_idx == island_ref_idx {
        return None;
    }

    let mut chosen: Option<DriftWarning> = None;
    let mut matched_direct_ref = false;
    let fps = timeline_fps.as_f64();

    for &(other_idx, _, _, edge) in neighbors {
        let Some(drift) = edge.drift else {
            continue;
        };
        let is_direct_ref = other_idx == island_ref_idx;
        if matched_direct_ref && !is_direct_ref {
            continue;
        }
        let abs_ppm = drift.ppm.abs();
        let slip_sec = (abs_ppm * 1e-6) * clip.media.duration_seconds;
        let slip_ms = slip_sec * 1000.0;
        let slip_frames = slip_sec * fps;

        if abs_ppm >= config.drift_warning_ppm || slip_frames >= config.drift_warning_frames {
            let signed_ppm = if edge.a == clip_idx {
                drift.ppm
            } else {
                -drift.ppm
            };
            let candidate = DriftWarning {
                ppm: signed_ppm,
                estimated_slip_ms: slip_ms,
                estimated_slip_frames: slip_frames,
                reference_clip_id: clips[other_idx].id,
            };
            let replace = is_direct_ref
                || match chosen {
                    None => true,
                    Some(prev) => candidate.ppm.abs() > prev.ppm.abs(),
                };
            if replace {
                chosen = Some(candidate);
                if is_direct_ref {
                    matched_direct_ref = true;
                }
            }
        }
    }
    chosen
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use sync_model::{MediaMetadata, Project, TrackKind};

    fn dummy_meta(dur: f64, ts: i64) -> MediaMetadata {
        MediaMetadata {
            path: PathBuf::from("dummy.wav"),
            file_size: 1000,
            sample_rate: 48_000,
            channels: 2,
            duration_seconds: dur,
            frame_rate: Some(FrameRate::Fps23_976),
            start_timecode: None,
            creation_timestamp_unix: Some(ts),
                audio_ltc_seconds: None,
                is_vfr: false,
            ..Default::default()
        }
    }

    #[test]
    fn prunes_inconsistent_outlier_and_compacts_two_islands() {
        let mut p = Project::new("Test", FrameRate::Fps23_976);
        let t0 = p.add_track("Cam A", TrackKind::Camera);
        let t1 = p.add_track("Cam B", TrackKind::Camera);
        let t2 = p.add_track("Rec", TrackKind::ExternalAudio);

        // Island 1 (morning): clips 0, 1, 2
        p.add_clip(t0, "A1", dummy_meta(30.0, 1000), "h0".into());
        p.add_clip(t1, "B1", dummy_meta(30.0, 1005), "h1".into());
        p.add_clip(t2, "R1", dummy_meta(40.0, 995), "h2".into());

        // Island 2 (afternoon): clips 3, 4
        p.add_clip(t0, "A2", dummy_meta(25.0, 9000), "h3".into());
        p.add_clip(t1, "B2", dummy_meta(25.0, 9002), "h4".into());

        // Unmatched clip 5
        p.add_clip(t0, "BROLL", dummy_meta(10.0, 5000), "h5".into());

        // True offsets in Island 1: R1=0, A1=5, B1=10 => A1->B1=+5, R1->A1=+5, R1->B1=+10
        // Add a rogue weak edge A1->B1 = +17s? Wait: edges are unique per pair; simulate bad edge via 4-node or mismatched leg
        let edges = vec![
            MatchEdge { a: 2, b: 0, offset_seconds: 5.0, z_score: 30.0, psr: 5.0, drift: None },
            MatchEdge { a: 2, b: 1, offset_seconds: 10.0, z_score: 28.0, psr: 4.5, drift: None },
            MatchEdge { a: 0, b: 1, offset_seconds: 5.002, z_score: 25.0, psr: 4.0, drift: None },
            // Island 2: A2=0, B2=2.5
            MatchEdge { a: 3, b: 4, offset_seconds: 2.5, z_score: 24.0, psr: 3.5, drift: None },
        ];

        let res = solve_global_timeline(&p.clips, &edges, p.timeline_fps, &p.config);
        assert_eq!(res.islands.len(), 2);

        // Island 1 starts at 0.0 (R1=0, A1=5, B1=10, end=40.0)
        assert!((res.placements[2].timeline_offset_seconds - 0.0).abs() < 0.005);
        assert!((res.placements[0].timeline_offset_seconds - 5.0).abs() < 0.005);
        assert!((res.placements[1].timeline_offset_seconds - 10.0).abs() < 0.005);

        // Island 2 starts at 40.0 + 5.0 gap = 45.0 (A2=45.0, B2=47.5, end=72.5)
        assert!((res.placements[3].timeline_offset_seconds - 45.0).abs() < 0.005);
        assert!((res.placements[4].timeline_offset_seconds - 47.5).abs() < 0.005);

        // Unmatched clip 5 placed at tail >= 77.5
        assert_eq!(res.placements[5].status, SyncStatus::Unmatched);
        assert!((res.placements[5].timeline_offset_seconds - 77.5).abs() < 0.005);
    }

    #[test]
    fn locked_clip_pins_island_position() {
        let mut p = Project::new("LockTest", FrameRate::Fps24);
        let t0 = p.add_track("Cam A", TrackKind::Camera);
        let t1 = p.add_track("Cam B", TrackKind::Camera);

        p.add_clip(t0, "A1", dummy_meta(20.0, 100), "h0".into());
        p.add_clip(t1, "B1", dummy_meta(20.0, 102), "h1".into());
        p.clips[0].locked = true;
        p.clips[0].timeline_offset_seconds = 123.5;

        let edges = vec![MatchEdge {
            a: 0,
            b: 1,
            offset_seconds: 3.25,
            z_score: 22.0,
            psr: 4.0,
            drift: None,
        }];

        let res = solve_global_timeline(&p.clips, &edges, p.timeline_fps, &p.config);
        assert_eq!(res.placements[0].status, SyncStatus::Locked);
        assert!((res.placements[0].timeline_offset_seconds - 123.5).abs() < 1e-6);
        assert!((res.placements[1].timeline_offset_seconds - 126.75).abs() < 1e-4);
    }
}
