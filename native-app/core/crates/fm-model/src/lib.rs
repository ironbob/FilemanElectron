//! `fm-model` — Fileman domain model, device capabilities, ZIP virtual paths (`::`),
//! sorting and unified error enum. Single Rust truth aligned with `shared/types.ts`,
//! `electron/src/adapters/capabilities.ts` and `shared/zipPath.ts`.

mod error;
mod path;
pub mod rename;
mod sort;
mod timestamp;
mod types;

pub use error::CoreError;
pub use path::{
    is_zip_virtual_path, join_zip_path, parent_path, parse_zip_virtual_path, path_segments,
    zip_virtual_parent, ZIP_PATH_SEP,
};
pub use sort::{natural_cmp, sort_entries, SortSpecExt};
pub use timestamp::{format_unix_timestamp, unix_now};
pub use types::*;
