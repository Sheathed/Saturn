//! Native Blowfish-CBC stripe decryptor for Deezer streams and offline downloads.
//!
//! Deezer encrypts every 3rd 2048-byte chunk (`chunk_index % 3 == 0`) using
//! Blowfish in CBC mode with no padding and a fixed 8-byte IV `[0,1,2,3,4,5,6,7]`.
//! Each encrypted stripe restarts CBC with the same IV.

use blowfish::Blowfish;
use cbc::Decryptor;
use cipher::{BlockDecryptMut, KeyIvInit};
use std::fs::File;
use std::io::{self, Read, Write};
use std::path::Path;

pub const DEEZER_STRIPE_SIZE: usize = 2048;
pub const DEEZER_IV: [u8; 8] = [0, 1, 2, 3, 4, 5, 6, 7];

type BlowfishCbcDec = Decryptor<Blowfish>;

/// Decrypt a single 2048-byte (or multiple-of-8-byte) Deezer stripe in place.
pub fn decrypt_stripe_in_place(key: &[u8], data: &mut [u8]) -> Result<(), String> {
    if key.is_empty() || key.len() > 56 {
        return Err(format!("Invalid Blowfish key length: {}", key.len()));
    }
    if data.len() % 8 != 0 {
        return Err(format!(
            "Blowfish CBC input length must be a multiple of 8, got {}",
            data.len()
        ));
    }
    let mut dec = BlowfishCbcDec::new_from_slices(key, &DEEZER_IV)
        .map_err(|e| format!("Failed to initialize Blowfish-CBC: {e}"))?;
    for block in data.chunks_exact_mut(8) {
        dec.decrypt_block_mut(block.into());
    }
    Ok(())
}

/// Decrypt a single stripe into a new `Vec<u8>`.
pub fn decrypt_stripe(key: &[u8], data: &[u8]) -> Result<Vec<u8>, String> {
    let mut out = data.to_vec();
    decrypt_stripe_in_place(key, &mut out)?;
    Ok(out)
}

/// Decrypt an entire Deezer file from `input_path` to `output_path`.
pub fn decrypt_deezer_file(
    key: &[u8],
    input_path: &Path,
    output_path: &Path,
) -> io::Result<()> {
    let mut reader = File::open(input_path)?;
    let mut writer = File::create(output_path)?;
    let mut buf = [0u8; DEEZER_STRIPE_SIZE];
    let mut chunk_index: u64 = 0;

    loop {
        let mut filled = 0;
        while filled < DEEZER_STRIPE_SIZE {
            let n = reader.read(&mut buf[filled..])?;
            if n == 0 {
                break;
            }
            filled += n;
        }
        if filled == 0 {
            break;
        }
        if filled == DEEZER_STRIPE_SIZE && chunk_index % 3 == 0 {
            decrypt_stripe_in_place(key, &mut buf)
                .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
        }
        writer.write_all(&buf[..filled])?;
        chunk_index += 1;
    }
    writer.flush()?;
    Ok(())
}

/// Stateful streaming decryptor that wraps any `Read` and decrypts Deezer stripes
/// on the fly starting from an arbitrary byte offset (supports HTTP Range seeks!).
pub struct DeezerDecryptingReader<R: Read> {
    inner: R,
    key: Vec<u8>,
    stream_offset: u64,
    stripe_buf: [u8; DEEZER_STRIPE_SIZE],
    stripe_len: usize,
    stripe_pos: usize,
    eof: bool,
}

impl<R: Read> DeezerDecryptingReader<R> {
    /// Create a decrypting reader whose `inner` starts at `aligned_offset`
    /// (must be a multiple of `DEEZER_STRIPE_SIZE`).
    pub fn new(inner: R, key: Vec<u8>, aligned_offset: u64) -> Self {
        Self {
            inner,
            key,
            stream_offset: aligned_offset,
            stripe_buf: [0u8; DEEZER_STRIPE_SIZE],
            stripe_len: 0,
            stripe_pos: 0,
            eof: false,
        }
    }

    fn refill(&mut self) -> io::Result<()> {
        self.stripe_len = 0;
        self.stripe_pos = 0;
        if self.eof {
            return Ok(());
        }
        let mut filled = 0;
        while filled < DEEZER_STRIPE_SIZE {
            match self.inner.read(&mut self.stripe_buf[filled..]) {
                Ok(0) => {
                    self.eof = true;
                    break;
                }
                Ok(n) => filled += n,
                Err(ref e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            }
        }
        if filled == 0 {
            return Ok(());
        }
        let chunk_index = self.stream_offset / DEEZER_STRIPE_SIZE as u64;
        if filled == DEEZER_STRIPE_SIZE && chunk_index % 3 == 0 {
            decrypt_stripe_in_place(&self.key, &mut self.stripe_buf)
                .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
        }
        self.stream_offset += filled as u64;
        self.stripe_len = filled;
        Ok(())
    }
}

impl<R: Read> Read for DeezerDecryptingReader<R> {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        if out.is_empty() {
            return Ok(0);
        }
        if self.stripe_pos >= self.stripe_len {
            self.refill()?;
            if self.stripe_len == 0 {
                return Ok(0);
            }
        }
        let avail = self.stripe_len - self.stripe_pos;
        let to_copy = avail.min(out.len());
        out[..to_copy].copy_from_slice(&self.stripe_buf[self.stripe_pos..self.stripe_pos + to_copy]);
        self.stripe_pos += to_copy;
        Ok(to_copy)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use cbc::Encryptor;
    use cipher::BlockEncryptMut;

    type BlowfishCbcEnc = Encryptor<Blowfish>;

    #[test]
    fn roundtrip_deezer_stripe() {
        let key = b"0123456789abcdef";
        let mut plain = [0u8; DEEZER_STRIPE_SIZE];
        for (i, b) in plain.iter_mut().enumerate() {
            *b = (i % 251) as u8;
        }
        let mut encrypted = plain;
        let mut enc = BlowfishCbcEnc::new_from_slices(key, &DEEZER_IV).unwrap();
        for block in encrypted.chunks_exact_mut(8) {
            enc.encrypt_block_mut(block.into());
        }
        assert_ne!(encrypted, plain);

        let decrypted = decrypt_stripe(key, &encrypted).unwrap();
        assert_eq!(decrypted.as_slice(), &plain[..]);
    }

    #[test]
    fn streaming_reader_decrypts_every_third_chunk() {
        let key = b"test_deezer_key!";
        let mut plain = vec![0u8; DEEZER_STRIPE_SIZE * 4 + 123];
        for (i, b) in plain.iter_mut().enumerate() {
            *b = ((i * 7) % 256) as u8;
        }
        let mut encrypted = plain.clone();
        for chunk_idx in 0..4 {
            if chunk_idx % 3 == 0 {
                let start = chunk_idx * DEEZER_STRIPE_SIZE;
                let end = start + DEEZER_STRIPE_SIZE;
                let mut enc = BlowfishCbcEnc::new_from_slices(key, &DEEZER_IV).unwrap();
                for block in encrypted[start..end].chunks_exact_mut(8) {
                    enc.encrypt_block_mut(block.into());
                }
            }
        }

        let mut reader = DeezerDecryptingReader::new(io::Cursor::new(encrypted), key.to_vec(), 0);
        let mut out = Vec::new();
        reader.read_to_end(&mut out).unwrap();
        assert_eq!(out, plain);
    }
}
