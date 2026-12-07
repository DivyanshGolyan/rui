//! Sizes shared by the composer thumbnails and the history tiles, so the draft and a sent message draw their images alike.

/// Rows a tile takes: its thumbnail, so the composer and history agree on how tall a tile is.
pub const thumbnail_rows: u16 = 3;
/// The most columns a tile's thumbnail may take.
pub const tile_cols: u16 = 16;
/// Columns after a tile's image before the next tile starts.
pub const tile_gap: u16 = 3;
/// Rows a history band takes: a tile row, and the blank row under it before the text.
pub const band_rows = thumbnail_rows + 1;
