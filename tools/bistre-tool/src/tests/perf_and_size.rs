//! Performance probe parsing, memory gating, and artifact size-check tests.

#[test]
fn perf_parses_probe_kv_and_median() {
    use crate::perf::{median_u64, parse_probe_kv};

    let kv =
        parse_probe_kv("[BISTRE_PERF] first_frame_ms=285 rss_bytes=88080384\nchat_ready_ms=340\n");
    assert_eq!(kv.get("first_frame_ms").map(String::as_str), Some("285"));
    assert_eq!(kv.get("rss_bytes").map(String::as_str), Some("88080384"));
    assert_eq!(kv.get("chat_ready_ms").map(String::as_str), Some("340"));

    assert_eq!(median_u64(&[]), None);
    assert_eq!(median_u64(&[42]), Some(42));
    assert_eq!(median_u64(&[510, 290, 340]), Some(340));
    assert_eq!(median_u64(&[100, 400, 200, 300]), Some(250));
}

#[test]
fn perf_parses_linux_proc_status_and_windows_cim_json() {
    use crate::perf::{parse_linux_proc_status, parse_windows_cim_memory_json};

    let status = "\
Name:\tbistre_app
VmRSS:\t   92160 kB
RssAnon:\t   40960 kB
RssFile:\t   49152 kB
RssShmem:\t   2048 kB
Threads:\t18
";
    let linux_mem = parse_linux_proc_status(status);
    assert!(linux_mem.is_some());
    if let Some(m) = linux_mem {
        assert_eq!(m.working_set_bytes, 92_160 * 1024);
        assert_eq!(m.private_bytes, Some(40_960 * 1024));
        assert_eq!(m.rss_anon_bytes, Some(40_960 * 1024));
        assert_eq!(m.rss_file_bytes, Some(49_152 * 1024));
        assert_eq!(m.rss_shmem_bytes, Some(2_048 * 1024));
        assert_eq!(m.thread_count, Some(18));
    }

    let win_json = r#"{"WorkingSetSize":73400320,"PrivatePageCount":31457280,"ThreadCount":14}"#;
    let win_mem = parse_windows_cim_memory_json(win_json);
    assert!(win_mem.is_some());
    if let Some(m) = win_mem {
        assert_eq!(m.working_set_bytes, 73_400_320);
        assert_eq!(m.private_bytes, Some(31_457_280));
        assert_eq!(m.thread_count, Some(14));
    }
}

#[test]
fn perf_evaluates_thresholds_and_vm_service_memory() -> Result<(), String> {
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::thread;

    use crate::perf::{
        DART_VM_IDLE_HEAP_BUDGET_MIB, DART_VM_IDLE_HEAP_HARD_FAIL_MIB, MetricStatus,
        evaluate_metric, parse_vm_service_uri, query_dart_vm_memory,
    };

    let ok = evaluate_metric(
        "dart_vm_idle_heap_mib",
        "profile",
        30,
        "MiB",
        Some(DART_VM_IDLE_HEAP_BUDGET_MIB),
        Some(DART_VM_IDLE_HEAP_HARD_FAIL_MIB),
    );
    assert_eq!(ok.status, MetricStatus::Ok);

    let over = evaluate_metric(
        "dart_vm_idle_heap_mib",
        "profile",
        31,
        "MiB",
        Some(DART_VM_IDLE_HEAP_BUDGET_MIB),
        Some(DART_VM_IDLE_HEAP_HARD_FAIL_MIB),
    );
    assert_eq!(over.status, MetricStatus::Over);

    let fail = evaluate_metric(
        "dart_vm_idle_heap_mib",
        "profile",
        41,
        "MiB",
        Some(DART_VM_IDLE_HEAP_BUDGET_MIB),
        Some(DART_VM_IDLE_HEAP_HARD_FAIL_MIB),
    );
    assert_eq!(fail.status, MetricStatus::Fail);

    let line = "The Dart VM service is listening on http://127.0.0.1:41234/abc123=/";
    assert_eq!(
        parse_vm_service_uri(line).as_deref(),
        Some("http://127.0.0.1:41234/abc123=/")
    );

    // Local mock RFC 6455 WebSocket server verifying getVM + getMemoryUsage round-trip.
    let listener = TcpListener::bind("127.0.0.1:0").map_err(|e| e.to_string())?;
    let port = listener.local_addr().map_err(|e| e.to_string())?.port();
    let server = thread::spawn(move || -> Result<(), String> {
        let (mut sock, _) = listener.accept().map_err(|e| e.to_string())?;
        let mut req = Vec::new();
        let mut b = [0_u8; 1];
        while !req.ends_with(b"\r\n\r\n") {
            sock.read_exact(&mut b).map_err(|e| e.to_string())?;
            req.push(b[0]);
        }
        sock.write_all(
            b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
        )
        .map_err(|e| e.to_string())?;

        // Read masked client frame and reply with unmasked server text frame.
        let read_client_frame = |s: &mut std::net::TcpStream| -> Result<String, String> {
            let mut hdr = [0_u8; 2];
            s.read_exact(&mut hdr).map_err(|e| e.to_string())?;
            let len_code = hdr[1] & 0x7f;
            let len: usize = if len_code < 126 {
                usize::from(len_code)
            } else {
                let mut ext = [0_u8; 2];
                s.read_exact(&mut ext).map_err(|e| e.to_string())?;
                usize::from(u16::from_be_bytes(ext))
            };
            let mut mask = [0_u8; 4];
            s.read_exact(&mut mask).map_err(|e| e.to_string())?;
            let mut buf = vec![0_u8; len];
            s.read_exact(&mut buf).map_err(|e| e.to_string())?;
            for (i, byte) in buf.iter_mut().enumerate() {
                if let Some(&m) = mask.get(i % 4) {
                    *byte ^= m;
                }
            }
            String::from_utf8(buf).map_err(|e| e.to_string())
        };
        let send_server_frame = |s: &mut std::net::TcpStream, body: &str| -> Result<(), String> {
            let bytes = body.as_bytes();
            let mut frame = Vec::with_capacity(bytes.len() + 4);
            frame.push(0x81);
            if bytes.len() < 126 {
                frame.push(u8::try_from(bytes.len()).map_err(|e| e.to_string())?);
            } else {
                frame.push(126);
                let l16 = u16::try_from(bytes.len()).map_err(|e| e.to_string())?;
                frame.extend_from_slice(&l16.to_be_bytes());
            }
            frame.extend_from_slice(bytes);
            s.write_all(&frame).map_err(|e| e.to_string())
        };

        let first = read_client_frame(&mut sock)?;
        assert!(first.contains("getVM"), "unexpected first rpc: {first}");
        send_server_frame(
            &mut sock,
            r#"{"jsonrpc":"2.0","id":"1","result":{"isolates":[{"id":"isolates/1","name":"main"}]}}"#,
        )?;
        let second = read_client_frame(&mut sock)?;
        assert!(
            second.contains("getMemoryUsage") && second.contains("isolates/1"),
            "unexpected second rpc: {second}"
        );
        send_server_frame(
            &mut sock,
            r#"{"jsonrpc":"2.0","id":"2","result":{"heapUsage":12582912,"heapCapacity":20971520,"externalUsage":5242880}}"#,
        )?;
        Ok(())
    });

    let uri = format!("http://127.0.0.1:{port}/tok=/");
    let mem = query_dart_vm_memory(&uri)?;
    let _ = server.join();
    assert_eq!(mem.heap_usage_bytes, 12_582_912);
    assert_eq!(mem.heap_capacity_bytes, 20_971_520);
    assert_eq!(mem.external_usage_bytes, 5_242_880);
    assert_eq!(mem.owned_bytes(), 26_214_400);
    Ok(())
}

