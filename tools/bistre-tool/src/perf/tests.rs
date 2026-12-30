//! Unit tests for pure metric evaluation, process-stat parsing, and VM-service framing.

use std::io::{self, Cursor, Read, Write};

use crate::size_check::TargetPlatform;

use super::process::{
    parse_linux_proc_status, parse_windows_cim_memory_json, parse_windows_daemon_cim_json,
};
use super::report::{
    DESKTOP_CHAT_READY_BUDGET_MS, DESKTOP_CHAT_READY_HARD_FAIL_MS, DESKTOP_FIRST_FRAME_BUDGET_MS,
    DESKTOP_FIRST_FRAME_HARD_FAIL_MS, LINUX_IDLE_PRIVATE_BUDGET_MIB,
    LINUX_IDLE_PRIVATE_HARD_FAIL_MIB, MetricStatus, PerfReport, WINDOWS_IDLE_PRIVATE_BUDGET_MIB,
    WINDOWS_IDLE_PRIVATE_HARD_FAIL_MIB, WINDOWS_IDLE_RSS_BUDGET_MIB,
    WINDOWS_IDLE_RSS_HARD_FAIL_MIB, evaluate_metric, format_perf_report, median_u64,
    parse_perf_markers,
};
use super::vm_service::{
    IsolateMemory, encode_masked_ws_frame, parse_http_host_port_path, parse_vm_memory_usage,
    read_http_upgrade_response, ws_read_frame, ws_read_text,
};
use super::{PerfMode, PerfOptions};

struct MockWsStream {
    incoming: Cursor<Vec<u8>>,
    outgoing: Vec<u8>,
}

impl MockWsStream {
    fn new(incoming: Vec<u8>) -> Self {
        Self {
            incoming: Cursor::new(incoming),
            outgoing: Vec::new(),
        }
    }
}

impl Read for MockWsStream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.incoming.read(buf)
    }
}

