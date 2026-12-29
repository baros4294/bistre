//! Unit tests for `attachments.rs`.

use super::*;
use bistre_protocol::{AttachmentInput, DiagnosticKey};
use serde_json::json;
use std::io::Write as _;

#[test]
fn extracts_docx_and_xlsx_text_without_mcp() -> Result<(), Box<dyn std::error::Error>> {
    let mut docx_buf = Vec::new();
    {
        let mut zw =
            crate::platform::mini_zip::MiniZipWriter::new(std::io::Cursor::new(&mut docx_buf));
        zw.start_file("word/document.xml", true)?;
        zw.write_all(
            br"<w:document><w:body><w:p><w:r><w:t>Hello &amp; welcome</w:t></w:r></w:p><w:p><w:r><w:t>Second line</w:t></w:r></w:p></w:body></w:document>",
        )?;
        zw.finish()?;
    }
    let docx_text = extract_office_text(&docx_buf, "docx").ok_or("docx extract failed")?;
    assert!(docx_text.contains("Hello & welcome"));
    assert!(docx_text.contains("Second line"));

    let mut xlsx_buf = Vec::new();
    {
        let mut zw =
            crate::platform::mini_zip::MiniZipWriter::new(std::io::Cursor::new(&mut xlsx_buf));
        zw.start_file("xl/sharedStrings.xml", true)?;
        zw.write_all(br"<sst><si><t>Quarter</t></si><si><t>Revenue</t></si></sst>")?;
        zw.start_file("xl/worksheets/sheet1.xml", true)?;
        zw.write_all(
            br#"<worksheet><sheetData><row><c t="s"><v>0</v></c><c t="s"><v>1</v></c></row><row><c><v>1</v></c><c><v>4200</v></c></row></sheetData></worksheet>"#,
        )?;
        zw.finish()?;
    }
    let xlsx_text = extract_office_text(&xlsx_buf, "xlsx").ok_or("xlsx extract failed")?;
    assert!(xlsx_text.contains("Quarter, Revenue"));
    assert!(xlsx_text.contains("1, 4200"));
    Ok(())
}

#[test]
fn encodes_multimodal_attachments_across_big_3() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let png_path = dir.path().join("sample.png");
    bistre_protocol::atomic_write_bytes(&png_path, &[137_u8, 80, 78, 71, 13, 10, 26, 10])?;
    let stored = ingest_attachment(
        dir.path(),
        &AttachmentInput {
            name: "sample.png".to_owned(),
            mime_type: String::new(),
            local_path: png_path.to_string_lossy().into_owned(),
        },
    )?;
    assert_eq!(stored.mime_type, "image/png");

    let node = bistre_protocol::NodeRecord {
        id: "n1".to_owned(),
        thread_id: "t1".to_owned(),
        parent_id: None,
        role: bistre_protocol::NodeRole::User,
        content: "Describe this".to_owned(),
        provider_meta_json: Some(json!({ "attachments": [stored] }).to_string()),
        created_at_ms: 0,
    };

    let oai = crate::wire_history::build_openai_responses_input_with_ctx(
        std::slice::from_ref(&node),
        Some(dir.path()),
        None,
    );
    assert_eq!(
        oai.first().and_then(|v| v.pointer("/content/0/type")),
        Some(&json!("input_image"))
    );

    let anth = crate::wire_history::build_anthropic_messages_with_ctx(
        std::slice::from_ref(&node),
        Some(dir.path()),
        None,
    );
    assert_eq!(
        anth.first().and_then(|v| v.pointer("/content/0/type")),
        Some(&json!("image"))
    );

    let gem = crate::wire_history::build_gemini_interactions_input_with_ctx(
        std::slice::from_ref(&node),
        Some(dir.path()),
        &HashMap::new(),
        None,
        0,
    );
    assert_eq!(
        gem.first().and_then(|v| v.pointer("/content/0/type")),
        Some(&json!("image"))
    );
    Ok(())
}