#[test]
fn size_check_enforces_budgets_and_fails_on_oversized_artifacts() -> Result<(), String> {
    use crate::size_check::{
        DESKTOP_APP_SO_BUDGET_BYTES, DESKTOP_APP_SO_HARD_FAIL_BYTES, DESKTOP_DAEMON_BUDGET_BYTES,
        DESKTOP_DAEMON_HARD_FAIL_BYTES, DESKTOP_FFI_BUDGET_BYTES, DESKTOP_FFI_HARD_FAIL_BYTES,
        SizeStatus, TargetPlatform, desktop_budgets, evaluate_size, run_size_check,
    };

    assert_eq!(DESKTOP_DAEMON_BUDGET_BYTES, 6_144 * 1024);
    assert_eq!(DESKTOP_DAEMON_HARD_FAIL_BYTES, 6_656 * 1024);
    assert_eq!(DESKTOP_FFI_BUDGET_BYTES, 2_048 * 1024);
    assert_eq!(DESKTOP_FFI_HARD_FAIL_BYTES, 2_560 * 1024);
    assert_eq!(DESKTOP_APP_SO_BUDGET_BYTES, 8_192 * 1024);
    assert_eq!(DESKTOP_APP_SO_HARD_FAIL_BYTES, 8_704 * 1024);

    let linux_budgets = desktop_budgets(TargetPlatform::Linux);
    let daemon_budget = linux_budgets
        .first()
        .ok_or_else(|| "missing daemon budget".to_owned())?;
    assert_eq!(
        evaluate_size(daemon_budget, DESKTOP_DAEMON_BUDGET_BYTES).status,
        SizeStatus::Ok
    );
    assert_eq!(
        evaluate_size(daemon_budget, DESKTOP_DAEMON_BUDGET_BYTES + 1).status,
        SizeStatus::Over
    );
    assert_eq!(
        evaluate_size(daemon_budget, DESKTOP_DAEMON_HARD_FAIL_BYTES + 1).status,
        SizeStatus::Fail
    );

    let root = crate::io_util::create_scratch_dir("bistre_tool_size_test")?;
    crate::io_util::write_string(&root.join("target/release/bistre-daemon"), "ok-daemon")?;
    crate::io_util::write_string(&root.join("target/release/libbistre_ffi.so"), "ok-ffi")?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/build/linux/x64/release/bundle/lib/libapp.so"),
        "ok-app-so",
    )?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/build/linux/x64/release/bundle/bistre_app"),
        "ok-bundle",
    )?;
    let report = run_size_check(&root, TargetPlatform::Linux)?;
    let _ = std::fs::remove_dir_all(&root);
    assert_eq!(report.failures, 0);
    assert_eq!(report.measurements.len(), 4);
    assert!(
        report
            .measurements
            .iter()
            .all(|m| m.status == SizeStatus::Ok && m.top_files.is_empty())
    );
    Ok(())
}

