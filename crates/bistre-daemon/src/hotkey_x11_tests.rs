#[cfg(target_os = "linux")]
use std::os::linux::net::SocketAddrExt;
#[cfg(target_os = "linux")]
use std::os::unix::net::SocketAddr;
#[cfg(target_os = "linux")]
use std::time::Duration;
#[cfg(target_os = "linux")]
use tokio::io::{AsyncReadExt, AsyncWriteExt};
#[cfg(target_os = "linux")]
use tokio::net::UnixStream;
#[cfg(target_os = "linux")]
use tokio::sync::watch;

use super::*;

#[test]
fn parses_x11_display_and_xauthority_cookie() {
    assert_eq!(parse_x11_display_number(":0"), Some(0));
    assert_eq!(parse_x11_display_number(":1.0"), Some(1));
    assert_eq!(parse_x11_display_number("unix:2"), Some(2));
    assert_eq!(parse_x11_display_number("remote:0"), None);

    let mut raw = Vec::new();
    raw.extend_from_slice(&256_u16.to_be_bytes()); // FamilyLocal
    raw.extend_from_slice(&4_u16.to_be_bytes());
    raw.extend_from_slice(b"host");
    raw.extend_from_slice(&1_u16.to_be_bytes());
    raw.extend_from_slice(b"0");
    raw.extend_from_slice(&18_u16.to_be_bytes());
    raw.extend_from_slice(b"MIT-MAGIC-COOKIE-1");
    raw.extend_from_slice(&4_u16.to_be_bytes());
    raw.extend_from_slice(&[1, 2, 3, 4]);
    let cookie = parse_xauthority_bytes(&raw, "0");
    assert_eq!(
        cookie,
        Some((b"MIT-MAGIC-COOKIE-1".to_vec(), vec![1, 2, 3, 4]))
    );
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn x11_handshake_times_out_against_unresponsive_socket()
-> Result<(), Box<dyn std::error::Error>> {
    let (client, _stalled_server) = UnixStream::pair()?;
    let spec = HotkeySpec::parse("Ctrl+Alt+Shift+B").ok_or("valid spec")?;
    let (_stop_tx, mut stop_rx) = watch::channel(false);
    let started = tokio::time::Instant::now();
    let outcome =
        linux::bind_x11_on_stream(client, 0, &spec, Duration::from_millis(80), &mut stop_rx).await;
    assert!(matches!(outcome, X11BindOutcome::Unavailable));
    assert!(started.elapsed() < Duration::from_millis(500));
    Ok(())
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn abstract_unix_socket_connects_safely() -> Result<(), Box<dyn std::error::Error>> {
    let name = format!("bistre-x11-abstract-test-{}", std::process::id());
    let addr = SocketAddr::from_abstract_name(name.as_bytes())?;
    let listener = std::os::unix::net::UnixListener::bind_addr(&addr)?;
    listener.set_nonblocking(true)?;
    let (_stop_tx, mut stop_rx) = watch::channel(false);
    let connected =
        linux::connect_abstract_unix_socket(name, Duration::from_millis(500), &mut stop_rx).await;
    assert!(connected.is_some());
    Ok(())
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn grab_key_drains_extra_reply_words_and_event_loop_reports_disconnect_vs_stop()
-> Result<(), Box<dyn std::error::Error>> {
    let (mut client, mut server) = UnixStream::pair()?;
    let server_task = tokio::spawn(async move {
        let mut req_buf = [0_u8; 16 * 4 + 4];
        if server.read_exact(&mut req_buf).await.is_err() {
            return;
        }
        // Reply packet with 2 extra 4-byte words (8 extra bytes) followed by EOF.
        let mut reply = [0_u8; 40];
        reply[0] = 1;
        reply[4..8].copy_from_slice(&2_u32.to_le_bytes());
        let _write_ok = server.write_all(&reply).await.is_ok();
    });
    let (_stop_tx, mut stop_rx) = watch::channel(false);
    let grab = linux::x11_grab_key_variants(
        &mut client,
        1,
        38,
        0,
        Duration::from_millis(500),
        &mut stop_rx,
    )
    .await;
    assert!(matches!(grab, linux::GrabResult::Ok));
    server_task.await?;

    let disconnected = X11ActiveGrab {
        stream: client,
        keycode: 38,
        mods: 0,
    }
    .run(stop_rx, || {})
    .await;
    assert!(disconnected);

    let (client2, _server2) = UnixStream::pair()?;
    let (cancel_tx, cancel_rx) = watch::channel(true);
    let disconnected2 = X11ActiveGrab {
        stream: client2,
        keycode: 38,
        mods: 0,
    }
    .run(cancel_rx, || {})
    .await;
    assert!(!disconnected2);
    drop(cancel_tx);
    Ok(())
}