impl Write for MockWsStream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.outgoing.extend_from_slice(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn unmasked_server_frame(fin: bool, opcode: u8, payload: &[u8]) -> Vec<u8> {
    let mut frame = Vec::new();
    let first = if fin { 0x80 } else { 0x00 } | (opcode & 0x0f);
    frame.push(first);
    if payload.len() < 126 {
        frame.push(u8::try_from(payload.len()).unwrap_or(0));
    } else if let Ok(len16) = u16::try_from(payload.len()) {
        frame.push(126);
        frame.extend_from_slice(&len16.to_be_bytes());
    }
    frame.extend_from_slice(payload);
    frame
}

#[test]
fn perf_mode_report_formatting_cover_all_statuses() -> Result<(), String> {
    assert_eq!(PerfMode::parse("ALL")?, PerfMode::All);
    assert_eq!(PerfMode::parse("release")?, PerfMode::Release);
    assert_eq!(PerfMode::parse("Profile")?, PerfMode::Profile);
    assert!(PerfMode::parse("debug").is_err());

    let defaults = PerfOptions::default();
    assert_eq!(defaults.mode, PerfMode::All);
    assert_eq!(defaults.runs, 3);
    assert_eq!(defaults.settle_secs, 10);

    let report = PerfReport {
        platform: TargetPlatform::Linux,
        metrics: vec![
            evaluate_metric("ok_m", "release", 10, "ms", Some(20), Some(30)),
            evaluate_metric("over_m", "release", 25, "ms", Some(20), Some(30)),
            evaluate_metric("fail_m", "profile", 35, "MiB", Some(20), Some(30)),
            evaluate_metric("info_m", "release", 5, "MiB", None, None),
        ],
        failures: 1,
        diagnostics: vec!["diag line".to_owned()],
    };
    let rendered = format_perf_report(&report);
    assert!(rendered.contains("bistre-tool perf (linux)"));
    assert!(rendered.contains("OK   [release] ok_m"));
    assert!(rendered.contains("OVER [release] over_m"));
    assert!(rendered.contains("FAIL [profile] fail_m"));
    assert!(rendered.contains("DIAG diag line"));
    assert!(rendered.contains("perf: FAIL (1 budget violation(s))"));
    Ok(())
}

#[test]
fn metric_evaluation_handles_boundary_thresholds_markers() {
    let at_budget = evaluate_metric("m", "release", 100, "ms", Some(100), Some(200));
    assert_eq!(at_budget.status, MetricStatus::Ok);

    let at_hard_fail = evaluate_metric("m", "release", 200, "ms", Some(100), Some(200));
    assert_eq!(at_hard_fail.status, MetricStatus::Over);

    let over_hard_fail = evaluate_metric("m", "release", 201, "ms", Some(100), Some(200));
    assert_eq!(over_hard_fail.status, MetricStatus::Fail);

    assert_eq!(median_u64(&[10, 30, 20]), Some(20));
    assert_eq!(median_u64(&[u64::MAX, u64::MAX]), Some(u64::MAX / 2));

    let markers = parse_perf_markers("first_frame_ms=not_a_number chat_ready_ms=140");
    assert_eq!(markers.first_frame_ms, None);
    assert_eq!(markers.chat_ready_ms, Some(140));
    assert_eq!(markers.threads, None);
}

#[test]
fn desktop_cold_start_idle_memory_thresholds_match_recalibrated() {
    assert_eq!(DESKTOP_FIRST_FRAME_BUDGET_MS, 30);
    assert_eq!(DESKTOP_FIRST_FRAME_HARD_FAIL_MS, 60);
    assert_eq!(DESKTOP_CHAT_READY_BUDGET_MS, 30);
    assert_eq!(DESKTOP_CHAT_READY_HARD_FAIL_MS, 180);
    assert_eq!(LINUX_IDLE_PRIVATE_BUDGET_MIB, 75);
    assert_eq!(LINUX_IDLE_PRIVATE_HARD_FAIL_MIB, 110);
    assert_eq!(WINDOWS_IDLE_RSS_BUDGET_MIB, 120);
    assert_eq!(WINDOWS_IDLE_RSS_HARD_FAIL_MIB, 160);
    assert_eq!(WINDOWS_IDLE_PRIVATE_BUDGET_MIB, 75);
    assert_eq!(WINDOWS_IDLE_PRIVATE_HARD_FAIL_MIB, 110);

    for (name, unit, budget, hard_fail) in [
        (
            "desktop_first_frame_ms",
            "ms",
            DESKTOP_FIRST_FRAME_BUDGET_MS,
            DESKTOP_FIRST_FRAME_HARD_FAIL_MS,
        ),
        (
            "desktop_chat_ready_ms",
            "ms",
            DESKTOP_CHAT_READY_BUDGET_MS,
            DESKTOP_CHAT_READY_HARD_FAIL_MS,
        ),
        (
            "desktop_idle_private_mib",
            "MiB",
            LINUX_IDLE_PRIVATE_BUDGET_MIB,
            LINUX_IDLE_PRIVATE_HARD_FAIL_MIB,
        ),
        (
            "desktop_idle_rss_mib",
            "MiB",
            WINDOWS_IDLE_RSS_BUDGET_MIB,
            WINDOWS_IDLE_RSS_HARD_FAIL_MIB,
        ),
        (
            "desktop_idle_private_mib",
            "MiB",
            WINDOWS_IDLE_PRIVATE_BUDGET_MIB,
            WINDOWS_IDLE_PRIVATE_HARD_FAIL_MIB,
        ),
    ] {
        assert_eq!(
            evaluate_metric(name, "release", budget, unit, Some(budget), Some(hard_fail)).status,
            MetricStatus::Ok
        );
        assert_eq!(
            evaluate_metric(
                name,
                "release",
                budget + 1,
                unit,
                Some(budget),
                Some(hard_fail)
            )
            .status,
            MetricStatus::Over
        );
        assert_eq!(
            evaluate_metric(
                name,
                "release",
                hard_fail,
                unit,
                Some(budget),
                Some(hard_fail)
            )
            .status,
            MetricStatus::Over
        );
        assert_eq!(
            evaluate_metric(
                name,
                "release",
                hard_fail + 1,
                unit,
                Some(budget),
                Some(hard_fail)
            )
            .status,
            MetricStatus::Fail
        );
    }
}

#[test]
fn process_stat_parsers_handle_malformed_fallback_inputs() {
    assert_eq!(parse_linux_proc_status("Name:\tbistre_app\n"), None);
    let minimal = parse_linux_proc_status("VmRSS:\t  1024 kB\n");
    assert!(minimal.is_some());
    if let Some(m) = minimal {
        assert_eq!(m.working_set_bytes, 1024 * 1024);
        assert_eq!(m.private_bytes, None);
        assert_eq!(m.thread_count, None);
    }

    assert_eq!(parse_windows_cim_memory_json(""), None);
    assert_eq!(parse_windows_cim_memory_json("{not json"), None);
    assert_eq!(
        parse_windows_cim_memory_json(r#"{"PrivatePageCount": 1024}"#),
        None
    );

    let arr_json = r#"[{"WorkingSet": 8388608, "PageFileUsage": 2048, "ThreadCount": 4}]"#;
    let parsed_arr = parse_windows_cim_memory_json(arr_json);
    assert!(parsed_arr.is_some());
    if let Some(m) = parsed_arr {
        assert_eq!(m.working_set_bytes, 8_388_608);
        assert_eq!(m.private_bytes, Some(2_048 * 1024));
        assert_eq!(m.thread_count, Some(4));
    }

    assert_eq!(parse_windows_daemon_cim_json(arr_json, &[""]), None);
    assert_eq!(parse_windows_daemon_cim_json("[]", &[r"C:\data"]), None);
}

#[test]
fn vm_service_uri_memory_usage_parsing_edge_cases() -> Result<(), String> {
    assert_eq!(
        parse_http_host_port_path("ws://127.0.0.1:9999/tok")?,
        ("127.0.0.1".to_owned(), 9999, "/tok/".to_owned())
    );
    assert!(parse_http_host_port_path("https://127.0.0.1:9999/").is_err());
    assert!(parse_http_host_port_path("http://127.0.0.1/no_port/").is_err());
    assert!(parse_http_host_port_path("http://127.0.0.1:abc/").is_err());

    let unwrapped = serde_json::json!({
        "heapUsage": 100,
        "heapCapacity": 200,
        "externalUsage": 50
    });
    assert_eq!(
        parse_vm_memory_usage(&unwrapped),
        Some(IsolateMemory {
            heap_usage_bytes: 100,
            heap_capacity_bytes: 200,
            external_usage_bytes: 50,
        })
    );
    assert_eq!(
        parse_vm_memory_usage(&serde_json::json!({ "heapUsage": 100 })),
        None
    );

    let mut ok_upgrade = Cursor::new(b"HTTP/1.1 101 Switching Protocols\r\n\r\n".to_vec());
    read_http_upgrade_response(&mut ok_upgrade)?;

    let mut bad_upgrade = Cursor::new(b"HTTP/1.1 403 Forbidden\r\n\r\n".to_vec());
    assert!(read_http_upgrade_response(&mut bad_upgrade).is_err());
    Ok(())
}

#[test]
fn vm_service_ws_framing_handles_masking_extended_len_fragments() -> Result<(), String> {
    let long_payload = "x".repeat(200);
    let encoded = encode_masked_ws_frame(0x01, [0xaa, 0xbb, 0xcc, 0xdd], long_payload.as_bytes())?;
    let (fin, opcode, decoded) = ws_read_frame(&mut Cursor::new(encoded))?;
    assert!(fin);
    assert_eq!(opcode, 0x01);
    assert_eq!(decoded, long_payload.as_bytes());

    let mut wire = Vec::new();
    wire.extend_from_slice(&unmasked_server_frame(true, 0x09, b"ping!"));
    wire.extend_from_slice(&unmasked_server_frame(true, 0x0a, b"ignored"));
    wire.extend_from_slice(&unmasked_server_frame(false, 0x01, b"hello "));
    wire.extend_from_slice(&unmasked_server_frame(true, 0x00, b"world"));

    let mut stream = MockWsStream::new(wire);
    let text = ws_read_text(&mut stream)?;
    assert_eq!(text, "hello world");

    let (pong_fin, pong_opcode, pong_payload) = ws_read_frame(&mut Cursor::new(stream.outgoing))?;
    assert!(pong_fin);
    assert_eq!(pong_opcode, 0x0a);
    assert_eq!(pong_payload, b"ping!");

    let mut close_stream = MockWsStream::new(unmasked_server_frame(true, 0x08, b""));
    assert!(ws_read_text(&mut close_stream).is_err());

    let mut binary_stream = MockWsStream::new(unmasked_server_frame(true, 0x02, b"bin"));
    assert!(ws_read_text(&mut binary_stream).is_err());
    Ok(())
}

#[test]
fn interactive_perf_mode_computes_combined_footprint() -> Result<(), String> {
    use super::interactive::{CombinedMemoryFootprint, evaluate_interactive_metrics};
    use super::process::ProcessMemory;

    const MIB: u64 = 1024 * 1024;
    assert_eq!(PerfMode::parse("interactive")?, PerfMode::Interactive);
    let app = ProcessMemory {
        working_set_bytes: 60 * MIB,
        private_bytes: Some(40 * MIB),
        private_dirty_bytes: Some(32 * MIB),
        rss_anon_bytes: Some(35 * MIB),
        pss_bytes: Some(45 * MIB),
        ..ProcessMemory::default()
    };
    let daemon = ProcessMemory {
        working_set_bytes: 16 * MIB,
        private_bytes: Some(10 * MIB),
        private_dirty_bytes: Some(8 * MIB),
        rss_anon_bytes: Some(9 * MIB),
        pss_bytes: Some(12 * MIB),
        ..ProcessMemory::default()
    };

    let combined = CombinedMemoryFootprint::from_pair(app, daemon)?;
    assert_eq!(combined.working_set_bytes, 76 * MIB);
    assert_eq!(combined.private_bytes, 50 * MIB);
    assert_eq!(combined.private_dirty_bytes, Some(40 * MIB));
    assert_eq!(combined.rss_anon_bytes, Some(44 * MIB));
    assert_eq!(combined.pss_bytes, Some(57 * MIB));

    let metrics = evaluate_interactive_metrics(Some(app), Some(daemon))?;
    assert!(
        metrics
            .iter()
            .any(|m| m.name == "combined_steady_private_dirty_mib" && m.value == 40)
    );
    assert!(
        metrics
            .iter()
            .any(|m| m.name == "combined_steady_rss_anon_mib" && m.value == 44)
    );
    assert!(
        metrics
            .iter()
            .any(|m| m.name == "combined_steady_pss_mib" && m.value == 57)
    );
    assert!(evaluate_interactive_metrics(Some(app), None).is_err());
    Ok(())
}

fn spawn_test_shell(
    unix_script: &str,
    windows_script: &str,
) -> Result<std::process::Child, String> {
    use std::path::Path;

    use crate::io_util::spawn_piped;

    #[cfg(unix)]
    {
        let _ = windows_script;
        spawn_piped(Path::new("/bin/sh"), &["-c", unix_script], &[])
    }
    #[cfg(windows)]
    {
        let _ = unix_script;
        spawn_piped(
            Path::new("powershell"),
            &["-NoProfile", "-Command", windows_script],
            &[],
        )
    }
}

#[test]
fn interactive_ready_succeeds_from_stdout_without_probe_file() -> Result<(), String> {
    use std::fs;
    use std::time::Duration;

    use crate::io_util::create_scratch_dir;

    use super::interactive::wait_for_interactive_ready;
    use super::spawn_pipe_collectors;

    let scratch = create_scratch_dir("bistre_interactive_ready_test")?;
    let probe_file = scratch.join("missing_probe.txt");
    let mut child = spawn_test_shell(
        r"printf '[BISTRE_PERF] first_frame_ms=12 chat_ready_ms=42\n'; exec sleep 30",
        r"Write-Output '[BISTRE_PERF] first_frame_ms=12 chat_ready_ms=42'; Start-Sleep -Seconds 30",
    )?;
    let collectors = spawn_pipe_collectors(&mut child);

    let result =
        wait_for_interactive_ready(&mut child, collectors, &probe_file, Duration::from_secs(5));
    let _ = fs::remove_dir_all(&scratch);

    let collectors = result?;
    assert!(child.try_wait().map_err(|e| e.to_string())?.is_none());
    let _ = child.kill();
    let _ = child.wait();
    collectors.join();
    Ok(())
}

#[test]
fn interactive_ready_fails_fast_on_early_exit_with_stderr_tail() -> Result<(), String> {
    use std::fs;
    use std::time::{Duration, Instant};

    use crate::io_util::create_scratch_dir;

    use super::interactive::wait_for_interactive_ready;
    use super::spawn_pipe_collectors;

    let scratch = create_scratch_dir("bistre_interactive_early_exit_test")?;
    let probe_file = scratch.join("missing_probe.txt");
    let mut child = spawn_test_shell(
        r"printf 'fatal: gpu init failed\n' >&2; exit 2",
        r"[Console]::Error.WriteLine('fatal: gpu init failed'); exit 2",
    )?;
    let collectors = spawn_pipe_collectors(&mut child);

    let started = Instant::now();
    let result =
        wait_for_interactive_ready(&mut child, collectors, &probe_file, Duration::from_secs(30));
    let elapsed = started.elapsed();
    let _ = fs::remove_dir_all(&scratch);

    let err = match result {
        Ok(collectors) => {
            let _ = child.kill();
            let _ = child.wait();
            collectors.join();
            return Err("expected early exit to return an error".to_owned());
        }
        Err(err) => err,
    };
    assert!(
        elapsed < Duration::from_secs(5),
        "expected fast failure on early exit, took {elapsed:?}"
    );
    assert!(
        err.contains("exited early"),
        "expected early-exit diagnostic, got: {err}"
    );
    assert!(
        err.contains("fatal: gpu init failed"),
        "expected stderr tail in error, got: {err}"
    );
    Ok(())
}
