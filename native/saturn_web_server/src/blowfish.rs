//! Blowfish-CBC stripe decryptor for Deezer streams (matches `saturn_audio_core`).
//!
//! Deezer encrypts every 3rd 2048-byte chunk (`chunk_index % 3 == 0`) using
//! Blowfish in CBC mode with no padding and a fixed 8-byte IV `[0,1,2,3,4,5,6,7]`.

use blowfish::Blowfish;
use cbc::Decryptor;
use cipher::{BlockDecryptMut, KeyIvInit};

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

/// Stateful incremental Deezer stripe decryptor for async byte streams.
///
/// Feed arbitrary chunks from an upstream HTTP response starting at `aligned_offset`
/// (must be a multiple of `DEEZER_STRIPE_SIZE`), and skip the first `skip_prefix`
/// decrypted bytes to satisfy arbitrary byte-range requests.
pub struct StreamingDeezerDecryptor {
    key: Vec<u8>,
    chunk_index: u64,
    skip_prefix: usize,
    buf: Vec<u8>,
}

impl StreamingDeezerDecryptor {
    pub fn new(key: Vec<u8>, aligned_offset: u64, skip_prefix: usize) -> Self {
        Self {
            key,
            chunk_index: aligned_offset / DEEZER_STRIPE_SIZE as u64,
            skip_prefix,
            buf: Vec::with_capacity(DEEZER_STRIPE_SIZE * 2),
        }
    }

    /// Push incoming ciphertext bytes and return all newly available plaintext bytes.
    pub fn push(&mut self, input: &[u8]) -> Result<Vec<u8>, String> {
        self.buf.extend_from_slice(input);
        let mut out = Vec::new();

        let full_stripes = self.buf.len() / DEEZER_STRIPE_SIZE;
        if full_stripes == 0 {
            return Ok(out);
        }

        let consume_bytes = full_stripes * DEEZER_STRIPE_SIZE;
        out.reserve(consume_bytes);

        for i in 0..full_stripes {
            let start = i * DEEZER_STRIPE_SIZE;
            let end = start + DEEZER_STRIPE_SIZE;
            let stripe = &mut self.buf[start..end];
            if self.chunk_index % 3 == 0 {
                decrypt_stripe_in_place(&self.key, stripe)?;
            }
            self.chunk_index += 1;

            if self.skip_prefix > 0 {
                if self.skip_prefix >= stripe.len() {
                    self.skip_prefix -= stripe.len();
                } else {
                    out.extend_from_slice(&stripe[self.skip_prefix..]);
                    self.skip_prefix = 0;
                }
            } else {
                out.extend_from_slice(stripe);
            }
        }

        self.buf.drain(..consume_bytes);
        Ok(out)
    }

    /// Flush any trailing partial stripe (< 2048 bytes, never encrypted by Deezer).
    pub fn finish(&mut self) -> Vec<u8> {
        if self.buf.is_empty() {
            return Vec::new();
        }
        let mut out = Vec::new();
        if self.skip_prefix < self.buf.len() {
            out.extend_from_slice(&self.buf[self.skip_prefix..]);
        }
        self.skip_prefix = 0;
        self.buf.clear();
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use cbc::Encryptor;
    use cipher::BlockEncryptMut;

    type BlowfishCbcEnc = Encryptor<Blowfish>;

    #[test]
    fn roundtrip_streaming_with_range_skip() {
        let key = b"0123456789abcdef".to_vec();
        // 4 stripes + 123 trailing bytes
        let mut plaintext = vec![0u8; DEEZER_STRIPE_SIZE * 4 + 123];
        for (i, b) in plaintext.iter_mut().enumerate() {
            *b = (i % 251) as u8;
        }

        // Encrypt stripes 0 and 3 (chunk_index % 3 == 0)
        let mut ciphertext = plaintext.clone();
        for chunk_idx in [0usize, 3usize] {
            let start = chunk_idx * DEEZER_STRIPE_SIZE;
            let slice = &mut ciphertext[start..start + DEEZER_STRIPE_SIZE];
            let mut enc = BlowfishCbcEnc::new_from_slices(&key, &DEEZER_IV).unwrap();
            for block in slice.chunks_exact_mut(8) {
                enc.encrypt_block_mut(block.into());
            }
        }

        // Simulate range starting at byte 500 (aligned_offset = 0, skip_prefix = 500)
        let mut dec = StreamingDeezerDecryptor::new(key.clone(), 0, 500);
        let mut out = Vec::new();
        for chunk in ciphertext.chunks(777) {
            out.extend_from_slice(&dec.push(chunk).unwrap());
        }
        out.extend_from_slice(&dec.finish());
        assert_eq!(out, plaintext[500..]);

        // Simulate range starting at byte 6500 (aligned_offset = 6144 = stripe 3, skip_prefix = 356)
        let mut dec2 = StreamingDeezerDecryptor::new(key, 6144, 356);
        let mut out2 = Vec::new();
        for chunk in ciphertext[6144..].chunks(500) {
            out2.extend_from_slice(&dec2.push(chunk).unwrap());
        }
        out2.extend_from_slice(&dec2.finish());
        assert_eq!(out2, plaintext[6500..]);
    }
}
