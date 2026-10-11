//! Per-session pre-allocated space that lets one journal replacement commit
//! while the volume is still at ENOSPC. Capture preparation writes a fixed
//! file of real blocks beside the journal. When no replacement file can be
//! created, that file receives the complete old+new journal in place, is
//! synced, and is renamed over the journal; the canonical inode is never
//! extended. Trailing newline fill is a valid empty-line tail and is trimmed
//! by the next ordinary replacement. The file is spent by one attempt.
use std::fs::File;
use std::io::{self, Read};
use std::os::unix::fs::FileExt;
use std::path::Path;

use super::{StoreError, sync_directory};
use rustix::fs as fd_fs;

pub(super) const NAME: &str = ".open-scribe-journal-slack-v1";
const MAGIC: &[u8] = b"Open Scribe journal slack v1\n";
pub(super) const BYTES: u64 = 4 * 1024 * 1024;

/// Allocates the slack with actual writes. Only capture preparation calls
/// this; opening or recovering a library never allocates capture space.
pub(super) fn prepare(session_directory: &Path) -> Result<(), StoreError> {
    let path = session_directory.join(NAME);
    let mut file = std::fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .open(&path)?;
    let allocation = (|| -> io::Result<()> {
        use std::io::Write;
        file.write_all(MAGIC)?;
        let fill = [b'\n'; 64 * 1024];
        let mut remaining = BYTES - MAGIC.len() as u64;
        while remaining > 0 {
            let count = remaining.min(fill.len() as u64) as usize;
            file.write_all(&fill[..count])?;
            remaining -= count as u64;
        }
        file.sync_all()
    })();
    if let Err(error) = allocation {
        drop(file);
        let _ = std::fs::remove_file(&path);
        return Err(StoreError::Io(error));
    }
    drop(file);
    sync_directory(session_directory)
}

/// Removes a session's slack once it can no longer journal capture. Missing
/// slack is allowed: restored, imported, and pre-slack sessions have none.
pub(super) fn discard(session_directory: &Path) -> Result<(), StoreError> {
    match std::fs::remove_file(session_directory.join(NAME)) {
        Ok(()) => sync_directory(session_directory),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error.into()),
    }
}

/// Journal fill left by a slack commit is empty lines after the last record.
pub(super) fn trim_fill(journal: &mut Vec<u8>) {
    while journal.ends_with(b"\n\n") {
        journal.pop();
    }
}

fn exhausted() -> StoreError {
    StoreError::Io(io::Error::from_raw_os_error(
        rustix::io::Errno::NOSPC.raw_os_error(),
    ))
}

/// Opens an owned, pristine slack: a regular single-link file of exactly
/// `BYTES` whose head is still the magic. A file a previous attempt already
/// wrote into is spent and is never reused, so no stale bytes can follow a
/// shorter journal.
fn open_pristine(session_directory: &Path) -> Result<File, StoreError> {
    let directory = super::open_managed_directory(session_directory)?;
    let flags = fd_fs::OFlags::RDWR | fd_fs::OFlags::CLOEXEC | fd_fs::OFlags::NOFOLLOW;
    let fd = match fd_fs::openat(&directory, NAME, flags, fd_fs::Mode::empty()) {
        Ok(fd) => fd,
        // No slack (restored, imported, or already-consumed session): the
        // exhaustion itself is the error the caller sees.
        Err(rustix::io::Errno::NOENT) => return Err(exhausted()),
        Err(error) => return Err(StoreError::Io(error.into())),
    };
    let mut file = File::from(fd);
    let stat = fd_fs::fstat(&file).map_err(std::io::Error::from)?;
    if fd_fs::FileType::from_raw_mode(stat.st_mode) != fd_fs::FileType::RegularFile
        || stat.st_nlink != 1
        || stat.st_size != BYTES as i64
    {
        return Err(StoreError::IntegrityMismatch(
            "journal slack is not an owned pre-allocated file",
        ));
    }
    let mut head = vec![0; MAGIC.len()];
    file.read_exact(&mut head)?;
    if head != MAGIC {
        return Err(StoreError::IntegrityMismatch(
            "journal slack was already spent",
        ));
    }
    Ok(file)
}