#[test]
fn multi_key_remote_cache_is_isolated_and_evictable() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let k_a = remote_file_cache_key(
        ProviderDialect::GoogleGemini,
        "https://example.test",
        "key-alpha",
        "hash123",
    );
    let k_b = remote_file_cache_key(
        ProviderDialect::GoogleGemini,
        "https://example.test",
        "key-beta",
        "hash123",
    );
    assert_ne!(
        k_a, k_b,
        "different API keys must never share cached remote URIs"
    );

    store_remote_cache(
        dir.path(),
        k_a.clone(),
        "https://files/a".to_owned(),
        60_000,
    );
    assert_eq!(
        lookup_remote_cache(dir.path(), &k_a).as_deref(),
        Some("https://files/a")
    );
    assert_eq!(lookup_remote_cache(dir.path(), &k_b), None);

    evict_remote_file_cache(
        Some(dir.path()),
        ProviderDialect::GoogleGemini,
        "https://example.test",
        "key-alpha",
    );
    assert_eq!(lookup_remote_cache(dir.path(), &k_a), None);
    Ok(())
}

#[tokio::test]
async fn gemini_upload_polls_processing_until_active_and_openai_uploads_file_id()
-> Result<(), Box<dyn std::error::Error>> {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    let dir = tempfile::tempdir()?;
    let pdf_path = dir.path().join("doc.pdf");
    bistre_protocol::atomic_write_bytes(&pdf_path, b"%PDF-1.7 test content")?;
    let stored = ingest_attachment(
        dir.path(),
        &AttachmentInput {
            name: "doc.pdf".to_owned(),
            mime_type: "application/pdf".to_owned(),
            local_path: pdf_path.to_string_lossy().into_owned(),
        },
    )?;

    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let polls = Arc::new(AtomicUsize::new(0));
    let polls_clone = Arc::clone(&polls);

    let srv = crate::task_spawn::spawn_erased(async move {
        for _ in 0..4 {
            let Ok((mut sock, _)) = listener.accept().await else {
                break;
            };
            let mut raw = Vec::new();
            let mut buf = [0_u8; 8192];
            let mut head_end = None;
            while head_end.is_none() {
                let Ok(n) = sock.read(&mut buf).await else {
                    break;
                };
                if n == 0 {
                    break;
                }
                raw.extend_from_slice(buf.get(..n).unwrap_or(&[]));
                head_end = raw.windows(4).position(|w| w == b"\r\n\r\n").map(|p| p + 4);
            }
            if let Some(end) = head_end {
                let content_len = String::from_utf8_lossy(raw.get(..end).unwrap_or(&[]))
                    .lines()
                    .skip(1)
                    .find_map(|line| {
                        let (k, v) = line.split_once(':')?;
                        k.trim()
                            .eq_ignore_ascii_case("content-length")
                            .then(|| match v.trim().parse::<usize>() {
                                Ok(n) => Some(n),
                                Err(_) => None,
                            })
                            .flatten()
                    })
                    .unwrap_or(0);
                while raw.len() < end + content_len {
                    let Ok(n) = sock.read(&mut buf).await else {
                        break;
                    };
                    if n == 0 {
                        break;
                    }
                    raw.extend_from_slice(buf.get(..n).unwrap_or(&[]));
                }
            }
            let req = String::from_utf8_lossy(&raw);
            let body = if req.starts_with("POST /upload/v1beta/files") {
                r#"{"file":{"name":"files/abc123","uri":"https://example.test/files/abc123","state":"PROCESSING"}}"#
                    .to_owned()
            } else if req.starts_with("GET /v1beta/files/abc123") {
                let count = polls_clone.fetch_add(1, Ordering::SeqCst);
                if count == 0 {
                    r#"{"name":"files/abc123","state":"PROCESSING"}"#.to_owned()
                } else {
                    r#"{"name":"files/abc123","state":"ACTIVE"}"#.to_owned()
                }
            } else if req.starts_with("POST /files") {
                r#"{"id":"file-openai-999"}"#.to_owned()
            } else {
                "{}".to_owned()
            };
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            if sock.write_all(resp.as_bytes()).await.is_err() {
                break;
            }
        }
    });

    let client = crate::providers::build_http_client()?;
    let base = format!("http://{addr}");
    let uri = gemini_upload_file(&client, &base, "gem-key", dir.path(), &stored).await;
    assert_eq!(uri.as_deref(), Some("https://example.test/files/abc123"));
    assert!(polls.load(Ordering::SeqCst) >= 2, "must poll until ACTIVE");

    let oai_id = upload_provider_file_api(
        &client,
        ProviderDialect::OpenAi,
        &base,
        "oai-key",
        dir.path(),
        &stored,
        false,
    )
    .await;
    assert_eq!(oai_id.as_deref(), Some("file-openai-999"));
    srv.abort();
    Ok(())
}

