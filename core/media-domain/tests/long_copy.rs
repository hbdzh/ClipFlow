use media_domain::parse_config;
use serde_json::{Value, json};

#[test]
fn long_copy_requires_explicit_queue_opt_in() {
    let mut config = json!({"schema_version":0,"media_backend":{"ffmpeg":"/ffmpeg","ffprobe":"/ffprobe","core003_enabled":true,"core004_enabled":true}});
    let parse = |v: &Value| parse_config(v.to_string().as_bytes());
    assert!(
        !parse(&config)
            .unwrap()
            .media_backend
            .unwrap()
            .long_copy_enabled
    );
    config["media_backend"]["long_copy_enabled"] = json!("true");
    assert!(parse(&config).is_err());
    config["media_backend"]["long_copy_enabled"] = json!(true);
    assert!(
        parse(&config)
            .unwrap()
            .media_backend
            .unwrap()
            .long_copy_enabled
    );
    config["media_backend"]["core004_enabled"] = json!(false);
    assert!(parse(&config).is_err());
}

#[test]
fn packet_checks_are_explicit_and_copy_only() {
    use media_domain::{MediaRequest, Request, TrimStrategy, parse_request};
    let mut r = json!({"schema_version":0,"operation":"trim","source":{"uri":"file:///a.mp4"},
        "destination":{"uri":"file:///b.mp4"},"range":{"start_us":0,"end_us":1000000},
        "strategy":"stream_copy","profile":"mp4_h264_copy_v1","stream_selection":"all_supported",
        "allow_reencode_fallback":false,"copy_validation":"packets_v1"});
    let parse = |v: &Value| parse_request(v.to_string().as_bytes());
    assert!(matches!(
        parse(&r),
        Ok(Request::Media(MediaRequest::Trim {
            strategy: TrimStrategy::PacketCopyV1,
            ..
        }))
    ));
    r["copy_validation"] = json!("none");
    assert!(parse(&r).is_err());
    r["copy_validation"] = json!("packets_v1");
    r.as_object_mut().unwrap().remove("profile");
    assert!(parse(&r).is_err());
}
