use clap::{Parser, Subcommand};
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use sync_cache::{compute_file_content_hash, DiskCache};
use sync_engine::{conform_drifted_wav, MediaDecoder, SyncEngine, WavMediaDecoder};
use sync_interchange::{
    build_aaf_export_plan, export_fcpxml, export_xmeml, parse_resolve_timeline_xml,
    AafExportOptions, FcpXmlExportOptions, FcpXmlTimelineMode, XmemlExportOptions,
};
use sync_model::{FrameRate, Project, TrackKind};

#[derive(Parser, Debug)]
#[command(
    name = "sync-cli",
    version,
    about = "Multicam audio sync CLI for DaVinci Resolve (FCPXML v1.10 + FCP7 XML + Linked-Media AAF)"
)]
struct Cli {
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand, Debug)]
enum Commands {
    /// Sync folders of camera/recorder audio clips and export a Resolve-ready FCPXML or FCP7 XML timeline.
    Sync {
        /// Camera track folder in `Name=/path/to/dir` or `/path/to/dir` format (repeatable).
        #[arg(long = "cam")]
        cameras: Vec<String>,
        /// External audio recorder folder in `Name=/path/to/dir` or `/path/to/dir` format (repeatable).
        #[arg(long = "audio")]
        audio_tracks: Vec<String>,
        /// Output FCPXML (.fcpxml) or FCP7 XML (.xml) path.
        #[arg(long)]
        out: PathBuf,
        /// Timeline name (default: Synced Multicam).
        #[arg(long, default_value = "Synced Multicam")]
        name: String,
        /// Timeline frame rate (23.976, 24, 25, 29.97, 30, 50, 59.94, 60).
        #[arg(long, default_value = "23.976")]
        fps: f64,
        /// Optional path to save the .syncproj project file.
        #[arg(long)]
        project: Option<PathBuf>,
        /// Optional path to export a linked-media AAF plan JSON manifest.
        #[arg(long)]
        aaf_plan: Option<PathBuf>,
        /// Optional persistent disk cache directory.
        #[arg(long)]
        cache: Option<PathBuf>,
        /// Mute camera scratch audio tracks (-96dB) in exported FCPXML/AAF.
        #[arg(long)]
        mute_scratch: bool,
        /// Export as a Native DaVinci Resolve Multicam Clip (<mc-clip>) instead of a stacked timeline.
        #[arg(long)]
        multicam: bool,
        /// Export as Final Cut Pro 7 XML (<xmeml version="5">, Syncaila-style .xml).
        #[arg(long)]
        xmeml: bool,
        /// Automatically apply non-destructive FCPXML <timeMap> speed conform for drifted clips.
        #[arg(long)]
        correct_drift: bool,
    },
    /// Import a Resolve-exported FCPXML or FCP7 XML timeline, sync its clips by audio, and write a synced timeline.
    Roundtrip {
        /// Input FCPXML (.fcpxml) or FCP7 XML (.xml) exported from DaVinci Resolve.
        #[arg(long = "in")]
        input: PathBuf,
        /// Output synced FCPXML (.fcpxml) or FCP7 XML (.xml) path.
        #[arg(long)]
        out: PathBuf,
        /// Optional path to save the .syncproj project file.
        #[arg(long)]
        project: Option<PathBuf>,
        /// Optional path to export a linked-media AAF plan JSON manifest.
        #[arg(long)]
        aaf_plan: Option<PathBuf>,
        /// Optional persistent disk cache directory.
        #[arg(long)]
        cache: Option<PathBuf>,
        /// Mute camera scratch audio tracks on export.
        #[arg(long)]
        mute_scratch: bool,
        /// Export as a Native DaVinci Resolve Multicam Clip (<mc-clip>) instead of a stacked timeline.
        #[arg(long)]
        multicam: bool,
        /// Export as Final Cut Pro 7 XML (<xmeml version="5">, Syncaila-style .xml).
        #[arg(long)]
        xmeml: bool,
        /// Automatically apply non-destructive FCPXML <timeMap> speed conform for drifted clips.
        #[arg(long)]
        correct_drift: bool,
    },
    /// Bake a high-precision sinc-resampled drift-corrected 32-bit float WAV from a drifted source WAV.
    ConformDrift {
        /// Source WAV file path.
        #[arg(long = "in")]
        input: PathBuf,
        /// Output conformed WAV file path.
        #[arg(long)]
        out: PathBuf,
        /// Measured signed drift in ppm (e.g. -35.0 to stretch playback by +35 ppm).
        #[arg(long, allow_hyphen_values = true)]
        ppm: f64,
    },
    /// Inspect an FCPXML or FCP7 XML file and print its frame rate, tracks, and clip paths.
    Inspect {
        /// Path to an FCPXML or FCP7 XML document.
        #[arg(long = "in")]
        input: PathBuf,
    },
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let cli = Cli::parse();
    match cli.command {
        Commands::Sync {
            cameras,
            audio_tracks,
            out,
            name,
            fps,
            project: project_out,
            aaf_plan,
            cache: cache_dir,
            mute_scratch,
            multicam,
            xmeml,
            correct_drift,
        } => {
            let timeline_fps = FrameRate::from_approx_fps(fps)
                .ok_or_else(|| format!("Unsupported timeline frame rate: {fps}"))?;
            let decoder = WavMediaDecoder;
            let mut project = Project::new(name, timeline_fps);

            for spec in cameras {
                let (track_name, dir) = parse_track_spec(&spec);
                let tid = project.add_track(track_name, TrackKind::Camera);
                project.tracks[tid.0 as usize].mute_scratch_audio_on_export = mute_scratch;
                ingest_folder(&mut project, tid, &dir, &decoder)?;
            }

            for spec in audio_tracks {
                let (track_name, dir) = parse_track_spec(&spec);
                let tid = project.add_track(track_name, TrackKind::ExternalAudio);
                ingest_folder(&mut project, tid, &dir, &decoder)?;
            }

            if project.clips.is_empty() {
                return Err("No readable .wav clips found in the specified folders.".into());
            }

            let export_as_xmeml = xmeml
                || out
                    .extension()
                    .and_then(|e| e.to_str())
                    .map(|e| e.eq_ignore_ascii_case("xml"))
                    .unwrap_or(false);

            run_sync_and_export(
                &mut project,
                &decoder,
                &out,
                project_out.as_deref(),
                aaf_plan.as_deref(),
                cache_dir.as_deref(),
                multicam,
                export_as_xmeml,
                correct_drift,
            )?;
        }
        Commands::Roundtrip {
            input,
            out,
            project: project_out,
            aaf_plan,
            cache: cache_dir,
            mute_scratch,
            multicam,
            xmeml,
            correct_drift,
        } => {
            let xml = std::fs::read_to_string(&input)?;
            let mut project = parse_resolve_timeline_xml(&xml)?;
            let decoder = WavMediaDecoder;

            // Refresh accurate metadata & BLAKE3 content hashes from disk for every clip
            for clip in &mut project.clips {
                if clip.media.path.is_file() {
                    let probed = decoder.probe(&clip.media.path)?;
                    clip.media.file_size = probed.file_size;
                    clip.media.sample_rate = probed.sample_rate;
                    clip.media.channels = probed.channels;
                    clip.media.duration_seconds = probed.duration_seconds;
                    clip.media.creation_timestamp_unix = probed.creation_timestamp_unix;
                    clip.content_hash = compute_file_content_hash(&clip.media.path)?;
                }
            }

            if mute_scratch {
                for track in &mut project.tracks {
                    if track.kind == TrackKind::Camera {
                        track.mute_scratch_audio_on_export = true;
                    }
                }
            }

            let export_as_xmeml = xmeml
                || out
                    .extension()
                    .and_then(|e| e.to_str())
                    .map(|e| e.eq_ignore_ascii_case("xml"))
                    .unwrap_or(false);

            run_sync_and_export(
                &mut project,
                &decoder,
                &out,
                project_out.as_deref(),
                aaf_plan.as_deref(),
                cache_dir.as_deref(),
                multicam,
                export_as_xmeml,
                correct_drift,
            )?;
        }
        Commands::ConformDrift { input, out, ppm } => {
            conform_drifted_wav(&input, &out, ppm)?;
            println!(
                "Conformed {} ({:+.2} ppm) -> {}",
                input.display(),
                ppm,
                out.display()
            );
        }
        Commands::Inspect { input } => {
            let xml = std::fs::read_to_string(&input)?;
            let project = parse_resolve_timeline_xml(&xml)?;
            println!("Timeline: {}", project.name);
            println!("FPS:      {:.3}", project.timeline_fps.as_f64());
            println!("Tracks:   {}", project.tracks.len());
            println!("Clips:    {}", project.clips.len());
            for track in &project.tracks {
                let count = project
                    .clips
                    .iter()
                    .filter(|c| c.track_id == track.id)
                    .count();
                println!(
                    "  - [{}] {:?} ({} clips, mute_scratch={})",
                    track.name, track.kind, count, track.mute_scratch_audio_on_export
                );
            }
            for clip in &project.clips {
                println!(
                    "    * {} @ {:.3}s (dur {:.3}s) -> {}",
                    clip.name,
                    clip.timeline_offset_seconds,
                    clip.media.duration_seconds,
                    clip.media.path.display()
                );
            }
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn run_sync_and_export(
    project: &mut Project,
    decoder: &dyn MediaDecoder,
    out_xml: &Path,
    project_out: Option<&Path>,
    aaf_plan_out: Option<&Path>,
    cache_dir: Option<&Path>,
    multicam: bool,
    export_as_xmeml: bool,
    correct_drift: bool,
) -> Result<(), Box<dyn std::error::Error>> {
    let cache = match cache_dir {
        Some(dir) => Some(DiskCache::open(dir)?),
        None => None,
    };
    let engine = SyncEngine::new(cache);
    let cancel = AtomicBool::new(false);

    let metrics = engine.sync_project(project, decoder, &cancel, |_| {})?;

    let xml = if export_as_xmeml {
        export_xmeml(project, &XmemlExportOptions::default())?
    } else {
        let opts = FcpXmlExportOptions {
            timeline_mode: if multicam {
                FcpXmlTimelineMode::NativeMulticam
            } else {
                FcpXmlTimelineMode::StackedTimeline
            },
            apply_drift_correction: correct_drift,
            ..Default::default()
        };
        export_fcpxml(project, &opts)?
    };
    if let Some(parent) = out_xml.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)?;
        }
    }
    std::fs::write(out_xml, xml)?;