/// Commits `journal` (complete old records plus the new ones, ending in a
/// newline) through the slack. Everything up to the rename leaves the
/// canonical journal untouched; an error after the rename reports a journal
/// that already holds the records and must not be replayed.
pub(super) fn commit_journal(
    journal_path: &Path,
    session_directory: &Path,
    journal: &[u8],
    fail_write: bool,
) -> Result<(), StoreError> {
    if journal.len() < MAGIC.len() || journal.len() as u64 > BYTES || !journal.ends_with(b"\n") {
        return Err(exhausted());
    }
    let slack = open_pristine(session_directory)?;
    if fail_write {
        // Mirror a short in-place write: the head is no longer the magic.
        slack.write_all_at(&journal[..journal.len() / 2], 0)?;
        return Err(exhausted());
    }
    slack.write_all_at(journal, 0)?;
    slack.sync_all()?;
    drop(slack);
    std::fs::rename(session_directory.join(NAME), journal_path)?;
    sync_directory(session_directory)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::MetadataExt;

    #[test]
    fn prepare_allocates_real_newline_fill_behind_the_magic() {
        let root = tempfile::tempdir().unwrap();
        prepare(root.path()).unwrap();
        let metadata = std::fs::metadata(root.path().join(NAME)).unwrap();
        assert_eq!(metadata.len(), BYTES);
        assert!(
            metadata.blocks() * 512 >= BYTES,
            "a sparse file is not slack"
        );
        let bytes = std::fs::read(root.path().join(NAME)).unwrap();
        assert!(bytes.starts_with(MAGIC));
        assert!(bytes[MAGIC.len()..].iter().all(|byte| *byte == b'\n'));
        assert!(matches!(
            prepare(root.path()).unwrap_err(),
            StoreError::Io(error) if error.kind() == io::ErrorKind::AlreadyExists
        ));
        discard(root.path()).unwrap();
        assert!(!root.path().join(NAME).exists());
        discard(root.path()).unwrap();
    }

    #[test]
    fn commit_refuses_oversized_journals_and_leaves_the_slack_pristine() {
        let root = tempfile::tempdir().unwrap();
        prepare(root.path()).unwrap();
        let journal_path = root.path().join("recovery.jsonl");
        std::fs::write(&journal_path, b"{\"old\":1}\n").unwrap();
        let oversized = vec![b'\n'; BYTES as usize + 1];
        let error = commit_journal(&journal_path, root.path(), &oversized, false).unwrap_err();
        assert!(matches!(error, StoreError::Io(error) if error.raw_os_error() == Some(28)));
        let error = commit_journal(&journal_path, root.path(), b"{\"x\":1}", false).unwrap_err();
        assert!(matches!(error, StoreError::Io(error) if error.raw_os_error() == Some(28)));
        assert_eq!(std::fs::read(&journal_path).unwrap(), b"{\"old\":1}\n");
        open_pristine(root.path()).unwrap();
    }

    #[test]
    fn commit_refuses_foreign_spent_or_linked_slack_without_changing_it() {
        let root = tempfile::tempdir().unwrap();
        let journal_path = root.path().join("recovery.jsonl");
        std::fs::write(&journal_path, b"{\"old\":1}\n").unwrap();
        let journal = format!(
            "{{\"old\":1,\"pad\":\"{}\"}}\n{{\"new\":2}}\n",
            "x".repeat(64)
        )
        .into_bytes();
        let slack = root.path().join(NAME);
        assert!(matches!(
            commit_journal(&journal_path, root.path(), &journal, false).unwrap_err(),
            StoreError::Io(error) if error.raw_os_error() == Some(28)
        ));
        // Foreign file of the right size but without the magic.
        std::fs::write(&slack, vec![b'x'; BYTES as usize]).unwrap();
        assert!(matches!(
            commit_journal(&journal_path, root.path(), &journal, false).unwrap_err(),
            StoreError::IntegrityMismatch("journal slack was already spent")
        ));
        assert_eq!(std::fs::read(&slack).unwrap().len(), BYTES as usize);
        std::fs::remove_file(&slack).unwrap();
        // Symlink to user bytes.
        let outside = root.path().join("outside");
        std::fs::write(&outside, b"user owned").unwrap();
        std::os::unix::fs::symlink(&outside, &slack).unwrap();
        assert!(commit_journal(&journal_path, root.path(), &journal, false).is_err());
        assert_eq!(std::fs::read(&outside).unwrap(), b"user owned");
        std::fs::remove_file(&slack).unwrap();
        // Hard link shares blocks with another name.
        prepare(root.path()).unwrap();
        std::fs::hard_link(&slack, root.path().join("twin")).unwrap();
        assert!(matches!(
            commit_journal(&journal_path, root.path(), &journal, false).unwrap_err(),
            StoreError::IntegrityMismatch("journal slack is not an owned pre-allocated file")
        ));
        assert_eq!(std::fs::read(&journal_path).unwrap(), b"{\"old\":1}\n");
    }

    #[test]
    fn trim_fill_keeps_exactly_one_terminator() {
        let mut journal = b"{\"a\":1}\n\n\n\n".to_vec();
        trim_fill(&mut journal);
        assert_eq!(journal, b"{\"a\":1}\n");
        let mut untouched = b"{\"a\":1}\n{\"b\":2}\n".to_vec();
        trim_fill(&mut untouched);
        assert_eq!(untouched, b"{\"a\":1}\n{\"b\":2}\n");
    }
}
