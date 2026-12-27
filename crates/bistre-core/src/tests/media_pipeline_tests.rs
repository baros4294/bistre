//! Concurrent attachment pre-upload, cancellation, and media fallback pipeline tests.

use std::collections::HashSet;
use std::future::Future;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use bistre_protocol::{NodeRecord, NodeRole, ProviderDialect, StoredAttachment};
use serde_json::json;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::TcpListener;
use tokio::sync::Notify;

use crate::attachment_upload::preupload_attachments_durable;
use crate::attachments::{parse_node_attachments, store_attachment_bytes};
#[cfg(unix)]
use crate::media_fallback::override_ffmpeg_for_test;
use crate::media_fallback::prepare_history_media_fallbacks;
use crate::remote_cleanup::{DurablePreuploadCtx, EphemeralUploadTracker};
use crate::test_support::provider;

pub(crate) struct MockServerStats {
    pub count: Arc<AtomicUsize>,
    pub peak: Arc<AtomicUsize>,
}

fn extract_name(raw: &str) -> String {
    for (needle, off) in [("filename=\"", 10), ("\"display_name\":\"", 16)] {
        if let Some(pos) = raw.find(needle)
            && let Some(rest) = raw.get(pos + off..)
            && let Some(end) = rest.find('"')
        {
            return rest.get(..end).unwrap_or("file").to_owned();
        }
    }
    "unknown".to_owned()
}

fn parse_content_length(head: &str) -> usize {
    for line in head.lines() {
        if let Some((k, v)) = line.split_once(':')
            && k.trim().eq_ignore_ascii_case("content-length")
            && let Ok(len) = v.trim().parse::<usize>()
        {
            return len;
        }
    }
    0
}

async fn read_req(sock: &mut tokio::net::TcpStream) -> String {
    let mut buf = Vec::with_capacity(16 * 1024);
    let mut tmp = [0_u8; 8192];
    let mut target_len: Option<usize> = None;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while target_len.is_none_or(|need| buf.len() < need) && buf.len() < 1024 * 1024 {
        let Ok(Ok(n)) = tokio::time::timeout_at(deadline, sock.read(&mut tmp)).await else {
            break;
        };
        if n == 0 {
            break;
        }
        if let Some(chunk) = tmp.get(..n) {
            buf.extend_from_slice(chunk);
        }
        if target_len.is_none()
            && let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n")
        {
            let head = String::from_utf8_lossy(buf.get(..pos).unwrap_or(&[]));
            target_len = Some(pos + 4 + parse_content_length(&head));
        }
    }
    String::from_utf8_lossy(&buf).into_owned()
}

async fn spawn_http<F, Fut>(
    handler: F,
) -> Result<(String, tokio::task::JoinHandle<()>), Box<dyn std::error::Error>>
where
    F: Fn(String) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = Option<String>> + Send + 'static,
{
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let base = format!("http://{}", listener.local_addr()?);
    let h = Arc::new(handler);
    let srv = crate::task_spawn::spawn_erased(async move {
        while let Ok((mut sock, _)) = listener.accept().await {
            let h = Arc::clone(&h);
            crate::task_spawn::spawn_erased(async move {
                let req = read_req(&mut sock).await;
                if let Some(body) = h(req).await {
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    if sock.write_all(resp.as_bytes()).await.is_err()
                        || sock.shutdown().await.is_err()
                    {
                        tracing::debug!("mock client closed");
                    }
                }
            });
        }
    });
    Ok((base, srv))
}