fn build_minimal_pdf(streams: &[(&str, &[u8])], trailer_extra: &str) -> Vec<u8> {
    let mut out = b"%PDF-1.4\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n\
2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n\
3 0 obj\n<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>\nendobj\n"
        .to_vec();
    for (idx, (extra_dict, body)) in streams.iter().enumerate() {
        let obj_num = idx + 4;
        let hdr = format!(
            "{obj_num} 0 obj\n<< /Length {} {extra_dict} >>\nstream\n",
            body.len()
        );
        out.extend_from_slice(hdr.as_bytes());
        out.extend_from_slice(body);
        out.extend_from_slice(b"\nendstream\nendobj\n");
    }
    let trailer = format!("trailer\n<< /Root 1 0 R {trailer_extra} >>\n%%EOF\n");
    out.extend_from_slice(trailer.as_bytes());
    out
}

fn zlib_compress_via_zip(payload: &[u8]) -> Result<Vec<u8>, Box<dyn std::error::Error>> {
    let mut enc = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::default());
    enc.write_all(payload)?;
    Ok(enc.finish()?)
}

async fn read_http_request_head(
    sock: &mut tokio::net::TcpStream,
) -> Result<String, Box<dyn std::error::Error>> {
    use tokio::io::AsyncReadExt as _;
    let mut head = Vec::new();
    let mut chunk = [0_u8; 8192];
    let mut header_end = None;
    while header_end.is_none() {
        let n = sock.read(&mut chunk).await?;
        if n == 0 {
            break;
        }
        head.extend_from_slice(chunk.get(..n).unwrap_or(&[]));
        header_end = head
            .windows(4)
            .position(|w| w == b"\r\n\r\n")
            .map(|p| p + 4);
    }
    let end = header_end.unwrap_or(head.len());
    let head_str = String::from_utf8_lossy(head.get(..end).unwrap_or(&head)).into_owned();
    let content_len: usize = head_str
        .lines()
        .find_map(|line| {
            let (k, v) = line.split_once(':')?;
            k.eq_ignore_ascii_case("content-length")
                .then(|| v.trim().parse::<usize>())
        })
        .and_then(|r| match r {
            Ok(n) => Some(n),
            Err(_) => None,
        })
        .unwrap_or(0);
    let mut remaining = content_len.saturating_sub(head.len().saturating_sub(end));
    while remaining > 0 {
        let n = sock.read(&mut chunk).await?;
        if n == 0 {
            break;
        }
        remaining = remaining.saturating_sub(n);
    }
    Ok(head_str)
}

#[test]
fn extracts_pdf_literal_tj_hex_and_tounicode_cmap() -> Result<(), Box<dyn std::error::Error>> {
    let cmap =
        b"/CIDInit begincmap\n2 beginbfchar\n<0001> <005A>\n<0002> <65E5>\nendbfchar\nendcmap";
    let content = b"BT /F1 12 Tf 72 720 Td (Hello \\(PDF\\) \\101) Tj \
[(Alpha) -180 (Beta)] TJ (Next line) ' <00010002> Tj ET";
    let pdf = build_minimal_pdf(&[("", content), ("", cmap)], "");
    let extracted = extract_pdf_text(&pdf)?;
    assert!(extracted.contains("Hello (PDF) A"), "{extracted}");
    assert!(extracted.contains("Alpha Beta"), "{extracted}");
    assert!(extracted.contains("Next line"), "{extracted}");
    assert!(extracted.contains("Z\u{65E5}"), "{extracted}");
    Ok(())
}

