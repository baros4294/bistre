//! Isolated integration test binary with a counting `#[global_allocator]` verifying Office
//! ZIP/XML extraction heap and output bounds (`D2-01`).

use std::alloc::{GlobalAlloc, Layout, System};
use std::io::Write as _;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};

use bistre_core::attachments::{MAX_EXTRACTED_TEXT_BYTES, extract_office_text};
use bistre_protocol::lock_or_recover;

const PEAK_HEAP_CAP_BYTES: usize = 32 * 1024 * 1024;
const EXTRACTED_OUTPUT_CAP_BYTES: usize = MAX_EXTRACTED_TEXT_BYTES + 64;

struct CountingAlloc;

static LIVE_BYTES: AtomicUsize = AtomicUsize::new(0);
static PEAK_BYTES: AtomicUsize = AtomicUsize::new(0);
static ALLOC_CALLS: AtomicUsize = AtomicUsize::new(0);
static ALLOC_LOCK: Mutex<()> = Mutex::new(());

fn record_alloc(size: usize) {
    ALLOC_CALLS.fetch_add(1, Ordering::Relaxed);
    let live = LIVE_BYTES
        .fetch_add(size, Ordering::Relaxed)
        .saturating_add(size);
    let _prev = PEAK_BYTES.fetch_max(live, Ordering::Relaxed);
}

fn record_dealloc(size: usize) {
    let _prev = LIVE_BYTES.fetch_sub(size, Ordering::Relaxed);
}

#[expect(
    unsafe_code,
    reason = "Isolated integration-test counting allocator for Harness #1 heap-cap verification."
)]
// SAFETY: delegates every allocation/deallocation/reallocation straight to `std::alloc::System`
// while maintaining atomic live/peak byte counters without allocating inside the allocator.
unsafe impl GlobalAlloc for CountingAlloc {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        // SAFETY: forwarded directly to `System::alloc` with the caller's validated `layout`.
        let ptr = unsafe { System.alloc(layout) };
        if !ptr.is_null() {
            record_alloc(layout.size());
        }
        ptr
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        record_dealloc(layout.size());
        // SAFETY: `ptr` and `layout` match the prior `System::alloc` / `realloc` contract.
        unsafe { System.dealloc(ptr, layout) };
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        // SAFETY: forwarded directly to `System::realloc` with the caller's contract.
        let next = unsafe { System.realloc(ptr, layout, new_size) };
        if !next.is_null() {
            if new_size >= layout.size() {
                record_alloc(new_size - layout.size());
            } else {
                record_dealloc(layout.size() - new_size);
            }
        }
        next
    }
}

#[global_allocator]
static GLOBAL: CountingAlloc = CountingAlloc;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn measure_peak_delta<F, R>(f: F) -> (R, usize)
where
    F: FnOnce() -> R,
{
    let (res, peak, _calls) = measure_allocs(f);
    (res, peak)
}

fn measure_allocs<F, R>(f: F) -> (R, usize, usize)
where
    F: FnOnce() -> R,
{
    let _guard = lock_or_recover(&ALLOC_LOCK, "alloc_harness_lock");
    let baseline = LIVE_BYTES.load(Ordering::SeqCst);
    let calls_before = ALLOC_CALLS.load(Ordering::SeqCst);
    PEAK_BYTES.store(baseline, Ordering::SeqCst);
    let result = f();
    let peak = PEAK_BYTES.load(Ordering::SeqCst);
    let calls_after = ALLOC_CALLS.load(Ordering::SeqCst);
    (
        result,
        peak.saturating_sub(baseline),
        calls_after.saturating_sub(calls_before),
    )
}

fn build_xlsx_zip(
    shared_strings_xml: Option<&str>,
    sheets: &[(&str, &str)],
) -> Result<Vec<u8>, Box<dyn std::error::Error>> {
    let mut writer = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    let opts = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Deflated);
    if let Some(shared) = shared_strings_xml {
        writer.start_file("xl/sharedStrings.xml", opts)?;
        writer.write_all(shared.as_bytes())?;
    }
    for (name, xml) in sheets {
        writer.start_file(*name, opts)?;
        writer.write_all(xml.as_bytes())?;
    }
    Ok(writer.finish()?.into_inner())
}

