use media_domain::{BackendConfig, MediaRequest};
use std::path::PathBuf;
use std::sync::atomic::AtomicBool;

fn missing_backend() -> BackendConfig {
    BackendConfig {
        ffmpeg: PathBuf::from("/definitely-missing-media-core/ffmpeg"),
        ffprobe: PathBuf::from("/definitely-missing-media-core/ffprobe"),
        timeout_ms: 100,
        accurate_reencode_timeout_ms: 600_000,
        core003_enabled: false,
        core004_enabled: false,
        video_transform_enabled: false,
        mix_stems_enabled: false,
        long_copy_enabled: false,
        transcode_timeout_ms: 600000,
        max_output_bytes: 1024,
        ai_backend: None,
    }
}

#[test]
fn cancelled_operation_does_not_spawn_or_create_output() {
    let request = MediaRequest::Probe {
        source: PathBuf::from("/definitely-missing-media-core/input.mp4"),
    };
    let error = media_ffmpeg::execute(&missing_backend(), &request, &AtomicBool::new(true))
        .expect_err("Cancellation must be checked before any media process");
    assert_eq!(error.code, "CANCELLED");
}

#[test]
fn missing_source_is_rejected_without_guessing_metadata() {
    let request = MediaRequest::Probe {
        source: PathBuf::from("/definitely-missing-media-core/input.mp4"),
    };
    let error = media_ffmpeg::execute(&missing_backend(), &request, &AtomicBool::new(false))
        .expect_err("Absent source must not report an empty successful probe");
    assert_eq!(error.code, "INVALID_INPUT");
}

#[test]
fn missing_tools_do_not_advertise_media_capability() {
    let capabilities = media_ffmpeg::backend_capabilities(&missing_backend());
    assert_eq!(capabilities["features"]["probe"]["available"], false);
    assert_eq!(
        capabilities["features"]["trim_stream_copy"]["available"],
        false
    );
    assert_eq!(
        capabilities["features"]["accurate_reencode"]["available"],
        false
    );
}

#[test]
#[ignore = "requires MEDIASTUDIO_FFMPEG and MEDIASTUDIO_FFPROBE with lavfi, libx264 and AAC"]
fn copy_with_aac_preroll_preserves_every_cfr_frame() {
    use media_domain::TrimStrategy;
    use std::process::Command;

    let config = BackendConfig {
        ffmpeg: std::env::var_os("MEDIASTUDIO_FFMPEG")
            .expect("ffmpeg")
            .into(),
        ffprobe: std::env::var_os("MEDIASTUDIO_FFPROBE")
            .expect("ffprobe")
            .into(),
        timeout_ms: 30000,
        max_output_bytes: 8 * 1024 * 1024,
        core003_enabled: true,
        ..missing_backend()
    };
    let dir = std::env::temp_dir().join(format!("clipflow-cfr-{}", std::process::id()));
    std::fs::create_dir(&dir).expect("fresh directory");
    let source = dir.join("source.mp4");
    let destination = dir.join("copy.mp4");
    let status = Command::new(&config.ffmpeg)
        .args([
            "-nostdin",
            "-v",
            "error",
            "-n",
            "-f",
            "lavfi",
            "-i",
            "testsrc2=size=320x180:rate=30",
            "-f",
            "lavfi",
            "-i",
            "sine=frequency=550:sample_rate=48000",
            "-t",
            "5",
            "-c:v",
            "libx264",
            "-g",
            "30",
            "-bf",
            "0",
            "-c:a",
            "aac",
            "-ac",
            "2",
        ])
        .arg(&source)
        .status()
        .expect("generate fixture");
    assert!(status.success());
    let request = MediaRequest::Trim {
        source,
        destination,
        start_us: 1_100_000,
        end_us: 2_600_000,
        strategy: TrimStrategy::StreamCopyV1,
    };
    let result = media_ffmpeg::execute(&config, &request, &AtomicBool::new(false));
    std::fs::remove_dir_all(dir).expect("remove generated media");
    let report = result.expect("verified keyframe-enclosing stream copy");
    assert_eq!(report["actual_range_us"]["start_us"], 1_000_000);
    assert_eq!(report["actual_range_us"]["end_us"], 3_000_000);
    assert_eq!(report["validation"]["verified_video_frames"], 60);
    assert_eq!(
        report["validation"]["source_relative_packet_timestamps"],
        true
    );
    assert_eq!(report["reencoded"], false);
}
