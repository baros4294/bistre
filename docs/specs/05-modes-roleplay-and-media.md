# Spec 05: Core Modes, Skills & AIO Media/Voice

## 1. Core Modes
Every thread declares a `ThreadMode` (`chat`, `plan`, `code`/`build`) controlling default prompt framing, active tools, and UI affordances (`ADR-0022` removed `Write` roleplay/story mode and unused `Translate` mode; message translation remains a per-message action):
- Chat: Multi-provider conversation, attachments (bounded image recall cap), inline branching, visual DAG Session Tree, FTS5 search, GFM tables, `NotoSansMath` LaTeX, and Mermaid diagrams.
- Plan / Build (Code): Workspace binding, in-process Rust tools (including bounded workspace image `read`), hash-anchored edits with `imara-diff` and 1-tap rewind, Streamable HTTP and stdio MCP tools (`ADR-0018`), worktree sub-agents, lifecycle hooks, reactive background shell tasks, `/goal` verification, and the collapsible Studio workbench.
- `SKILL.md` Skills: Discovered from workspace and user skill directories (`crates/bistre-core/src/skills.rs`); YAML frontmatter (`name`, `description`) indexed at startup with zero prompt bloat and bodies loaded on demand via `skill_load`.

## 2. AIO Media & Voice Architecture
- Async Media Jobs (Image / Video / Speech): Catalog-driven modality routing (`ADR-0019`), WAL-before-POST durable job ledger, status polling, content-addressed local artifact storage, and Wallet Shield pre-authorization gate.
- Voice:
  - Read aloud uses the speech model chosen in Settings > Providers & Keys > Default models > Read aloud (a provider and model), or the system voice when none is chosen; it never guesses from the chat model's name. Core picks the provider's default voice for read aloud and live voice (`voice_or_default`, `crates/bistre-core/src/voice.rs`).
  - OS dictation (`host_speech.cpp`, `flutter_window.cpp`, `MainActivity.kt`, `folio_controller_media.dart`):
    - Windows runs SAPI 5 (`CLSID_SpInprocRecognizer`, `CLSCTX_INPROC_SERVER`, `SPRST_INACTIVE` before setup, `CreateGrammar(1)`, `SPRST_ACTIVE` on listen, `SPRS_INACTIVE` + `SPRST_INACTIVE_WITH_PURGE` + `UnloadDictation` + `SetInput(nullptr, FALSE)` on teardown) on a background worker with per-invocation cancel handles and generation tokens. The Win32/Flutter platform thread never calls `.join()` on the dictation worker. Superseded calls resolve as `__bistre_status:cancelled`. Earlier dictated text is preserved if the recognizer emits a blank final result.
    - Provider STT fallback on Windows: when SAPI returns `mic_unavailable` or fails to initialize and an audio-capable provider is configured, Bistre captures a bounded clip via existing `waveIn` behind `FloatingVoicePill` and transcribes it through core `transcribe_dictation_audio` (Wallet Shield gated, zero disk persistence after transcription).
    - Android runs `AndroidSpeechDictation` (`SpeechRecognizer` + `RecognitionListener`) silently behind `FloatingVoicePill`.
    - Linux hides the composer Mic button (`BistreDesktopHost.canDictate`) until native Linux dictation is implemented.
  - Live voice streams the microphone through the host runner on Windows (`waveIn`) for realtime dialects and falls back to a turn-based hands-free voice loop on non-realtime dialects. Live voice that cannot start the microphone ends with `diag.voice.mic_unavailable`; a failed session shows its diagnostic in words until End dismisses it, and the transcript names the speaker from the catalog (`voice_test.dart`). Dictation and Live Voice share `FloatingVoicePill` (`floating_voice_pill.dart`).
