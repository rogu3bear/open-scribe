use open_scribe_core::ImportedPlaybackLease;

#[derive(Clone, Copy, Debug, Eq, PartialEq, uniffi::Enum)]
pub enum NativePlaybackStrategy {
    SnapshotCaf,
    ChunkedCaf,
    ChunkedM4a,
}

impl NativePlaybackStrategy {
    pub(crate) fn for_import(format: &str, byte_length: u64) -> Self {
        if format == open_scribe_types::MEDIA_FORMAT_M4A_ALAC_OR_AAC {
            Self::ChunkedM4a
        } else if byte_length > ImportedPlaybackLease::maximum_snapshot_byte_length() {
            Self::ChunkedCaf
        } else {
            Self::SnapshotCaf
        }
    }
}

/// The file descriptor is borrowed. Keep the originating lease alive while reading it.
#[derive(Clone, Debug, Eq, PartialEq, uniffi::Record)]
pub struct NativePlaybackDescriptor {
    pub strategy: NativePlaybackStrategy,
    pub file_descriptor: i32,
    pub byte_length: u64,
    pub digest_sha256: String,
    /// Maximum snapshot length, or the verification chunk length for chunked playback.
    pub read_limit_bytes: u64,
}

impl NativePlaybackDescriptor {
    pub(crate) fn from_lease(
        lease: &ImportedPlaybackLease,
        strategy: NativePlaybackStrategy,
    ) -> Self {
        Self {
            strategy,
            file_descriptor: lease.raw_file_descriptor(),
            byte_length: lease.byte_length(),
            digest_sha256: lease.digest_sha256().to_owned(),
            read_limit_bytes: match strategy {
                NativePlaybackStrategy::SnapshotCaf => {
                    ImportedPlaybackLease::maximum_snapshot_byte_length()
                }
                NativePlaybackStrategy::ChunkedCaf | NativePlaybackStrategy::ChunkedM4a => {
                    ImportedPlaybackLease::chunk_byte_length()
                }
            },
        }
    }

    pub(crate) fn legacy_receipt(&self) -> String {
        let Self {
            strategy,
            file_descriptor,
            byte_length,
            digest_sha256,
            read_limit_bytes,
        } = self;
        let fields =
            format!("fd={file_descriptor};byte_length={byte_length};sha256={digest_sha256}");
        match strategy {
            NativePlaybackStrategy::SnapshotCaf => {
                format!("v1;{fields};max_byte_length={read_limit_bytes}")
            }
            NativePlaybackStrategy::ChunkedCaf => {
                format!("v2;{fields};chunk_byte_length={read_limit_bytes}")
            }
            NativePlaybackStrategy::ChunkedM4a => {
                format!("v3;{fields};chunk_byte_length={read_limit_bytes};format=m4a")
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn import_strategy_preserves_the_snapshot_boundary_and_compressed_format() {
        let cap = ImportedPlaybackLease::maximum_snapshot_byte_length();
        assert_eq!(
            NativePlaybackStrategy::for_import("caf-pcm-s16le", cap),
            NativePlaybackStrategy::SnapshotCaf
        );
        assert_eq!(
            NativePlaybackStrategy::for_import("caf-pcm-s16le", cap + 1),
            NativePlaybackStrategy::ChunkedCaf
        );
        for length in [cap, cap + 1] {
            assert_eq!(
                NativePlaybackStrategy::for_import("m4a-alac-or-aac", length),
                NativePlaybackStrategy::ChunkedM4a
            );
        }
    }
}