#[test]
fn valid_xlsx_corpus_extracts_cells_within_heap_and_output_caps() -> TestResult {
    let shared = "<sst><si><t>Revenue</t></si><si><t>Q1 &amp; Q2</t></si></sst>";
    let sheet1 = r#"<worksheet><sheetData><row><c t="s"><v>0</v></c><c t="s"><v>1</v></c><c><v>4200</v></c></row></sheetData></worksheet>"#;
    let sheet2 = r#"<worksheet><sheetData><row><c t="inlineStr"><is><t>Notes</t></is></c></row></sheetData></worksheet>"#;
    let zip_bytes = build_xlsx_zip(
        Some(shared),
        &[
            ("xl/worksheets/sheet1.xml", sheet1),
            ("xl/worksheets/sheet2.xml", sheet2),
        ],
    )?;

    let (extracted, peak_delta) = measure_peak_delta(|| extract_office_text(&zip_bytes, "xlsx"));
    let text = extracted.ok_or("expected extracted xlsx text")?;
    assert!(text.contains("Revenue, Q1 & Q2, 4200"), "{text}");
    assert!(text.contains("Notes"), "{text}");
    assert!(text.len() <= EXTRACTED_OUTPUT_CAP_BYTES);
    assert!(peak_delta < PEAK_HEAP_CAP_BYTES, "peak={peak_delta}");
    Ok(())
}

#[test]
fn xlsx_shared_strings_expansion_bomb_stays_under_heap_and_output_caps() -> TestResult {
    let payload = "B".repeat(48 * 1024);
    let shared = format!("<sst><si><t>{payload}</t></si></sst>");
    let mut sheet = String::from("<worksheet><sheetData>");
    for _ in 0..500 {
        sheet.push_str("<row>");
        for _ in 0..20 {
            sheet.push_str(r#"<c t="s"><v>0</v></c>"#);
        }
        sheet.push_str("</row>");
    }
    sheet.push_str("</sheetData></worksheet>");
    let zip_bytes = build_xlsx_zip(Some(&shared), &[("xl/worksheets/sheet1.xml", &sheet)])?;
    assert!(
        zip_bytes.len() < 32 * 1024,
        "compressed bomb should be compact, got {} bytes",
        zip_bytes.len()
    );

    let (extracted, peak_delta) = measure_peak_delta(|| extract_office_text(&zip_bytes, "xlsx"));
    let text = extracted.ok_or("expected truncated output")?;
    assert!(
        text.len() <= EXTRACTED_OUTPUT_CAP_BYTES,
        "output len {} exceeded cap {EXTRACTED_OUTPUT_CAP_BYTES}",
        text.len()
    );
    assert!(text.ends_with("[...truncated...]"));
    assert!(
        peak_delta < PEAK_HEAP_CAP_BYTES,
        "peak live heap delta {peak_delta} exceeded 32 MiB"
    );
    Ok(())
}

#[test]
fn xlsx_massive_shared_strings_table_and_deep_xml_stay_bounded() -> TestResult {
    let mut shared = String::from("<sst>");
    for i in 0..20_000_u32 {
        shared.push_str("<si><t>entry_");
        shared.push_str(&i.to_string());
        shared.push_str("_payload_text</t></si>");
    }
    shared.push_str("</sst>");

    let mut deep_sheet = String::from("<worksheet><sheetData><row><c>");
    for _ in 0..2_000 {
        deep_sheet.push_str("<x>");
    }
    deep_sheet.push_str("deep_leaf");
    for _ in 0..2_000 {
        deep_sheet.push_str("</x>");
    }
    deep_sheet.push_str("</c></row></sheetData></worksheet>");
    let zip_bytes = build_xlsx_zip(Some(&shared), &[("xl/worksheets/sheet1.xml", &deep_sheet)])?;

    let (extracted, peak_delta) = measure_peak_delta(|| extract_office_text(&zip_bytes, "xlsx"));
    let text = extracted.ok_or("expected extracted deep xml")?;
    assert!(text.contains("deep_leaf"));
    assert!(text.len() <= EXTRACTED_OUTPUT_CAP_BYTES);
    assert!(peak_delta < PEAK_HEAP_CAP_BYTES, "peak={peak_delta}");
    Ok(())
}

proptest::proptest! {
    #![proptest_config(proptest::test_runner::Config {
        cases: 24,
        rng_seed: proptest::test_runner::RngSeed::Fixed(0x0FF1_CE01),
        failure_persistence: None,
        ..proptest::test_runner::Config::default()
    })]

    #[test]
    fn synthetic_xlsx_expansion_bombs_stay_under_heap_and_output_caps(
        cell_len in 64_usize..=16_384,
        repeat_cells in 1_usize..=1_024,
        sheet_count in 1_usize..=3,
    ) {
        let token = "X".repeat(cell_len);
        let shared = format!("<sst><si><t>{token}</t></si></sst>");
        let mut sheet_xml = String::from("<worksheet><sheetData><row>");
        for _ in 0..repeat_cells {
            sheet_xml.push_str(r#"<c t="s"><v>0</v></c>"#);
        }
        sheet_xml.push_str("</row></sheetData></worksheet>");
        let names: Vec<String> = (1..=sheet_count)
            .map(|i| format!("xl/worksheets/sheet{i}.xml"))
            .collect();
        let pairs: Vec<(&str, &str)> = names.iter().map(|n| (n.as_str(), sheet_xml.as_str())).collect();
        let Ok(zip_bytes) = build_xlsx_zip(Some(&shared), &pairs) else {
            return Err(proptest::test_runner::TestCaseError::fail("zip build failed"));
        };
        let (extracted, peak_delta) = measure_peak_delta(|| extract_office_text(&zip_bytes, "xlsx"));
        if let Some(text) = extracted {
            proptest::prop_assert!(text.len() <= EXTRACTED_OUTPUT_CAP_BYTES);
        }
        proptest::prop_assert!(peak_delta < PEAK_HEAP_CAP_BYTES);
    }
}

