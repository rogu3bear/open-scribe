//! Storage policy for capture.
//!
//! Two floors protect a recording. The capture floor (`RESERVE_BYTES`) is free
//! space sealing and recovery may spend; opening another source segment under
//! critical pressure never does. The emergency reserve is physically allocated
//! space for journaling and sealing after ENOSPC. Only explicit capture
//! preparation replenishes it; opening/recovering a library must leave
//! released space available.
use super::*;

/// Below this free space the volume is critical for capture.
pub(crate) const RESERVE_BYTES: u64 = 512 * 1024 * 1024;
/// Below this free space a recording continues with a visible warning.
pub(crate) const WARNING_BYTES: u64 = 1024 * 1024 * 1024;
/// The allocated emergency reserve, released before journaling at ENOSPC.
pub(crate) const EMERGENCY_RESERVE_BYTES: u64 = 16 * 1024 * 1024;
/// A preparing or paused capture must have room for this much new audio.
const PREFLIGHT_SECONDS: u64 = 5 * 60;

const NAME: &str = ".capture-journal-reserve-v1";
const MAGIC: &[u8] = b"Open Scribe emergency journal reserve v1\n";

/// The capture floor plus `PREFLIGHT_SECONDS` of 16-bit PCM for each source.
pub(crate) fn preflight_bytes(sources: impl IntoIterator<Item = MediaSourceKind>) -> u64 {
    let pcm_bytes: u64 = sources
        .into_iter()
        .map(|kind| {
            u64::from(capture_channels(kind))
                * u64::from(MEDIA_SAMPLE_RATE_HZ)
                * 2
                * PREFLIGHT_SECONDS
        })
        .sum();
    RESERVE_BYTES + pcm_bytes
}

impl SessionStore {
    pub(super) fn prepare_storage_reserve(&self) -> Result<(), StoreError> {
        self.ensure_storage_reserve(EMERGENCY_RESERVE_BYTES)
    }

    fn ensure_storage_reserve(&self, bytes: u64) -> Result<(), StoreError> {
        let (mut file, _created) =
            self.open_storage_reserve(true)?
                .ok_or(StoreError::InvalidState(
                    "capture emergency reserve could not be created",
                ))?;
        #[cfg(target_os = "macos")]
        if let Some(complete) = has_private_reserve(&file, bytes)? {
            use std::os::unix::fs::MetadataExt;
            if complete {
                let result = file.sync_all();
                return self.finish_reserve(file, result);
            }
            // F_PEOFPOSMODE appends past existing physical extents. Rebuild
            // an incomplete/shared reserve from a fresh owned header so a
            // repeated repair cannot accumulate allocations beyond EOF.
            if !_created {
                self.unlink_storage_reserve(file)?;
                let Some((fresh, true)) = self.open_storage_reserve(true)? else {
                    return Err(StoreError::IntegrityMismatch(
                        "reserve changed during repair",
                    ));
                };
                file = fresh;
            }
            if open_scribe_darwin_fs::preallocate_persistent(&file, bytes).is_ok() {
                if let Err(error) = file.sync_all() {
                    return self.finish_reserve(file, Err(error));
                }
                let identity = file.metadata()?;
                drop(file);
                let Some((reopened, _)) = self.open_storage_reserve(false)? else {
                    return Err(StoreError::IntegrityMismatch(
                        "reserve disappeared after allocation",
                    ));
                };
                let current = reopened.metadata()?;
                if (current.dev(), current.ino()) != (identity.dev(), identity.ino()) {
                    return Err(StoreError::IntegrityMismatch(
                        "reserve changed after allocation",
                    ));
                }
                if has_private_reserve(&reopened, bytes)? == Some(true) {
                    return Ok(());
                }
                file = reopened;
            }
        }
        let result = materialize(&mut file, bytes);
        self.finish_reserve(file, result)
    }

    fn finish_reserve(&self, file: File, result: std::io::Result<()>) -> Result<(), StoreError> {
        if let Err(error) = result {
            // No session has been admitted. Return even a partial allocation.
            self.unlink_storage_reserve(file)?;
            return Err(StoreError::Io(error));
        }
        Ok(())
    }

    pub(super) fn release_storage_reserve(&self) -> Result<(), StoreError> {
        if let Some((file, _)) = self.open_storage_reserve(false)? {
            self.unlink_storage_reserve(file)?;
        }
        Ok(())
    }