#[test]
fn size_check_formats_top_files_breakdown_on_bundle_failure() -> Result<(), String> {
    use crate::size_check::{
        DESKTOP_BUNDLE_BUDGET_BYTES, DESKTOP_BUNDLE_HARD_FAIL_BYTES, FileSizeEntry,
        SizeMeasurement, SizeReport, SizeStatus, TargetPlatform, format_size_report,
        top_directory_files,
    };

    assert_eq!(DESKTOP_BUNDLE_BUDGET_BYTES, 33 * 1024 * 1024);
    assert_eq!(DESKTOP_BUNDLE_HARD_FAIL_BYTES, 38 * 1024 * 1024);

    let root = crate::io_util::create_scratch_dir("bistre_tool_top_files_test")?;
    crate::io_util::write_string(&root.join("data/app.so"), &"a".repeat(4096))?;
    crate::io_util::write_string(&root.join("flutter_windows.dll"), &"b".repeat(8192))?;
    crate::io_util::write_string(&root.join("bistre_app.exe"), &"c".repeat(1024))?;
    crate::io_util::write_string(&root.join("data/tiny.txt"), "x")?;
    let top = top_directory_files(&root, 2)?;
    let _ = std::fs::remove_dir_all(&root);

    assert_eq!(
        top,
        vec![
            FileSizeEntry {
                path: "flutter_windows.dll".to_owned(),
                bytes: 8192,
            },
            FileSizeEntry {
                path: "data/app.so".to_owned(),
                bytes: 4096,
            },
        ]
    );

    let report = SizeReport {
        platform: TargetPlatform::Windows,
        measurements: vec![SizeMeasurement {
            name: "release_bundle_windows".to_owned(),
            path: "apps/bistre_app/build/windows/x64/runner/Release".to_owned(),
            bytes: DESKTOP_BUNDLE_HARD_FAIL_BYTES + 1024,
            budget_bytes: DESKTOP_BUNDLE_BUDGET_BYTES,
            hard_fail_bytes: DESKTOP_BUNDLE_HARD_FAIL_BYTES,
            status: SizeStatus::Fail,
            top_files: top,
        }],
        failures: 1,
    };
    let formatted = format_size_report(&report);
    assert!(formatted.contains("top 2 files in apps/bistre_app/build/windows/x64/runner/Release:"));
    assert!(formatted.contains("flutter_windows.dll"));
    assert!(formatted.contains("data/app.so"));
    assert!(formatted.contains("size-check: FAIL (1 budget violation(s))"));
    Ok(())
}

#[test]
fn size_check_emits_top_files_on_over_budget_and_omits_on_ok() -> Result<(), String> {
    use crate::size_check::{
        DESKTOP_BUNDLE_BUDGET_BYTES, FileSizeEntry, SizeStatus, TargetPlatform, format_size_report,
        run_size_check,
    };

    let root = crate::io_util::create_scratch_dir("bistre_tool_over_budget_test")?;
    crate::io_util::write_string(&root.join("target/release/bistre-daemon"), "ok-daemon")?;
    crate::io_util::write_string(&root.join("target/release/libbistre_ffi.so"), "ok-ffi")?;

    let bundle_dir = root.join("apps/bistre_app/build/linux/x64/release/bundle");
    let libapp_path = bundle_dir.join("lib/libapp.so");
    crate::io_util::write_string(&libapp_path, "ok-app-so")?;
    let engine_path = bundle_dir.join("lib/libflutter_linux_gtk.so");
    crate::io_util::write_string(&engine_path, "")?;
    std::fs::OpenOptions::new()
        .write(true)
        .open(&engine_path)
        .and_then(|file| file.set_len(DESKTOP_BUNDLE_BUDGET_BYTES))
        .map_err(|err| format!("failed to size libflutter_linux_gtk.so: {err}"))?;
    let runner_path = bundle_dir.join("bistre_app");
    crate::io_util::write_string(&runner_path, "")?;
    std::fs::OpenOptions::new()
        .write(true)
        .open(&runner_path)
        .and_then(|file| file.set_len(4096))
        .map_err(|err| format!("failed to size bistre_app: {err}"))?;

    let over_report = run_size_check(&root, TargetPlatform::Linux)?;
    let bundle = over_report
        .measurements
        .iter()
        .find(|m| m.name == "release_bundle_linux")
        .ok_or_else(|| "missing release_bundle_linux measurement".to_owned())?;
    assert_eq!(over_report.failures, 0);
    assert_eq!(bundle.status, SizeStatus::Over);
    assert_eq!(
        bundle.top_files,
        vec![
            FileSizeEntry {
                path: "lib/libflutter_linux_gtk.so".to_owned(),
                bytes: DESKTOP_BUNDLE_BUDGET_BYTES,
            },
            FileSizeEntry {
                path: "bistre_app".to_owned(),
                bytes: 4096,
            },
            FileSizeEntry {
                path: "lib/libapp.so".to_owned(),
                bytes: 9,
            },
        ]
    );
    let over_formatted = format_size_report(&over_report);
    assert!(over_formatted.contains("OVER release_bundle_linux"));
    assert!(
        over_formatted.contains("top 3 files in apps/bistre_app/build/linux/x64/release/bundle:")
    );
    assert!(over_formatted.contains("lib/libflutter_linux_gtk.so"));
    assert!(over_formatted.contains("bistre_app"));
    assert!(over_formatted.contains("size-check: PASS"));

    std::fs::OpenOptions::new()
        .write(true)
        .open(&engine_path)
        .and_then(|file| file.set_len(1024))
        .map_err(|err| format!("failed to shrink libflutter_linux_gtk.so: {err}"))?;
    let ok_report = run_size_check(&root, TargetPlatform::Linux)?;
    std::fs::remove_dir_all(&root).map_err(|err| format!("failed to clean scratch dir: {err}"))?;

    let ok_bundle = ok_report
        .measurements
        .iter()
        .find(|m| m.name == "release_bundle_linux")
        .ok_or_else(|| "missing release_bundle_linux measurement".to_owned())?;
    assert_eq!(ok_bundle.status, SizeStatus::Ok);
    assert_eq!(ok_bundle.top_files, Vec::<FileSizeEntry>::new());
    let ok_formatted = format_size_report(&ok_report);
    assert!(!ok_formatted.contains("top "));
    assert!(ok_formatted.contains("size-check: PASS"));
    Ok(())
}