#[test]
fn extracts_flate_compressed_pdf_and_wires_text_fallback() -> Result<(), Box<dyn std::error::Error>>
{
    let dir = tempfile::tempdir()?;
    let stream = b"BT /F1 12 Tf (Flate stream OK) Tj 0 -14 Td [(Item) -200 (One)] TJ ET";
    let compressed = zlib_compress_via_zip(stream)?;
    let pdf = build_minimal_pdf(&[("/Filter /FlateDecode", &compressed)], "");
    let extracted = extract_pdf_text(&pdf)?;
    assert!(extracted.contains("Flate stream OK"), "{extracted}");
    assert!(extracted.contains("Item One"), "{extracted}");

    let stored = store_attachment_bytes(
        dir.path(),
        "report.pdf".to_owned(),
        "application/pdf".to_owned(),
        &pdf,
    )?;
    let block = read_attachment_as_text_block(dir.path(), &stored)
        .ok_or("expected PDF text fallback block")?;
    assert!(block.contains("[Attached document: report.pdf (application/pdf)]"));
    assert!(block.contains("Flate stream OK"));

    let node = bistre_protocol::NodeRecord {
        id: "n_pdf".to_owned(),
        thread_id: "t_pdf".to_owned(),
        parent_id: None,
        role: bistre_protocol::NodeRole::User,
        content: "Summarize".to_owned(),
        provider_meta_json: Some(json!({ "attachments": [stored] }).to_string()),
        created_at_ms: 0,
    };
    let mut refs = HashMap::new();
    refs.insert(stored.blake3_hex.clone(), "file_remote_pdf".to_owned());
    let fallbacks = extract_input_file_fallbacks(dir.path(), &[node], &refs);
    assert!(
        fallbacks
            .get("report.pdf")
            .is_some_and(|s| s.contains("Item One"))
    );
    assert!(
        fallbacks
            .get("file_remote_pdf")
            .is_some_and(|s| s.contains("Flate stream OK"))
    );
    Ok(())
}

#[test]
fn rejects_encrypted_corrupt_and_truncated_pdfs_with_typed_errors()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let bad_hdr = extract_pdf_text(b"not a pdf")
        .err()
        .ok_or("expected header err")?;
    assert_eq!(bad_hdr.key, DiagnosticKey::InvalidInput);
    assert_eq!(bad_hdr.detail_code.as_deref(), Some("pdf_invalid_header"));

    let truncated = extract_pdf_text(b"%PDF-1.7\n1 0 obj\n<< >>\nstream\nBT (Hi) Tj ET")
        .err()
        .ok_or("expected truncated err")?;
    assert_eq!(truncated.detail_code.as_deref(), Some("pdf_truncated"));

    let encrypted_pdf = build_minimal_pdf(&[("", b"BT (Secret) Tj ET")], "/Encrypt 9 0 R");
    let enc_err = extract_pdf_text(&encrypted_pdf)
        .err()
        .ok_or("expected encrypt err")?;
    assert_eq!(enc_err.key, DiagnosticKey::InvalidInput);
    assert_eq!(enc_err.detail_code.as_deref(), Some("pdf_encrypted"));

    let stored_enc = store_attachment_bytes(
        dir.path(),
        "locked.pdf".to_owned(),
        "application/pdf".to_owned(),
        &encrypted_pdf,
    )?;
    assert_eq!(read_attachment_as_text_block(dir.path(), &stored_enc), None);

    let corrupt_pdf = build_minimal_pdf(
        &[(
            "/Filter /FlateDecode",
            &[0x78, 0x9c, 0xff, 0xff, 0xff, 0xff],
        )],
        "",
    );
    let cor_err = extract_pdf_text(&corrupt_pdf)
        .err()
        .ok_or("expected corrupt err")?;
    assert_eq!(cor_err.key, DiagnosticKey::InvalidInput);
    assert_eq!(cor_err.detail_code.as_deref(), Some("pdf_corrupt_stream"));
    Ok(())
}

