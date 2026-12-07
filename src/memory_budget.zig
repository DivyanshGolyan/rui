//! The Host's memory promise. The release memory gate (tests/ci/host_memory.py) measures a built Host against
//! these numbers; unit tests hold the Host's resident values to shares of them, so growth fails on the PR.

/// Bytes each further waiting agent may add to the Host.
pub const per_agent = 4_096;
/// The README headline: this many waiting agents fit in `headline` bytes.
pub const headline_agents = 1_000;
pub const headline = 8_000_000;
