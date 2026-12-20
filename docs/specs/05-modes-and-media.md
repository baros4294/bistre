# Spec 05: Core Modes, Skills & AIO Media/Voice

## 1. Core Modes
Every thread declares a universal `ThreadMode` (`act` | `plan`, `ADR-0023`; legacy stored `"chat"`, `"code"`, and `"build"` values parse directly into `act` with zero migration):
- Act (default): Universal execution mode for answering, writing, research, coding, attachments, branching, visual DAG Session Tree, FTS5 search, GFM tables, `NotoSansMath` LaTeX, Mermaid diagrams, and workspace/web/MCP tools (governed by Trust Preset and Persistent Mode).
- Plan: Read-only exploration and design mode that hides write/mutation tools and refuses non-read tool calls fail-closed.
- `SKILL.md` Skills: Discovered from workspace and user skill directories (`crates/bistre-core/src/tools/skills.rs`); YAML frontmatter (`name`, `description`) indexed at startup with zero prompt bloat and bodies loaded on demand via `skill_load`.

## 2. AIO Media & Voice Architecture
- Async Media Jobs (Image / Video / Speech): Catalog-driven modality routing (`ADR-0019`), WAL-before-POST durable job ledger, status polling, content-addressed local artifact storage, and Wallet Shield pre-authorization gate.
- Voice:
  - Read aloud uses the speech model chosen in Settings > Providers & Keys > Default models > Read aloud (a provider and model), or the system voice when none is chosen; it never guesses from the chat model's name. Core picks the provider's default voice for read aloud and live voice (`voice_or_default`, `crates/bistre-core/src/media/voice.rs`).
  - OS dictation (`host_speech.cpp`, `flutter_window.cpp`, `MainActivity.kt`, `folio_controller_media.dart`):
    - Windows runs SAPI 5 (`CLSID_SpInprocRecognizer`, `CLSCTX_INPROC_SERVER`, `SPRST_INACTIVE` before setup, `CreateGrammar(1)`, `SPRST_ACTIVE` on listen, `SPRS_INACTIVE` + `SPRST_INACTIVE_WITH_PURGE` + `UnloadDictation` + `SetInput(nullptr, FALSE)` on teardown) on a background worker with per-invocation cancel handles and generation tokens. The Win32/Flutter platform thread never calls `.join()` on the dictation worker. Superseded calls resolve as `__bistre_status:cancelled`. Earlier dictated text is preserved if the recognizer emits a blank final result.
    - Provider STT discovery & billing (`crates/bistre-core/src/media/{stt_billing.rs,pcm_audio.rs,media_fallback.rs}`): when SAPI returns `mic_unavailable` or fails to initialize on Windows (or when audio-provider dictation is selected), Bistre captures a bounded PCM clip via `waveIn` (or Android `AudioRecord`) behind `FloatingVoicePill`, resolves a catalog STT model, and transcribes through core `transcribe_dictation_audio` with duration-based Wallet Shield reservation/settlement and zero disk persistence after transcription.
    - Android runs `AndroidSpeechDictation` (`SpeechRecognizer` + `RecognitionListener`) silently behind `FloatingVoicePill`.
    - Linux hides the composer Mic button (`BistreDesktopHost.canDictate` returns `Platform.isWindows || Platform.isAndroid`) until native Linux dictation is implemented.
  - Live voice (`crates/bistre-core/src/media/live_voice.rs`) streams microphone audio via `waveIn` on Windows and `AndroidMicCapture` (`AudioRecord`) on Android for realtime dialects and falls back to a turn-based hands-free voice loop on non-realtime dialects. Live voice that cannot start the microphone ends with `diag.voice.mic_unavailable`; a failed session shows its diagnostic in words until End dismisses it, and the transcript names the speaker from the catalog (`voice_test.dart`). Dictation and Live Voice share `FloatingVoicePill` (`floating_voice_pill.dart`).
