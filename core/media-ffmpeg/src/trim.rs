use crate::files::{self, Source, Temporary};
use crate::media::{self, Media, integer};
use crate::process::{Context, args};
use crate::time::{Rational, seconds_arg};
use media_domain::{MAX_MEDIA_RESULT_BYTES, MediaError, TrimStrategy};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::path::Path;

struct Plan {
    start_index: usize,
    end_index: usize,
    start_pts: i64,
    end_pts: i64,
    start_us: i64,
    end_us: i64,
    durations_us: Vec<Option<i64>>,
}

fn seek_error() -> MediaError {
    MediaError::new(
        "SEEK_NOT_EXACT",
        "A complete keyframe-enclosing stream-copy interval cannot be verified.",
    )
}

fn supported(media: &Media) -> Result<(), MediaError> {
    if !media.trim_display_metadata_supported {
        return Err(MediaError::new(
            "UNSUPPORTED_FORMAT",
            "Rotation, display side data and explicit colour metadata require separate stream-copy acceptance.",
        ));
    }
    for stream in &media.streams {
        let allowed = (stream["codec_type"] == "video" && stream["codec_name"] == "h264")
            || (stream["codec_type"] == "audio" && stream["codec_name"] == "aac");
        if !allowed {
            return Err(MediaError::new(
                "UNSUPPORTED_FORMAT",
                "Stream copy currently supports one H.264 video and all AAC audio streams in MP4; other streams are not dropped.",
            ));
        }
    }
    Ok(())
}

fn plan(media: &Media, start_us: i64, end_us: i64) -> Result<Plan, MediaError> {
    if start_us < 0 || end_us <= start_us || end_us > media.duration_us {
        return Err(MediaError::new(
            "INVALID_INPUT",
            "Requested interval must be inside normalized video duration.",
        ));
    }
    let requested_start = media
        .origin_us
        .checked_add(start_us)
        .ok_or_else(seek_error)?;
    let requested_end = media.origin_us.checked_add(end_us).ok_or_else(seek_error)?;
    let mut start_index = None;
    for (index, frame) in media.frames.iter().enumerate() {
        if frame.key && media.time_base.micros(frame.pts)? <= requested_start {
            start_index = Some(index);
        }
    }
    let start_index = start_index.ok_or_else(seek_error)?;
    let mut end_index = media.frames.len();
    for (index, frame) in media.frames.iter().enumerate().skip(start_index + 1) {
        if frame.key && media.time_base.micros(frame.pts)? >= requested_end {
            end_index = index;
            break;
        }
    }
    let start_pts = media.frames[start_index].pts;
    let end_pts = if end_index == media.frames.len() {
        let last = media.frames.last().ok_or_else(seek_error)?;
        last.pts.checked_add(last.duration).ok_or_else(seek_error)?
    } else {
        media.frames[end_index].pts
    };
    let mut durations_us = Vec::new();
    if end_index == media.frames.len() {
        // Reading to EOF avoids inventing a cutoff that can orphan terminal B frames.
        durations_us.push(None);
    } else {
        let boundary = media
            .packets
            .iter()
            .find(|packet| {
                integer(&packet["stream_index"]).ok() == Some(media.video_index)
                    && integer(&packet["pts"]).ok() == Some(end_pts)
                    && packet["flags"]
                        .as_str()
                        .is_some_and(|flags| flags.contains('K'))
            })
            .ok_or_else(seek_error)?;
        let boundary_dts = integer(&boundary["dts"])?;
        let ticks = boundary_dts.checked_sub(start_pts).ok_or_else(seek_error)?;
        let cutoff = media.time_base.micros(ticks)?;
        // Candidates are derived from the actual next keyframe's decode timestamp,
        // never a fixture-specific t value. Microsecond cutoff is exclusive.
        if cutoff > 1 {
            durations_us.push(Some(cutoff - 1));
        }
        if cutoff > 0 {
            durations_us.push(Some(cutoff));
        }
        let preceding = media
            .packets
            .iter()
            .filter(|packet| integer(&packet["stream_index"]).ok() == Some(media.video_index))
            .filter_map(|packet| integer(&packet["dts"]).ok())
            .filter(|dts| *dts < boundary_dts)
            .max();
        if let Some(preceding) = preceding {
            let midpoint = preceding
                .checked_add(boundary_dts.checked_sub(preceding).ok_or_else(seek_error)? / 2)
                .ok_or_else(seek_error)?;
            if let Some(ticks) = midpoint.checked_sub(start_pts) {
                let value = media.time_base.micros(ticks)?;
                if value > 0 && !durations_us.contains(&Some(value)) {
                    durations_us.push(Some(value));
                }
            }
        }
    }
    if durations_us.is_empty() {
        return Err(seek_error());
    }
    Ok(Plan {
        start_index,
        end_index,
        start_pts,
        end_pts,
        start_us: media.time_base.micros(start_pts)?,
        end_us: media.time_base.micros(end_pts)?,
        durations_us,
    })
}