#[test]
fn anthropic_inline_image_cap_enforces_5mb_base64_and_raw_ceilings()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    assert_eq!(ANTHROPIC_MAX_INLINE_IMAGE_BASE64_BYTES, 5 * 1024 * 1024);
    assert_eq!(ANTHROPIC_MAX_INLINE_IMAGE_BYTES, 3_932_160);

    let at_cap = store_attachment_bytes(
        dir.path(),
        "at_cap.png".to_owned(),
        "image/png".to_owned(),
        &vec![0x42_u8; ANTHROPIC_MAX_INLINE_IMAGE_BYTES],
    )?;
    let ok_b64 =
        read_attachment_base64_for_dialect(dir.path(), &at_cap, ProviderDialect::Anthropic)?;
    assert_eq!(ok_b64.len(), ANTHROPIC_MAX_INLINE_IMAGE_BASE64_BYTES);

    let over_b64 = store_attachment_bytes(
        dir.path(),
        "over_b64.png".to_owned(),
        "image/png".to_owned(),
        &vec![0x43_u8; ANTHROPIC_MAX_INLINE_IMAGE_BYTES + 1],
    )?;
    let err_b64 =
        read_attachment_base64_for_dialect(dir.path(), &over_b64, ProviderDialect::Anthropic)
            .err()
            .ok_or("expected base64 cap error")?;
    assert_eq!(err_b64.key, DiagnosticKey::AttachmentNotSent);
    assert_eq!(
        err_b64.detail_code.as_deref(),
        Some("anthropic_inline_image_exceeds_5mb")
    );
    assert!(
        read_attachment_base64_for_dialect(dir.path(), &over_b64, ProviderDialect::OpenAi).is_ok()
    );

    let over_raw = store_attachment_bytes(
        dir.path(),
        "over_5mb.png".to_owned(),
        "image/png".to_owned(),
        &vec![0x44_u8; 5 * 1024 * 1024 + 64],
    )?;
    let err_raw =
        read_attachment_base64_for_dialect(dir.path(), &over_raw, ProviderDialect::Anthropic)
            .err()
            .ok_or("expected >5 MiB raw cap error")?;
    assert_eq!(
        err_raw.detail_code.as_deref(),
        Some("anthropic_inline_image_exceeds_5mb")
    );

    let node = bistre_protocol::NodeRecord {
        id: "n_img".to_owned(),
        thread_id: "t_img".to_owned(),
        parent_id: None,
        role: bistre_protocol::NodeRole::User,
        content: "Inspect".to_owned(),
        provider_meta_json: Some(
            json!({ "attachments": [at_cap, over_b64, over_raw] }).to_string(),
        ),
        created_at_ms: 0,
    };
    let unsent = unsent_attachment_names_for_target(
        dir.path(),
        &[node],
        &HashMap::new(),
        ProviderDialect::Anthropic,
        false,
        None,
    );
    assert_eq!(
        unsent,
        vec!["over_b64.png".to_owned(), "over_5mb.png".to_owned()]
    );
    Ok(())
}

async fn spawn_anthropic_files_mock(
    responses: Vec<(&'static str, &'static str)>,
) -> Result<
    (
        String,
        std::sync::Arc<std::sync::atomic::AtomicUsize>,
        tokio::task::JoinHandle<()>,
    ),
    Box<dyn std::error::Error>,
