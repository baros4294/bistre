//! Legacy Schema v7 Expand-Contract DDL retained dormant on disk for N-1 compatibility
//! after Writing & Roleplay Studio removal (ADR-0022).

/// Expand-Contract Schema v7 SQL retained so migrations through v7->v14 remain additive.
pub(crate) const SCHEMA_V7_EXPAND_SQL: &str = r#"
CREATE TABLE IF NOT EXISTS character_cards (
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    nickname TEXT NOT NULL DEFAULT '',
    spec_version TEXT NOT NULL DEFAULT '3.0',
    description TEXT NOT NULL DEFAULT '',
    personality TEXT NOT NULL DEFAULT '',
    scenario TEXT NOT NULL DEFAULT '',
    first_message TEXT NOT NULL DEFAULT '',
    alternate_greetings_json TEXT NOT NULL DEFAULT '[]',
    system_prompt TEXT NOT NULL DEFAULT '',
    post_history_instructions TEXT NOT NULL DEFAULT '',
    creator_notes TEXT NOT NULL DEFAULT '',
    tags_json TEXT NOT NULL DEFAULT '[]',
    avatar_path TEXT NOT NULL DEFAULT '',
    extensions_json TEXT NOT NULL DEFAULT '{}',
    updated_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS user_personas (
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    description TEXT NOT NULL DEFAULT '',
    avatar_path TEXT NOT NULL DEFAULT '',
    is_default INTEGER NOT NULL DEFAULT 0,
    updated_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS story_books (
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    description TEXT NOT NULL DEFAULT '',
    created_at_ms INTEGER NOT NULL
);

INSERT OR IGNORE INTO story_books (id, name, description, created_at_ms)
VALUES ('default_book', 'Story Bible', 'Default unified codex and lorebook', 0);

CREATE TABLE IF NOT EXISTS story_entries (
    id TEXT PRIMARY KEY NOT NULL,
    book_id TEXT NOT NULL DEFAULT 'default_book',
    category TEXT NOT NULL DEFAULT 'lore',
    name TEXT NOT NULL,
    keys_json TEXT NOT NULL DEFAULT '[]',
    secondary_keys_json TEXT NOT NULL DEFAULT '[]',
    selective_logic TEXT NOT NULL DEFAULT 'and_any',
    content TEXT NOT NULL DEFAULT '',
    insertion_order INTEGER NOT NULL DEFAULT 100,
    priority INTEGER NOT NULL DEFAULT 10,
    position TEXT NOT NULL DEFAULT 'after_char',
    depth INTEGER NOT NULL DEFAULT 4,
    role TEXT NOT NULL DEFAULT 'system',
    constant INTEGER NOT NULL DEFAULT 0,
    use_regex INTEGER NOT NULL DEFAULT 0,
    case_sensitive INTEGER NOT NULL DEFAULT 0,
    sticky_turns INTEGER NOT NULL DEFAULT 0,
    cooldown_turns INTEGER NOT NULL DEFAULT 0,
    delay_turns INTEGER NOT NULL DEFAULT 0,
    decorators_json TEXT NOT NULL DEFAULT '[]',
    enabled INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_story_entries_book ON story_entries (book_id, insertion_order ASC);

CREATE TABLE IF NOT EXISTS story_progressions (
    id TEXT PRIMARY KEY NOT NULL,
    entry_id TEXT NOT NULL REFERENCES story_entries(id) ON DELETE CASCADE,
    chapter_order INTEGER NOT NULL DEFAULT 1,
    scene_order INTEGER NOT NULL DEFAULT 0,
    delta_text TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_story_progressions_entry
    ON story_progressions (entry_id, chapter_order ASC, scene_order ASC);

CREATE TABLE IF NOT EXISTS story_chapters (
    id TEXT PRIMARY KEY NOT NULL,
    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    order_index INTEGER NOT NULL DEFAULT 1,
    title TEXT NOT NULL,
    summary TEXT NOT NULL DEFAULT '',
    era_summary TEXT NOT NULL DEFAULT '',
    created_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_story_chapters_thread
    ON story_chapters (thread_id, order_index ASC);

CREATE TABLE IF NOT EXISTS story_scenes (
    id TEXT PRIMARY KEY NOT NULL,
    chapter_id TEXT NOT NULL REFERENCES story_chapters(id) ON DELETE CASCADE,
    order_index INTEGER NOT NULL DEFAULT 1,
    title TEXT NOT NULL,
    beats_text TEXT NOT NULL DEFAULT '',
    prose_text TEXT NOT NULL DEFAULT '',
    pov_character_id TEXT,
    word_count INTEGER NOT NULL DEFAULT 0,
    updated_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_story_scenes_chapter
    ON story_scenes (chapter_id, order_index ASC);

CREATE TABLE IF NOT EXISTS story_thread_state (
    thread_id TEXT PRIMARY KEY NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    active_character_ids_json TEXT NOT NULL DEFAULT '[]',
    user_persona_id TEXT,
    active_book_ids_json TEXT NOT NULL DEFAULT '["default_book"]',
    author_note TEXT NOT NULL DEFAULT '',
    author_note_depth INTEGER NOT NULL DEFAULT 4,
    story_memory TEXT NOT NULL DEFAULT '',
    group_turn_mode TEXT NOT NULL DEFAULT 'natural',
    dialogue_styling INTEGER NOT NULL DEFAULT 0,
    samplers_json TEXT NOT NULL DEFAULT '{}',
    prewriter_enabled INTEGER NOT NULL DEFAULT 0,
    librarian_enabled INTEGER NOT NULL DEFAULT 0,
    current_chapter_order INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS regex_rules (
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    pattern TEXT NOT NULL,
    replacement TEXT NOT NULL DEFAULT '',
    scope TEXT NOT NULL DEFAULT 'display_only',
    enabled INTEGER NOT NULL DEFAULT 1,
    order_index INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS story_snapshots (
    id TEXT PRIMARY KEY NOT NULL,
    entity_type TEXT NOT NULL,
    entity_id TEXT NOT NULL,
    snapshot_json TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_story_snapshots_entity
    ON story_snapshots (entity_type, entity_id, created_at_ms DESC);
"#;