pub(crate) async fn spawn_concurrent_gemini_mock(
    upload_delay: Duration,
) -> Result<(String, MockServerStats, tokio::task::JoinHandle<()>), Box<dyn std::error::Error>> {
    let (count, in_flight, peak) = (
        Arc::new(AtomicUsize::new(0)),
        Arc::new(AtomicUsize::new(0)),
        Arc::new(AtomicUsize::new(0)),
    );
    let (c, inf, pk) = (
        Arc::clone(&count),
        Arc::clone(&in_flight),
        Arc::clone(&peak),
    );
    let (base, srv) = spawn_http(move |req| {
        let (c, inf, pk) = (Arc::clone(&c), Arc::clone(&inf), Arc::clone(&pk));
        async move {
            let line = req.lines().next().unwrap_or("");
            if line.starts_with("POST /upload/v1beta/files") {
                let cur = inf.fetch_add(1, Ordering::SeqCst) + 1;
                pk.fetch_max(cur, Ordering::SeqCst);
                c.fetch_add(1, Ordering::SeqCst);
                tokio::time::sleep(upload_delay).await;
                inf.fetch_sub(1, Ordering::SeqCst);
                let id = extract_name(&req).trim_end_matches(".pdf").to_owned();
                Some(format!(
                    r#"{{"file":{{"name":"files/{id}","uri":"https://example.test/files/{id}","state":"PROCESSING"}}}}"#
                ))
            } else {
                let name = line
                    .split_whitespace()
                    .nth(1)
                    .unwrap_or("/v1beta/files/x")
                    .trim_start_matches("/v1beta/");
                Some(format!(r#"{{"name":"{name}","state":"ACTIVE"}}"#))
            }
        }
    })
    .await?;
    Ok((base, MockServerStats { count, peak }, srv))
}

pub(crate) fn build_preupload_batch_fixture(
    dir: &Path,
) -> Result<Vec<NodeRecord>, Box<dyn std::error::Error>> {
    let mut pdfs = Vec::new();
    for idx in 0..4_u8 {
        pdfs.push(store_attachment_bytes(
            dir,
            format!("doc_{idx}.pdf"),
            "application/pdf".to_owned(),
            format!("%PDF-1.7 unique-{idx}").as_bytes(),
        )?);
    }
    let dup = pdfs.get(1).ok_or("d1")?.clone();
    Ok(vec![
        user_node(
            "n0",
            "B1",
            &[
                pdfs.first().ok_or("d0")?.clone(),
                pdfs.get(1).ok_or("d1")?.clone(),
            ],
        ),
        user_node(
            "n1",
            "B2",
            &[
                dup,
                pdfs.get(2).ok_or("d2")?.clone(),
                pdfs.get(3).ok_or("d3")?.clone(),
            ],
        ),
    ])
}

fn user_node(id: &str, content: &str, atts: &[StoredAttachment]) -> NodeRecord {
    NodeRecord {
        id: id.to_owned(),
        thread_id: "t_media".to_owned(),
        parent_id: None,
        role: NodeRole::User,
        content: content.to_owned(),
        provider_meta_json: Some(json!({ "attachments": atts }).to_string()),
        created_at_ms: 0,
    }
}

#[tokio::test]
async fn cancelling_preupload_mid_batch_aborts_pending_and_keeps_completed_ephemeral_ids()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let mut atts = Vec::new();
    for label in ["fast_0", "fast_1", "slow_2", "slow_3"] {
        atts.push(store_attachment_bytes(
            dir.path(),
            format!("{label}.pdf"),
            "application/pdf".to_owned(),
            format!("%PDF-1.7 {label}").as_bytes(),
        )?);
    }
    let (fast_done, ready) = (Arc::new(AtomicUsize::new(0)), Arc::new(Notify::new()));
    let (fd, rd) = (Arc::clone(&fast_done), Arc::clone(&ready));
    let (base, srv) = spawn_http(move |req| {
        let (fd, rd) = (Arc::clone(&fd), Arc::clone(&rd));
        async move {
            let id = extract_name(&req).trim_end_matches(".pdf").to_owned();
            if id.starts_with("slow_") {
                tokio::time::sleep(Duration::from_secs(5)).await;
                return None;
            }
            if fd.fetch_add(1, Ordering::SeqCst) + 1 >= 2 {
                rd.notify_one();
            }
            Some(format!(
                r#"{{"file":{{"name":"files/{id}","uri":"https://example.test/files/{id}","state":"PROCESSING"}}}}"#
            ))
        }
    })
    .await?;

    let client = crate::providers::build_http_client()?;
    let tracker: EphemeralUploadTracker = Arc::new(std::sync::Mutex::new(Vec::new()));
    let ctx = DurablePreuploadCtx {
        client: &client,
        storage: None,
        provider_id: "p_gem",
        dialect: ProviderDialect::GoogleGemini,
        base: &base,
        api_key: "gem-test-key",
        data_dir: Some(dir.path()),
        store_server_state: false,
        allow_insecure_http: true,
        ephemeral_tracker: Some(&tracker),
    };
    let history = vec![user_node("n_cancel", "Cancel", &atts)];
    let tw = Arc::clone(&tracker);
    let started = Instant::now();
    let cancelled = tokio::select! {
        biased;
        () = async {
            ready.notified().await;
            for _ in 0..40 {
                if bistre_protocol::lock_or_recover(&tw, "ephemeral_tracker").len() >= 2 {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        } => true,
        _ = preupload_attachments_durable(&ctx, &history) => false,
    };
    srv.abort();

    assert!(cancelled && started.elapsed() < Duration::from_secs(1));
    let recorded_ids: HashSet<String> =
        bistre_protocol::lock_or_recover(&tracker, "ephemeral_tracker")
            .iter()
            .map(|(_, id)| id.clone())
            .collect();
    assert!(recorded_ids.contains("files/fast_0") && recorded_ids.contains("files/fast_1"));
    assert!(!recorded_ids.contains("files/slow_2") && !recorded_ids.contains("files/slow_3"));
    Ok(())
}

fn build_audio_batch_fixture(dir: &Path) -> Result<Vec<NodeRecord>, Box<dyn std::error::Error>> {
    let img = store_attachment_bytes(
        dir,
        "keep.png".to_owned(),
        "image/png".to_owned(),
        &[137_u8, 80, 78, 71, 13, 10, 26, 10],
    )?;
    let mut clips = Vec::new();
    for idx in 0..4_u8 {
        let wav = crate::media::pcm_audio::wrap_pcm16_as_wav(&vec![idx; 8_000], 16_000);
        clips.push(store_attachment_bytes(
            dir,
            format!("clip_{idx}.wav"),
            "audio/wav".to_owned(),
            &wav,
        )?);
    }
    let mut dup = clips.get(1).ok_or("c1")?.clone();
    dup.name = "clip_1_dup.wav".to_owned();
    Ok(vec![
        user_node(
            "n0",
            "T1",
            &[
                img,
                clips.first().ok_or("c0")?.clone(),
                clips.get(1).ok_or("c1")?.clone(),
            ],
        ),
        user_node(
            "n1",
            "T2",
            &[
                dup,
                clips.get(2).ok_or("c2")?.clone(),
                clips.get(3).ok_or("c3")?.clone(),
            ],
        ),
    ])
}

#[tokio::test]
async fn media_fallback_runs_audio_concurrently_dedups_and_preserves_order()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = bistre_storage::StorageHandle::open(dir.path().join("bistre.db"))?;
    let (count, inf, peak) = (
        Arc::new(AtomicUsize::new(0)),
        Arc::new(AtomicUsize::new(0)),
        Arc::new(AtomicUsize::new(0)),
    );
    let two_inflight = Arc::new(Notify::new());
    let (c, i, p, gate) = (
        Arc::clone(&count),
        Arc::clone(&inf),
        Arc::clone(&peak),
        Arc::clone(&two_inflight),
    );
    let (base, srv) = spawn_http(move |req| {
        let (c, i, p, gate) = (
            Arc::clone(&c),
            Arc::clone(&i),
            Arc::clone(&p),
            Arc::clone(&gate),
        );
        async move {
            let cur = i.fetch_add(1, Ordering::SeqCst) + 1;
            let seen_peak = p.fetch_max(cur, Ordering::SeqCst).max(cur);
            c.fetch_add(1, Ordering::SeqCst);
            if seen_peak >= 2 {
                gate.notify_waiters();
            } else if tokio::time::timeout(Duration::from_secs(5), gate.notified())
                .await
                .is_err()
            {
                tracing::debug!(
                    "audio concurrency barrier timed out waiting for second in-flight request"
                );
            }
            i.fetch_sub(1, Ordering::SeqCst);
            let name = extract_name(&req);
            Some(json!({ "text": format!("tr_{name}"), "usage": { "seconds": 2 } }).to_string())
        }
    })
    .await?;
    let mut stt_prof = provider(ProviderDialect::OpenAi, &base);
    stt_prof.default_model = "test-stt-model".to_owned();
    let mut history = build_audio_batch_fixture(dir.path())?;

    let client = crate::providers::build_http_client()?;
    let outcome = prepare_history_media_fallbacks(
        &storage,
        &client,
        dir.path(),
        ProviderDialect::Anthropic,
        "https://api.anthropic.com/v1",
        None,
        Some((&stt_prof, "sk-test")),
        &mut history,
    )
    .await;
    srv.abort();

    assert!((2..=4).contains(&peak.load(Ordering::SeqCst)));
    assert_eq!(count.load(Ordering::SeqCst), 4);
    assert_eq!(outcome.handled_hashes.len(), 4);
    assert_eq!(
        history.first().ok_or("n0")?.content,
        "T1\n\n[Audio transcript of clip_0.wav]\ntr_clip_0.wav\n\n[Audio transcript of clip_1.wav]\ntr_clip_1.wav"
    );
    assert_eq!(
        history.get(1).ok_or("n1")?.content,
        "T2\n\n[Audio transcript of clip_1_dup.wav]\ntr_clip_1.wav\n\n[Audio transcript of clip_2.wav]\ntr_clip_2.wav\n\n[Audio transcript of clip_3.wav]\ntr_clip_3.wav"
    );
    let kept = parse_node_attachments(history.first().ok_or("n0")?.provider_meta_json.as_deref());
    assert_eq!(kept.first().map(|a| a.name.as_str()), Some("keep.png"));
    Ok(())
}

#[cfg(unix)]
fn parse_ffmpeg_log(log_path: &Path) -> Result<(usize, usize), Box<dyn std::error::Error>> {
    let mut events = Vec::new();
    let mut starts = 0_usize;
    for line in std::fs::read_to_string(log_path)?.lines() {
        let mut p = line.split_whitespace();
        let kind = p.next().unwrap_or("");
        let ts = match p.nth(1).map(str::parse::<u64>) {
            Some(Ok(v)) => v,
            Some(Err(_)) | None => 0,
        };
        if kind == "START" {
            starts += 1;
            events.push((ts, 1_i32));
        } else if kind == "END" {
            events.push((ts, -1_i32));
        }
    }
    events.sort_by_key(|&(ts, d)| (ts, d));
    let (mut cur, mut peak) = (0_i32, 0_i32);
    for (_, d) in events {
        cur += d;
        peak = peak.max(cur);
    }
    Ok((starts, usize::try_from(peak.max(0)).unwrap_or(0)))
}

#[cfg(unix)]
async fn run_video_batch(
    history: &mut [NodeRecord],
    dir: &Path,
) -> Result<(usize, usize, usize), Box<dyn std::error::Error>> {
    use std::os::unix::fs::PermissionsExt as _;
    let storage = bistre_storage::StorageHandle::open(dir.join("bistre.db"))?;
    let mut settings = storage.load_settings()?;
    settings.provider_stateless_default = false;
    storage.save_settings(settings)?;
    let log_path = dir.join("ffmpeg.log");
    let script_path = dir.join("fake_ffmpeg.sh");
    let script = format!(
        "#!/bin/sh\nm=x; o=\nfor a in \"$@\"; do case \"$a\" in *frame_%02d.jpg) m=f; o=\"$(dirname \"$a\")/frame_01.jpg\";; *track.mp3) m=a; o=\"$a\";; esac; done\necho \"START $m $(date +%s%3N)\" >> \"{0}\"\nsleep 0.18\n[ \"$m\" = f ] && printf '\\377\\330\\377\\331f' > \"$o\" || printf 'ID3a' > \"$o\"\necho \"END $m $(date +%s%3N)\" >> \"{0}\"\n",
        log_path.display()
    );
    bistre_protocol::atomic_write_bytes(&script_path, script.as_bytes())?;
    let mut perms = std::fs::metadata(&script_path)?.permissions();
    perms.set_mode(0o755);
    std::fs::set_permissions(&script_path, perms)?;
    let _ff = override_ffmpeg_for_test(script_path).await;
    let client = crate::providers::build_http_client()?;
    let out = prepare_history_media_fallbacks(
        &storage,
        &client,
        dir,
        ProviderDialect::Anthropic,
        "https://api.anthropic.com/v1",
        None,
        None,
        history,
    )
    .await;
    let (runs, peak) = parse_ffmpeg_log(&log_path)?;
    Ok((runs, peak, out.handled_hashes.len()))
}

#[cfg(unix)]
#[tokio::test]
async fn try_video_fallback_overlaps_keyframes_and_audio_extraction()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let solo = store_attachment_bytes(
        dir.path(),
        "solo.mp4".to_owned(),
        "video/mp4".to_owned(),
        b"fake-mp4-solo",
    )?;
    let mut hist = vec![user_node("n_solo", "Watch", std::slice::from_ref(&solo))];
    let (runs, peak, handled) = run_video_batch(&mut hist, dir.path()).await?;
    assert_eq!(
        runs, 2,
        "solo video must run both keyframe and audio ffmpeg tasks"
    );
    assert_eq!(
        peak, 2,
        "keyframe and audio extraction must overlap concurrently"
    );
    assert_eq!(handled, 1, "solo video must be recorded as 1 handled hash");
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn media_fallback_bounds_ffmpeg_concurrency_dedups_videos_and_preserves_order()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let mut vids = Vec::new();
    for idx in 0..4_u8 {
        vids.push(store_attachment_bytes(
            dir.path(),
            format!("vid_{idx}.mp4"),
            "video/mp4".to_owned(),
            format!("fake-mp4-{idx}").as_bytes(),
        )?);
    }
    let mut dup = vids.get(1).ok_or("v1")?.clone();
    dup.name = "vid_1_dup.mp4".to_owned();
    let mut hist = vec![
        user_node(
            "nv0",
            "A",
            &[
                vids.first().ok_or("v0")?.clone(),
                vids.get(1).ok_or("v1")?.clone(),
            ],
        ),
        user_node(
            "nv1",
            "B",
            &[
                dup,
                vids.get(2).ok_or("v2")?.clone(),
                vids.get(3).ok_or("v3")?.clone(),
            ],
        ),
    ];
    let (runs, peak, handled) = run_video_batch(&mut hist, dir.path()).await?;
    assert_eq!(runs, 8, "4 unique videos must run 8 ffmpeg tasks total");
    assert_eq!(peak, 2, "ffmpeg concurrency must stay bounded at 2");
    assert_eq!(
        handled, 4,
        "duplicate video must be deduplicated across nodes"
    );

    let nv1 = hist.get(1).ok_or("nv1")?;
    let names: Vec<String> = parse_node_attachments(nv1.provider_meta_json.as_deref())
        .into_iter()
        .map(|a| a.name)
        .collect();
    assert_eq!(
        names,
        vec![
            "vid_1_dup.mp4_frame_01.jpg",
            "vid_2.mp4_frame_01.jpg",
            "vid_3.mp4_frame_01.jpg"
        ]
    );
    let p0 = nv1.content.find("vid_1_dup.mp4").ok_or("dup")?;
    let p1 = nv1.content.find("vid_2.mp4").ok_or("v2")?;
    let p2 = nv1.content.find("vid_3.mp4").ok_or("v3")?;
    assert!(p0 < p1 && p1 < p2);
    Ok(())
}
