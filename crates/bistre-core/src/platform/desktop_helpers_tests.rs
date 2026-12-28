use super::*;

#[test]
fn uri_list_and_open_file_restrict_to_safe_local_files() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let (file, note, script) = (
        dir.path().join("a b.png"),
        dir.path().join("note.txt"),
        dir.path().join("run.sh"),
    );
    for f in [&file, &note, &script] {
        bistre_protocol::atomic_write_bytes(f, b"x")?;
    }
    let uri = format!("file://{}", file.to_string_lossy().replace(' ', "%20"));
    let list =
        format!("# comment\n{uri}\nhttps://example.com/x.png\nfile://other-host/etc/passwd\n");
    let empty: Vec<String> = Vec::new();
    // Windows paths are not `/`-rooted, so no Linux URI resolves there.
    let want = if cfg!(windows) {
        empty.clone()
    } else {
        vec![file.to_string_lossy().into_owned()]
    };
    assert_eq!(uri_list_files(&list), want);
    assert_eq!(uri_list_files("file:///no/such/bistre/file"), empty);
    let text = |p: &Path| p.to_string_lossy().into_owned();
    assert!(checked_open_file_path(&text(&note)).is_ok());
    for refused in [
        text(&script),
        text(dir.path()),
        "note.txt".to_owned(),
        r"\\server\share\note.txt".to_owned(),
    ] {
        assert!(checked_open_file_path(&refused).is_err(), "{refused}");
    }
    Ok(())
}

#[test]
fn clipboard_commands_mime_preference_and_wayland_fallback() {
    let (wl, args) = clipboard_command(true, Some("image/png"));
    assert_eq!(wl, "wl-paste");
    assert_eq!(args.last().map(String::as_str), Some("image/png"));
    let (x, targets) = clipboard_command(false, None);
    assert_eq!(x, "xclip");
    assert_eq!(targets.last().map(String::as_str), Some("TARGETS"));
    let mime = select_clipboard_image_mime;
    let all = "text/plain\nimage/webp\nimage/jpeg\nimage/png\n";
    assert_eq!(mime(all), Some("image/png"));
    assert_eq!(mime("image/webp\nimage/jpeg\n"), Some("image/jpeg"));
    assert_eq!(mime("IMAGE/WEBP;q=1\n"), Some("image/webp"));
    assert_eq!(mime("text/plain\nimage/gif\n"), None);
    let be = |w, x, tool: &str| select_clipboard_backend(w, x, |p| p == tool);
    assert_eq!(be(true, true, "wl-paste"), Some(true));
    assert_eq!(be(true, true, "xclip"), Some(false));
    assert_eq!(be(true, false, "xclip"), None);
    assert_eq!(be(false, true, ""), None);
}