#[test]
fn perf_parses_chat_ready_markers_and_emits_private_memory_metrics() -> Result<(), String> {
    use crate::perf::{MetricStatus, ProcessMemory, evaluate_release_metrics, parse_perf_markers};
    use crate::size_check::TargetPlatform;

    let log = "[BISTRE_PERF] first_frame_ms=112 rss_bytes=62914560\n\
               [BISTRE_PERF] chat_ready_ms=245 threads=300\n";
    let markers = parse_perf_markers(log);
    assert_eq!(markers.first_frame_ms, Some(112));
    assert_eq!(markers.chat_ready_ms, Some(245));
    assert_eq!(markers.threads, Some(300));

    let app_mem = ProcessMemory {
        working_set_bytes: 90 * 1024 * 1024,
        private_bytes: Some(44 * 1024 * 1024),
        thread_count: Some(16),
        ..ProcessMemory::default()
    };
    let daemon_mem = ProcessMemory {
        working_set_bytes: 18 * 1024 * 1024,
        private_bytes: Some(10 * 1024 * 1024),
        thread_count: Some(6),
        ..ProcessMemory::default()
    };
    let metrics = evaluate_release_metrics(
        TargetPlatform::Linux,
        &[18, 16, 17],
        &[28, 24, 26],
        Some(app_mem),
        Some(daemon_mem),
    )?;
    let by_name = |name: &str| {
        metrics
            .iter()
            .find(|m| m.name == name)
            .ok_or_else(|| format!("missing metric {name}"))
    };
    assert_eq!(by_name("desktop_first_frame_ms")?.value, 17);
    assert_eq!(by_name("desktop_first_frame_ms")?.budget, Some(30));
    assert_eq!(by_name("desktop_first_frame_ms")?.hard_fail, Some(60));
    assert_eq!(by_name("desktop_chat_ready_ms")?.value, 26);
    assert_eq!(by_name("desktop_chat_ready_ms")?.budget, Some(30));
    assert_eq!(by_name("desktop_chat_ready_ms")?.hard_fail, Some(180));
    assert_eq!(by_name("desktop_idle_rss_mib")?.value, 90);
    assert_eq!(by_name("desktop_idle_rss_mib")?.hard_fail, None);
    assert_eq!(by_name("desktop_idle_private_mib")?.value, 44);
    assert_eq!(by_name("desktop_idle_private_mib")?.budget, Some(75));
    assert_eq!(by_name("desktop_idle_private_mib")?.hard_fail, Some(110));
    assert_eq!(by_name("daemon_idle_rss_mib")?.value, 18);
    assert_eq!(by_name("daemon_idle_private_mib")?.value, 10);
    assert!(metrics.iter().all(|m| m.status == MetricStatus::Ok));

    let over_boot = evaluate_release_metrics(
        TargetPlatform::Linux,
        &[31],
        &[180],
        Some(app_mem),
        Some(daemon_mem),
    )?;
    assert_eq!(
        over_boot
            .iter()
            .find(|m| m.name == "desktop_chat_ready_ms")
            .ok_or_else(|| "missing desktop_chat_ready_ms".to_owned())?
            .status,
        MetricStatus::Over
    );

    let fail_boot = evaluate_release_metrics(
        TargetPlatform::Linux,
        &[61],
        &[181],
        Some(app_mem),
        Some(daemon_mem),
    )?;
    assert_eq!(
        fail_boot
            .iter()
            .find(|m| m.name == "desktop_first_frame_ms")
            .ok_or_else(|| "missing desktop_first_frame_ms".to_owned())?
            .status,
        MetricStatus::Fail
    );
    assert_eq!(
        fail_boot
            .iter()
            .find(|m| m.name == "desktop_chat_ready_ms")
            .ok_or_else(|| "missing desktop_chat_ready_ms".to_owned())?
            .status,
        MetricStatus::Fail
    );

    let over_priv = ProcessMemory {
        working_set_bytes: 40 * 1024 * 1024,
        private_bytes: Some(130 * 1024 * 1024),
        thread_count: Some(12),
        ..ProcessMemory::default()
    };
    let win_metrics = evaluate_release_metrics(
        TargetPlatform::Windows,
        &[18],
        &[25],
        Some(over_priv),
        Some(daemon_mem),
    )?;
    let win_rss = win_metrics
        .iter()
        .find(|m| m.name == "desktop_idle_rss_mib")
        .ok_or_else(|| "missing desktop_idle_rss_mib".to_owned())?;
    assert_eq!(win_rss.budget, Some(120));
    assert_eq!(win_rss.hard_fail, Some(160));
    let win_priv = win_metrics
        .iter()
        .find(|m| m.name == "desktop_idle_private_mib")
        .ok_or_else(|| "missing desktop_idle_private_mib".to_owned())?;
    assert_eq!(win_priv.budget, Some(75));
    assert_eq!(win_priv.hard_fail, Some(110));
    assert_eq!(win_priv.status, MetricStatus::Fail);
    Ok(())
}

