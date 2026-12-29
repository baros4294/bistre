//! Canonical environment-variable scrub lists shared across detached daemon launches
//! (`bistre-crypto::daemon_env`) and untrusted/desktop-host child processes
//! (`bistre-core::platform::process_util`).
//!
//! Compiled unconditionally on both desktop and Android targets so every crate derives its
//! secret-scrubbing boundary from one single source of truth.

/// Exact secret, provider, cloud, registry, and dynamic-linker environment variable names
/// scrubbed from both detached daemon launches and child processes.
pub const SCRUBBED_EXACT_ENV_VARS: &[&str] = &[
    "BISTRE_VAULT_KEY",
    "OPENAI_API_KEY",
    "ANTHROPIC_API_KEY",
    "GEMINI_API_KEY",
    "GOOGLE_API_KEY",
    "OPENROUTER_API_KEY",
    "DEEPSEEK_API_KEY",
    "XAI_API_KEY",
    "MISTRAL_API_KEY",
    "GROQ_API_KEY",
    "COHERE_API_KEY",
    "PERPLEXITY_API_KEY",
    "AZURE_OPENAI_API_KEY",
    "AWS_ACCESS_KEY_ID",
    "AWS_SECRET_ACCESS_KEY",
    "AWS_SESSION_TOKEN",
    "GH_TOKEN",
    "GITHUB_TOKEN",
    "GITLAB_TOKEN",
    "NPM_TOKEN",
    "CARGO_REGISTRY_TOKEN",
    "LD_PRELOAD",
    "LD_AUDIT",
    "LD_DEBUG",
    "DYLD_INSERT_LIBRARIES",
    "DYLD_LIBRARY_PATH",
    "DYLD_FRAMEWORK_PATH",
    "BASH_ENV",
];

/// Base secret environment variable suffixes scrubbed from both detached daemon launches and
/// child processes.
pub const SCRUBBED_ENV_SUFFIXES: &[&str] = &[
    "_API_KEY",
    "_SECRET_KEY",
    "_ACCESS_TOKEN",
    "_AUTH_TOKEN",
    "_PRIVATE_KEY",
];