#[test]
fn notification_picker_and_wav_commands_sanitize_arguments() {
    let args = notification_args("--help", "-u critical\u{7}", true, "critical");
    let pos = args.iter().position(|a| a == "--");
    assert_eq!(pos, Some(args.len() - 3), "{args:?}");
    let second = args.get(args.len() - 2).map(String::as_str);
    assert_eq!(second, Some("--help"));
    assert_eq!(args.last().map(String::as_str), Some("-u critical"));
    assert!(args.contains(&"--urgency=critical".to_owned()));
    assert!(args.contains(&"string:sound-name:message-new-instant".to_owned()));
    let silent = notification_args("a", "b", false, "normal");
    assert!(silent.contains(&"--urgency=normal".to_owned()));
    assert!(silent.contains(&"--hint".to_owned()));
    assert!(silent.contains(&"boolean:suppress-sound:true".to_owned()));
    let unknown = notification_args("a", "b", false, "--expire-time=0");
    assert!(unknown.contains(&"--urgency=normal".to_owned()));
    let clipped = notification_args("t", &"é".repeat(MAX_NOTIFICATION_CHARS + 50), false, "");
    let clipped_len = clipped.last().map(|b| b.chars().count());
    assert_eq!(clipped_len, Some(MAX_NOTIFICATION_CHARS));
    let [(zenity, z_args), (kdialog, k_args)] = folder_picker_commands("Choose --directory");
    assert_eq!((zenity, kdialog), ("zenity", "kdialog"));
    let z_last = z_args.last().map(String::as_str);
    assert_eq!(z_last, Some("--title=Choose --directory"));
    assert_eq!(
        k_args.get(1).map(String::as_str),
        Some("Choose --directory")
    );
    let [pw_play, paplay, aplay] = wav_player_commands(Path::new("/tmp/bistre_chime.wav"));
    assert_eq!(
        [pw_play.0, paplay.0, aplay.0],
        ["pw-play", "paplay", "aplay"]
    );
    assert_eq!(pw_play.1, ["/tmp/bistre_chime.wav"]);
    assert_eq!(aplay.1, ["-q", "/tmp/bistre_chime.wav"]);
    let [pa_first, pw_second, alsa_third] =
        wav_player_commands_for(Path::new("/tmp/bistre_chime.wav"), false);
    assert_eq!(
        [pa_first.0, pw_second.0, alsa_third.0],
        ["paplay", "pw-play", "aplay"]
    );
    let msg = format_wav_player_failure(
        "paplay",
        Some(1),
        b"Connection refused\n\tcheck pulseaudio\n",
    );
    assert_eq!(msg, "paplay (exit 1): Connection refused check pulseaudio");
    assert_eq!(
        format_wav_player_failure("pw-play", None, b""),
        "pw-play (terminated by signal)"
    );
}

#[test]
fn linux_quiet_output_parser_handles_gnome_dunst_and_unknown_tools() {
    assert!(parse_linux_quiet_output("gsettings", "false\n"));
    assert!(!parse_linux_quiet_output("gsettings", "true\n"));
    assert!(parse_linux_quiet_output("dunstctl", "true\n"));
    assert!(!parse_linux_quiet_output("dunstctl", "false\n"));
    assert!(!parse_linux_quiet_output("unknown", "true\n"));
    assert!(!parse_linux_quiet_output("gsettings", ""));
}

#[test]
fn speak_commands_end_options_before_text() {
    let [a, b, c] = speak_commands("--rate=99 hello\u{7}", None);
    assert_eq!([a.0, b.0, c.0], ["spd-say", "espeak-ng", "espeak"]);
    assert_eq!(a.1, ["--wait", "--", "--rate=99 hello"]);
    assert_eq!(b.1, ["--", "--rate=99 hello"]);
    assert_eq!(c.1, ["--", "--rate=99 hello"]);
    let [la, lb, _] = speak_commands("bonjour", Some("fr_FR.UTF-8"));
    assert_eq!(la.1, ["--wait", "-l", "fr-fr", "--", "bonjour"]);
    assert_eq!(lb.1, ["-v", "fr-fr", "--", "bonjour"]);
    let [bad, _, _] = speak_commands("hi", Some("--evil"));
    assert_eq!(bad.1, ["--wait", "--", "hi"]);
    let (stop_prog, stop_args) = stop_speech_command();
    assert_eq!(stop_prog, "spd-say");
    assert_eq!(stop_args, ["--cancel"]);
}

#[tokio::test]
async fn wav_validation_and_open_folder_reject_invalid_inputs() {
    assert!(play_wav_bytes(b"not a wav").await.is_err());
    let huge = vec![0u8; MAX_SOUND_CLIP_BYTES + 1];
    assert!(play_wav_bytes(&huge).await.is_err());
    for bad in ["relative/dir", "/definitely/not/a/bistre/dir"] {
        let key = open_folder(bad).await.err().map(|e| e.key);
        assert_eq!(key, Some(DiagnosticKey::InvalidInput), "{bad}");
    }
}
