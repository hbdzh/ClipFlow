//! Long copy keeps compact decode-order packet records, never a whole ffprobe
//! JSON tree. The presentation index is sorted separately for B frames.
use crate::media::{Frame, Media, integer};
use crate::process::{Context, args};
use crate::time::{Rational, seconds_arg};
use media_domain::MediaError;
use serde_json::json;
use std::collections::BTreeMap;
use std::path::Path;

struct Packet {
    pts: i64,
    dts: i64,
    duration: i64,
    key: bool,
    discard: bool,
    hash: [u8; 32],
}
#[derive(Default)]
pub(crate) struct Index {
    tracks: BTreeMap<i64, Vec<Packet>>,
    count: usize,
}

fn invalid() -> MediaError {
    MediaError::new(
        "OUTPUT_VALIDATION_FAILED",
        "Recording packet continuity, frame boundaries or timing could not be verified.",
    )
}
fn parse(line: &str) -> Option<(i64, Packet)> {
    let mut fields = line.split('|');
    let mut next = |name: &str| fields.next()?.strip_prefix(name);
    let id = next("stream_index=")?.parse().ok()?;
    let pts = next("pts=")?.parse().ok()?;
    let dts = next("dts=")?.parse().ok()?;
    let duration = next("duration=")?.parse().ok()?;
    let flags = next("flags=")?;
    let text = next("data_hash=SHA256:")?;
    if text.len() != 64 || !text.is_ascii() || duration <= 0 || !(0..16).contains(&id) {
        return None;
    }
    let mut hash = [0; 32];
    for (i, byte) in hash.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&text[2 * i..2 * i + 2], 16).ok()?;
    }
    Some((
        id,
        Packet {
            pts,
            dts,
            duration,
            key: flags.contains('K'),
            discard: flags.contains('D'),
            hash,
        },
    ))
}
fn read(context: &Context<'_>, path: &Path, interval: Option<&str>) -> Result<Index, MediaError> {
    let mut cmd = args(&[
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
        "-show_packets",
        "-show_data_hash",
        "sha256",
        "-show_entries",
        "packet=stream_index,pts,dts,duration,flags,data_hash:packet_side_data=",
        "-of",
        "compact=p=0",
    ]);
    if let Some(range) = interval {
        cmd.extend(args(&["-read_intervals", range]));
    }
    cmd.push(path.as_os_str().to_owned());
    let index = context.records(
        &context.config.ffprobe,
        &cmd,
        Index::default(),
        |index, line| {
            if line.is_empty() {
                return true;
            }
            let Some((id, p)) = parse(line) else {
                return false;
            };
            if index.count >= 2_000_000 {
                return false;
            }
            let track = index.tracks.entry(id).or_default();
            if track.last().is_some_and(|prev| prev.dts >= p.dts) {
                return false;
            }
            track.push(p);
            index.count += 1;
            true
        },
    )?;
    if index.count == 0 {
        return Err(invalid());
    }
    Ok(index)
}