fn av_end_delta(streams: &[Value], packets: &[Value]) -> Result<i64, MediaError> {
    let mut ends = BTreeMap::<i64, i64>::new();
    for packet in packets {
        let index = integer(&packet["stream_index"])?;
        let stream = streams
            .iter()
            .find(|stream| integer(&stream["index"]).ok() == Some(index))
            .ok_or_else(seek_error)?;
        let time = Rational::parse(stream["time_base"].as_str().ok_or_else(seek_error)?)?;
        let end = integer(&packet["pts"])?
            .checked_add(integer(&packet["duration"])?)
            .ok_or_else(seek_error)?;
        let end = time.micros(end)?;
        ends.entry(index)
            .and_modify(|previous| *previous = (*previous).max(end))
            .or_insert(end);
    }
    let video = streams
        .iter()
        .find(|stream| stream["codec_type"] == "video")
        .ok_or_else(seek_error)?;
    let video_end = *ends
        .get(&integer(&video["index"])?)
        .ok_or_else(seek_error)?;
    let mut maximum = 0_i64;
    for stream in streams
        .iter()
        .filter(|stream| stream["codec_type"] == "audio")
    {
        let audio_end = *ends
            .get(&integer(&stream["index"])?)
            .ok_or_else(seek_error)?;
        maximum = maximum.max(
            video_end
                .abs_diff(audio_end)
                .try_into()
                .map_err(|_| seek_error())?,
        );
    }
    if maximum > 150_000 {
        return Err(MediaError::new(
            "OUTPUT_VALIDATION_FAILED",
            "Audio/video stream end-time difference exceeds the bounded backend tolerance.",
        ));
    }
    Ok(maximum)
}

