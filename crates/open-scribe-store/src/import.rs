use std::ffi::OsStr;
use std::fs::{self, File};
use std::io::{Read, Seek};
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::path::{Path, PathBuf};

use open_scribe_types::{MEDIA_FORMAT_CAF_PCM_S16LE, MEDIA_FORMAT_M4A_ALAC_OR_AAC, SessionId};
use rusqlite::{OptionalExtension, params};
use rustix::fs as fd_fs;
use serde_json::{Value, json};
use uuid::Uuid;

use super::{
    AUDIO_DIRECTORY, CAF_HEADER, JOURNAL_VERSION, JournalRecord, MEDIA_SAMPLE_RATE_HZ,
    MediaLengthRequirement, PrepareSessionRequest, RecoveryDisposition, SCHEMA_VERSION,
    SealedEvidence, SessionLifecycle, SessionOrigin, SessionStore, StoreError, ValidatedMediaFile,
    import_file, import_staging_file, insert_journaled_event, inspect_pcm_caf, missing_row,
    open_managed_directory, open_managed_directory_at, payload_string, payload_u64,
    saturating_frames_to_nanoseconds, sealed_media_identity, sha256_of_length, sha256_to_end,
    track_file_path, validate_request, wall_time_milliseconds,
};

/// Imported PCM up to this size plays from an in-memory snapshot. Larger
/// files stream in verified chunks and are not held in memory.
const MAX_IMPORTED_PLAYBACK_SNAPSHOT_BYTES: u64 = 256 * 1024 * 1024;
/// Streamed playback verifies and serves bytes in chunks of this size.
const PLAYBACK_CHUNK_BYTES: u64 = 64 * 1024;
const MAX_IMPORT_SECONDS: u64 = 4 * 60 * 60;
const MAX_IMPORT_SAMPLES: u64 = MAX_IMPORT_SECONDS * MEDIA_SAMPLE_RATE_HZ as u64;
/// The longest import as stereo 16-bit PCM, plus CAF container slack.
const MAX_IMPORT_BYTES: u64 = (MAX_IMPORT_SAMPLES * 2 * 2) + (1024 * 1024);
const MAX_COMPRESSED_IMPORT_BYTES: u64 = 4 * 1024 * 1024 * 1024;
const MAX_IMPORT_DURATION_NANOSECONDS: u64 = MAX_IMPORT_SECONDS * 1_000_000_000;
pub(super) const IMPORT_SOURCE_KIND: &str = super::TrackSourceKind::ImportedAudio.as_str();
/// The source name of an import whose file name is unreadable.
pub(super) const IMPORTED_AUDIO_DISPLAY_NAME: &str = "Imported audio";
const PLAYBACK_SNAPSHOT_PREFIX: &str = ".playback-";
const PLAYBACK_SNAPSHOT_SUFFIX: &str = ".caf";
const PLAYBACK_QUARANTINE_PREFIX: &str = ".playback-recovery-";

pub(super) struct ManagedPlaybackMedia {
    pub(super) source_display_name: String,
    pub(super) relative_path: String,
    pub(super) sample_count: i64,
    pub(super) byte_length: i64,
    pub(super) segment_digest: String,
    pub(super) source_digest: String,
    pub(super) device: i64,
    pub(super) inode: i64,
    pub(super) media_format: String,
}

impl ManagedPlaybackMedia {
    pub(super) fn select(
        connection: &rusqlite::Connection,
        session: &str,
    ) -> rusqlite::Result<Option<Self>> {
        let mut statement = connection.prepare_cached(
            "SELECT sources.display_name, segments.relative_path, segments.sample_count,
                    segments.byte_length, segments.digest,
                    CASE WHEN sessions.origin = 'import' THEN imports.source_digest
                         ELSE segments.digest END,
                    segments.file_device, segments.file_inode, segments.media_format,
                    sessions.origin = 'import', segments.seal_state = 'sealed'
             FROM sessions
             JOIN segments ON segments.session_id = sessions.id
             JOIN tracks ON tracks.id = segments.track_id AND tracks.session_id = segments.session_id
             JOIN sources ON sources.id = tracks.source_id AND sources.session_id = tracks.session_id
             LEFT JOIN imports ON imports.session_id = sessions.id
             WHERE sessions.id = ?1 AND sessions.lifecycle = 'ready_for_review'
               AND segments.lifecycle = 'sealed'
               AND ((sessions.origin = 'import'
                     AND segments.relative_path = imports.relative_path
                     AND segments.media_format IN (?2, ?3))
                    OR (sessions.origin = 'capture'
                        AND segments.seal_state = 'sealed'
                        AND sessions.health IN ('healthy', 'degraded')
                        AND segments.recovery_state = 'not_required'
                        AND segments.media_format = ?2
                        AND NOT EXISTS (
                            SELECT 1 FROM recovery_runs WHERE recovery_runs.session_id = sessions.id
                              AND recovery_runs.disposition = 'playable_media_recovered')))
             ORDER BY CASE WHEN sources.lifecycle = 'failed' THEN 1 ELSE 0 END,
                      CASE sources.kind WHEN 'microphone' THEN 0 WHEN 'application_audio' THEN 1
                                        WHEN 'system_audio' THEN 2 ELSE 3 END,
                      segments.sequence, segments.id
             LIMIT 2",
        )?;
        let mut rows = statement.query(params![
            session,
            MEDIA_FORMAT_CAF_PCM_S16LE,
            MEDIA_FORMAT_M4A_ALAC_OR_AAC
        ])?;
        let Some(row) = rows.next()? else {
            return Ok(None);
        };
        if !row.get::<_, bool>(10)? {
            return Ok(None);
        }
        let imported: bool = row.get(9)?;
        let media = Self {
            source_display_name: row.get(0)?,
            relative_path: row.get(1)?,
            sample_count: row.get(2)?,
            byte_length: row.get(3)?,
            segment_digest: row.get(4)?,
            source_digest: row.get(5)?,
            device: row.get(6)?,
            inode: row.get(7)?,
            media_format: row.get(8)?,
        };
        // An import binds a single managed segment. A capture can have many;
        // the first eligible source in the order above is its default.
        if imported && rows.next()?.is_some() {
            return Ok(None);
        }
        Ok(Some(media))
    }
}

/// One already user-authorized local file to copy into the managed conversation library.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ImportMediaRequest {
    pub title: String,
    pub source_path: PathBuf,
}

/// Native-probed details of an original compressed file. Rust independently
/// validates managed bytes before any library entry becomes visible.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct OriginalImportMetadata {
    pub display_name: String,
    pub byte_length: u64,
    pub duration_nanoseconds: u64,
    pub sample_rate_hz: u32,
    pub channel_count: u32,
    pub media_format: String,
}

/// Platform decoder evidence, bound to the exact source bytes by SHA-256.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct CompressedImportMetadata {
    pub original: OriginalImportMetadata,
    pub sample_count: u64,
    pub digest_sha256: String,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ImportPolicy {
    pub maximum_source_bytes: u64,
    pub maximum_managed_bytes: u64,
    pub maximum_duration_nanoseconds: u64,
    pub maximum_managed_samples: u64,
}

#[must_use]
pub const fn import_policy() -> ImportPolicy {
    ImportPolicy {
        maximum_source_bytes: MAX_COMPRESSED_IMPORT_BYTES,
        maximum_managed_bytes: MAX_IMPORT_BYTES,
        maximum_duration_nanoseconds: MAX_IMPORT_DURATION_NANOSECONDS,
        maximum_managed_samples: MAX_IMPORT_SAMPLES,
    }
}

/// Content-free admission evidence for one managed imported conversation.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ImportedMediaEvidence {
    pub session_id: SessionId,
    pub relative_path: String,
    pub byte_length: u64,
    pub sample_count: u64,
    pub digest_sha256: String,
    pub journal_version: u32,
    pub last_journal_sequence: u64,
    pub original_untouched: bool,
    pub ready_for_review: bool,
    /// Another ready conversation already stores this source digest.
    pub repeated_source: bool,
}