pub(crate) fn source_index(
    context: &Context<'_>,
    path: &Path,
    media: &mut Media,
    start: i64,
    end: i64,
) -> Result<Index, MediaError> {
    let first = media.origin_us.checked_add(start).ok_or_else(invalid)?;
    let last = media.origin_us.checked_add(end).ok_or_else(invalid)?;
    let eof = media.duration_us.saturating_sub(end) <= 8_000_000;
    let from = if first > 6_000_000 {
        seconds_arg(first - 6_000_000)
    } else {
        String::new()
    };
    let to = if eof {
        String::new()
    } else {
        seconds_arg(last.checked_add(8_000_000).ok_or_else(invalid)?)
    };
    let range = format!("{from}%{to}");
    let index = read(context, path, (range != "%").then_some(range.as_str()))?;
    let packets = index.tracks.get(&media.video_index).ok_or_else(invalid)?;
    media.frames = packets
        .iter()
        .filter(|p| !p.discard)
        .map(|p| Frame {
            pts: p.pts,
            duration: p.duration,
            key: p.key,
        })
        .collect();
    media.frames.sort_unstable_by_key(|f| f.pts);
    if media.frames.windows(2).any(|w| w[0].pts == w[1].pts) {
        return Err(invalid());
    }
    // The planner only needs the next keyframe DTS and its predecessor.
    let mut boundary = None;
    for f in &media.frames {
        if f.key && media.time_base.micros(f.pts)? >= last {
            boundary = Some(f.pts);
            break;
        }
    }
    if let Some(pts) = boundary {
        let i = packets
            .iter()
            .position(|p| p.pts == pts && p.key)
            .ok_or_else(invalid)?;
        media.packets = packets[i.saturating_sub(1)..=i]
            .iter()
            .map(|p| {
                json!({
                    "stream_index": media.video_index,
                    "pts": p.pts,
                    "dts": p.dts,
                    "flags": if p.key { "K" } else { "_" }
                })
            })
            .collect();
    } else if !eof {
        return Err(MediaError::new(
            "SEEK_NOT_EXACT",
            "No enclosing keyframe in the scanned interval.",
        ));
    }
    Ok(index)
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn verify(
    context: &Context<'_>,
    path: &Path,
    source: &Index,
    media: &Media,
    output: &Media,
    start: i64,
    duration: i64,
    count: usize,
) -> Result<i64, MediaError> {
    let result = read(context, path, None)?;
    let video = result.tracks.get(&media.video_index).ok_or_else(invalid)?;
    if !video[0].key
        || video[0].discard
        || video.iter().filter(|p| !p.discard).count() != count
        || result.tracks.len() != media.streams.len()
    {
        return Err(invalid());
    }
    let shift = i128::from(output.time_base.micros(video[0].pts)?)
        - i128::from(media.time_base.micros(start)?);
    let mut ends = BTreeMap::new();
    for (a, b) in media.streams.iter().zip(&output.streams) {
        context.check()?;
        let id = integer(&a["index"])?;
        if integer(&b["index"])? != id {
            return Err(invalid());
        }
        let before = source.tracks.get(&id).ok_or_else(invalid)?;
        let after = result.tracks.get(&id).ok_or_else(invalid)?;
        let ta = Rational::parse(a["time_base"].as_str().ok_or_else(invalid)?)?;
        let tb = Rational::parse(b["time_base"].as_str().ok_or_else(invalid)?)?;
        let aligned = |x, y| -> Result<bool, MediaError> {
            Ok((i128::from(tb.micros(y)?) - i128::from(ta.micros(x)?) - shift).abs() <= 2000)
        };
        let mut offset = None;
        for (i, p) in before.iter().enumerate() {
            if p.hash == after[0].hash
                && aligned(p.pts, after[0].pts)?
                && aligned(p.dts, after[0].dts)?
            {
                offset = Some(i);
                break;
            }
        }
        let run = &before[offset.ok_or_else(invalid)?..];
        if id == media.video_index && (run[0].pts != start || !run[0].key) {
            return Err(invalid());
        }
        if run.len() < after.len() {
            return Err(invalid());
        }
        let mut end = i64::MIN;
        for (i, (p, q)) in run.iter().zip(after).enumerate() {
            if i % 4096 == 0 {
                context.check()?;
            }
            if p.hash != q.hash || !aligned(p.pts, q.pts)? || !aligned(p.dts, q.dts)? {
                return Err(invalid());
            }
            end = end.max(tb.micros(q.pts.checked_add(q.duration).ok_or_else(invalid)?)?);
        }
        ends.insert(id, end);
    }
    let end = *ends.get(&media.video_index).ok_or_else(invalid)?;
    let delta = ends
        .values()
        .map(|e| e.abs_diff(end))
        .max()
        .ok_or_else(invalid)?;
    if delta > 150_000
        || end
            .checked_sub(output.origin_us)
            .is_none_or(|d| d.abs_diff(duration) > 2000)
    {
        return Err(invalid());
    }
    Ok(delta as i64)
}

/// Decode the leading and trailing second. An empty stream must never count as
/// evidence of decodability, even if the decoder exits successfully.
pub(crate) fn decode_edges(
    context: &Context<'_>,
    path: &Path,
    duration: i64,
) -> Result<(), MediaError> {
    for tail in [false, true] {
        let mut command = args(&[
            "-hide_banner",
            "-nostdin",
            "-v",
            "error",
            "-xerror",
            "-abort_on",
            "empty_output_stream",
            "-protocol_whitelist",
            "file",
            "-format_whitelist",
            "mov",
            "-enable_drefs",
            "0",
            "-use_absolute_path",
            "0",
        ]);
        if tail {
            command.extend(args(&["-ss", &seconds_arg(duration - 1_000_000)]));
        }
        command.extend(args(&["-i"]));
        command.push(path.as_os_str().to_owned());
        if !tail && duration > 2_000_000 {
            command.extend(args(&["-t", "1"]));
        }
        command.extend(args(&["-map", "0:v", "-map", "0:a?", "-f", "null", "-"]));
        context.run(&context.config.ffmpeg, &command)?;
        if duration <= 2_000_000 {
            break;
        }
    }
    Ok(())
}