#[test]
fn perf_parses_linux_smaps_rollup_breakdown() -> Result<(), String> {
    use crate::perf::{parse_linux_proc_memory, parse_linux_smaps_rollup};

    let status = "\
Name:\tbistre_app
VmRSS:\t  175104 kB
RssAnon:\t   86016 kB
RssFile:\t   87040 kB
RssShmem:\t   2048 kB
Threads:\t18
";
    let smaps = "\
555555554000-7ffffffff000 ---p 00000000 00:00 0 [rollup]
Rss:              175104 kB
Pss:              112640 kB
Pss_Dirty:         81920 kB
Shared_Clean:      84992 kB
Private_Clean:      4096 kB
Private_Dirty:     81920 kB
";
    let rollup =
        parse_linux_smaps_rollup(smaps).ok_or_else(|| "expected valid smaps_rollup".to_owned())?;
    assert_eq!(rollup.pss_bytes, 112_640 * 1024);
    assert_eq!(rollup.private_clean_bytes, 4_096 * 1024);
    assert_eq!(rollup.private_dirty_bytes, 81_920 * 1024);
    assert_eq!(rollup.private_bytes(), 86_016 * 1024);
    assert_eq!(parse_linux_smaps_rollup("Pss: 100 kB\n"), None);

    let combined = parse_linux_proc_memory(status, Some(smaps))
        .ok_or_else(|| "expected combined linux memory".to_owned())?;
    assert_eq!(combined.working_set_bytes, 175_104 * 1024);
    assert_eq!(combined.private_bytes, Some(86_016 * 1024));
    assert_eq!(combined.rss_anon_bytes, Some(86_016 * 1024));
    assert_eq!(combined.rss_file_bytes, Some(87_040 * 1024));
    assert_eq!(combined.rss_shmem_bytes, Some(2_048 * 1024));
    assert_eq!(combined.pss_bytes, Some(112_640 * 1024));
    assert_eq!(combined.private_clean_bytes, Some(4_096 * 1024));
    assert_eq!(combined.private_dirty_bytes, Some(81_920 * 1024));

    let fallback = parse_linux_proc_memory(status, None)
        .ok_or_else(|| "expected RssAnon fallback".to_owned())?;
    assert_eq!(fallback.private_bytes, Some(86_016 * 1024));
    assert_eq!(fallback.pss_bytes, None);
    Ok(())
}

#[test]
fn perf_gates_linux_private_memory_strictly() -> Result<(), String> {
    use crate::perf::{
        LINUX_IDLE_PRIVATE_HARD_FAIL_MIB, MetricStatus, ProcessMemory, evaluate_release_metrics,
    };
    use crate::size_check::TargetPlatform;

    let mib = 1024 * 1024;
    let app_ok = ProcessMemory {
        working_set_bytes: 171 * mib,
        private_bytes: Some(44 * mib),
        thread_count: Some(16),
        rss_anon_bytes: Some(44 * mib),
        rss_file_bytes: Some(85 * mib),
        rss_shmem_bytes: Some(2 * mib),
        pss_bytes: Some(110 * mib),
        private_clean_bytes: Some(4 * mib),
        private_dirty_bytes: Some(40 * mib),
    };
    let daemon_mem = ProcessMemory {
        working_set_bytes: 14 * mib,
        private_bytes: Some(4 * mib),
        thread_count: Some(6),
        ..ProcessMemory::default()
    };

    let metrics = evaluate_release_metrics(
        TargetPlatform::Linux,
        &[100],
        &[63],
        Some(app_ok),
        Some(daemon_mem),
    )?;
    let find_metric = |name: &str| {
        metrics
            .iter()
            .find(|m| m.name == name)
            .ok_or_else(|| format!("missing metric {name}"))
    };
    assert_eq!(find_metric("desktop_idle_rss_mib")?.value, 171);
    assert_eq!(
        find_metric("desktop_idle_rss_mib")?.status,
        MetricStatus::Ok
    );
    assert_eq!(find_metric("desktop_idle_rss_mib")?.budget, None);
    assert_eq!(find_metric("desktop_idle_rss_mib")?.hard_fail, None);
    assert_eq!(find_metric("desktop_idle_private_mib")?.value, 44);
    assert_eq!(
        find_metric("desktop_idle_private_mib")?.status,
        MetricStatus::Ok
    );
    assert_eq!(find_metric("desktop_idle_rss_anon_mib")?.value, 44);
    assert_eq!(find_metric("desktop_idle_rss_file_mib")?.value, 85);
    assert_eq!(find_metric("desktop_idle_rss_shmem_mib")?.value, 2);
    assert_eq!(find_metric("desktop_idle_pss_mib")?.value, 110);
    assert_eq!(find_metric("desktop_idle_private_dirty_mib")?.value, 40);
    assert_eq!(find_metric("desktop_idle_private_clean_mib")?.value, 4);

    let app_leak = ProcessMemory {
        working_set_bytes: 210 * mib,
        private_bytes: Some((LINUX_IDLE_PRIVATE_HARD_FAIL_MIB + 1) * mib),
        ..app_ok
    };
    let fail_metrics = evaluate_release_metrics(
        TargetPlatform::Linux,
        &[100],
        &[63],
        Some(app_leak),
        Some(daemon_mem),
    )?;
    let priv_metric = fail_metrics
        .iter()
        .find(|m| m.name == "desktop_idle_private_mib")
        .ok_or_else(|| "missing desktop_idle_private_mib".to_owned())?;
    assert_eq!(priv_metric.status, MetricStatus::Fail);
    Ok(())
}

