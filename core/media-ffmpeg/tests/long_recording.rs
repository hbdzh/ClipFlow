use media_domain::{MediaRequest, TrimStrategy, parse_config};
use serde_json::json;
use std::sync::atomic::AtomicBool;

#[test]
#[ignore = "requires macOS and MEDIASTUDIO_FFMPEG / MEDIASTUDIO_FFPROBE with libx264"]
fn long_import_and_keyframe_window_are_independent_of_full_frame_scan() {
    let config = json!({"schema_version":0,"media_backend":{
        "ffmpeg":std::env::var("MEDIASTUDIO_FFMPEG").unwrap(),
        "ffprobe":std::env::var("MEDIASTUDIO_FFPROBE").unwrap(),
        "core003_enabled":true,"core004_enabled":true,"long_copy_enabled":true,
        "max_output_bytes":1048576,"timeout_ms":30000}});
    let config = parse_config(config.to_string().as_bytes())
        .unwrap()
        .media_backend
        .unwrap();
    let dir = std::env::temp_dir().join(format!("clipflow-long-{}", std::process::id()));
    std::fs::create_dir(&dir).unwrap();
    let source = dir.join("long.mp4");
    let destination = dir.join("cut.mp4");
    assert!(
        std::process::Command::new(&config.ffmpeg)
            .args([
                "-nostdin",
                "-v",
                "error",
                "-n",
                "-f",
                "lavfi",
                "-i",
                "color=size=64x64:rate=30:duration=3606",
                "-c:v",
                "libx264",
                "-g",
                "60",
                "-bf",
                "2",
                "-threads",
                "1"
            ])
            .arg(&source)
            .status()
            .unwrap()
            .success()
    );
    let cancel = AtomicBool::new(false);
    let probe = media_ffmpeg::execute(
        &config,
        &MediaRequest::Probe {
            source: source.clone(),
        },
        &cancel,
    )
    .unwrap();
    let info = &probe["media_info"];
    assert_eq!(info["long_copy_max_range_us"], 3_606_000_000_i64);
    assert!(info.get("video_cfr_rate").is_none() && info.get("video_frame_count").is_none());
    let clip = |start_us, end_us| MediaRequest::Trim {
        source: source.clone(),
        destination: destination.clone(),
        start_us,
        end_us,
        strategy: TrimStrategy::StreamCopyV1,
    };
    for (request, code) in [
        (clip(0, 3_606_000_001), "INVALID_INPUT"),
        (clip(606_000_000, 605_000_000), "INVALID_INPUT"),
    ] {
        assert_eq!(
            media_ffmpeg::execute(&config, &request, &cancel)
                .unwrap_err()
                .code,
            code
        );
        assert!(!destination.exists());
    }
    let request = clip(301_000_000, 303_000_000);
    let plan = media_ffmpeg::preflight(&config, &request, &cancel).unwrap();
    assert_eq!(
        media_ffmpeg::execute_prepared(&config, &plan, &AtomicBool::new(true))
            .unwrap_err()
            .code,
        "CANCELLED"
    );
    drop(plan);
    assert!(!destination.exists());
    let result = media_ffmpeg::execute(&config, &request, &cancel).unwrap();
    assert_eq!(
        result["actual_range_us"],
        json!({"start_us":300_000_000,"end_us":304_000_000})
    );
    assert_eq!(result["validation"]["long_copy_scope_verified"], true);
    assert_eq!(result["validation"]["verified_video_frames"], 120);
    assert!(result["validation"].get("core003_scope_verified").is_none());
    for (start, end, frames) in [
        (301_000_000, 391_000_000, 2760),
        (3_605_000_000, 3_606_000_000, 60),
        (0, 3_606_000_000, 108180),
    ] {
        std::fs::remove_file(&destination).unwrap();
        let result = media_ffmpeg::execute(&config, &clip(start, end), &cancel).unwrap();
        assert_eq!(result["validation"]["verified_video_frames"], frames);
        assert_eq!(
            result["stream_copy_plan"]["read_to_eof"],
            end == 3_606_000_000
        );
    }
    let fast = dir.join("checked.mp4");
    let request = MediaRequest::Trim {
        source: source.clone(),
        destination: fast.clone(),
        start_us: 0,
        end_us: 3_606_000_000,
        strategy: TrimStrategy::PacketCopyV1,
    };
    let plan = media_ffmpeg::preflight(&config, &request, &cancel).unwrap();
    assert_eq!(plan.copy_phase(), None);
    let result = media_ffmpeg::execute_prepared(&config, &plan, &cancel).unwrap();
    assert_eq!(plan.copy_phase(), Some("verifying"));
    assert!(
        result["output_media_info"]
            .get("video_frame_count")
            .is_none()
    );
    let evidence = &result["validation"];
    assert_eq!(evidence["verified_video_packets"], 108180);
    assert_eq!(evidence["edges_decoded"], true);
    assert_eq!(evidence["verified_video_frames"], 0);
    assert_eq!(evidence["complete_source_frame_sequence"], false);
    assert_eq!(evidence["decode_all_streams"], false);
    assert_eq!(
        std::fs::read(&destination).unwrap(),
        std::fs::read(&fast).unwrap()
    );
    drop(plan);
    std::fs::remove_dir_all(dir).unwrap();
}