#[test]
fn boot_snapshot_and_node_projection_stay_within_heap_alloc_and_wire_ceilings() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine =
        bistre_core::InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
    let hidden_meta = serde_json::json!({
        "model_id": "test-chat-model",
        "input_tokens": 120,
        "output_tokens": 45,
        "interrupted": false,
        "truncated": false,
        "reasoning_blocks": [{"kind": "plain_reasoning", "text": "r".repeat(2048)}],
        "server_state": {"response_id": "resp_12345"},
        "grounding": {"v": 1, "sources": []},
    })
    .to_string();

    let mut nodes = Vec::with_capacity(300);
    let mut prev: Option<String> = None;
    for i in 0..300_u32 {
        let oid = format!("seed-n-{i:04}");
        let role = if i % 2 == 0 {
            bistre_protocol::NodeRole::User
        } else {
            bistre_protocol::NodeRole::Assistant
        };
        nodes.push(bistre_storage::ImportedNodeInput {
            old_id: oid.clone(),
            parent_old_id: prev,
            role,
            content: format!("Message #{i}: sepia archive body payload for snapshot ceiling."),
            provider_meta_json: Some(hidden_meta.clone()),
        });
        prev = Some(oid);
    }
    engine
        .storage()
        .import_threads_atomic(vec![bistre_storage::ImportedThreadInput {
            title: "Alloc Ceiling Folio".to_owned(),
            mode: bistre_protocol::ThreadMode::Act,
            topic: "general".to_owned(),
            is_pinned: true,
            active_head_old_id: prev,
            nodes,
        }])?;

    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    let (snap_res, boot_peak, boot_allocs) =
        measure_allocs(|| rt.block_on(engine.boot_snapshot(300)));
    let snap = snap_res?;

    // Strict laziness invariant: engine open + boot_snapshot never initializes `tiktoken` CORE_BPE.
    assert!(!bistre_core::tokenizer_is_initialized());
    assert_eq!(snap.active_nodes.len(), 300);
    assert!(!snap.active_has_earlier_nodes);
    assert!(boot_peak < 16 * 1024 * 1024, "boot_peak={boot_peak}");
    assert!(boot_allocs < 60_000, "boot_allocs={boot_allocs}");

    let wire_bytes = serde_json::to_vec(&snap)?.len();
    assert!(wire_bytes < 2 * 1024 * 1024, "wire_bytes={wire_bytes}");

    let (proj, proj_peak, proj_allocs) =
        measure_allocs(|| bistre_protocol::project_node_meta_single_pass(Some(&hidden_meta)));
    let slim = proj.slim_meta_json.ok_or("missing slim meta")?;
    assert!(slim.len() * 2 < hidden_meta.len(), "slim={}", slim.len());
    assert!(proj_peak < 64 * 1024, "proj_peak={proj_peak}");
    assert!(proj_allocs < 256, "proj_allocs={proj_allocs}");
    Ok(())
}
