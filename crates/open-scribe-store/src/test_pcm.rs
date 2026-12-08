use std::fs::File;
use std::io::{self, Seek, SeekFrom, Write};

/// Holes read as zero-valued PCM. Physical allocation and throughput tests
/// explicitly write the same bytes. Both forms leave the cursor at EOF.
#[derive(Clone, Copy)]
pub(crate) enum SilentPcm {
    Sparse,
    Written,
}

impl SilentPcm {
    pub(crate) fn append(self, file: &mut File, frames: u64, channels: u16) -> io::Result<()> {
        let bytes = frames
            .checked_mul(2 * u64::from(channels))
            .ok_or(io::ErrorKind::InvalidInput)?;
        let start = file.seek(SeekFrom::End(0))?;
        let end = start
            .checked_add(bytes)
            .ok_or(io::ErrorKind::InvalidInput)?;
        match self {
            Self::Sparse => {
                file.set_len(end)?;
                file.seek(SeekFrom::Start(end))?;
            }
            Self::Written => {
                let block = [0; 8192];
                let mut remaining = bytes;
                while remaining > 0 {
                    let count = remaining.min(block.len() as u64) as usize;
                    file.write_all(&block[..count])?;
                    remaining -= count as u64;
                }
            }
        }
        Ok(())
    }
}

#[test]
fn sparse_and_written_silence_preserve_existing_audio_and_have_the_same_digest() {
    use sha2::{Digest, Sha256};
    use std::io::Read;
    let digests = [SilentPcm::Sparse, SilentPcm::Written].map(|mode| {
        let mut file = tempfile::tempfile().unwrap();
        let prefix = b"test CAF header and existing audio";
        file.write_all(prefix).unwrap();
        mode.append(&mut file, 8_192, 2).unwrap();
        // A later write should follow the silence just as it would after a
        // physical PCM write.
        file.write_all(b"tail").unwrap();
        file.sync_all().unwrap();
        file.rewind().unwrap();
        let mut contents = Vec::new();
        file.read_to_end(&mut contents).unwrap();
        assert_eq!(contents.len(), prefix.len() + 32_768 + 4);
        assert!(contents.starts_with(prefix) && contents.ends_with(b"tail"));
        assert!(
            contents[prefix.len()..prefix.len() + 32_768]
                .iter()
                .all(|byte| *byte == 0)
        );
        Sha256::digest(&contents)
    });
    assert_eq!(digests[0], digests[1]);
}