    fn unlink_storage_reserve(&self, file: File) -> Result<(), StoreError> {
        // On a fully exhausted APFS volume even truncate-to-zero can fail
        // with ENOSPC. Unlink the validated owned allocation, close its last
        // descriptor, then sync the directory before journaling. Missing
        // reserves are allowed for released or pre-policy libraries.
        let root = open_managed_directory(&self.managed_root)?;
        verify_owned_name(&root, NAME, &file)?;
        fd_fs::unlinkat(&root, NAME, fd_fs::AtFlags::empty()).map_err(std::io::Error::from)?;
        drop(file);
        fd_fs::fsync(&root).map_err(std::io::Error::from)?;
        Ok(())
    }

    fn open_storage_reserve(&self, create: bool) -> Result<Option<(File, bool)>, StoreError> {
        let root = open_managed_directory(&self.managed_root)?;
        let flags = fd_fs::OFlags::RDWR | fd_fs::OFlags::CLOEXEC | fd_fs::OFlags::NOFOLLOW;
        let fd = match fd_fs::openat(&root, NAME, flags, fd_fs::Mode::empty()) {
            Ok(fd) => fd,
            Err(rustix::io::Errno::NOENT) if create => {
                let file = publish_reserve_header(&root, |file| file.write_all(MAGIC))?;
                return Ok(Some((file, true)));
            }
            Err(rustix::io::Errno::NOENT) => return Ok(None),
            Err(error) => return Err(StoreError::Io(error.into())),
        };
        let mut file = File::from(fd);
        let stat = fd_fs::fstat(&file).map_err(std::io::Error::from)?;
        if fd_fs::FileType::from_raw_mode(stat.st_mode) != fd_fs::FileType::RegularFile
            || stat.st_nlink != 1
        {
            return Err(StoreError::IntegrityMismatch(
                "emergency reserve is not an owned regular file",
            ));
        }
        let mut header = [0; MAGIC.len()];
        file.read_exact(&mut header)?;
        if header != MAGIC
            || stat.st_size < MAGIC.len() as i64
            || stat.st_size > EMERGENCY_RESERVE_BYTES as i64
        {
            return Err(StoreError::IntegrityMismatch(
                "emergency reserve ownership is invalid",
            ));
        }
        Ok(Some((file, false)))
    }
}

fn verify_owned_name(root: &OwnedFd, name: &str, file: &File) -> Result<(), StoreError> {
    let opened = fd_fs::fstat(file).map_err(std::io::Error::from)?;
    let named = fd_fs::statat(root, name, fd_fs::AtFlags::SYMLINK_NOFOLLOW)
        .map_err(std::io::Error::from)?;
    if opened.st_dev != named.st_dev
        || opened.st_ino != named.st_ino
        || named.st_nlink != 1
        || fd_fs::FileType::from_raw_mode(named.st_mode) != fd_fs::FileType::RegularFile
    {
        return Err(StoreError::IntegrityMismatch(
            "emergency reserve name changed",
        ));
    }
    Ok(())
}

fn publish_reserve_header(
    root: &OwnedFd,
    write_header: impl FnOnce(&mut File) -> std::io::Result<()>,
) -> Result<File, StoreError> {
    // The canonical name must contain a durable ownership header even if a
    // crash or ENOSPC interrupts publication. A stranded stage is at most
    // one header and cannot block a subsequent preparation.
    let stage = format!(".capture-journal-header-{}.tmp", Uuid::now_v7());
    let flags = fd_fs::OFlags::RDWR
        | fd_fs::OFlags::CLOEXEC
        | fd_fs::OFlags::NOFOLLOW
        | fd_fs::OFlags::CREATE
        | fd_fs::OFlags::EXCL;
    let mut file = File::from(
        fd_fs::openat(
            root,
            stage.as_str(),
            flags,
            fd_fs::Mode::RUSR | fd_fs::Mode::WUSR,
        )
        .map_err(std::io::Error::from)?,
    );
    let result = (|| -> Result<(), StoreError> {
        write_header(&mut file)?;
        file.sync_all()?;
        verify_owned_name(root, &stage, &file)?;
        fd_fs::renameat_with(
            root,
            stage.as_str(),
            root,
            NAME,
            fd_fs::RenameFlags::NOREPLACE,
        )
        .map_err(std::io::Error::from)?;
        verify_owned_name(root, NAME, &file)?;
        fd_fs::fsync(root).map_err(std::io::Error::from)?;
        Ok(())
    })();
    if result.is_err() && verify_owned_name(root, &stage, &file).is_ok() {
        let _ = fd_fs::unlinkat(root, stage.as_str(), fd_fs::AtFlags::empty());
    }
    result?;
    Ok(file)
}

