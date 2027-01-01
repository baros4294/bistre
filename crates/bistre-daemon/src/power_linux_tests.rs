use super::*;

#[test]
fn maps_logind_sleep_flags_power_events() {
    assert_eq!(map_prepare_for_sleep(true), SystemPowerEvent::WillSuspend);
    assert_eq!(map_prepare_for_sleep(false), SystemPowerEvent::DidResume);
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn pre_cancelled_sleep_watcher_exits_immediately() -> Result<(), Box<dyn std::error::Error>> {
    let coordinator =
        PowerCoordinator::new(Arc::new(bistre_platform::power::NoopPowerGuardBackend));
    let (stop_tx, stop_rx) = watch::channel(true);
    let task = spawn_linux_sleep_watcher(coordinator, stop_rx);
    tokio::time::timeout(Duration::from_millis(200), task).await??;
    assert!(*stop_tx.borrow());
    Ok(())
}

#[test]
fn ac_power_reports_online_mains_node() {
    assert!(any_mains_online(["0\n", "1\n"]));
    assert!(any_mains_online(["1", "0"]));
    assert!(any_mains_online(["0", " 1 \n"]));
    assert!(!any_mains_online(["0", "0"]));
    assert!(!any_mains_online(["0\n", ""]));
    assert!(any_mains_online(Vec::<&str>::new()));
}

#[cfg(target_os = "linux")]
#[test]
fn linux_power_guard_degrades_drops_fd() -> Result<(), Box<dyn std::error::Error>> {
    let degraded =
        LinuxPowerGuard::with_inhibit(|_| Err(BistreError::new(DiagnosticKey::PowerGuardDegraded)));
    let err = degraded
        .acquire(PowerLeasePolicy::default(), "active run")
        .err()
        .ok_or("expected PowerGuardDegraded")?;
    assert_eq!(err.key, DiagnosticKey::PowerGuardDegraded);
    assert!(!degraded.acquire(
        PowerLeasePolicy {
            keep_awake_while_running: false,
            windows_keep_awake_on_battery: false,
        },
        "disabled",
    )?);

    let guard = LinuxPowerGuard::with_inhibit(|_| {
        let (a, _b) = std::os::unix::net::UnixStream::pair()
            .map_err(|_| BistreError::new(DiagnosticKey::PowerGuardDegraded))?;
        Ok(OwnedFd::from(a))
    });
    assert!(guard.acquire(PowerLeasePolicy::default(), "active run")?);
    assert!(lock_or_recover(&guard.holder, "holder").is_some());
    guard.release();
    assert!(lock_or_recover(&guard.holder, "holder").is_none());
    Ok(())
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn wire_prepare_for_sleep_delivers_power_events() -> Result<(), Box<dyn std::error::Error>> {
    use crate::dbus_wire::{
        HeaderSpec, MSG_METHOD_RETURN, MSG_SIGNAL, MsgWriter, decode_message, encode_message,
        peek_message_lengths,
    };
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let (client_stream, mut server) = tokio::net::UnixStream::pair()?;
    let server_task = bistre_core::task_spawn::spawn_erased_value(async move {
        let mut buf = [0_u8; 512];
        let mut acc = Vec::new();
        while !acc.ends_with(b"\r\n") {
            let n = server.read(&mut buf).await.map_err(|e| e.to_string())?;
            if let Some(s) = buf.get(..n) {
                acc.extend_from_slice(s);
            }
        }
        server
            .write_all(b"OK 0123456789abcdef\r\n")
            .await
            .map_err(|e| e.to_string())?;
        acc.clear();
        while !acc.windows(7).any(|w| w == b"BEGIN\r\n") {
            let n = server.read(&mut buf).await.map_err(|e| e.to_string())?;
            if let Some(s) = buf.get(..n) {
                acc.extend_from_slice(s);
            }
        }
        if let Some(pos) = acc.windows(7).position(|w| w == b"BEGIN\r\n") {
            acc.drain(..pos + 7);
        }
        for reply_idx in 0..2_u32 {
            let (hdr_len, body_len) = loop {
                if let Some(lens) = peek_message_lengths(&acc)? {
                    break lens;
                }
                let n = server.read(&mut buf).await.map_err(|e| e.to_string())?;
                if let Some(s) = buf.get(..n) {
                    acc.extend_from_slice(s);
                }
            };
            while acc.len() < hdr_len + body_len {
                let n = server.read(&mut buf).await.map_err(|e| e.to_string())?;
                if let Some(s) = buf.get(..n) {
                    acc.extend_from_slice(s);
                }
            }
            let frame: Vec<u8> = acc.drain(..hdr_len + body_len).collect();
            let req = decode_message(&frame, hdr_len, Vec::new())?;
            let mut rw = MsgWriter::new();
            let sig = if reply_idx == 0 {
                rw.write_str(":1.42");
                Some("s")
            } else {
                None
            };
            let resp = encode_message(
                &HeaderSpec {
                    msg_type: MSG_METHOD_RETURN,
                    flags: 0,
                    serial: reply_idx + 1,
                    destination: Some(":1.42"),
                    path: None,
                    interface: None,
                    member: None,
                    error_name: None,
                    reply_serial: Some(req.serial),
                    signature: sig,
                },
                &rw.into_bytes(),
            );
            server.write_all(&resp).await.map_err(|e| e.to_string())?;
        }
        for (i, sleeping) in [true, false].into_iter().enumerate() {
            let mut sw = MsgWriter::new();
            sw.write_bool(sleeping);
            let sig_frame = encode_message(
                &HeaderSpec {
                    msg_type: MSG_SIGNAL,
                    flags: 0,
                    serial: 10 + u32::try_from(i).unwrap_or(0),
                    destination: None,
                    path: Some(LOGIND_PATH),
                    interface: Some(LOGIND_MANAGER_IFACE),
                    member: Some("PrepareForSleep"),
                    error_name: None,
                    reply_serial: None,
                    signature: Some("b"),
                },
                &sw.into_bytes(),
            );
            server
                .write_all(&sig_frame)
                .await
                .map_err(|e| e.to_string())?;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
        Ok::<(), String>(())
    });

    let coordinator =
        PowerCoordinator::new(Arc::new(bistre_platform::power::NoopPowerGuardBackend));
    let mut rx = coordinator.subscribe();
    let conn = DbusConn::connect_stream(client_stream, false).await?;
    let (stop_tx, mut stop_rx) = watch::channel(false);
    let watcher = bistre_core::task_spawn::spawn_erased(async move {
        watch_prepare_for_sleep_on_conn(conn, coordinator, &mut stop_rx).await;
    });

    assert_eq!(
        tokio::time::timeout(Duration::from_secs(2), rx.recv()).await??,
        SystemPowerEvent::WillSuspend
    );
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(2), rx.recv()).await??,
        SystemPowerEvent::DidResume
    );
    stop_tx.send_replace(true);
    tokio::time::timeout(Duration::from_secs(2), watcher).await??;
    server_task.await??;
    Ok(())
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn wire_inhibit_receives_scm_rights_fd() -> Result<(), Box<dyn std::error::Error>> {
    use std::os::fd::AsFd;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    use crate::dbus_wire::{
        HeaderSpec, MSG_METHOD_RETURN, MsgWriter, decode_message, encode_message,
        peek_message_lengths,
    };

    let (client_stream, mut server) = tokio::net::UnixStream::pair()?;
    let server_task = bistre_core::task_spawn::spawn_erased_value(async move {
        let mut buf = [0_u8; 512];
        let mut acc = Vec::new();
        while !acc.ends_with(b"\r\n") {
            let n = server.read(&mut buf).await.map_err(|e| e.to_string())?;
            if let Some(s) = buf.get(..n) {
                acc.extend_from_slice(s);
            }
        }
        server
            .write_all(b"OK 0123456789abcdef\r\n")
            .await
            .map_err(|e| e.to_string())?;
        acc.clear();
        while !acc.windows(19).any(|w| w == b"NEGOTIATE_UNIX_FD\r\n") {
            let n = server.read(&mut buf).await.map_err(|e| e.to_string())?;
            if let Some(s) = buf.get(..n) {
                acc.extend_from_slice(s);
            }
        }
        server
            .write_all(b"AGREE_UNIX_FD\r\n")
            .await
            .map_err(|e| e.to_string())?;
        acc.clear();
        while !acc.windows(7).any(|w| w == b"BEGIN\r\n") {
            let n = server.read(&mut buf).await.map_err(|e| e.to_string())?;
            if let Some(s) = buf.get(..n) {
                acc.extend_from_slice(s);
            }
        }
        if let Some(pos) = acc.windows(7).position(|w| w == b"BEGIN\r\n") {
            acc.drain(..pos + 7);
        }
        for step in 0..2_u32 {
            let (hdr_len, body_len) = loop {
                if let Some(lens) = peek_message_lengths(&acc)? {
                    break lens;
                }
                let n = server.read(&mut buf).await.map_err(|e| e.to_string())?;
                if let Some(s) = buf.get(..n) {
                    acc.extend_from_slice(s);
                }
            };
            while acc.len() < hdr_len + body_len {
                let n = server.read(&mut buf).await.map_err(|e| e.to_string())?;
                if let Some(s) = buf.get(..n) {
                    acc.extend_from_slice(s);
                }
            }
            let frame: Vec<u8> = acc.drain(..hdr_len + body_len).collect();
            let req = decode_message(&frame, hdr_len, Vec::new())?;
            if step == 0 {
                let mut rw = MsgWriter::new();
                rw.write_str(":1.99");
                let resp = encode_message(
                    &HeaderSpec {
                        msg_type: MSG_METHOD_RETURN,
                        flags: 0,
                        serial: 1,
                        destination: Some(":1.99"),
                        path: None,
                        interface: None,
                        member: None,
                        error_name: None,
                        reply_serial: Some(req.serial),
                        signature: Some("s"),
                    },
                    &rw.into_bytes(),
                );
                server.write_all(&resp).await.map_err(|e| e.to_string())?;
            } else {
                let mut w = MsgWriter::new();
                w.write_u8(b'l');
                w.write_u8(MSG_METHOD_RETURN);
                w.write_u8(0);
                w.write_u8(1);
                w.write_u32(4);
                w.write_u32(2);
                w.write_array(8, |w| {
                    w.write_struct(|w| {
                        w.write_u8(5);
                        w.write_signature("u");
                        w.write_u32(req.serial);
                    });
                    w.write_struct(|w| {
                        w.write_u8(8);
                        w.write_signature("g");
                        w.write_signature("h");
                    });
                    w.write_struct(|w| {
                        w.write_u8(9);
                        w.write_signature("u");
                        w.write_u32(1);
                    });
                });
                w.align(8);
                w.write_u32(0);
                let wire = w.into_bytes();
                let (lock_a, _lock_b) =
                    std::os::unix::net::UnixStream::pair().map_err(|e| e.to_string())?;
                bistre_crypto::pipe_identity::send_unix_with_fds(
                    server.as_fd(),
                    &wire,
                    &[lock_a.as_fd()],
                )
                .map_err(|e| e.to_string())?;
            }
        }
        Ok::<(), String>(())
    });

    let conn = DbusConn::connect_stream(client_stream, true).await?;
    let fd = acquire_logind_inhibitor_on_conn(conn, "active run").await?;
    drop(fd);
    server_task.await??;
    Ok(())
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn linux_power_guard_sync_current_thread() {
    let guard = LinuxPowerGuard::new();
    let outcome = guard.acquire(PowerLeasePolicy::default(), "runtime check");
    assert!(
        outcome.is_ok()
            || matches!(
                outcome,
                Err(ref err) if err.key == DiagnosticKey::PowerGuardDegraded
            )
    );
    guard.release();
}

#[cfg(target_os = "linux")]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn linux_power_guard_sync_multi_thread() {
    let guard = LinuxPowerGuard::new();
    let outcome = guard.acquire(PowerLeasePolicy::default(), "runtime check");
    assert!(
        outcome.is_ok()
            || matches!(
                outcome,
                Err(ref err) if err.key == DiagnosticKey::PowerGuardDegraded
            )
    );
    guard.release();
}