/// Open descriptor lease for one revalidated managed media object.
///
/// Native playback must match `digest_sha256` before exposing playback and retain this lease for
/// the full decoder lifetime. Imported PCM CAF uses a bounded anonymous snapshot; compressed
/// imports and recovered playback verify bounded chunks whenever AudioToolbox reads them. The
/// descriptor keeps the identity-bound managed object open and is never represented to the native
/// adapter by a pathname.
pub struct ImportedPlaybackLease {
    file: File,
    byte_length: u64,
    digest_sha256: String,
    media_format: String,
}

impl ImportedPlaybackLease {
    pub(super) fn verified_derived_m4a(
        file: File,
        byte_length: u64,
        digest_sha256: String,
    ) -> Self {
        Self {
            file,
            byte_length,
            digest_sha256,
            media_format: MEDIA_FORMAT_M4A_ALAC_OR_AAC.to_owned(),
        }
    }

    #[must_use]
    pub fn raw_file_descriptor(&self) -> RawFd {
        self.file.as_raw_fd()
    }

    #[must_use]
    pub const fn byte_length(&self) -> u64 {
        self.byte_length
    }

    #[must_use]
    pub fn digest_sha256(&self) -> &str {
        &self.digest_sha256
    }

    #[must_use]
    pub fn media_format(&self) -> &str {
        &self.media_format
    }

    #[must_use]
    pub const fn maximum_snapshot_byte_length() -> u64 {
        MAX_IMPORTED_PLAYBACK_SNAPSHOT_BYTES
    }

    #[must_use]
    pub const fn chunk_byte_length() -> u64 {
        PLAYBACK_CHUNK_BYTES
    }

    /// The identity-bound descriptor, for in-crate readers of sealed bytes.
    pub(crate) fn file(&self) -> &File {
        &self.file
    }
}

struct ValidatedImportSource {
    file: File,
    byte_length: u64,
    sample_count: u64,
    digest_sha256: String,
    device: u64,
    inode: u64,
}

struct ImportPaths {
    track_id: String,
    relative_path: String,
    media_format: &'static str,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum ImportFailurePoint {
    PreparationDurable,
    ManagedCopyComplete,
    StagedJournalDurable,
}