#[test]
fn perf_hard_fails_when_daemon_memory_or_chat_ready_is_missing() {
    use crate::perf::{
        IsolateMemory, ProcessMemory, evaluate_profile_metrics, evaluate_release_metrics,
    };
    use crate::size_check::TargetPlatform;

    let app_mem = ProcessMemory {
        working_set_bytes: 64 * 1024 * 1024,
        private_bytes: Some(40 * 1024 * 1024),
        thread_count: Some(12),
        ..ProcessMemory::default()
    };
    let daemon_mem = ProcessMemory {
        working_set_bytes: 16 * 1024 * 1024,
        private_bytes: Some(9 * 1024 * 1024),
        thread_count: Some(4),
        ..ProcessMemory::default()
    };

    let missing_chat_ready = evaluate_release_metrics(
        TargetPlatform::Linux,
        &[100],
        &[],
        Some(app_mem),
        Some(daemon_mem),
    );
    assert!(missing_chat_ready.is_err());

    let missing_daemon =
        evaluate_release_metrics(TargetPlatform::Linux, &[100], &[200], Some(app_mem), None);
    assert!(missing_daemon.is_err());

    let missing_priv = evaluate_release_metrics(
        TargetPlatform::Windows,
        &[100],
        &[200],
        Some(ProcessMemory {
            working_set_bytes: 64 * 1024 * 1024,
            private_bytes: None,
            thread_count: Some(12),
            ..ProcessMemory::default()
        }),
        Some(daemon_mem),
    );
    assert!(missing_priv.is_err());

    let iso = IsolateMemory {
        heap_usage_bytes: 10 * 1024 * 1024,
        heap_capacity_bytes: 20 * 1024 * 1024,
        external_usage_bytes: 4 * 1024 * 1024,
    };
    assert!(evaluate_profile_metrics(None, Some(daemon_mem), iso).is_err());
    assert!(evaluate_profile_metrics(Some(210), None, iso).is_err());
    assert!(evaluate_profile_metrics(Some(210), Some(daemon_mem), iso).is_ok());
}

#[test]
fn perf_headless_linux_env_isolates_llvmpipe_without_affecting_gpu_hosts() -> Result<(), String> {
    use std::fs;

    use crate::io_util::create_scratch_dir;
    use crate::perf::{build_desktop_app_env, linux_has_drm_render_node};
    use crate::size_check::TargetPlatform;

    let root = create_scratch_dir("perf_drm_test")?;
    let missing = root.join("no_dri");
    assert!(!linux_has_drm_render_node(&missing));

    let card_only = root.join("dri_card_only");
    fs::create_dir_all(&card_only).map_err(|e| e.to_string())?;
    let _card_file = fs::File::create(card_only.join("card0")).map_err(|e| e.to_string())?;
    assert!(!linux_has_drm_render_node(&card_only));

    let with_render = root.join("dri_gpu");
    fs::create_dir_all(&with_render).map_err(|e| e.to_string())?;
    let _render_file =
        fs::File::create(with_render.join("renderD128")).map_err(|e| e.to_string())?;
    assert!(linux_has_drm_render_node(&with_render));

    let headless = build_desktop_app_env(TargetPlatform::Linux, "/d", "/p", false, None, None);
    assert!(
        headless
            .iter()
            .any(|(k, v)| *k == "GALLIUM_NOOP" && v == "1")
    );

    let gpu_linux = build_desktop_app_env(TargetPlatform::Linux, "/d", "/p", true, None, None);
    assert!(!gpu_linux.iter().any(|(k, _)| *k == "GALLIUM_NOOP"));

    let explicit_noop =
        build_desktop_app_env(TargetPlatform::Linux, "/d", "/p", false, Some("0"), None);
    assert!(!explicit_noop.iter().any(|(k, _)| *k == "GALLIUM_NOOP"));

    let explicit_impeller =
        build_desktop_app_env(TargetPlatform::Linux, "/d", "/p", false, None, Some("on"));
    assert!(!explicit_impeller.iter().any(|(k, _)| *k == "GALLIUM_NOOP"));

    let windows =
        build_desktop_app_env(TargetPlatform::Windows, "C:\\d", "C:\\p", false, None, None);
    assert!(!windows.iter().any(|(k, _)| *k == "GALLIUM_NOOP"));

    fs::remove_dir_all(&root).map_err(|e| e.to_string())?;
    Ok(())
}

