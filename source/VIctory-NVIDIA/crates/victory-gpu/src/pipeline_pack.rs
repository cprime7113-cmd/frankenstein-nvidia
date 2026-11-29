//! The compressed on-disk form of `known-pipelines.bin`.
//!
//! The file is a sequence of deflate blocks: the eight-byte magic, then
//! `[u32 raw length][u32 deflate length][deflate bytes]` for each block. A
//! block ends on a record boundary, so appending a run's new pipelines only
//! appends one more block. Files written before this format (no magic) are
//! read as they are; `compact` rewrites one, keeping a `.bak` first.
//!
//! This module is deliberately outside `shader_cache.rs`: that file is part
//! of the translator's fingerprint, and cache maintenance must not invalidate
//! translations.

use std::io::{Read, Write};
use std::path::{Path, PathBuf};

const MAGIC: &[u8; 8] = b"VKPIPE1\n";
const BLOCK: usize = 1 << 20;

#[derive(Debug, Default)]
pub struct CompactStats {
    pub raw_bytes: u64,
    pub packed_bytes: u64,
    pub blocks: usize,
    pub already_compact: bool,
    pub backup: Option<PathBuf>,
}

fn file(dir: &Path) -> PathBuf {
    dir.join("known-pipelines.bin")
}

fn deflate(data: &[u8]) -> Option<Vec<u8>> {
    let mut out = vec![0u8; zlib_rs::compress_bound(data.len())];
    let (packed, rc) =
        zlib_rs::compress_slice(&mut out, data, zlib_rs::DeflateConfig::new(6));
    (rc == zlib_rs::ReturnCode::Ok).then(|| packed.to_vec())
}

fn inflate(data: &[u8], raw_len: usize) -> Option<Vec<u8>> {
    // `compress_slice`'s default `DeflateConfig` writes a zlib header.
    let mut state = zlib_rs::Inflate::new(true, 15);
    let mut out = vec![0u8; raw_len];
    let mut in_pos = 0;
    let mut out_pos = 0;
    loop {
        let status = state
            .decompress(
                &data[in_pos..],
                &mut out[out_pos..],
                zlib_rs::InflateFlush::NoFlush,
            )
            .ok()?;
        let next_in = state.total_in() as usize;
        let next_out = state.total_out() as usize;
        match status {
            zlib_rs::Status::StreamEnd => {
                out.truncate(next_out);
                return (next_out == raw_len && next_in <= data.len()).then_some(out);
            }
            zlib_rs::Status::Ok if next_in != in_pos || next_out != out_pos => {
                in_pos = next_in;
                out_pos = next_out;
            }
            zlib_rs::Status::Ok | zlib_rs::Status::BufError => return None,
        }
    }
}

/// Whether the file is in this module's compressed block form.
pub fn is_compact(dir: &Path) -> bool {
    let Ok(mut file) = std::fs::File::open(file(dir)) else {
        return false;
    };
    let mut magic = [0u8; 8];
    file.read_exact(&mut magic).is_ok() && &magic == MAGIC
}

/// The entries of `known-pipelines.bin`, decompressed; empty if it is absent.
pub fn read(dir: &Path) -> Vec<u8> {
    let Ok(data) = std::fs::read(file(dir)) else {
        return Vec::new();
    };
    if !data.starts_with(MAGIC) {
        return data;
    }
    let mut out = Vec::new();
    let mut at = MAGIC.len();
    while at + 8 <= data.len() {
        let raw_len = u32::from_le_bytes(data[at..at + 4].try_into().ok().unwrap_or_default()) as usize;
        let packed_len = u32::from_le_bytes(data[at + 4..at + 8].try_into().ok().unwrap_or_default()) as usize;
        let Some(packed) = data.get(at + 8..at + 8 + packed_len) else {
            break;
        };
        let Some(block) = inflate(packed, raw_len) else {
            break;
        };
        out.extend_from_slice(&block);
        at += 8 + packed_len;
    }
    out
}

/// Adds `entries` to the file: a deflate block if it is compact, raw bytes if
/// it is an old file. The caller has the file's format from `read`.
pub fn append(dir: &Path, entries: &[u8]) -> std::io::Result<()> {
    if entries.is_empty() {
        return Ok(());
    }
    let path = file(dir);
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .read(true)
        .append(true)
        .open(&path)?;
    let mut magic = [0u8; 8];
    let compact = file.read_exact(&mut magic).is_ok() && &magic == MAGIC;
    if compact {
        let packed = deflate(entries).ok_or_else(|| std::io::Error::other("deflate failed"))?;
        file.write_all(&(entries.len() as u32).to_le_bytes())?;
        file.write_all(&(packed.len() as u32).to_le_bytes())?;
        file.write_all(&packed)?;
    } else {
        file.write_all(entries)?;
    }
    Ok(())
}

/// Rewrites an old file as a sequence of deflate blocks. With `apply` false,
/// only reports what it would do. A `.bak` is kept beside it.
pub fn compact(dir: &Path, apply: bool) -> std::io::Result<CompactStats> {
    let path = file(dir);
    let raw = std::fs::read(&path)?;
    let mut stats = CompactStats {
        raw_bytes: raw.len() as u64,
        ..CompactStats::default()
    };
    if raw.starts_with(MAGIC) {
        stats.packed_bytes = raw.len() as u64;
        stats.already_compact = true;
        return Ok(stats);
    }
    let mut packed = Vec::new();
    packed.extend_from_slice(MAGIC);
    for chunk in raw.chunks(BLOCK) {
        let Some(block) = deflate(chunk) else {
            return Err(std::io::Error::other("deflate failed"));
        };
        packed.extend_from_slice(&(chunk.len() as u32).to_le_bytes());
        packed.extend_from_slice(&(block.len() as u32).to_le_bytes());
        packed.extend_from_slice(&block);
        stats.blocks += 1;
    }
    stats.packed_bytes = packed.len() as u64;
    if !apply {
        return Ok(stats);
    }
    let backup = dir.join("known-pipelines.bin.bak");
    if backup.exists() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::AlreadyExists,
            format!("{} already exists; move it away first", backup.display()),
        ));
    }
    let tmp = dir.join(format!(".known-pipelines.compact-{}", std::process::id()));
    std::fs::write(&tmp, &packed)?;
    std::fs::rename(&path, &backup)?;
    if let Err(e) = std::fs::rename(&tmp, &path) {
        let _ = std::fs::rename(&backup, &path);
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    stats.backup = Some(backup);
    Ok(stats)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compact_round_trips_and_accepts_new_blocks() {
        let dir = tempfile::tempdir().unwrap();
        let mut raw = Vec::new();
        for _ in 0..1000u32 {
            raw.extend_from_slice(&4u32.to_le_bytes());
            raw.extend_from_slice(&0u32.to_le_bytes());
        }
        std::fs::write(dir.path().join("known-pipelines.bin"), &raw).unwrap();
        let stats = compact(dir.path(), true).unwrap();
        assert!(stats.packed_bytes < stats.raw_bytes, "compressed");
        assert_eq!(read(dir.path()), raw);
        let mut more = Vec::new();
        more.extend_from_slice(&4u32.to_le_bytes());
        more.extend_from_slice(&0u32.to_le_bytes());
        append(dir.path(), &more).unwrap();
        let mut expected = raw.clone();
        expected.extend_from_slice(&more);
        assert_eq!(read(dir.path()), expected);
    }
}