impl SessionStore {
    /// Historical normalized imports retained PCM, not the selected M4A.
    /// Do not describe that derived file as an original-audio export.
    pub fn retains_imported_original(&self, session: &SessionId) -> Result<bool, StoreError> {
        let payload: Option<String> = self
            .connection
            .query_row(
                "SELECT payload_json FROM session_events
             WHERE session_id = ?1 AND event_kind = 'media_imported'
             ORDER BY sequence DESC LIMIT 1",
                [&session.0],
                |row| row.get(0),
            )
            .optional()?;
        if let Some(payload) = payload {
            let payload: Value = serde_json::from_str(&payload)?;
            return Ok(payload["media_format"] == MEDIA_FORMAT_M4A_ALAC_OR_AAC
                || payload["original_media"].is_null());
        }
        // A verified package restore uses segment_restored/package_restored,
        // not media_imported. Its imported PCM file is still retained media.
        Ok(self.connection.query_row(
            "SELECT EXISTS(SELECT 1 FROM session_restorations
             JOIN imports USING (session_id)
             JOIN sessions ON sessions.id = imports.session_id
             WHERE session_id = ?1 AND sessions.origin = 'import')",
            [&session.0],
            |row| row.get(0),
        )?)
    }

    /// Copies one bounded, independently validated CAF into the existing managed library.
    ///
    /// The caller remains responsible for obtaining user-selected file authority. This
    /// operation never mutates the original and never creates capture or recovery claims.
    pub fn import_recoverable_caf(
        &mut self,
        request: ImportMediaRequest,
    ) -> Result<ImportedMediaEvidence, StoreError> {
        let _writer = self.write_guard()?;
        self.import_recoverable_caf_inner(request, None, None)
    }

    pub fn import_normalized_caf(
        &mut self,
        request: ImportMediaRequest,
        original: OriginalImportMetadata,
    ) -> Result<ImportedMediaEvidence, StoreError> {
        let _writer = self.write_guard()?;
        if original.byte_length > MAX_IMPORT_BYTES {
            return Err(StoreError::ImportSizeLimit);
        }
        if original.duration_nanoseconds > MAX_IMPORT_DURATION_NANOSECONDS {
            return Err(StoreError::ImportDurationLimit);
        }
        if original.display_name.is_empty()
            || original.display_name.len() > 255
            || original
                .display_name
                .chars()
                .any(|character| matches!(character, '/' | '\\' | '\0'))
            || original.media_format != "m4a"
            || original.byte_length == 0
            || original.duration_nanoseconds == 0
            || original.sample_rate_hz == 0
            || original.channel_count != 1
        {
            return Err(StoreError::InvalidRequest(
                "original import metadata is invalid",
            ));
        }
        self.import_recoverable_caf_inner(request, Some(original), None)
    }

    pub fn import_compressed_m4a(
        &mut self,
        request: ImportMediaRequest,
        metadata: CompressedImportMetadata,
    ) -> Result<ImportedMediaEvidence, StoreError> {
        let _writer = self.write_guard()?;
        validate_compressed_import_bounds(metadata.original.byte_length, metadata.sample_count)?;
        if metadata.original.duration_nanoseconds > MAX_IMPORT_DURATION_NANOSECONDS {
            return Err(StoreError::ImportDurationLimit);
        }
        if metadata.original.media_format != "m4a"
            || metadata.original.sample_rate_hz == 0
            || !matches!(metadata.original.channel_count, 1 | 2)
            || metadata.original.byte_length == 0
            || metadata.original.byte_length > MAX_COMPRESSED_IMPORT_BYTES
            || metadata.sample_count == 0
            || metadata.sample_count > MAX_IMPORT_SAMPLES
            || metadata.original.duration_nanoseconds == 0
            || metadata.original.duration_nanoseconds > MAX_IMPORT_DURATION_NANOSECONDS
            || metadata.original.display_name.is_empty()
            || metadata.original.display_name.len() > 255
            || metadata
                .original
                .display_name
                .chars()
                .any(|c| matches!(c, '/' | '\\' | '\0'))
            || metadata.digest_sha256.len() != 64
            || !metadata
                .digest_sha256
                .bytes()
                .all(|b| b.is_ascii_hexdigit())
        {
            return Err(StoreError::InvalidRequest(
                "compressed import metadata is invalid",
            ));
        }
        let expected_duration = saturating_frames_to_nanoseconds(metadata.sample_count);
        if expected_duration.abs_diff(metadata.original.duration_nanoseconds) > 1_000_000 {
            return Err(StoreError::InvalidRequest(
                "compressed import duration disagrees with frames",
            ));
        }
        self.import_inner(
            request,
            Some(metadata.original.clone()),
            Some(metadata),
            None,
        )
    }

    fn import_recoverable_caf_inner(
        &mut self,
        request: ImportMediaRequest,
        original: Option<OriginalImportMetadata>,
        failure: Option<ImportFailurePoint>,
    ) -> Result<ImportedMediaEvidence, StoreError> {
        self.import_inner(request, original, None, failure)
    }

    fn import_inner(
        &mut self,
        request: ImportMediaRequest,
        original: Option<OriginalImportMetadata>,
        compressed: Option<CompressedImportMetadata>,
        failure: Option<ImportFailurePoint>,
    ) -> Result<ImportedMediaEvidence, StoreError> {
        let title = super::conversation_titles::imported_title(&request.title);
        validate_request(&PrepareSessionRequest {
            title: title.clone(),
            origin: SessionOrigin::Import,
        })?;
        let mut source = match compressed.as_ref() {
            Some(metadata) => validate_compressed_import_source(&request.source_path, metadata)?,
            None => validate_import_source(&request.source_path)?,
        };
        let media_format = if compressed.is_some() {
            MEDIA_FORMAT_M4A_ALAC_OR_AAC
        } else {
            MEDIA_FORMAT_CAF_PCM_S16LE
        };
        let suffix = if compressed.is_some() { "m4a" } else { "caf" };
        let prepared = self.prepare_session_inner(
            PrepareSessionRequest {
                title,
                origin: SessionOrigin::Import,
            },
            None,
        )?;

        let session_id = prepared.session_id.clone();
        let import_result = (|| {
            interrupt_import_if(failure, ImportFailurePoint::PreparationDurable)?;

            let source_id = Uuid::now_v7().to_string();
            let track_id = Uuid::now_v7().to_string();
            let segment_id = Uuid::now_v7().to_string();
            let staging_relative_path = track_file_path(&track_id, &import_staging_file(suffix));
            let relative_path = track_file_path(&track_id, &import_file(suffix));
            let audio_directory = self.open_managed_audio_directory(&prepared.session_id.0)?;
            fd_fs::mkdirat(
                &audio_directory,
                &track_id,
                fd_fs::Mode::from_raw_mode(0o700),
            )
            .map_err(|_| {
                StoreError::IntegrityMismatch("managed import track could not be created")
            })?;
            let track_directory =
                open_managed_directory_at(&audio_directory, OsStr::new(&track_id))?;
            source.file.rewind()?;
            let staging_fd = fd_fs::openat(
                &track_directory,
                OsStr::new(&import_staging_file(suffix)),
                fd_fs::OFlags::WRONLY
                    | fd_fs::OFlags::CREATE
                    | fd_fs::OFlags::EXCL
                    | fd_fs::OFlags::CLOEXEC
                    | fd_fs::OFlags::NOFOLLOW,
                fd_fs::Mode::from_raw_mode(0o600),
            )
            .map_err(|_| {
                StoreError::IntegrityMismatch("managed import staging could not be created")
            })?;
            let mut staging = File::from(staging_fd);
            let staging_stat = fd_fs::fstat(&staging).map_err(|_| {
                StoreError::IntegrityMismatch("managed import staging identity is unavailable")
            })?;
            fd_fs::fsync(&track_directory).map_err(|_| {
                StoreError::IntegrityMismatch("managed import track was not synchronized")
            })?;
            fd_fs::fsync(&audio_directory).map_err(|_| {
                StoreError::IntegrityMismatch("managed import audio directory was not synchronized")
            })?;
            self.append_session_journal(
                &prepared.session_id.0,
                "media_import_copy_started",
                Some(&staging_relative_path),
                json!({
                    "track_id": track_id,
                    "staging_relative_path": staging_relative_path,
                    "file_device": staging_stat.st_dev as u64,
                    "file_inode": staging_stat.st_ino as u64,
                    "expected_byte_length": source.byte_length,
                    "expected_digest_sha256": source.digest_sha256,
                }),
            )?;
            let copied = std::io::copy(&mut source.file, &mut staging)?;
            if copied != source.byte_length {
                return Err(StoreError::IntegrityMismatch(
                    "managed import copy length changed",
                ));
            }
            staging.sync_all()?;
            drop(staging);
            fd_fs::fsync(&track_directory).map_err(|_| {
                StoreError::IntegrityMismatch("managed import track was not synchronized")
            })?;

            let staged = self.validate_import_media_file(
                &prepared.session_id.0,
                &staging_relative_path,
                source.byte_length,
                media_format,
                true,
            )?;
            if staged.digest_sha256.as_deref() != Some(source.digest_sha256.as_str())
                || (compressed.is_none()
                    && staged.recoverable_sample_count != Some(source.sample_count))
            {
                return Err(StoreError::IntegrityMismatch(
                    "managed import copy does not match the validated source",
                ));
            }
            revalidate_import_source(&source)?;
            revalidate_import_path(&request.source_path, &source)?;
            interrupt_import_if(failure, ImportFailurePoint::ManagedCopyComplete)?;

            let payload = json!({
                "source_id": source_id,
                "source_kind": IMPORT_SOURCE_KIND,
                "source_display_name": original.as_ref().map_or_else(
                    || request.source_path.file_name().and_then(OsStr::to_str).unwrap_or(IMPORTED_AUDIO_DISPLAY_NAME),
                    |metadata| metadata.display_name.as_str(),
                ),
                "original_media": original.as_ref().map(|metadata| json!({
                    "format": metadata.media_format,
                    "byte_length": metadata.byte_length,
                    "duration_nanoseconds": metadata.duration_nanoseconds,
                    "sample_rate_hz": metadata.sample_rate_hz,
                    "channel_count": metadata.channel_count,
                })),
                "track_id": track_id,
                "segment_id": segment_id,
                "staging_relative_path": staging_relative_path,
                "relative_path": relative_path,
                "media_format": media_format,
                "byte_length": source.byte_length,
                "sample_count": source.sample_count,
                "digest_sha256": source.digest_sha256,
            });
            let journal_record = self.append_session_journal(
                &prepared.session_id.0,
                "media_import_staged",
                Some(&relative_path),
                payload.clone(),
            )?;
            interrupt_import_if(failure, ImportFailurePoint::StagedJournalDurable)?;

            rename_import_entry(&track_directory, media_format)?;
            fd_fs::fsync(&track_directory).map_err(|_| {
                StoreError::IntegrityMismatch("managed import rename was not synchronized")
            })?;
            self.project_import(&prepared.session_id.0, &journal_record)?;
            let repeated_source = self
                .another_ready_import_has_digest(&source.digest_sha256, &prepared.session_id.0)?;

            Ok(ImportedMediaEvidence {
                session_id: prepared.session_id,
                relative_path,
                byte_length: source.byte_length,
                sample_count: source.sample_count,
                digest_sha256: source.digest_sha256,
                journal_version: JOURNAL_VERSION,
                last_journal_sequence: journal_record.body.sequence,
                original_untouched: true,
                ready_for_review: true,
                repeated_source,
            })
        })();

        match import_result {
            Ok(evidence) => Ok(evidence),
            Err(original_error) => match self.reconcile_import_attempt(&session_id.0)? {
                Some(evidence) => Ok(evidence),
                None => Err(original_error),
            },
        }
    }

    /// Revalidates an import and leases its identity-bound descriptor for native playback.
    pub fn lease_imported_playback(
        &self,
        session_id: &SessionId,
    ) -> Result<ImportedPlaybackLease, StoreError> {
        let media = ManagedPlaybackMedia::select(&self.connection, &session_id.0)?.ok_or(
            StoreError::InvalidState("managed playback evidence is unavailable"),
        )?;
        let ManagedPlaybackMedia {
            relative_path,
            sample_count: stored_sample_count,
            byte_length: stored_byte_length,
            segment_digest,
            source_digest: import_digest,
            device: stored_device,
            inode: stored_inode,
            media_format,
            ..
        } = &media;
        let sample_count = u64::try_from(*stored_sample_count)
            .map_err(|_| StoreError::IntegrityMismatch("managed sample count is invalid"))?;
        let byte_length = u64::try_from(*stored_byte_length)
            .map_err(|_| StoreError::IntegrityMismatch("managed byte length is invalid"))?;
        if media_format == MEDIA_FORMAT_M4A_ALAC_OR_AAC {
            validate_compressed_import_bounds(byte_length, sample_count)?;
        }
        if media_format == MEDIA_FORMAT_CAF_PCM_S16LE && byte_length > MAX_IMPORT_BYTES {
            return Err(StoreError::ImportSizeLimit);
        }
        if segment_digest != import_digest {
            return Err(StoreError::IntegrityMismatch(
                "managed media receipt and segment digest disagree",
            ));
        }
        let mut validated = self.validate_import_media_file(
            &session_id.0,
            relative_path,
            byte_length,
            media_format,
            true,
        )?;
        if !validated.matches_sealed_identity(
            u64::try_from(*stored_device).unwrap_or(0),
            u64::try_from(*stored_inode).unwrap_or(0),
            byte_length,
            import_digest,
        ) || (media_format == MEDIA_FORMAT_CAF_PCM_S16LE
            && validated.recoverable_sample_count != Some(sample_count))
            || validated.digest_sha256.as_deref() != Some(import_digest.as_str())
        {
            return Err(StoreError::IntegrityMismatch(
                "managed playback lease does not match durable evidence",
            ));
        }
        validated.file.rewind()?;
        Ok(ImportedPlaybackLease {
            file: validated.file,
            byte_length,
            digest_sha256: import_digest.clone(),
            media_format: media_format.clone(),
        })
    }

    /// Revalidates one exact recovered record and retains its descriptor for native playback.
    pub fn lease_recovered_playback(
        &self,
        session_id: &SessionId,
        source_id: &str,
        track_id: &str,
        segment_id: &str,
    ) -> Result<ImportedPlaybackLease, StoreError> {
        self.lease_capture_playback(session_id, source_id, track_id, segment_id, false)
    }

    pub fn lease_capture_playback(
        &self,
        session_id: &SessionId,
        source_id: &str,
        track_id: &str,
        segment_id: &str,
        allow_saved: bool,
    ) -> Result<ImportedPlaybackLease, StoreError> {
        let row = self
            .connection
            .query_row(
                &format!(
                    "SELECT segments.relative_path, segments.sample_count, segments.byte_length,
                    segments.digest, segments.file_device, segments.file_inode
             FROM sessions
             JOIN sources ON sources.session_id = sessions.id
             JOIN tracks ON tracks.session_id = sessions.id AND tracks.source_id = sources.id
             JOIN segments ON segments.session_id = sessions.id AND segments.track_id = tracks.id
             WHERE sessions.id = ?1
               AND sources.id = ?2
               AND tracks.id = ?3
               AND segments.id = ?4
               AND sessions.origin = 'capture'
               AND sessions.lifecycle = 'ready_for_review'
               AND segments.lifecycle = 'sealed'
               AND segments.seal_state = 'sealed'
               AND segments.recovery_state IN ('recovered', 'not_required')
               AND segments.media_format = ?6
               AND (?5 = 1 OR {})",
                    super::library_recovery::RECOVERED_SESSION_EVIDENCE_SQL
                ),
                params![
                    &session_id.0,
                    source_id,
                    track_id,
                    segment_id,
                    allow_saved,
                    MEDIA_FORMAT_CAF_PCM_S16LE
                ],
                |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, i64>(1)?,
                        row.get::<_, i64>(2)?,
                        row.get::<_, String>(3)?,
                        row.get::<_, i64>(4)?,
                        row.get::<_, i64>(5)?,
                    ))
                },
            )
            .map_err(missing_row("recovered playback evidence is unavailable"))?;
        let (relative_path, stored_samples, stored_bytes, digest, stored_device, stored_inode) =
            row;
        let sample_count = u64::try_from(stored_samples)
            .map_err(|_| StoreError::IntegrityMismatch("recovered sample count is invalid"))?;
        let byte_length = u64::try_from(stored_bytes)
            .map_err(|_| StoreError::IntegrityMismatch("recovered byte length is invalid"))?;
        let mut validated = self.validate_media_file(
            &session_id.0,
            &relative_path,
            MediaLengthRequirement::Exact(byte_length),
            true,
        )?;
        if !validated.matches_sealed(&SealedEvidence {
            device: u64::try_from(stored_device).unwrap_or(0),
            inode: u64::try_from(stored_inode).unwrap_or(0),
            byte_length,
            digest: &digest,
            sample_count,
            channels: None,
        }) {
            return Err(StoreError::IntegrityMismatch(
                "recovered playback lease does not match durable evidence",
            ));
        }
        validated.file.rewind()?;
        Ok(ImportedPlaybackLease {
            file: validated.file,
            byte_length,
            digest_sha256: digest,
            media_format: MEDIA_FORMAT_CAF_PCM_S16LE.to_owned(),
        })
    }

    fn reconcile_import_attempt(
        &mut self,
        session_id: &str,
    ) -> Result<Option<ImportedMediaEvidence>, StoreError> {
        let journal_path = self
            .session_directory(session_id)?
            .join(super::JOURNAL_NAME);
        let records = match super::validate_journal(&journal_path, session_id)? {
            super::JournalValidation::Valid(records) => records,
            _ => {
                return Err(StoreError::IntegrityMismatch(
                    "import journal is not recoverable",
                ));
            }
        };
        let disposition =
            self.reconcile_import(session_id, &records, RecoveryDisposition::Prepared)?;
        match disposition {
            RecoveryDisposition::ImportedMediaReady
            | RecoveryDisposition::ImportProjectionRepaired => {
                self.imported_media_evidence(session_id).map(Some)
            }
            RecoveryDisposition::ImportFailed => Ok(None),
            _ => Err(StoreError::IntegrityMismatch(
                "failed import did not reach a terminal disposition",
            )),
        }
    }

    fn imported_media_evidence(
        &self,
        session_id: &str,
    ) -> Result<ImportedMediaEvidence, StoreError> {
        let (relative_path, byte_length, sample_count, digest_sha256) = self.connection.query_row(
            "SELECT imports.relative_path, segments.byte_length,
                        segments.sample_count, imports.source_digest
                 FROM imports
                 JOIN segments ON segments.session_id = imports.session_id
                              AND segments.relative_path = imports.relative_path
                 JOIN sessions ON sessions.id = imports.session_id
                 WHERE imports.session_id = ?1
                   AND sessions.lifecycle = 'ready_for_review'
                   AND segments.lifecycle = 'sealed'",
            [session_id],
            |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, i64>(1)?,
                    row.get::<_, i64>(2)?,
                    row.get::<_, String>(3)?,
                ))
            },
        )?;
        let journal_path = self
            .session_directory(session_id)?
            .join(super::JOURNAL_NAME);
        let records = match super::validate_journal(&journal_path, session_id)? {
            super::JournalValidation::Valid(records) => records,
            _ => {
                return Err(StoreError::IntegrityMismatch(
                    "import journal is not recoverable",
                ));
            }
        };
        let staged = records
            .iter()
            .find(|record| record.body.event_kind == "media_import_staged")
            .ok_or(StoreError::IntegrityMismatch("import evidence is missing"))?;
        let repeated_source = self.another_ready_import_has_digest(&digest_sha256, session_id)?;
        Ok(ImportedMediaEvidence {
            session_id: SessionId(session_id.to_owned()),
            relative_path,
            byte_length: u64::try_from(byte_length)
                .map_err(|_| StoreError::IntegrityMismatch("import byte length is invalid"))?,
            sample_count: u64::try_from(sample_count)
                .map_err(|_| StoreError::IntegrityMismatch("import sample count is invalid"))?,
            digest_sha256,
            journal_version: JOURNAL_VERSION,
            last_journal_sequence: staged.body.sequence,
            original_untouched: true,
            ready_for_review: true,
            repeated_source,
        })
    }

    fn another_ready_import_has_digest(
        &self,
        digest: &str,
        session_id: &str,
    ) -> Result<bool, StoreError> {
        let count: i64 = self.connection.query_row(
            "SELECT COUNT(*)
             FROM imports
             JOIN sessions ON sessions.id = imports.session_id
             WHERE imports.source_digest = ?1
               AND sessions.id != ?2
               AND sessions.lifecycle = 'ready_for_review'",
            params![digest, session_id],
            |row| row.get(0),
        )?;
        Ok(count > 0)
    }

    pub(super) fn reconcile_import(
        &mut self,
        session_id: &str,
        records: &[JournalRecord],
        base: RecoveryDisposition,
    ) -> Result<RecoveryDisposition, StoreError> {
        let _writer = self.write_guard()?;
        let (origin, lifecycle): (String, SessionLifecycle) = self.connection.query_row(
            "SELECT origin, lifecycle FROM sessions WHERE id = ?1",
            [session_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        if origin != "import" {
            return Ok(base);
        }

        let failures: Vec<_> = records
            .iter()
            .filter(|record| record.body.event_kind == "media_import_failed")
            .collect();
        if !failures.is_empty() {
            if failures.len() != 1 || failures[0].body.sequence != records.len() as u64 {
                return Ok(RecoveryDisposition::IntegrityMismatch);
            }
            if lifecycle == SessionLifecycle::Preparing {
                self.project_import_failure(session_id, failures[0])?;
            } else if lifecycle != SessionLifecycle::Deleted {
                return Ok(RecoveryDisposition::IntegrityMismatch);
            }
            return Ok(RecoveryDisposition::ImportFailed);
        }

        let imports: Vec<_> = records
            .iter()
            .filter(|record| record.body.event_kind == "media_import_staged")
            .collect();
        if imports.is_empty() {
            self.cleanup_unstaged_import(session_id, records)?;
            return self.tombstone_import(session_id, "before_durable_stage");
        }
        if imports.len() != 1 || imports[0].body.sequence != records.len() as u64 {
            return Ok(RecoveryDisposition::IntegrityMismatch);
        }
        let record = imports[0];
        let payload = &record.body.payload;
        let paths = validate_import_paths(payload)?;
        let track_directory = self.managed_import_track_directory(session_id, &paths.track_id)?;
        let suffix = if paths.media_format == MEDIA_FORMAT_M4A_ALAC_OR_AAC {
            "m4a"
        } else {
            "caf"
        };
        if !managed_import_entry_exists(&track_directory, OsStr::new(&import_file(suffix)))? {
            if !managed_import_entry_exists(
                &track_directory,
                OsStr::new(&import_staging_file(suffix)),
            )? {
                return self.tombstone_import(session_id, "staged_media_missing");
            }
            rename_import_entry(&track_directory, paths.media_format)?;
            fd_fs::fsync(&track_directory).map_err(|_| {
                StoreError::IntegrityMismatch("recovered import rename was not synchronized")
            })?;
        }
        let already_projected: bool = self.connection.query_row(
            "SELECT EXISTS(SELECT 1 FROM imports WHERE session_id = ?1)",
            [session_id],
            |row| row.get(0),
        )?;
        if already_projected {
            return Ok(RecoveryDisposition::ImportedMediaReady);
        }
        self.project_import(session_id, record)?;
        Ok(RecoveryDisposition::ImportProjectionRepaired)
    }

    fn tombstone_import(
        &mut self,
        session_id: &str,
        reason: &str,
    ) -> Result<RecoveryDisposition, StoreError> {
        let payload = json!({ "reason": reason });
        let journal_record =
            self.append_session_journal(session_id, "media_import_failed", None, payload.clone())?;
        self.project_import_failure(session_id, &journal_record)?;
        Ok(RecoveryDisposition::ImportFailed)
    }

    fn cleanup_unstaged_import(
        &self,
        session_id: &str,
        records: &[JournalRecord],
    ) -> Result<(), StoreError> {
        let intents = records
            .iter()
            .filter(|record| record.body.event_kind == "media_import_copy_started")
            .collect::<Vec<_>>();
        if intents.len() > 1 {
            return Err(StoreError::IntegrityMismatch(
                "managed import has multiple copy intents",
            ));
        }
        let audio_directory = self.open_managed_audio_directory(session_id)?;
        let audio_path = self.session_directory(session_id)?.join(AUDIO_DIRECTORY);
        let entries = fs::read_dir(&audio_path)?.collect::<Result<Vec<_>, _>>()?;
        if entries.is_empty() {
            return Ok(());
        }
        if entries.len() != 1 {
            return Err(StoreError::IntegrityMismatch(
                "unstaged import audio directory is not uniquely owned",
            ));
        }
        let entry = &entries[0];
        let track_name = entry.file_name();
        let track_id = track_name.to_str().ok_or(StoreError::IntegrityMismatch(
            "unstaged import track ID is invalid",
        ))?;
        if Uuid::parse_str(track_id).is_err()
            || entry.file_type()?.is_symlink()
            || !entry.file_type()?.is_dir()
        {
            return Err(StoreError::IntegrityMismatch(
                "unstaged import track is not a managed UUID directory",
            ));
        }
        let track_directory = open_managed_directory_at(&audio_directory, &track_name)?;
        let track_path = audio_path.join(&track_name);
        let track_entries = fs::read_dir(&track_path)?.collect::<Result<Vec<_>, _>>()?;
        let staging_name = if let Some(intent) = intents.first() {
            let staged = payload_string(&intent.body.payload, "staging_relative_path")?;
            if staged == format!("audio/{track_id}/.importing.m4a") {
                ".importing.m4a"
            } else if staged == format!("audio/{track_id}/.importing.caf") {
                ".importing.caf"
            } else {
                return Err(StoreError::IntegrityMismatch(
                    "unstaged import path is invalid",
                ));
            }
        } else if track_entries
            .first()
            .is_some_and(|entry| entry.file_name() == OsStr::new(".importing.m4a"))
        {
            ".importing.m4a"
        } else {
            ".importing.caf"
        };
        if track_entries.len() > 1
            || track_entries
                .first()
                .is_some_and(|entry| entry.file_name() != OsStr::new(staging_name))
        {
            return Err(StoreError::IntegrityMismatch(
                "unstaged import track contains unexpected media",
            ));
        }

        if let Some(intent) = intents.first() {
            let payload = &intent.body.payload;
            if payload_string(payload, "track_id")? != track_id
                || payload_string(payload, "staging_relative_path")?
                    != track_file_path(track_id, staging_name)
            {
                return Err(StoreError::IntegrityMismatch(
                    "unstaged import cleanup intent does not match its target",
                ));
            }
            if track_entries.is_empty() {
                fd_fs::unlinkat(&audio_directory, &track_name, fd_fs::AtFlags::REMOVEDIR).map_err(
                    |_| {
                        StoreError::IntegrityMismatch(
                            "empty unstaged import track could not be removed",
                        )
                    },
                )?;
                fd_fs::fsync(&audio_directory).map_err(|_| {
                    StoreError::IntegrityMismatch(
                        "unstaged import audio cleanup was not synchronized",
                    )
                })?;
                return Ok(());
            }
            let staging_fd = fd_fs::openat(
                &track_directory,
                OsStr::new(staging_name),
                fd_fs::OFlags::RDONLY | fd_fs::OFlags::CLOEXEC | fd_fs::OFlags::NOFOLLOW,
                fd_fs::Mode::empty(),
            )
            .map_err(|_| {
                StoreError::IntegrityMismatch("unstaged import media could not be rebound")
            })?;
            let staging_stat = fd_fs::fstat(&staging_fd).map_err(|_| {
                StoreError::IntegrityMismatch("unstaged import media identity is unavailable")
            })?;
            if fd_fs::FileType::from_raw_mode(staging_stat.st_mode) != fd_fs::FileType::RegularFile
                || staging_stat.st_dev as u64 != payload_u64(payload, "file_device")?
                || staging_stat.st_ino as u64 != payload_u64(payload, "file_inode")?
            {
                return Err(StoreError::IntegrityMismatch(
                    "unstaged import media no longer matches cleanup authority",
                ));
            }
        } else if let Some(staging_entry) = track_entries.first() {
            let metadata = fs::symlink_metadata(staging_entry.path())?;
            if metadata.file_type().is_symlink() || !metadata.is_file() || metadata.len() != 0 {
                return Err(StoreError::IntegrityMismatch(
                    "unjournaled import media is not an empty staging file",
                ));
            }
        }

        if !track_entries.is_empty() {
            fd_fs::unlinkat(
                &track_directory,
                OsStr::new(staging_name),
                fd_fs::AtFlags::empty(),
            )
            .map_err(|_| {
                StoreError::IntegrityMismatch("unstaged import media could not be removed")
            })?;
            fd_fs::fsync(&track_directory).map_err(|_| {
                StoreError::IntegrityMismatch("unstaged import track cleanup was not synchronized")
            })?;
        }
        fd_fs::unlinkat(&audio_directory, &track_name, fd_fs::AtFlags::REMOVEDIR).map_err(
            |_| StoreError::IntegrityMismatch("unstaged import track could not be removed"),
        )?;
        fd_fs::fsync(&audio_directory).map_err(|_| {
            StoreError::IntegrityMismatch("unstaged import audio cleanup was not synchronized")
        })?;
        Ok(())
    }

    fn project_import_failure(
        &mut self,
        session_id: &str,
        journal_record: &JournalRecord,
    ) -> Result<(), StoreError> {
        let payload = &journal_record.body.payload;
        let reason = payload_string(payload, "reason")?;
        if !matches!(reason, "before_durable_stage" | "staged_media_missing") {
            return Err(StoreError::IntegrityMismatch(
                "import failure reason is unsupported",
            ));
        }
        let transaction = self.connection.transaction()?;
        let changed = transaction.execute(
            "UPDATE sessions
             SET lifecycle = 'deleted', health = 'degraded', media_files_open = 0,
                 updated_at_ms = ?2
             WHERE id = ?1 AND origin = 'import' AND lifecycle = 'preparing'",
            params![session_id, journal_record.body.wall_time_milliseconds],
        )?;
        if changed != 1 {
            return Err(StoreError::InvalidState(
                "import failure projection is not awaiting evidence",
            ));
        }
        insert_journaled_event(&transaction, journal_record, "media_import_failed")?;
        transaction.commit()?;
        Ok(())
    }

    fn project_import(
        &mut self,
        session_id: &str,
        journal_record: &JournalRecord,
    ) -> Result<(), StoreError> {
        let payload = &journal_record.body.payload;
        let paths = validate_import_paths(payload)?;
        let source_id = payload_string(payload, "source_id")?;
        let track_id = paths.track_id.as_str();
        let segment_id = payload_string(payload, "segment_id")?;
        let relative_path = paths.relative_path.as_str();
        let byte_length = payload_u64(payload, "byte_length")?;
        let sample_count = payload_u64(payload, "sample_count")?;
        let digest_sha256 = payload_string(payload, "digest_sha256")?;
        let media_format = payload_string(payload, "media_format")?;
        let validated = self.validate_import_media_file(
            session_id,
            relative_path,
            byte_length,
            media_format,
            true,
        )?;
        if validated.digest_sha256.as_deref() != Some(digest_sha256)
            || (media_format == MEDIA_FORMAT_CAF_PCM_S16LE
                && validated.recoverable_sample_count != Some(sample_count))
        {
            return Err(StoreError::IntegrityMismatch(
                "managed import evidence does not match its file",
            ));
        }

        let now = wall_time_milliseconds();
        let transaction = self.connection.transaction()?;
        let lifecycle: SessionLifecycle = transaction.query_row(
            "SELECT lifecycle FROM sessions WHERE id = ?1 AND origin = 'import'",
            [session_id],
            |row| row.get(0),
        )?;
        if lifecycle != SessionLifecycle::Preparing {
            return Err(StoreError::InvalidState(
                "import session is not awaiting managed media",
            ));
        }
        transaction.execute(
            "INSERT INTO sources (id, schema_version, session_id, kind, display_name, lifecycle)
             VALUES (?1, ?2, ?3, ?4, ?5, 'sealed')",
            params![
                source_id,
                SCHEMA_VERSION,
                session_id,
                IMPORT_SOURCE_KIND,
                payload_string(payload, "source_display_name")?
            ],
        )?;
        transaction.execute(
            "INSERT INTO tracks (id, schema_version, session_id, source_id, kind, lifecycle)
             VALUES (?1, ?2, ?3, ?4, 'audio', 'sealed')",
            params![track_id, SCHEMA_VERSION, session_id, source_id],
        )?;
        transaction.execute(
            "INSERT INTO segments (
                id, schema_version, session_id, track_id, sequence, relative_path,
                lifecycle, original_start, mapped_start_ns, media_format,
                sample_count, byte_length, digest, seal_state, recovery_state,
                open_token, writer_generation, file_device, file_inode
             ) VALUES (?1, ?2, ?3, ?4, 0, ?5, 'sealed', 0, 0, ?6,
                       ?7, ?8, ?9, 'sealed', 'not_required', NULL, 0, ?10, ?11)",
            params![
                segment_id,
                SCHEMA_VERSION,
                session_id,
                track_id,
                relative_path,
                media_format,
                sample_count as i64,
                byte_length as i64,
                digest_sha256,
                validated.device as i64,
                validated.inode as i64,
            ],
        )?;
        transaction.execute(
            "INSERT INTO imports (
                id, schema_version, session_id, relative_path, source_digest, created_at_ms
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![
                Uuid::now_v7().to_string(),
                SCHEMA_VERSION,
                session_id,
                relative_path,
                digest_sha256,
                now
            ],
        )?;
        insert_journaled_event(&transaction, journal_record, "media_imported")?;
        transaction.execute(
            "UPDATE sessions
             SET lifecycle = 'ready_for_review', media_files_open = 0, updated_at_ms = ?2
             WHERE id = ?1 AND origin = 'import' AND lifecycle = 'preparing'",
            params![session_id, now],
        )?;
        transaction.commit()?;
        Ok(())
    }

    fn managed_import_track_directory(
        &self,
        session_id: &str,
        track_id: &str,
    ) -> Result<OwnedFd, StoreError> {
        let audio_directory = self.open_managed_audio_directory(session_id)?;
        open_managed_directory_at(&audio_directory, OsStr::new(track_id))
    }
}