pub(crate) fn execute(
    context: &Context<'_>,
    source: &Source,
    destination: &Path,
    mut media: Media,
    start_us: i64,
    end_us: i64,
    strategy: TrimStrategy,
) -> Result<Value, MediaError> {
    let extended = strategy != TrimStrategy::StreamCopy;
    let phase = |v| {
        if let Some(slot) = context.copy_phase {
            slot.store(v, std::sync::atomic::Ordering::Relaxed)
        }
    };
    phase(1);
    if strategy == TrimStrategy::PacketCopyV1 && !context.config.long_copy_enabled {
        return Err(MediaError::new(
            "UNSUPPORTED_BACKEND",
            "Packet verification unavailable.",
        ));
    }
    let window = extended && context.config.long_copy_enabled && media.frames.is_empty();
    if extended {
        crate::scope::copy_layout(&media, window)?;
    } else {
        supported(&media)?;
    }
    let destination = files::destination(source, destination)?;
    let index = if window {
        Some(crate::recording::source_index(
            context,
            &source.path,
            &mut media,
            start_us,
            end_us,
        )?)
    } else {
        media.packets = media::packet_info(context, &source.path)?;
        None
    };
    let plan = plan(&media, start_us, end_us)?;
    if window
        && (plan.start_us < media.origin_us
            || plan
                .end_us
                .checked_sub(media.origin_us)
                .is_none_or(|end| end.saturating_add(50_000) < end_us))
    {
        return Err(seek_error());
    }
    let count = plan.end_index - plan.start_index;
    let quick = window && strategy == TrimStrategy::PacketCopyV1;
    let source_hashes = if quick {
        None
    } else {
        let hashes = media::frame_hashes_at(
            context,
            &source.path,
            window.then_some((plan.start_us, count)),
        )?;
        if hashes.len() != if window { count } else { media.frames.len() } {
            return Err(seek_error());
        }
        if !window {
            media::full_decode(context, &source.path)?;
        }
        Some(hashes)
    };
    let origin_pts = if window {
        integer(
            &media
                .streams
                .iter()
                .find(|s| s["codec_type"] == "video")
                .ok_or_else(seek_error)?["start_pts"],
        )?
    } else {
        media.frames[0].pts
    };
    source.unchanged()?;
    let mut last_error = seek_error();
    for (attempt, duration) in plan.durations_us.iter().enumerate() {
        context.check()?;
        let mut temporary = Temporary::new(&destination)?;
        let candidate = (|| {
            let mut command = args(&[
                "-hide_banner",
                "-nostdin",
                "-n",
                "-v",
                "error",
                "-protocol_whitelist",
                "file",
                "-format_whitelist",
                "mov",
                "-enable_drefs",
                "0",
                "-use_absolute_path",
                "0",
                "-seek_timestamp",
                "1",
                "-ss",
                &seconds_arg(plan.start_us),
                "-i",
            ]);
            command.push(source.path.as_os_str().to_owned());
            if let Some(duration) = duration {
                command.extend(args(&["-t", &seconds_arg(*duration)]));
            }
            command.extend(args(&[
                "-map",
                "0",
                "-c",
                "copy",
                "-avoid_negative_ts",
                // Let the MP4 edit list represent AAC preroll and reordered
                // DTS. Shifting them to zero can shorten the final decoded
                // video frame and invalidate an otherwise exact CFR grid.
                if extended { "disabled" } else { "make_zero" },
                "-map_metadata",
                "-1",
                "-f",
                "mp4",
            ]));
            if extended {
                // Global metadata stripping can also suppress implicit stream
                // tag copying. The opt-in profile explicitly preserves each
                // stream's validated language, in mapped stream order.
                for (ordinal, stream) in media.streams.iter().enumerate() {
                    if let Some(language) = stream["language"].as_str() {
                        command.extend(args(&[
                            &format!("-metadata:s:{ordinal}"),
                            &format!("language={language}"),
                        ]));
                    }
                }
            }
            command.push(temporary.path.as_os_str().to_owned());
            phase(2);
            context.run_media(
                &context.config.ffmpeg,
                &command,
                &temporary.path,
                context.media_file_budget.unwrap_or(u64::MAX),
            )?;
            phase(3);
            let mut output = if quick {
                media::inspect_copy(context, &temporary.path)?
            } else if window {
                media::inspect_video(context, &temporary.path, true)?
            } else {
                media::inspect(context, &temporary.path)?
            };
            if extended {
                crate::scope::copy_layout(&output, window).map_err(|_| {
                    MediaError::new(
                        "OUTPUT_VALIDATION_FAILED",
                        "Stream-copy output changed its accepted CORE-003 scope.",
                    )
                })?;
                for (before, after) in media.streams.iter().zip(&output.streams) {
                    for key in [
                        "width",
                        "height",
                        "pix_fmt",
                        "sample_aspect_ratio",
                        "color_range",
                        "color_space",
                        "color_transfer",
                        "color_primaries",
                        "channels",
                        "sample_rate",
                        "profile",
                    ] {
                        if before[key] != after[key] {
                            return Err(MediaError::new(
                                "OUTPUT_VALIDATION_FAILED",
                                "Stream-copy output metadata changed.",
                            ));
                        }
                    }
                }
            }
            let source_layout = media
                .streams
                .iter()
                .map(|s| {
                    (
                        &s["codec_type"],
                        &s["codec_name"],
                        crate::media::language(&s["language"]),
                    )
                })
                .collect::<Vec<_>>();
            let output_layout = output
                .streams
                .iter()
                .map(|s| {
                    (
                        &s["codec_type"],
                        &s["codec_name"],
                        crate::media::language(&s["language"]),
                    )
                })
                .collect::<Vec<_>>();
            if source_layout != output_layout {
                return Err(MediaError::new(
                    "OUTPUT_VALIDATION_FAILED",
                    "Output stream layout changed.",
                ));
            }
            if let Some(source_hashes) = &source_hashes {
                let hashes = media::frame_hashes(context, &temporary.path)?;
                let first = if window { 0 } else { plan.start_index };
                media::validate_hashes(source_hashes, &hashes, first, first + count)?;
            }
            let av_delta = if let Some(index) = &index {
                let delta = crate::recording::verify(
                    context,
                    &temporary.path,
                    index,
                    &media,
                    &output,
                    plan.start_pts,
                    plan.end_us - plan.start_us,
                    count,
                )?;
                if !quick {
                    output.info["video_frame_count"] = json!(count);
                }
                delta
            } else {
                let output_packets = media::packet_info(context, &temporary.path)?;
                media::validate_packets(&media.packets, &output_packets)?;
                media::validate_packet_timing(
                    &media.streams,
                    &media.packets,
                    &output.streams,
                    &output_packets,
                    plan.start_pts,
                )?;
                av_end_delta(&output.streams, &output_packets)?
            };
            if quick {
                crate::recording::decode_edges(
                    context,
                    &temporary.path,
                    plan.end_us - plan.start_us,
                )?;
            } else {
                media::full_decode(context, &temporary.path)?;
            }
            let mut result = json!({
                "schema_version": 0,"mock_only":false,"file_created":true,
                "requested_range_us":{"start_us":start_us,"end_us":end_us},
                "actual_range_us":{"start_us":plan.start_us-media.origin_us,"end_us":plan.end_us-media.origin_us},
                "actual_source_range_us":{"start_us":plan.start_us,"end_us":plan.end_us},
                "output_media_info":output.info,
                "stream_copy_plan":{
                    "alignment":"enclose_keyframes","source_time_base":format!("{}/{}",media.time_base.numerator,media.time_base.denominator),
                    "video_origin_pts":origin_pts,"actual_start_pts":plan.start_pts,"actual_end_exclusive_pts":plan.end_pts,
                    "input_seek_timestamp":true,"execution_duration_us":duration,"read_to_eof":duration.is_none(),
                    "attempts":attempt+1,"maximum_attempts":plan.durations_us.len(),"microsecond_rounding":"integer division toward zero; exclusive DTS cutoff candidates validated against selected stream boundaries"
                },
                "validation":{"all_streams_retained":true,"complete_source_frame_sequence":!quick,"verified_video_frames":if quick {0}else{count},
                    "compressed_packet_payloads_from_source":true,"decode_all_streams":!quick,"packet_dts_monotonic":true,
                    "all_stream_packet_sequences_contiguous":true,"source_relative_packet_timestamps":true,"packet_timestamp_tolerance_us":2000,
                    "audio_video_end_difference_us":av_delta,"perceptual_av_sync_verified":false,"source_identity_unchanged":true}
            });
            if quick {
                result["validation"]["verified_video_packets"] = json!(count);
                result["validation"]["edges_decoded"] = json!(true);
            }
            if extended {
                result["strategy"] = json!("stream_copy");
                result["profile"] = json!("mp4_h264_copy_v1");
                result["reencoded"] = json!(false);
                result["lossless"] = json!(true);
                if window {
                    result["validation"]["long_copy_scope_verified"] = json!(true);
                } else {
                    result["validation"]["core003_scope_verified"] = json!(true);
                }
            }
            let serialized = serde_json::to_vec(&result)
                .map_err(|_| MediaError::new("INTERNAL", "Result cannot be serialized."))?;
            if serialized.len() > MAX_MEDIA_RESULT_BYTES {
                return Err(MediaError::new(
                    "RESOURCE_LIMIT",
                    "Media result exceeded its retained-result bound.",
                ));
            }
            source.unchanged()?;
            context.check()?;
            temporary.commit(&destination)?;
            // No fallible serialization/check/cancellation after publication: a late
            // cancel cannot turn an already committed successful result into cancelled.
            Ok(result)
        })();
        match candidate {
            Ok(result) => return Ok(result),
            Err(error) => {
                temporary.cleanup()?;
                if ![
                    "SEEK_NOT_EXACT",
                    "OUTPUT_VALIDATION_FAILED",
                    "PROCESS_FAILED",
                ]
                .contains(&error.code)
                {
                    return Err(error);
                }
                last_error = error;
            }
        }
    }
    Err(last_error)
}

pub(crate) fn preflight(
    media: &Media,
    start: i64,
    end: i64,
    extended: bool,
) -> Result<(), MediaError> {
    if extended {
        crate::scope::supported(media)?;
    } else {
        supported(media)?;
    }
    plan(media, start, end)?;
    Ok(())
}