    if let Some(proj_path) = project_out {
        project.save_to_file(proj_path)?;
    }

    if let Some(aaf_path) = aaf_plan_out {
        let plan = build_aaf_export_plan(project, &AafExportOptions::default());
        plan.write_plan_json(aaf_path)?;
    }

    println!(
        "Synced {} clips ({} synced, {} unmatched, {} islands, {} drift warnings) in {} ms",
        project.clips.len(),
        metrics.synced_clips,
        metrics.unmatched_clips,
        metrics.islands_found,
        metrics.drift_warnings,
        metrics.total_ms
    );
    println!("Wrote Timeline XML: {}", out_xml.display());
    if let Some(p) = project_out {
        println!("Wrote Project: {}", p.display());
    }
    if let Some(a) = aaf_plan_out {
        println!("Wrote AAF Plan: {}", a.display());
    }
    Ok(())
}

fn parse_track_spec(spec: &str) -> (String, PathBuf) {
    if let Some((name, path)) = spec.split_once('=') {
        (name.to_string(), PathBuf::from(path))
    } else {
        let p = PathBuf::from(spec);
        let name = p
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| "Track".to_string());
        (name, p)
    }
}

fn ingest_folder(
    project: &mut Project,
    track_id: sync_model::TrackId,
    dir: &Path,
    decoder: &dyn MediaDecoder,
) -> Result<(), Box<dyn std::error::Error>> {
    let mut files: Vec<PathBuf> = std::fs::read_dir(dir)?
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| {
            p.is_file()
                && p.extension()
                    .and_then(|ext| ext.to_str())
                    .map(|ext| ext.eq_ignore_ascii_case("wav"))
                    .unwrap_or(false)
        })
        .collect();
    files.sort();

    for path in files {
        let meta = decoder.probe(&path)?;
        let hash = compute_file_content_hash(&path)?;
        let name = path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| "clip.wav".to_string());
        project.add_clip(track_id, name, meta, hash);
    }
    Ok(())
}