fn interrupt_import_if(
    selected: Option<ImportFailurePoint>,
    current: ImportFailurePoint,
) -> Result<(), StoreError> {
    if selected == Some(current) {
        return Err(StoreError::IntegrityMismatch(
            "simulated managed import interruption",
        ));
    }
    Ok(())
}

pub(super) fn cleanup_stale_playback_snapshot_placeholders(
    managed_root: &Path,
) -> Result<(), StoreError> {
    cleanup_stale_playback_snapshot_placeholders_with_hook(managed_root, |_| {})
}

fn cleanup_stale_playback_snapshot_placeholders_with_hook(
    managed_root: &Path,
    mut after_inspection: impl FnMut(&Path),
) -> Result<(), StoreError> {
    // A crash can occur only after the empty file is created and before it is unlinked.
    // Atomically quarantine that zero-byte evidence instead of deleting by pathname: a
    // same-user replacement is restored and preserved, while a matched tombstone remains
    // recoverable evidence and is ignored by every library/media lookup.
    let managed_directory = open_managed_directory(managed_root)?;
    let mut quarantined = false;
    for entry in fs::read_dir(managed_root)? {
        let entry = entry?;
        let file_name = entry.file_name();
        let Some(name) = file_name.to_str() else {
            continue;
        };
        let Some(identifier) = name
            .strip_prefix(PLAYBACK_SNAPSHOT_PREFIX)
            .and_then(|value| value.strip_suffix(PLAYBACK_SNAPSHOT_SUFFIX))
        else {
            continue;
        };
        if Uuid::parse_str(identifier).is_err() {
            continue;
        }
        let inspected_fd = fd_fs::openat(
            &managed_directory,
            &file_name,
            fd_fs::OFlags::RDONLY | fd_fs::OFlags::CLOEXEC | fd_fs::OFlags::NOFOLLOW,
            fd_fs::Mode::empty(),
        )
        .map_err(|_| {
            StoreError::IntegrityMismatch("stale playback placeholder changed before recovery")
        })?;
        let inspected_stat = fd_fs::fstat(&inspected_fd).map_err(|_| {
            StoreError::IntegrityMismatch("stale playback placeholder identity is unavailable")
        })?;
        if fd_fs::FileType::from_raw_mode(inspected_stat.st_mode) != fd_fs::FileType::RegularFile
            || inspected_stat.st_size != 0
        {
            return Err(StoreError::IntegrityMismatch(
                "stale playback snapshot placeholder is not an empty regular file",
            ));
        }
        after_inspection(&entry.path());
        let quarantine_name = format!("{PLAYBACK_QUARANTINE_PREFIX}{}", Uuid::now_v7());
        fd_fs::renameat_with(
            &managed_directory,
            &file_name,
            &managed_directory,
            OsStr::new(&quarantine_name),
            fd_fs::RenameFlags::NOREPLACE,
        )
        .map_err(|_| {
            StoreError::IntegrityMismatch("stale playback placeholder could not be quarantined")
        })?;
        let quarantined_fd = fd_fs::openat(
            &managed_directory,
            OsStr::new(&quarantine_name),
            fd_fs::OFlags::RDONLY | fd_fs::OFlags::CLOEXEC | fd_fs::OFlags::NOFOLLOW,
            fd_fs::Mode::empty(),
        );
        let disposition = quarantined_fd.and_then(|fd| fd_fs::fstat(&fd));
        let identity_matches = disposition.is_ok_and(|stat| {
            stat.st_dev == inspected_stat.st_dev
                && stat.st_ino == inspected_stat.st_ino
                && stat.st_size == inspected_stat.st_size
                && fd_fs::FileType::from_raw_mode(stat.st_mode) == fd_fs::FileType::RegularFile
        });
        if !identity_matches {
            let _ = fd_fs::renameat_with(
                &managed_directory,
                OsStr::new(&quarantine_name),
                &managed_directory,
                &file_name,
                fd_fs::RenameFlags::NOREPLACE,
            );
            return Err(StoreError::IntegrityMismatch(
                "quarantined playback placeholder does not match the inspected object",
            ));
        }
        quarantined = true;
    }
    if quarantined {
        fd_fs::fsync(&managed_directory).map_err(|_| {
            StoreError::IntegrityMismatch("stale playback snapshot quarantine was not synchronized")
        })?;
    }
    Ok(())
}