#[test]
fn perf_parses_and_logs_linux_smaps_rollup_breakdown_when_rss_exceeds_budget() {
    use crate::perf::{
        LinuxRssBreakdown, MetricStatus, PerfReport, ProcessMemory, collect_release_diagnostics,
        evaluate_release_metrics, format_linux_rss_breakdown, format_perf_report,
        parse_linux_proc_memory,
    };
    use crate::size_check::TargetPlatform;

    let status = "VmRSS:\t  175104 kB\nRssAnon:\t   86016 kB\nRssFile:\t   85504 kB\nRssShmem:\t    3584 kB\n";
    let smaps_rollup = "\
Rss:              175104 kB
Pss:              122880 kB
Private_Clean:      4096 kB
Private_Dirty:     81920 kB
";
    let mem = parse_linux_proc_memory(status, Some(smaps_rollup));
    assert!(mem.is_some());
    let Some(parsed_mem) = mem else {
        return;
    };
    let breakdown = LinuxRssBreakdown::from_process_memory(parsed_mem);
    assert!(breakdown.is_some());
    let Some(b) = breakdown else {
        return;
    };
    assert_eq!(b.rss_anon_bytes, Some(86_016 * 1024));
    assert_eq!(b.rss_file_bytes, Some(85_504 * 1024));
    assert_eq!(b.rss_shmem_bytes, Some(3_584 * 1024));
    assert_eq!(b.pss_bytes, Some(122_880 * 1024));

    let formatted = format_linux_rss_breakdown(&b);
    assert!(formatted.contains("RssAnon=84MiB"));
    assert!(formatted.contains("RssFile=83MiB"));
    assert!(formatted.contains("RssShmem=3MiB"));
    assert!(formatted.contains("Pss=120MiB"));

    assert!(LinuxRssBreakdown::from_process_memory(ProcessMemory::default()).is_none());

    let daemon_mem = ProcessMemory {
        working_set_bytes: 12 * 1024 * 1024,
        private_bytes: Some(4 * 1024 * 1024),
        thread_count: Some(4),
        ..ProcessMemory::default()
    };
    let ok_app = ProcessMemory {
        working_set_bytes: 76 * 1024 * 1024,
        private_bytes: Some(41 * 1024 * 1024),
        thread_count: Some(12),
        ..ProcessMemory::default()
    };
    let ok_metrics = evaluate_release_metrics(
        TargetPlatform::Linux,
        &[2],
        &[150],
        Some(ok_app),
        Some(daemon_mem),
    );
    assert!(ok_metrics.is_ok());
    if let Ok(metrics) = ok_metrics {
        assert_eq!(
            collect_release_diagnostics(&metrics, Some(b)),
            Vec::<String>::new()
        );
    }

    let over_app = ProcessMemory {
        working_set_bytes: 210 * 1024 * 1024,
        private_bytes: Some(171 * 1024 * 1024),
        thread_count: Some(18),
        ..ProcessMemory::default()
    };
    let over_metrics = evaluate_release_metrics(
        TargetPlatform::Linux,
        &[2],
        &[150],
        Some(over_app),
        Some(daemon_mem),
    );
    assert!(over_metrics.is_ok());
    if let Ok(metrics) = over_metrics {
        let diagnostics = collect_release_diagnostics(&metrics, Some(b));
        assert_eq!(diagnostics.len(), 1);
        let failures = metrics
            .iter()
            .filter(|m| m.status == MetricStatus::Fail)
            .count();
        let report = PerfReport {
            platform: TargetPlatform::Linux,
            metrics,
            failures,
            diagnostics,
        };
        let rendered = format_perf_report(&report);
        assert!(rendered.contains("DIAG desktop_idle_rss_mib smaps_rollup breakdown:"));
        assert!(rendered.contains("RssAnon=84MiB RssFile=83MiB RssShmem=3MiB Pss=120MiB"));
    }
}

#[test]
fn perf_matches_windows_daemon_cim_json() {
    use crate::perf::{ProcessMemory, normalize_windows_match_path, parse_windows_daemon_cim_json};

    assert_eq!(
        normalize_windows_match_path(r"\\?\C:\Users\runneradmin\AppData\Local\Temp\bistre\data\"),
        "c:/users/runneradmin/appdata/local/temp/bistre/data"
    );
    assert_eq!(
        normalize_windows_match_path(r"\\?\UNC\server\share\bistre\data"),
        "//server/share/bistre/data"
    );

    let cim_array = r#"[
        {
            "ProcessId": 1001,
            "CommandLine": "\"C:\\bistre\\bistre-daemon.exe\" --active-scoped --data-dir C:\\Users\\runneradmin\\AppData\\Local\\Temp\\other\\data",
            "WorkingSetSize": 99000000,
            "PrivatePageCount": 55000000,
            "ThreadCount": 9
        },
        {
            "ProcessId": 2002,
            "CommandLine": "\"C:\\bistre\\bistre-daemon.exe\" --active-scoped --data-dir \"\\\\?\\C:\\Users\\runneradmin\\AppData\\Local\\Temp\\bistre_perf_rel_[1]\\data\"",
            "WorkingSetSize": 18874368,
            "PrivatePageCount": 10485760,
            "ThreadCount": 6
        }
    ]"#;
    let matched = parse_windows_daemon_cim_json(
        cim_array,
        &[
            r"C:\Users\runneradmin\AppData\Local\Temp\bistre_perf_rel_[1]\data",
            r"C:\Users\RUNNER~1\AppData\Local\Temp\bistre_perf_rel_[1]\data",
        ],
    );
    assert_eq!(
        matched,
        Some(ProcessMemory {
            working_set_bytes: 18_874_368,
            private_bytes: Some(10_485_760),
            thread_count: Some(6),
            ..ProcessMemory::default()
        })
    );

    let single_obj = r#"{
        "ProcessId": 3003,
        "CommandLine": "C:\\bistre\\bistre-daemon.exe --active-scoped --data-dir C:\\Users\\runneradmin\\Temp\\run0\\data",
        "WorkingSetSize": 16777216,
        "PageFileUsage": 8192,
        "ThreadCount": 5
    }"#;
    assert_eq!(
        parse_windows_daemon_cim_json(single_obj, &[r"C:\Users\runneradmin\Temp\run0\data"]),
        Some(ProcessMemory {
            working_set_bytes: 16_777_216,
            private_bytes: Some(8_192 * 1024),
            thread_count: Some(5),
            ..ProcessMemory::default()
        })
    );
    assert_eq!(
        parse_windows_daemon_cim_json(single_obj, &[r"C:\Users\RUNNER~1\Temp\run0\data"]),
        None
    );
    assert_eq!(
        parse_windows_daemon_cim_json("", &[r"C:\Users\runneradmin\Temp\run0\data"]),
        None
    );
}

