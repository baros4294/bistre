//! Unit tests for `media_wire.rs`, `media_wire_gen.rs`, and `media_pick.rs`.

use serde_json::{Value, json};

use super::*;
use crate::media_pick::{AudioPick, VideoPick, VideoWireFields};

const PNG: &[u8] = b"\x89PNG\r\n\x1a\nimage";

fn b64(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

fn png_data_url() -> String {
    format!("data:image/png;base64,{}", b64(PNG))
}

fn to_val<T: Serialize>(v: &T) -> Value {
    match serde_json::to_value(v) {
        Ok(val) => val,
        Err(err) => Value::String(format!("encode_err:{err}")),
    }
}

fn from_val<T: for<'de> Deserialize<'de> + Default>(v: &Value) -> T {
    match serde_json::from_str(&v.to_string()) {
        Ok(val) => val,
        Err(err) => {
            assert_eq!(err.to_string(), "", "test fixture failed to deserialize");
            T::default()
        }
    }
}

#[test]
fn chat_frames_yield_images_and_spoken_audio_with_its_transcript() {
    let mut media = MediaCollector::default();
    let image = json!({"choices": [{"delta": {"images": [{"type": "image_url", "image_url": {"url": png_data_url()}}]}}]}).to_string();
    assert_eq!(media.absorb(ProviderDialect::CustomOpenAi, &image), None);
    let pcm = [1_u8, 0, 2, 0];
    let a = json!({"choices": [{"delta": {"audio": {"id": "a1", "data": b64(&pcm[..2]), "transcript": "Hel"}}}]}).to_string();
    let b =
        json!({"choices": [{"delta": {"audio": {"data": b64(&pcm[2..]), "transcript": "lo"}}}]})
            .to_string();
    assert_eq!(
        media.absorb(ProviderDialect::CustomOpenAi, &a).as_deref(),
        Some("Hel")
    );
    assert_eq!(
        media.absorb(ProviderDialect::CustomOpenAi, &b).as_deref(),
        Some("lo")
    );
    let files = media.finish();
    assert_eq!(files.len(), 2);
    assert_eq!(
        files.first(),
        Some(&GeneratedMedia {
            mime_type: "image/png".to_owned(),
            bytes: PNG.to_vec()
        })
    );
    let wav = files.get(1).map(|f| (f.mime_type.as_str(), f.bytes.len()));
    assert_eq!(wav, Some(("audio/wav", 44 + pcm.len())));
}

#[test]
fn gemini_media_parts_are_kept_and_thought_parts_never() {
    let mut media = MediaCollector::default();
    let frame = json!({"candidates": [{"content": {"parts": [
        {"text": "Here it is"},
        {"thought": true, "inlineData": {"mimeType": "image/png", "data": b64(b"draft")}},
        {"inlineData": {"mimeType": "image/png", "data": b64(PNG)}},
        {"inlineData": {"mimeType": "application/pdf", "data": b64(b"%PDF-")}}
    ]}}]})
    .to_string();
    media.absorb(ProviderDialect::GoogleGemini, &frame);
    let delta = json!({"event_type": "step.delta", "delta": {"type": "image", "mime_type": "image/jpeg", "data": b64(b"\xff\xd8\xffjpeg")}}).to_string();
    media.absorb(ProviderDialect::GoogleGemini, &delta);
    let kinds: Vec<_> = media.finish().into_iter().map(|m| m.mime_type).collect();
    assert_eq!(kinds, vec!["image/png", "image/jpeg"]);
}

#[test]
fn a_reply_keeps_at_most_the_bounded_number_of_files() {
    let mut media = MediaCollector::default();
    let one = json!({"choices": [{"delta": {"images": [{"image_url": {"url": png_data_url()}}]}}]})
        .to_string();
    for _ in 0..=MAX_MEDIA_ITEMS {
        media.absorb(ProviderDialect::CustomOpenAi, &one);
    }
    assert!(media.dropped);
    assert_eq!(media.finish().len(), MAX_MEDIA_ITEMS);
}

#[test]
fn chat_requests_ask_for_the_extra_output_kinds_only() {
    assert_eq!(chat_output_fields(ModalitySet::default(), true, None), None);
    let image = chat_output_fields(ModalitySet::of(&[Modality::Image]), true, None);
    assert_eq!(
        image.as_ref().map(to_val),
        Some(json!({"modalities": ["image", "text"]}))
    );
    let only_image = chat_output_fields(ModalitySet::of(&[Modality::Image]), false, None);
    assert_eq!(
        only_image.as_ref().map(to_val),
        Some(json!({"modalities": ["image"]}))
    );
    let audio = chat_output_fields(ModalitySet::of(&[Modality::Audio]), true, Some("verse"));
    assert_eq!(
        audio.as_ref().map(to_val),
        Some(json!({
            "modalities": ["audio", "text"],
            "audio": {"voice": "verse", "format": "pcm16"}
        }))
    );
}

#[test]
fn image_requests_and_replies_cover_both_shapes() {
    let refs = [png_data_url()];
    let (path, req) = image_request(ImageApi::OpenRouter, "m", "a fox", &refs, None, None);
    let body = to_val(&req);
    assert_eq!(path, "/images");
    assert_eq!(
        body.pointer("/input_references/0/image_url/url"),
        Some(&json!(png_data_url()))
    );
    let (path, req) = image_request(ImageApi::OpenAi, "m", "a fox", &[], None, None);
    assert_eq!(
        (path, to_val(&req)),
        (
            "/images/generations",
            json!({"model": "m", "prompt": "a fox", "n": 1})
        )
    );

    let reply: ImageReply = from_val(&json!({"data": [
        {"b64_json": b64(PNG)},
        {"url": "https://cdn.example.com/x.jpeg", "media_type": "image/jpeg"},
        {"url": "file:///etc/passwd"}
    ]}));
    assert_eq!(
        image_reply_media(&reply),
        vec![
            MediaRef::Inline(GeneratedMedia {
                mime_type: "image/png".to_owned(),
                bytes: PNG.to_vec()
            }),
            MediaRef::Url {
                url: "https://cdn.example.com/x.jpeg".to_owned(),
                mime_type: Some("image/jpeg".to_owned())
            }
        ]
    );
}

#[test]
fn video_jobs_read_every_status_shape() {
    let frames = ["data:image/png;base64,AA==", "data:image/png;base64,BB=="];
    let (path, req) =
        VideoApi::Videos.submit("m", "waves", &frames, VideoWireFields::default(), None);
    let body = to_val(&req);
    assert_eq!(path, "/videos");
    assert_eq!(
        body.pointer("/frame_images/0/frame_type"),
        Some(&json!("first_frame"))
    );
    assert_eq!(
        body.pointer("/frame_images/1/frame_type"),
        Some(&json!("last_frame"))
    );
    let (path, req) = VideoApi::Tasks.submit("m", "waves", &[], VideoWireFields::default(), None);
    let body = to_val(&req);
    assert_eq!(path, "/contents/generations/tasks");
    assert_eq!(
        body.get("content"),
        Some(&json!([{"type": "text", "text": "waves"}]))
    );
    let (_, req_two) =
        VideoApi::Tasks.submit("m", "waves", &frames, VideoWireFields::default(), None);
    let task_two = to_val(&req_two);
    assert_eq!(
        task_two.pointer("/content/1/role"),
        Some(&json!("first_frame"))
    );
    assert_eq!(
        task_two.pointer("/content/2/role"),
        Some(&json!("last_frame"))
    );
    assert_eq!(
        VideoApi::Tasks.poll_path("t1"),
        "/contents/generations/tasks/t1"
    );
    assert_eq!(
        VideoApi::Videos.content_path("j1").as_deref(),
        Some("/videos/j1/content")
    );
    assert_eq!(VideoApi::Tasks.content_path("t1"), None);

    assert_eq!(
        job_id(&from_val(&json!({"id": "abc-123", "status": "pending"}))).as_deref(),
        Some("abc-123")
    );
    assert_eq!(
        job_id(&from_val(&json!({"id": "../x"}))),
        None,
        "an id never becomes a path"
    );
    assert_eq!(
        job_state(&from_val(&json!({"status": "in_progress"}))),
        JobState::Pending
    );
    assert_eq!(
        job_state(&from_val(&json!({"status": "queued"}))),
        JobState::Pending
    );
    assert_eq!(
        job_state(&from_val(
            &json!({"status": "completed", "unsigned_urls": ["https://openrouter.ai/api/v1/videos/j/content?index=0"], "usage": {"cost": 0.25}})
        )),
        JobState::Done {
            media: vec![MediaRef::Url {
                url: "https://openrouter.ai/api/v1/videos/j/content?index=0".to_owned(),
                mime_type: None
            }],
            cost_micros: Some(250_000)
        }
    );
    assert_eq!(
        job_state(&from_val(
            &json!({"status": "succeeded", "content": {"video_url": "https://cdn.example.com/v.mp4"}})
        )),
        JobState::Done {
            media: vec![MediaRef::Url {
                url: "https://cdn.example.com/v.mp4".to_owned(),
                mime_type: None
            }],
            cost_micros: None
        }
    );
    assert_eq!(
        job_state(&from_val(
            &json!({"status": "failed", "error": {"code": "x", "message": "policy"}})
        )),
        JobState::Failed("policy".to_owned())
    );
    assert_eq!(
        job_state(&from_val(&json!({"status": "expired"}))),
        JobState::Failed("expired".to_owned())
    );
}

#[test]
fn gemini_video_replies_skip_thought_steps() {
    let reply: GeminiInteractionReply = from_val(&json!({"steps": [
        {"type": "thought", "content": [{"type": "image", "mime_type": "image/png", "data": b64(b"draft")}]},
        {"type": "model_output", "content": [{"type": "video", "mime_type": "video/mp4", "data": b64(b"mp4")}]}
    ]}));
    assert_eq!(
        gemini_interaction_media(&reply),
        vec![MediaRef::Inline(GeneratedMedia {
            mime_type: "video/mp4".to_owned(),
            bytes: b"mp4".to_vec()
        })]
    );
    let body = to_val(&gemini_video_request(
        "models/omni",
        "waves",
        &[],
        VideoWireFields::default(),
        false,
    ));
    assert_eq!(
        body,
        json!({"model": "omni", "input": "waves", "response_format": {"type": "video"}})
    );
    let two_frames = [
        GeneratedMedia {
            mime_type: "image/png".to_owned(),
            bytes: PNG.to_vec(),
        },
        GeneratedMedia {
            mime_type: "image/png".to_owned(),
            bytes: PNG.to_vec(),
        },
    ];
    let with_frames = to_val(&gemini_video_request(
        "models/omni",
        "morph",
        &two_frames,
        VideoWireFields::default(),
        true,
    ));
    assert_eq!(
        with_frames
            .get("input")
            .and_then(Value::as_array)
            .map(Vec::len),
        Some(3)
    );
    assert_eq!(with_frames.get("store"), Some(&json!(false)));
}

fn node(id: &str, role: NodeRole, content: &str, files: &[(&str, &str)]) -> NodeRecord {
    let atts: Vec<Value> = files
        .iter()
        .map(|(name, mime)| {
            json!({"id": name, "name": name, "mime_type": mime, "blob_rel_path": format!("b/{name}"), "size_bytes": 1, "blake3_hex": "00"})
        })
        .collect();
    NodeRecord {
        id: id.to_owned(),
        thread_id: "t".to_owned(),
        parent_id: None,
        role,
        content: content.to_owned(),
        provider_meta_json: (!files.is_empty()).then(|| json!({ "attachments": atts }).to_string()),
        created_at_ms: 0,
    }
}

fn names(n: &NodeRecord) -> Vec<String> {
    parse_node_attachments(n.provider_meta_json.as_deref())
        .into_iter()
        .map(|a| a.name)
        .collect()
}

#[test]
fn generated_files_go_back_with_the_next_message_for_kinds_the_model_reads() {
    let history = vec![
        node("u1", NodeRole::User, "a fox", &[]),
        node(
            "a1",
            NodeRole::Assistant,
            "",
            &[("fox.png", "image/png"), ("fox.wav", "audio/wav")],
        ),
        node(
            "u2",
            NodeRole::User,
            "make it red",
            &[("ref.jpg", "image/jpeg")],
        ),
        node(
            "a2",
            NodeRole::Assistant,
            "Here it is.",
            &[("red.png", "image/png")],
        ),
    ];
    let mut seen = history.clone();
    carry_generated_media(
        &mut seen,
        Some(ModalitySet::of(&[Modality::Text, Modality::Image])),
    );
    if let [_, s1, s2, s3] = seen.as_slice() {
        assert_eq!(s1.content, "[Generated files: fox.png, fox.wav]");
        assert_eq!(names(s2), ["fox.png", "ref.jpg"]);
        assert_eq!(s3.content, "Here it is.");
        assert_eq!(names(s3), ["red.png"]);
    } else {
        assert_eq!(seen.len(), 4);
    }

    let mut text_only = history;
    carry_generated_media(&mut text_only, None);
    if let [_, t1, t2, _] = text_only.as_slice() {
        assert_eq!(t1.content, "[Generated files: fox.png, fox.wav]");
        assert_eq!(names(t2), ["ref.jpg"]);
    } else {
        assert_eq!(text_only.len(), 4);
    }
}

fn sample_scoped_pick() -> MediaPick {
    MediaPick {
        image: ImagePick {
            aspect_ratio: Some("5:4".to_owned()),
            resolution: Some("2K".to_owned()),
            quality: Some("high".to_owned()),
            output_format: Some("jpeg".to_owned()),
            background: Some("transparent".to_owned()),
            count: Some(3),
            seed: Some(42),
            negative_prompt: Some("blur".to_owned()),
            watermark: Some(false),
            moderation: Some("low".to_owned()),
        },
        video: VideoPick {
            aspect_ratio: Some("21:9".to_owned()),
            resolution: Some("1080p".to_owned()),
            duration_s: Some(12),
            generate_audio: Some(true),
            camera_fixed: Some(true),
            fps: Some(30),
            seed: Some(99),
            negative_prompt: Some("flicker".to_owned()),
            watermark: Some(false),
        },
        audio: AudioPick {
            voice: Some("verse".to_owned()),
            speed_milli: Some(1_250),
            output_format: Some("flac".to_owned()),
            instructions: Some("Speak calmly".to_owned()),
            duration_s: Some(15),
        },
    }
}

#[test]
fn media_pick_applies_image_wires_and_edits_multipart() {
    let pick = sample_scoped_pick();
    let oai = to_val(&pick.image_wire_fields(PickWire::OpenAiImages));
    assert_eq!(oai.get("size"), Some(&json!("2K")));
    assert_eq!(oai.get("quality"), Some(&json!("high")));
    assert_eq!(oai.get("output_format"), Some(&json!("png")));
    assert_eq!(oai.get("background"), Some(&json!("transparent")));
    assert_eq!(oai.get("moderation"), Some(&json!("low")));
    assert_eq!(oai.get("n"), Some(&json!(3)));
    assert!(oai.get("aspect_ratio").is_none());

    let compat = to_val(&pick.image_wire_fields(PickWire::CompatImages));
    assert_eq!(compat.get("size"), Some(&json!("2K")));
    assert_eq!(compat.get("aspect_ratio"), Some(&json!("5:4")));
    assert_eq!(compat.get("seed"), Some(&json!(42)));
    assert_eq!(compat.get("negative_prompt"), Some(&json!("blur")));
    assert_eq!(compat.get("watermark"), Some(&json!(false)));

    let (ct, mp) = openai_image_edits_multipart(
        "img-model",
        "make it blue",
        &[GeneratedMedia {
            mime_type: "image/png".to_owned(),
            bytes: PNG.to_vec(),
        }],
        &pick.image,
    );
    assert!(ct.starts_with("multipart/form-data; boundary=bistre_img_"));
    let mp_text = String::from_utf8_lossy(&mp);
    assert!(mp_text.contains("name=\"model\"\r\n\r\nimg-model"));
    assert!(mp_text.contains("name=\"output_format\"\r\n\r\npng"));
    assert!(mp_text.contains("filename=\"input_0.png\""));
}

#[test]
fn media_pick_applies_video_wires_and_ignores_flat_keys() -> Result<(), Box<dyn std::error::Error>>
{
    let flat: MediaPick =
        serde_json::from_str(r#"{"aspect_ratio":"9:19.5","resolution":"2K","duration_s":8}"#)?;
    assert_eq!(flat, MediaPick::default());

    let scoped: MediaPick = serde_json::from_str(
        r#"{"image":{"aspect_ratio":"9:19.5","resolution":"2K"},"video":{"duration_s":8}}"#,
    )?;
    assert_eq!(scoped.image.aspect_ratio.as_deref(), Some("9:19.5"));
    assert_eq!(scoped.image.resolution.as_deref(), Some("2K"));
    assert_eq!(scoped.video.duration_s, Some(8));

    let pick = sample_scoped_pick();
    let videos = to_val(&pick.video_wire_fields(PickWire::Videos));
    assert_eq!(videos.get("aspect_ratio"), Some(&json!("21:9")));
    assert_eq!(videos.get("duration"), Some(&json!(12)));
    assert_eq!(videos.get("generate_audio"), Some(&json!(true)));
    assert_eq!(videos.get("camera_fixed"), Some(&json!(true)));
    assert_eq!(videos.get("fps"), Some(&json!(30)));
    assert!(videos.get("quality").is_none());

    let tasks = to_val(&pick.video_wire_fields(PickWire::Tasks));
    assert_eq!(tasks.get("ratio"), Some(&json!("21:9")));
    assert_eq!(tasks.get("resolution"), Some(&json!("1080p")));
    assert_eq!(tasks.get("duration"), Some(&json!(12)));
    assert_eq!(tasks.get("watermark"), Some(&json!(false)));

    let video = to_val(&gemini_video_request(
        "omni",
        "waves",
        &[],
        pick.video_wire_fields(PickWire::GeminiVideo),
        false,
    ));
    let fmt = video.get("response_format").ok_or("missing")?;
    assert_eq!(fmt.get("duration"), Some(&json!("12s")));
    assert_eq!(fmt.get("generate_audio"), Some(&json!(true)));

    assert!(
        MediaPick::default()
            .image_wire_fields(PickWire::GeminiImage)
            .is_none()
    );
    assert_eq!(extension_for("audio/flac"), "flac");
    assert_eq!(extension_for("audio/aac"), "aac");
    assert_eq!(extension_for("audio/opus"), "opus");
    Ok(())
}

#[test]
fn media_wire_requests_serialize_inline_options_without_flatten() {
    let pick = sample_scoped_pick();
    let priv_provider = openrouter_media_privacy("https://openrouter.ai/api/v1", true);

    let (_, or_req) = image_request(
        ImageApi::OpenRouter,
        "m",
        "a fox",
        &[],
        pick.image_wire_fields(PickWire::Images),
        priv_provider,
    );
    let or_val = to_val(&or_req);
    assert_eq!(or_val.get("aspect_ratio"), Some(&json!("5:4")));
    assert_eq!(or_val.get("resolution"), Some(&json!("2K")));
    assert_eq!(or_val.get("n"), Some(&json!(3)));
    assert_eq!(or_val.pointer("/provider/zdr"), Some(&json!(true)));

    let (_, oai_req) = image_request(
        ImageApi::OpenAi,
        "m",
        "a fox",
        &[],
        pick.image_wire_fields(PickWire::OpenAiImages),
        None,
    );
    let oai_val = to_val(&oai_req);
    assert_eq!(oai_val.get("n"), Some(&json!(3)));
    assert_eq!(oai_val.get("size"), Some(&json!("2K")));
    assert_eq!(oai_val.get("moderation"), Some(&json!("low")));
    assert!(oai_val.get("provider").is_none());

    let (_, vid_req) = VideoApi::Videos.submit(
        "m",
        "waves",
        &[],
        pick.video_wire_fields(PickWire::Videos),
        priv_provider,
    );
    let vid_val = to_val(&vid_req);
    assert_eq!(vid_val.get("aspect_ratio"), Some(&json!("21:9")));
    assert_eq!(vid_val.get("duration"), Some(&json!(12)));
    assert_eq!(
        vid_val.pointer("/provider/data_collection"),
        Some(&json!("deny"))
    );

    let (_, task_req) = VideoApi::Tasks.submit(
        "m",
        "waves",
        &[],
        pick.video_wire_fields(PickWire::Tasks),
        None,
    );
    let task_val = to_val(&task_req);
    assert_eq!(task_val.get("ratio"), Some(&json!("21:9")));
    assert_eq!(task_val.get("watermark"), Some(&json!(false)));
}

#[test]
fn zero_dom_media_codecs_have_no_value_dom_or_em_dash() {
    let files = [
        ("live_voice_wire.rs", include_str!("live_voice_wire.rs")),
        ("live_voice_codec.rs", include_str!("live_voice_codec.rs")),
        ("live_voice.rs", include_str!("live_voice.rs")),
        ("media_wire.rs", include_str!("media_wire.rs")),
        ("media_wire_gen.rs", include_str!("media_wire_gen.rs")),
        ("media_wire_video.rs", include_str!("media_wire_video.rs")),
        ("media_pick.rs", include_str!("media_pick.rs")),
        ("media_gen_http.rs", include_str!("media_gen_http.rs")),
        ("media_stt_http.rs", include_str!("media_stt_http.rs")),
    ];
    for (name, src) in files {
        assert!(
            !src.contains("serde_json::Value") && !src.contains("json!("),
            "{name} must not construct serde_json::Value DOM trees"
        );
        assert!(
            !src.contains('\u{2014}'),
            "{name} must not contain U+2014 em dashes"
        );
        assert!(
            !src.contains("serde(flatten)"),
            "{name} must not instantiate serde FlatMapSerializer"
        );
    }
}