fn validate_import_paths(payload: &Value) -> Result<ImportPaths, StoreError> {
    let source_id = payload_string(payload, "source_id")?;
    let track_id = payload_string(payload, "track_id")?;
    let segment_id = payload_string(payload, "segment_id")?;
    if [source_id, track_id, segment_id]
        .iter()
        .any(|value| Uuid::parse_str(value).is_err())
    {
        return Err(StoreError::IntegrityMismatch(
            "managed import identity is invalid",
        ));
    }
    let media_format = payload_string(payload, "media_format")?;
    if payload_string(payload, "source_kind")? != IMPORT_SOURCE_KIND
        || !matches!(
            media_format,
            MEDIA_FORMAT_CAF_PCM_S16LE | MEDIA_FORMAT_M4A_ALAC_OR_AAC
        )
    {
        return Err(StoreError::IntegrityMismatch(
            "managed import kind or format is invalid",
        ));
    }
    let suffix = if media_format == MEDIA_FORMAT_M4A_ALAC_OR_AAC {
        "m4a"
    } else {
        "caf"
    };
    let staging_relative_path = track_file_path(track_id, &import_staging_file(suffix));
    let relative_path = track_file_path(track_id, &import_file(suffix));
    if payload_string(payload, "staging_relative_path")? != staging_relative_path
        || payload_string(payload, "relative_path")? != relative_path
    {
        return Err(StoreError::IntegrityMismatch(
            "managed import path is not the generated destination",
        ));
    }
    if media_format == MEDIA_FORMAT_CAF_PCM_S16LE {
        validate_import_bounds(
            payload_u64(payload, "byte_length")?,
            payload_u64(payload, "sample_count")?,
        )?;
    } else {
        validate_compressed_import_bounds(
            payload_u64(payload, "byte_length")?,
            payload_u64(payload, "sample_count")?,
        )?;
    }
    let digest = payload_string(payload, "digest_sha256")?;
    if digest.len() != 64 || !digest.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err(StoreError::IntegrityMismatch(
            "managed import digest is invalid",
        ));
    }
    Ok(ImportPaths {
        track_id: track_id.to_owned(),
        relative_path,
        media_format: if media_format == MEDIA_FORMAT_M4A_ALAC_OR_AAC {
            MEDIA_FORMAT_M4A_ALAC_OR_AAC
        } else {
            MEDIA_FORMAT_CAF_PCM_S16LE
        },
    })
}