> {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::io::AsyncWriteExt as _;
    use tokio::net::TcpListener;

    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let base = format!("http://{}", listener.local_addr()?);
    let uploads = Arc::new(AtomicUsize::new(0));
    let uploads_srv = Arc::clone(&uploads);
    let handle = crate::task_spawn::spawn_erased(async move {
        for (status, body) in responses {
            let Ok((mut sock, _)) = listener.accept().await else {
                break;
            };
            let Ok(head) = read_http_request_head(&mut sock).await else {
                break;
            };
            if head.starts_with("POST /files")
                && head.to_ascii_lowercase().contains("files-api-2025-04-14")
            {
                let _prev = uploads_srv.fetch_add(1, Ordering::SeqCst);
            }
            let resp = format!(
                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            if sock.write_all(resp.as_bytes()).await.is_err() {
                break;
            }
        }
    });
    Ok((base, uploads, handle))
}

#[tokio::test]
async fn preupload_routes_oversized_anthropic_image_to_files_api()
-> Result<(), Box<dyn std::error::Error>> {
    use std::sync::atomic::Ordering;

    let dir = tempfile::tempdir()?;
    let small = store_attachment_bytes(
        dir.path(),
        "small.png".to_owned(),
        "image/png".to_owned(),
        &vec![0x11_u8; 1024],
    )?;
    let large = store_attachment_bytes(
        dir.path(),
        "large.png".to_owned(),
        "image/png".to_owned(),
        &vec![0x22_u8; 4 * 1024 * 1024],
    )?;
    let (base, uploads, srv) =
        spawn_anthropic_files_mock(vec![("200 OK", r#"{"id":"file_anth_img_1"}"#)]).await?;
    let client = crate::providers::build_http_client()?;
    let node = bistre_protocol::NodeRecord {
        id: "n_anth".to_owned(),
        thread_id: "t_anth".to_owned(),
        parent_id: None,
        role: bistre_protocol::NodeRole::User,
        content: "Compare".to_owned(),
        provider_meta_json: Some(
            json!({ "attachments": [small.clone(), large.clone()] }).to_string(),
        ),
        created_at_ms: 0,
    };
    let pre = preupload_attachments_for_dialect(
        &client,
        ProviderDialect::Anthropic,
        &base,
        "anth-key",
        Some(dir.path()),
        &[node],
        false,
    )
    .await;
    assert_eq!(
        pre.refs.get(&large.blake3_hex).map(String::as_str),
        Some("file_anth_img_1")
    );
    assert!(!pre.refs.contains_key(&small.blake3_hex));
    assert_eq!(
        pre.ephemeral_ids,
        vec![(ProviderDialect::Anthropic, "file_anth_img_1".to_owned())]
    );
    assert_eq!(uploads.load(Ordering::SeqCst), 1);
    srv.abort();
    Ok(())
}

#[tokio::test]
async fn prepare_anthropic_image_delivery_enforces_zdr_and_fail_closed()
-> Result<(), Box<dyn std::error::Error>> {
    use std::sync::atomic::Ordering;

    let dir = tempfile::tempdir()?;
    let small = store_attachment_bytes(
        dir.path(),
        "small.png".to_owned(),
        "image/png".to_owned(),
        &vec![0x11_u8; 1024],
    )?;
    let large = store_attachment_bytes(
        dir.path(),
        "large.png".to_owned(),
        "image/png".to_owned(),
        &vec![0x22_u8; 4 * 1024 * 1024],
    )?;
    let (base, uploads, srv) = spawn_anthropic_files_mock(vec![
        ("200 OK", r#"{"id":"file_anth_img_2"}"#),
        ("500 Internal Server Error", r#"{"error":"unavailable"}"#),
    ])
    .await?;
    let client = crate::providers::build_http_client()?;

    let inline =
        prepare_anthropic_image_delivery(&client, &base, "anth-key", dir.path(), &small, None)
            .await?;
    assert!(matches!(inline, AnthropicImageDelivery::InlineBase64(_)));

    let zdr_err =
        prepare_anthropic_image_delivery(&client, &base, "anth-key", dir.path(), &large, None)
            .await
            .err()
            .ok_or("expected fail-closed ZDR error")?;
    assert_eq!(zdr_err.key, DiagnosticKey::AttachmentNotSent);
    assert_eq!(
        zdr_err.detail_code.as_deref(),
        Some("anthropic_inline_image_exceeds_5mb")
    );
    assert_eq!(uploads.load(Ordering::SeqCst), 0);

    let uploaded = prepare_anthropic_image_delivery(
        &client,
        &base,
        "anth-key",
        dir.path(),
        &large,
        Some(false),
    )
    .await?;
    assert_eq!(
        uploaded,
        AnthropicImageDelivery::RemoteFileId("file_anth_img_2".to_owned())
    );

    let fail_err = prepare_anthropic_image_delivery(
        &client,
        &base,
        "anth-key",
        dir.path(),
        &large,
        Some(false),
    )
    .await
    .err()
    .ok_or("expected fail-closed upload error")?;
    assert_eq!(
        fail_err.detail_code.as_deref(),
        Some("anthropic_inline_image_exceeds_5mb")
    );
    assert_eq!(uploads.load(Ordering::SeqCst), 2);
    srv.abort();
    Ok(())
}

#[tokio::test]
async fn preupload_runs_concurrently_deduplicates_and_preserves_ephemeral_order()
-> Result<(), Box<dyn std::error::Error>> {
    use std::sync::atomic::Ordering;
    use std::time::{Duration, Instant};

    let dir = tempfile::tempdir()?;
    let history = crate::tests::media_pipeline_tests::build_preupload_batch_fixture(dir.path())?;
    let (base, stats, srv) =
        crate::tests::media_pipeline_tests::spawn_concurrent_gemini_mock(Duration::from_millis(80))
            .await?;
    let client = crate::providers::build_http_client()?;
    let started = Instant::now();
    let pre = preupload_attachments_for_dialect(
        &client,
        ProviderDialect::GoogleGemini,
        &base,
        "gem-key",
        Some(dir.path()),
        &history,
        false,
    )
    .await;
    let elapsed = started.elapsed();
    srv.abort();

    assert!((2..=4).contains(&stats.peak.load(Ordering::SeqCst)));
    assert_eq!(stats.count.load(Ordering::SeqCst), 4);
    assert!(elapsed < Duration::from_millis(750), "took {elapsed:?}");
    let names: Vec<&str> = pre.ephemeral_ids.iter().map(|(_, n)| n.as_str()).collect();
    assert_eq!(
        names,
        vec!["files/doc_0", "files/doc_1", "files/doc_2", "files/doc_3"]
    );
    Ok(())
}

#[test]
fn current_thread_remote_cache_read_write_and_evict_offload_without_starving_worker()
-> Result<(), Box<dyn std::error::Error>> {
    use crate::off_worker::test_util::{
        assert_future_runs_on_blocking_pool, run_with_single_blocking_thread,
    };

    run_with_single_blocking_thread(|| async {
        let dir = tempfile::tempdir()?;
        let key = remote_file_cache_key(
            ProviderDialect::GoogleGemini,
            "https://example.test",
            "key-offload",
            "hash-offload",
        );

        assert_future_runs_on_blocking_pool(store_remote_cache_async(
            dir.path(),
            key.clone(),
            "https://files/offload".to_owned(),
            60_000,
        ))
        .await?;
        let found =
            assert_future_runs_on_blocking_pool(lookup_remote_cache_async(dir.path(), &key))
                .await?;
        assert_future_runs_on_blocking_pool(evict_remote_file_cache_async(
            Some(dir.path()),
            ProviderDialect::GoogleGemini,
            "https://example.test",
            "key-offload",
        ))
        .await?;
        let after_evict =
            assert_future_runs_on_blocking_pool(lookup_remote_cache_async(dir.path(), &key))
                .await?;

        assert_eq!(found.as_deref(), Some("https://files/offload"));
        assert_eq!(after_evict, None);
        Ok(())
    })
}

#[test]
fn office_text_rejects_corrupt_zip_and_oversized_part() -> Result<(), Box<dyn std::error::Error>> {
    assert_eq!(extract_office_text(b"not a zip archive", "docx"), None);
    assert_eq!(extract_office_text(b"", "xlsx"), None);
    assert_eq!(extract_office_text(b"PK\x03\x04truncated", "pptx"), None);

    // Deflate a >2 MiB XML payload (exceeds MAX_OFFICE_PART_BYTES) and verify fail-closed skip.
    let huge_xml = format!("<w:p>{}</w:p>", "A".repeat(2 * 1024 * 1024 + 128));
    let mut buf = Vec::new();
    {
        let mut zw = crate::platform::mini_zip::MiniZipWriter::new(std::io::Cursor::new(&mut buf));
        zw.start_file("word/document.xml", true)?;
        zw.write_all(huge_xml.as_bytes())?;
        zw.finish()?;
    }
    assert_eq!(extract_office_text(&buf, "docx"), None);
    Ok(())
}

#[test]
fn pdf_text_bounds_oversized_literal_and_ignores_oversized_cmap_entries()
-> Result<(), Box<dyn std::error::Error>> {
    let huge_src = "AA".repeat(32);
    let huge_dst = "0041".repeat(40);
    let big_literal = "B".repeat(300 * 1024);
    let pdf = format!(
        "%PDF-1.7\n1 0 obj\n<< >>\nstream\nbegincmap\nbeginbfchar\n<{huge_src}> <{huge_dst}>\n<01> <005A>\nendbfchar\nendcmap\nendstream\n2 0 obj\n<< >>\nstream\nBT ({big_literal}) Tj <01> Tj ET\nendstream\n%%EOF"
    );
    let extracted = extract_pdf_text(pdf.as_bytes())?;
    assert!(extracted.len() <= MAX_EXTRACTED_TEXT_BYTES + 64);
    assert!(extracted.starts_with("BBBB"));
    Ok(())
}