#[test]
fn perf_windows_cim_prefers_resident_private_working_set_over_commit() -> Result<(), String> {
    use crate::perf::{
        MetricStatus, ProcessMemory, evaluate_release_metrics, parse_windows_cim_memory_json,
        parse_windows_daemon_cim_json,
    };
    use crate::size_check::TargetPlatform;

    // Headless windows-2025 after post-boot working-set trim: 2 MiB resident WS,
    // 1 MiB resident private WS, 161 MiB virtual commit charge (PrivatePageCount).
    let trimmed_app_json = r#"{
        "WorkingSetSize": 2097152,
        "WorkingSetPrivate": 1048576,
        "PrivatePageCount": 168820736,
        "PageFileUsage": 164864,
        "ThreadCount": 14
    }"#;
    let app_mem = parse_windows_cim_memory_json(trimmed_app_json)
        .ok_or_else(|| "expected Windows app memory parse".to_owned())?;
    assert_eq!(
        app_mem,
        ProcessMemory {
            working_set_bytes: 2 * 1024 * 1024,
            private_bytes: Some(1024 * 1024),
            thread_count: Some(14),
            ..ProcessMemory::default()
        }
    );

    let daemon_json = r#"{
        "ProcessId": 4004,
        "CommandLine": "C:\\bistre\\bistre-daemon.exe --active-scoped --data-dir C:\\Temp\\run0\\data",
        "WorkingSetSize": 12582912,
        "WorkingSetPrivate": 6291456,
        "PrivatePageCount": 25165824,
        "ThreadCount": 5
    }"#;
    let daemon_mem = parse_windows_daemon_cim_json(daemon_json, &[r"C:\Temp\run0\data"])
        .ok_or_else(|| "expected Windows daemon memory parse".to_owned())?;
    assert_eq!(daemon_mem.private_bytes, Some(6 * 1024 * 1024));

    let ok_metrics = evaluate_release_metrics(
        TargetPlatform::Windows,
        &[18],
        &[24],
        Some(app_mem),
        Some(daemon_mem),
    )?;
    assert!(ok_metrics.iter().all(|m| m.status == MetricStatus::Ok));

    // When WorkingSetPrivate is null, fallback still reads PrivatePageCount.
    let null_ws_priv = r#"{
        "WorkingSetSize": 41943040,
        "WorkingSetPrivate": null,
        "PrivatePageCount": 31457280,
        "ThreadCount": 10
    }"#;
    let fallback_mem = parse_windows_cim_memory_json(null_ws_priv)
        .ok_or_else(|| "expected fallback parse".to_owned())?;
    assert_eq!(fallback_mem.private_bytes, Some(30 * 1024 * 1024));

    // Resident private working set over 110 MiB hard-fail still fails.
    let bloated_json = r#"{
        "WorkingSet": 146800640,
        "WorkingSetPrivate": 136314880,
        "PrivatePageCount": 168820736,
        "ThreadCount": 18
    }"#;
    let bloated_mem = parse_windows_cim_memory_json(bloated_json)
        .ok_or_else(|| "expected bloated parse".to_owned())?;
    let fail_metrics = evaluate_release_metrics(
        TargetPlatform::Windows,
        &[80],
        &[90],
        Some(bloated_mem),
        Some(daemon_mem),
    )?;
    let priv_metric = fail_metrics
        .iter()
        .find(|m| m.name == "desktop_idle_private_mib")
        .ok_or_else(|| "missing desktop_idle_private_mib".to_owned())?;
    assert_eq!(priv_metric.value, 130);
    assert_eq!(priv_metric.status, MetricStatus::Fail);
    Ok(())
}

#[test]
fn perf_reads_daemon_pid_canonical_scratch() -> Result<(), String> {
    use crate::perf::parse_daemon_pid_file;

    let root = crate::io_util::create_scratch_dir("bistre_perf_pid_test")?;
    let canon =
        std::fs::canonicalize(&root).map_err(|err| format!("canonicalize failed: {err}"))?;
    let expected = crate::io_util::strip_windows_verbatim_str(&canon.to_string_lossy());
    assert_eq!(root.to_string_lossy(), expected);

    let pid_file = root.join("daemon.pid");
    assert_eq!(parse_daemon_pid_file(&pid_file), None);

    crate::io_util::write_string(&pid_file, "4242\n")?;
    assert_eq!(parse_daemon_pid_file(&pid_file), Some(4242));

    crate::io_util::write_string(&pid_file, "0\n")?;
    assert_eq!(parse_daemon_pid_file(&pid_file), None);

    crate::io_util::write_string(&pid_file, "not-a-pid")?;
    assert_eq!(parse_daemon_pid_file(&pid_file), None);

    let _cleanup = std::fs::remove_dir_all(&root);
    Ok(())
}