fn managed_import_entry_exists(
    track_directory: &OwnedFd,
    name: &OsStr,
) -> Result<bool, StoreError> {
    let entry = match fd_fs::openat(
        track_directory,
        name,
        fd_fs::OFlags::RDONLY | fd_fs::OFlags::CLOEXEC | fd_fs::OFlags::NOFOLLOW,
        fd_fs::Mode::empty(),
    ) {
        Ok(entry) => entry,
        Err(error) if error == rustix::io::Errno::NOENT => return Ok(false),
        Err(_) => {
            return Err(StoreError::IntegrityMismatch(
                "managed import entry is missing, replaced, or symlinked",
            ));
        }
    };
    let stat = fd_fs::fstat(&entry)
        .map_err(|_| StoreError::IntegrityMismatch("managed import entry could not be read"))?;
    if fd_fs::FileType::from_raw_mode(stat.st_mode) != fd_fs::FileType::RegularFile {
        return Err(StoreError::IntegrityMismatch(
            "managed import entry is not a regular file",
        ));
    }
    Ok(true)
}

fn rename_import_entry(track_directory: &OwnedFd, media_format: &str) -> Result<(), StoreError> {
    let suffix = if media_format == MEDIA_FORMAT_M4A_ALAC_OR_AAC {
        "m4a"
    } else {
        "caf"
    };
    fd_fs::renameat_with(
        track_directory,
        OsStr::new(&import_staging_file(suffix)),
        track_directory,
        OsStr::new(&import_file(suffix)),
        fd_fs::RenameFlags::NOREPLACE,
    )
    .map_err(|_| StoreError::IntegrityMismatch("managed import rename could not be completed"))
}

