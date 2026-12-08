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
        let mut file = self
            .open_storage_reserve(true)?
            .ok_or(StoreError::InvalidState(
                "capture emergency reserve could not be created",
            ))?;
        if let Err(error) = provision(&mut file, EMERGENCY_RESERVE_BYTES) {
            // No session has been created. Return a partial allocation too;
            // truncation itself can need unavailable APFS metadata space.
            drop(file);
            self.release_storage_reserve()?;
            return Err(StoreError::Io(error));
        }
        Ok(())
    }

    pub(super) fn release_storage_reserve(&self) -> Result<(), StoreError> {
        if let Some(file) = self.open_storage_reserve(false)? {
            // On a fully exhausted APFS volume even truncate-to-zero can fail
            // with ENOSPC. Unlink the validated owned allocation, close its last
            // descriptor, then sync the directory before journaling. Missing
            // reserves are allowed for released or pre-policy libraries.
            let root = open_managed_directory(&self.managed_root)?;
            let opened = fd_fs::fstat(&file).map_err(std::io::Error::from)?;
            let named = fd_fs::statat(&root, NAME, fd_fs::AtFlags::SYMLINK_NOFOLLOW)
                .map_err(std::io::Error::from)?;
            if opened.st_dev != named.st_dev || opened.st_ino != named.st_ino || named.st_nlink != 1
            {
                return Err(StoreError::IntegrityMismatch(
                    "emergency reserve changed before release",
                ));
            }
            fd_fs::unlinkat(&root, NAME, fd_fs::AtFlags::empty()).map_err(std::io::Error::from)?;
            drop(file);
            fd_fs::fsync(&root).map_err(std::io::Error::from)?;
        }
        Ok(())
    }

    fn open_storage_reserve(&self, create: bool) -> Result<Option<File>, StoreError> {
        let root = open_managed_directory(&self.managed_root)?;
        let flags = fd_fs::OFlags::RDWR | fd_fs::OFlags::CLOEXEC | fd_fs::OFlags::NOFOLLOW;
        let mut created = false;
        let fd = match fd_fs::openat(&root, NAME, flags, fd_fs::Mode::empty()) {
            Ok(fd) => fd,
            Err(rustix::io::Errno::NOENT) if create => {
                let fd = fd_fs::openat(
                    &root,
                    NAME,
                    flags | fd_fs::OFlags::CREATE | fd_fs::OFlags::EXCL,
                    fd_fs::Mode::RUSR | fd_fs::Mode::WUSR,
                )
                .map_err(std::io::Error::from)?;
                created = true;
                fd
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
        if created {
            file.write_all(MAGIC)?;
            file.sync_all()?;
            fd_fs::fsync(&root).map_err(std::io::Error::from)?;
        } else {
            let mut header = vec![0; MAGIC.len()];
            file.read_exact(&mut header)?;
            if header != MAGIC
                || stat.st_size < MAGIC.len() as i64
                || stat.st_size > EMERGENCY_RESERVE_BYTES as i64
            {
                return Err(StoreError::IntegrityMismatch(
                    "emergency reserve ownership is invalid",
                ));
            }
        }
        Ok(Some(file))
    }
}

fn provision(file: &mut File, bytes: u64) -> std::io::Result<()> {
    #[cfg(target_os = "macos")]
    if let Ok(Some(private_bytes)) = open_scribe_darwin_fs::private_size(file) {
        use std::os::unix::fs::MetadataExt;
        let meta = file.metadata()?;
        if meta.len() == bytes && meta.blocks() * 512 >= bytes && private_bytes >= bytes {
            return file.sync_all();
        }
        // F_PREALLOCATE allocates from the physical EOF. Start with just the
        // ownership header, including when repairing a sparse or cloned file.
        file.set_len(MAGIC.len() as u64)?;
        file.rewind()?;
        file.write_all(MAGIC)?;
        if fd_fs::fallocate(&*file, fd_fs::FallocateFlags::empty(), 0, bytes).is_ok() {
            file.sync_all()?;
            let meta = file.metadata()?;
            if meta.len() == bytes
                && meta.blocks() * 512 >= bytes
                && open_scribe_darwin_fs::private_size(file)
                    .is_ok_and(|n| n.is_some_and(|n| n >= bytes))
            {
                return Ok(());
            }
        }
    }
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
        let mut file = tempfile::tempfile().unwrap();
        file.write_all(MAGIC).unwrap();
        file.set_len(BYTES).unwrap();
        assert!(file.metadata().unwrap().blocks() * 512 < BYTES);
        provision(&mut file, BYTES).unwrap();
        assert!(file.metadata().unwrap().blocks() * 512 >= BYTES);
        if let Some(private) = open_scribe_darwin_fs::private_size(&file).unwrap() {
            assert!(private >= BYTES);
            let stamp = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000_000);
            file.set_modified(stamp).unwrap();
            provision(&mut file, BYTES).unwrap();
            assert_eq!(file.metadata().unwrap().modified().unwrap(), stamp);
        }
    }

    #[test]
    fn shared_clone_blocks_cannot_be_reused_as_emergency_space() {
        const BYTES: u64 = 128 * 1024;
        let directory = tempfile::tempdir().unwrap();
        let mut reserve = File::options()
            .read(true)
            .write(true)
            .create_new(true)
            .open(directory.path().join("reserve"))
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
        provision(&mut reserve, BYTES).unwrap();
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
}
