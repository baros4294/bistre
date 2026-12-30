//! Orphaned Rust source file and bidirectional C-ABI export parity guards for `bistre-tool`.

mod c_abi;
mod rust_files;

pub use c_abi::check_dead_c_abi_exports;
pub(crate) use c_abi::check_dead_c_abi_exports_with_index;
pub use rust_files::check_orphaned_rust_files;
pub(crate) use rust_files::check_orphaned_rust_files_with_index;