fn validate_import_bounds(byte_length: u64, sample_count: u64) -> Result<(), StoreError> {
    if byte_length > MAX_IMPORT_BYTES {
        return Err(StoreError::ImportSizeLimit);
    }
    if byte_length < CAF_HEADER.len() as u64 {
        return Err(StoreError::InvalidRequest(
            "import source is too short to be a CAF",
        ));
    }
    if sample_count > MAX_IMPORT_SAMPLES {
        return Err(StoreError::ImportDurationLimit);
    }
    if sample_count == 0 {
        return Err(StoreError::InvalidRequest(
            "import source contains no audio samples",
        ));
    }
    Ok(())
}

pub(super) fn validate_compressed_import_bounds(
    byte_length: u64,
    sample_count: u64,
) -> Result<(), StoreError> {
    if byte_length > MAX_COMPRESSED_IMPORT_BYTES {
        return Err(StoreError::ImportSizeLimit);
    }
    if byte_length < 12 || sample_count == 0 {
        return Err(StoreError::InvalidRequest(
            "compressed import has no supported audio",
        ));
    }
    if sample_count > MAX_IMPORT_SAMPLES {
        return Err(StoreError::ImportDurationLimit);
    }
    Ok(())
}

fn has_m4a_file_type(file: &mut File) -> Result<bool, StoreError> {
    file.rewind()?;
    let mut header = [0_u8; 12];
    file.read_exact(&mut header)?;
    Ok(&header[4..8] == b"ftyp" && matches!(&header[8..12], b"M4A " | b"mp42" | b"isom"))
}

fn validate_compressed_import_source(
    path: &Path,
    metadata: &CompressedImportMetadata,
) -> Result<ValidatedImportSource, StoreError> {
    if path.as_os_str().is_empty() || fs::symlink_metadata(path)?.file_type().is_symlink() {
        return Err(StoreError::InvalidRequest(
            "compressed import must be a regular file",
        ));
    }
    let fd = fd_fs::open(
        path,
        fd_fs::OFlags::RDONLY | fd_fs::OFlags::CLOEXEC | fd_fs::OFlags::NOFOLLOW,
        fd_fs::Mode::empty(),
    )
    .map_err(|_| StoreError::InvalidRequest("compressed import could not be opened safely"))?;
    let mut file = File::from(fd);
    let stat = fd_fs::fstat(&file)
        .map_err(|_| StoreError::IntegrityMismatch("compressed source identity is unavailable"))?;
    if fd_fs::FileType::from_raw_mode(stat.st_mode) != fd_fs::FileType::RegularFile {
        return Err(StoreError::InvalidRequest(
            "compressed import must be a regular file",
        ));
    }
    let byte_length = u64::try_from(stat.st_size)
        .map_err(|_| StoreError::InvalidRequest("compressed source length is invalid"))?;
    validate_compressed_import_bounds(byte_length, metadata.sample_count)?;
    if byte_length != metadata.original.byte_length || !has_m4a_file_type(&mut file)? {
        return Err(StoreError::InvalidRequest(
            "compressed source does not match its M4A probe",
        ));
    }
    file.rewind()?;
    let digest_sha256 = sha256_to_end(&mut file)?;
    revalidate_stat(&file, stat.st_dev as u64, stat.st_ino as u64, byte_length)?;
    if digest_sha256 != metadata.digest_sha256 {
        return Err(StoreError::IntegrityMismatch(
            "compressed source changed since its native decode probe",
        ));
    }
    Ok(ValidatedImportSource {
        file,
        byte_length,
        sample_count: metadata.sample_count,
        digest_sha256,
        device: stat.st_dev as u64,
        inode: stat.st_ino as u64,
    })
}

