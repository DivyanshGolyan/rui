//! MySQL user and password byte limits. A leaf: the URL setting that bounds its
//! fields and the wire that enforces the same limits both import it, so neither
//! depends on the other.

pub const max_user_bytes = 32 * 4;
pub const max_password_bytes = 1024;