#[cfg(target_os = "macos")]
fn has_private_reserve(file: &File, bytes: u64) -> std::io::Result<Option<bool>> {
    use std::os::unix::fs::MetadataExt;
    let meta = file.metadata()?;
    // Older v1 reserves extended logical EOF. A persistent allocation keeps
    // only the ownership header readable. Both must free the full reserve.
    let expected_length = meta.len() == MAGIC.len() as u64 || meta.len() == bytes;
    Ok(open_scribe_darwin_fs::private_size(file)
        .ok()
        .flatten()
        .map(|size| expected_length && size >= bytes && meta.blocks().saturating_mul(512) >= bytes))
}

fn materialize(file: &mut File, bytes: u64) -> std::io::Result<()> {
    // Other filesystems, unsupported preallocation or a short physical
    // allocation keep the existing real-write path. set_len alone is sparse.
    file.seek(std::io::SeekFrom::Start(MAGIC.len() as u64))?;
    let block = [0xa5; 64 * 1024];
    let mut remaining = bytes - MAGIC.len() as u64;
    while remaining > 0 {
        let count = remaining.min(block.len() as u64) as usize;
        file.write_all(&block[..count])?;
        remaining -= count as u64;
    }
    file.sync_all()?;
    #[cfg(target_os = "macos")]
    if matches!(open_scribe_darwin_fs::private_size(file), Ok(Some(n)) if n < bytes) {
        return Err(std::io::Error::other(
            "capture reserve does not have enough private storage",
        ));
    }
    Ok(())
}

#[cfg(test)]
mod header_tests {
    use super::*;
    use std::os::unix::fs::MetadataExt;

    #[test]
    fn interrupted_header_write_never_claims_the_reserve_name_and_can_retry() {
        let directory = tempfile::tempdir().unwrap();
        let store = SessionStore::open(directory.path()).unwrap();
        let root = open_managed_directory(directory.path()).unwrap();
        let failed = publish_reserve_header(&root, |file| {
            file.write_all(&MAGIC[..3])?;
            assert!(!directory.path().join(NAME).exists());
            Err(std::io::Error::from(rustix::io::Errno::NOSPC))
        });
        assert!(
            matches!(failed, Err(StoreError::Io(e)) if e.raw_os_error() == Some(rustix::io::Errno::NOSPC.raw_os_error()))
        );
        assert!(!directory.path().join(NAME).exists());
        assert!(fs::read_dir(directory.path()).unwrap().all(|entry| {
            !entry
                .unwrap()
                .file_name()
                .to_string_lossy()
                .starts_with(".capture-journal-header-")
        }));

        // A hard kill can leave the staging name behind. A later preparation
        // must neither depend on its contents nor alter the abandoned inode.
        let abandoned = directory
            .path()
            .join(format!(".capture-journal-header-{}.tmp", Uuid::now_v7()));
        fs::write(&abandoned, &MAGIC[..3]).unwrap();
        let (_, created) = store.open_storage_reserve(true).unwrap().unwrap();
        assert!(created);
        assert_eq!(fs::read(directory.path().join(NAME)).unwrap(), MAGIC);
        assert_eq!(fs::read(abandoned).unwrap(), &MAGIC[..3]);
    }

    #[test]
    fn reserve_publication_preserves_a_foreign_empty_inode_that_wins_the_name() {
        let directory = tempfile::tempdir().unwrap();
        let store = SessionStore::open(directory.path()).unwrap();
        let root = open_managed_directory(directory.path()).unwrap();
        let target = directory.path().join(NAME);
        let mut winner = None;
        let raced = publish_reserve_header(&root, |file| {
            file.write_all(MAGIC)?;
            winner = Some(File::create_new(&target)?);
            Ok(())
        });
        assert!(
            matches!(raced, Err(StoreError::Io(e)) if e.kind() == std::io::ErrorKind::AlreadyExists)
        );
        assert!(store.open_storage_reserve(true).is_err());
        assert!(store.release_storage_reserve().is_err());
        let named = fs::metadata(&target).unwrap();
        assert_eq!(named.ino(), winner.unwrap().metadata().unwrap().ino());
        assert_eq!(named.len(), 0);
    }
}

#[cfg(all(test, target_os = "macos"))]
mod allocation_tests {
    use super::*;
    use std::{
        os::unix::fs::MetadataExt,
        time::{Duration, SystemTime},
    };

