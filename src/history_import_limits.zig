//! Sizes of a history import's source name (#2081), shared by the Store's catalog and the
//! import domain.

pub const max_system_bytes = 64;
pub const max_version_bytes = 64;
pub const max_source_id_bytes = 256;

/// One `transcript/1` item, as the line its reader wrote: the hub's limit (`import_transcript.zig`)
/// and the bound the Host's import door holds a request body to.
pub const max_item_bytes = 8 << 20;
