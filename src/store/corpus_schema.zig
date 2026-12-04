//! SQLite-only, rebuildable public Activity projection.
pub const publications = "CREATE TABLE corpus_publication(key INTEGER PRIMARY KEY, session_ref TEXT NOT NULL, position INTEGER NOT NULL, kind INTEGER NOT NULL, UNIQUE(session_ref,position)) STRICT";
pub fn checkpoint(comptime constrained: bool) [:0]const u8 {
    return "CREATE TABLE corpus_checkpoint(slot INTEGER PRIMARY KEY" ++
        (if (constrained) " CHECK(slot=1)" else "") ++
        ", generation TEXT NOT NULL, indexed INTEGER NOT NULL, initial INTEGER NOT NULL, field INTEGER NOT NULL, byte_offset INTEGER NOT NULL, chunk INTEGER NOT NULL, skipping INTEGER NOT NULL) STRICT";
}
pub const words = "CREATE VIRTUAL TABLE corpus_fts USING fts5(body, field UNINDEXED, part UNINDEXED, byte_offset UNINDEXED, linked, tokenize='ascii')";
pub const initialize = "INSERT INTO corpus_checkpoint VALUES(1,lower(hex(randomblob(16))),0,0,0,0,0,0)";

// Existing Stores record second-resolution publication times. Session and position break ties deterministically.

pub const shadow = .{
    .{ "corpus_fts_data", "CREATE TABLE 'corpus_fts_data'(id INTEGER PRIMARY KEY, block BLOB)" },
    .{ "corpus_fts_idx", "CREATE TABLE 'corpus_fts_idx'(segid, term, pgno, PRIMARY KEY(segid, term)) WITHOUT ROWID" },
    .{ "corpus_fts_content", "CREATE TABLE 'corpus_fts_content'(id INTEGER PRIMARY KEY, c0, c1, c2, c3, c4)" },
    .{ "corpus_fts_docsize", "CREATE TABLE 'corpus_fts_docsize'(id INTEGER PRIMARY KEY, sz BLOB)" },
    .{ "corpus_fts_config", "CREATE TABLE 'corpus_fts_config'(k PRIMARY KEY, v) WITHOUT ROWID" },
};