    #[test]
    fn repairs_a_sparse_reserve_and_reuses_its_private_allocation() {
        const BYTES: u64 = 128 * 1024;
        let directory = tempfile::tempdir().unwrap();
        let store = SessionStore::open(directory.path()).unwrap();
        let path = directory.path().join(NAME);
        let mut file = File::create(&path).unwrap();
        file.write_all(MAGIC).unwrap();
        file.set_len(BYTES).unwrap();
        assert!(file.metadata().unwrap().blocks() * 512 < BYTES);
        drop(file);
        store.ensure_storage_reserve(BYTES).unwrap();
        let file = File::open(&path).unwrap();
        assert!(file.metadata().unwrap().blocks() * 512 >= BYTES);
        if let Some(private) = open_scribe_darwin_fs::private_size(&file).unwrap() {
            assert!(private >= BYTES);
            let stamp = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000_000);
            file.set_modified(stamp).unwrap();
            let original = file.metadata().unwrap();
            drop(file);
            store.ensure_storage_reserve(BYTES).unwrap();
            let reused = fs::metadata(&path).unwrap();
            assert_eq!(reused.ino(), original.ino());
            assert_eq!(reused.modified().unwrap(), stamp);
        }
    }

    #[test]
    fn shared_clone_blocks_cannot_be_reused_as_emergency_space() {
        const BYTES: u64 = 128 * 1024;
        let directory = tempfile::tempdir().unwrap();
        let store = SessionStore::open(directory.path()).unwrap();
        let mut reserve = File::options()
            .read(true)
            .write(true)
            .create_new(true)
            .open(directory.path().join(NAME))
            .unwrap();
        reserve.write_all(MAGIC).unwrap();
        reserve
            .write_all(&vec![0x53; BYTES as usize - MAGIC.len()])
            .unwrap();
        reserve.sync_all().unwrap();
        let Some(_) = open_scribe_darwin_fs::private_size(&reserve).unwrap() else {
            return;
        };
        let clone = directory.path().join("clone");
        match fd_fs::fclonefileat(&reserve, fd_fs::CWD, &clone, fd_fs::CloneFlags::empty()) {
            Ok(()) => {}
            Err(rustix::io::Errno::NOTSUP) => return,
            Err(error) => panic!("clone reserve: {error}"),
        }
        assert!(reserve.metadata().unwrap().blocks() * 512 >= BYTES);
        assert!(
            open_scribe_darwin_fs::private_size(&reserve)
                .unwrap()
                .unwrap()
                < BYTES
        );
        drop(reserve);
        store.ensure_storage_reserve(BYTES).unwrap();
        let reserve = File::open(directory.path().join(NAME)).unwrap();
        assert!(
            open_scribe_darwin_fs::private_size(&reserve)
                .unwrap()
                .unwrap()
                >= BYTES
        );
        assert!(
            std::fs::read(clone).unwrap()[MAGIC.len()..]
                .iter()
                .all(|b| *b == 0x53)
        );
    }

    #[test]
    fn legacy_full_length_reserve_is_reused_without_replacing_it() {
        const BYTES: u64 = 128 * 1024;
        let directory = tempfile::tempdir().unwrap();
        let store = SessionStore::open(directory.path()).unwrap();
        let path = directory.path().join(NAME);
        let mut file = File::create(&path).unwrap();
        file.write_all(MAGIC).unwrap();
        materialize(&mut file, BYTES).unwrap();
        if has_private_reserve(&file, BYTES).unwrap().is_none() {
            return;
        }
        let stamp = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000_000);
        file.set_modified(stamp).unwrap();
        let inode = file.metadata().unwrap().ino();
        drop(file);
        store.ensure_storage_reserve(BYTES).unwrap();
        let metadata = fs::metadata(path).unwrap();
        assert_eq!(metadata.ino(), inode);
        assert_eq!(metadata.len(), BYTES);
        assert_eq!(metadata.modified().unwrap(), stamp);
    }

    #[test]
    fn a_short_persistent_allocation_is_replaced_before_repairing_it() {
        const BYTES: u64 = 256 * 1024;
        let directory = tempfile::tempdir().unwrap();
        let store = SessionStore::open(directory.path()).unwrap();
        let path = directory.path().join(NAME);
        let mut file = File::create(&path).unwrap();
        file.write_all(MAGIC).unwrap();
        if open_scribe_darwin_fs::preallocate_persistent(&file, BYTES / 2).is_err() {
            return;
        }
        file.sync_all().unwrap();
        drop(file);
        let partial = File::open(&path).unwrap();
        let Some(private) = open_scribe_darwin_fs::private_size(&partial).unwrap() else {
            return;
        };
        if private < BYTES / 2 {
            return;
        }
        assert!(private < BYTES);
        store.ensure_storage_reserve(BYTES).unwrap();
        let repaired = File::open(&path).unwrap();
        assert_ne!(
            repaired.metadata().unwrap().ino(),
            partial.metadata().unwrap().ino()
        );
        assert_eq!(repaired.metadata().unwrap().len(), MAGIC.len() as u64);
        assert_eq!(has_private_reserve(&repaired, BYTES).unwrap(), Some(true));
    }
}
