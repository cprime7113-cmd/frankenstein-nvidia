//! Paths for the shader cache's garbage collector.
//!
//! This lives outside `shader_cache.rs` on purpose: that file is part of the
//! translator's fingerprint (`build.rs`), and adding cache maintenance to it
//! would invalidate every translation on a change that changes no generated
//! code.

use std::path::{Path, PathBuf};

use victory_pipeline::{CacheKey, Converter};

/// The path `Cache` gives a translated `container` under `root`.
/// Keep it in step with `shader_cache::cached`.
pub(crate) fn cache_path(root: &Path, build: &[u8; 32], container: &[u8]) -> PathBuf {
    let mut input = Vec::with_capacity(32 + container.len());
    input.extend_from_slice(build);
    input.extend_from_slice(container);
    let key = CacheKey::new(&KeyOnly, &input);
    let hex = key.to_hex();
    root.join(&hex[..2]).join(&hex[2..])
}

/// The key only: `CacheKey::new` asks a converter for its id and version.
struct KeyOnly;

impl Converter for KeyOnly {
    fn id(&self) -> &'static str {
        "shader.dxil"
    }
    fn version(&self) -> u32 {
        1
    }
    fn convert(&self, _input: &[u8]) -> anyhow::Result<Vec<u8>> {
        unreachable!("the cache key is computed, not converted")
    }
}