impl SessionStore {
    pub(super) fn validate_import_media_file(
        &self,
        session_id: &str,
        relative_path: &str,
        byte_length: u64,
        media_format: &str,
        calculate_digest: bool,
    ) -> Result<ValidatedMediaFile, StoreError> {
        if media_format == MEDIA_FORMAT_CAF_PCM_S16LE {
            return self.validate_media_file(
                session_id,
                relative_path,
                MediaLengthRequirement::Exact(byte_length),
                true,
            );
        }
        if media_format != MEDIA_FORMAT_M4A_ALAC_OR_AAC
            || !relative_path.starts_with("audio/")
            || !relative_path.ends_with(".m4a")
            || Path::new(relative_path).components().count() != 3
        {
            return Err(StoreError::IntegrityMismatch(
                "compressed import path or format is invalid",
            ));
        }
        validate_compressed_import_bounds(byte_length, 1)?;
        let parts: Vec<_> = Path::new(relative_path).components().collect();
        let [
            std::path::Component::Normal(audio),
            std::path::Component::Normal(track),
            std::path::Component::Normal(name),
        ] = parts.as_slice()
        else {
            return Err(StoreError::IntegrityMismatch(
                "compressed import path is invalid",
            ));
        };
        if audio != &OsStr::new("audio")
            || (name != &OsStr::new(".importing.m4a") && name != &OsStr::new("000000-import.m4a"))
        {
            return Err(StoreError::IntegrityMismatch(
                "compressed import destination is invalid",
            ));
        }
        let audio_directory = self.open_managed_audio_directory(session_id)?;
        let track_directory = open_managed_directory_at(&audio_directory, track)?;
        let fd = fd_fs::openat(
            &track_directory,
            *name,
            fd_fs::OFlags::RDONLY | fd_fs::OFlags::CLOEXEC | fd_fs::OFlags::NOFOLLOW,
            fd_fs::Mode::empty(),
        )
        .map_err(|_| {
            StoreError::IntegrityMismatch("compressed managed media is missing or replaced")
        })?;
        let mut file = File::from(fd);
        let stat = fd_fs::fstat(&file).map_err(|_| {
            StoreError::IntegrityMismatch("compressed managed media identity is unavailable")
        })?;
        let identity = sealed_media_identity::media_identity(&file)?;
        if identity.0 != stat.st_dev as u64
            || identity.1 != stat.st_ino as u64
            || identity.2 != byte_length
        {
            return Err(StoreError::IntegrityMismatch(
                "compressed media changed before hashing",
            ));
        }
        if fd_fs::FileType::from_raw_mode(stat.st_mode) != fd_fs::FileType::RegularFile
            || stat.st_size != byte_length as i64
            || !has_m4a_file_type(&mut file)?
        {
            return Err(StoreError::IntegrityMismatch(
                "compressed managed media format or length changed",
            ));
        }
        file.rewind()?;
        let digest_sha256 = if calculate_digest {
            Some(sha256_of_length(
                &mut file,
                byte_length,
                "compressed managed media ended early",
            )?)
        } else {
            None
        };
        if calculate_digest && file.read(&mut [0_u8; 1])? != 0 {
            return Err(StoreError::IntegrityMismatch(
                "compressed managed media grew",
            ));
        }
        if calculate_digest {
            self.digest_memo.borrow_mut().computed();
        }
        #[cfg(test)]
        self.run_media_validation_hook();
        if sealed_media_identity::media_identity(&file)? != identity {
            return Err(StoreError::IntegrityMismatch(
                "compressed media changed during hashing",
            ));
        }
        let current_audio = self.open_managed_audio_directory(session_id)?;
        let current_track = open_managed_directory_at(&current_audio, track)?;
        let rebound = fd_fs::openat(
            &current_track,
            *name,
            fd_fs::OFlags::RDONLY | fd_fs::OFlags::CLOEXEC | fd_fs::OFlags::NOFOLLOW,
            fd_fs::Mode::empty(),
        )
        .map_err(|_| {
            StoreError::IntegrityMismatch("compressed managed media changed during validation")
        })?;
        let after = fd_fs::fstat(&rebound).map_err(|_| {
            StoreError::IntegrityMismatch("compressed managed media identity changed")
        })?;
        if after.st_dev != stat.st_dev
            || after.st_ino != stat.st_ino
            || after.st_size != stat.st_size
            || sealed_media_identity::media_identity(&File::from(rebound))? != identity
        {
            return Err(StoreError::IntegrityMismatch(
                "compressed managed media was replaced",
            ));
        }
        file.rewind()?;
        Ok(ValidatedMediaFile {
            file,
            identity,
            byte_length,
            device: stat.st_dev as u64,
            inode: stat.st_ino as u64,
            digest_sha256,
            recoverable_sample_count: None,
            channels: None,
        })
    }
}

fn validate_import_source(path: &Path) -> Result<ValidatedImportSource, StoreError> {
    if path.as_os_str().is_empty() {
        return Err(StoreError::InvalidRequest("import path is empty"));
    }
    let metadata = fs::symlink_metadata(path)?;
    if metadata.file_type().is_symlink() || !metadata.is_file() {
        return Err(StoreError::InvalidRequest(
            "import source must be a regular file, not a symlink",
        ));
    }
    let source_fd = fd_fs::open(
        path,
        fd_fs::OFlags::RDONLY | fd_fs::OFlags::CLOEXEC | fd_fs::OFlags::NOFOLLOW,
        fd_fs::Mode::empty(),
    )
    .map_err(|_| StoreError::InvalidRequest("import source could not be opened safely"))?;
    let mut file = File::from(source_fd);
    let stat = fd_fs::fstat(&file)
        .map_err(|_| StoreError::IntegrityMismatch("import source identity could not be read"))?;
    if fd_fs::FileType::from_raw_mode(stat.st_mode) != fd_fs::FileType::RegularFile {
        return Err(StoreError::InvalidRequest(
            "import source is not a regular file",
        ));
    }
    let byte_length = u64::try_from(stat.st_size)
        .map_err(|_| StoreError::InvalidRequest("import source length is invalid"))?;
    validate_import_bounds(byte_length, 1)?;
    let mut header = [0_u8; 8];
    file.read_exact(&mut header)?;
    if &header != CAF_HEADER {
        return Err(StoreError::InvalidRequest(
            "import source is not a supported CAF file",
        ));
    }
    file.rewind()?;
    let inspection = inspect_pcm_caf(&mut file, byte_length)?.ok_or(StoreError::InvalidRequest(
        "import source is not recoverable mono PCM CAF",
    ))?;
    let sample_count = inspection
        .sample_count
        .filter(|_| inspection.channels == 1)
        .ok_or(StoreError::InvalidRequest(
            "import source is not recoverable mono PCM CAF",
        ))?;
    validate_import_bounds(byte_length, sample_count)?;
    file.rewind()?;
    let digest_sha256 = sha256_to_end(&mut file)?;
    revalidate_stat(&file, stat.st_dev as u64, stat.st_ino as u64, byte_length)?;
    Ok(ValidatedImportSource {
        file,
        byte_length,
        sample_count,
        digest_sha256,
        device: stat.st_dev as u64,
        inode: stat.st_ino as u64,
    })
}

fn revalidate_import_source(source: &ValidatedImportSource) -> Result<(), StoreError> {
    revalidate_stat(
        &source.file,
        source.device,
        source.inode,
        source.byte_length,
    )
}

/// The open descriptor can still name the file that was removed from the
/// selected path. Admission also requires that path to be the same regular file.
fn revalidate_import_path(path: &Path, source: &ValidatedImportSource) -> Result<(), StoreError> {
    let metadata = fs::symlink_metadata(path)
        .map_err(|_| StoreError::IntegrityMismatch("import source changed during admission"))?;
    let same_file = metadata.is_file()
        && !metadata.file_type().is_symlink()
        && metadata.len() == source.byte_length
        && std::os::unix::fs::MetadataExt::dev(&metadata) == source.device
        && std::os::unix::fs::MetadataExt::ino(&metadata) == source.inode;
    if same_file {
        Ok(())
    } else {
        Err(StoreError::IntegrityMismatch(
            "import source changed during admission",
        ))
    }
}

fn revalidate_stat(
    file: &File,
    expected_device: u64,
    expected_inode: u64,
    expected_length: u64,
) -> Result<(), StoreError> {
    let stat = fd_fs::fstat(file)
        .map_err(|_| StoreError::IntegrityMismatch("import source could not be revalidated"))?;
    if stat.st_dev as u64 != expected_device
        || stat.st_ino as u64 != expected_inode
        || stat.st_size as u64 != expected_length
    {
        return Err(StoreError::IntegrityMismatch(
            "import source changed during admission",
        ));
    }
    Ok(())
}

#[cfg(test)]
#[path = "import_tests.rs"]
mod tests;
