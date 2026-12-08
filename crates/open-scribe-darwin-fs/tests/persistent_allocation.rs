#![cfg(target_os = "macos")]

use std::{
    ffi::CStr,
    fs::{File, OpenOptions},
    io::{Read, Write},
    mem::MaybeUninit,
    os::{fd::AsRawFd, unix::fs::MetadataExt},
    path::PathBuf,
    time::{SystemTime, UNIX_EPOCH},
};

struct OwnedProbe(PathBuf);

impl Drop for OwnedProbe {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

fn is_apfs(file: &File) -> bool {
    let mut info = MaybeUninit::<libc::statfs>::uninit();
    // SAFETY: fstatfs initializes this statfs on success for our open descriptor.
    assert_eq!(
        unsafe { libc::fstatfs(file.as_raw_fd(), info.as_mut_ptr()) },
        0
    );
    let info = unsafe { info.assume_init() };
    // SAFETY: f_fstypename is a NUL-terminated filesystem type in the statfs ABI.
    unsafe { CStr::from_ptr(info.f_fstypename.as_ptr()).to_bytes() == b"apfs" }
}

fn written_bytes() -> u64 {
    let mut info = MaybeUninit::<libc::rusage_info_v4>::uninit();
    // SAFETY: self is a live pid; flavor and output buffer agree. The kernel
    // populates the structure before it returns success.
    let status = unsafe {
        libc::proc_pid_rusage(
            libc::getpid(),
            libc::RUSAGE_INFO_V4,
            info.as_mut_ptr().cast(),
        )
    };
    assert_eq!(status, 0);
    unsafe { info.assume_init().ri_diskio_byteswritten }
}

// Keep this test alone in its process. The kernel counter covers all threads.
#[test]
fn an_exact_16_mib_apfs_reserve_survives_close_without_writing_its_payload() {
    const BYTES: u64 = 16 * 1024 * 1024;
    const HEADER: &[u8] = b"owned allocation probe\n";
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let path = std::env::temp_dir().join(format!(
        "open-scribe-reserve-{}-{nonce}",
        std::process::id()
    ));
    let mut file = OpenOptions::new()
        .create_new(true)
        .read(true)
        .write(true)
        .open(&path)
        .unwrap();
    let probe = OwnedProbe(path);
    if !is_apfs(&file) {
        return;
    }
    file.write_all(HEADER).unwrap();
    file.sync_all().unwrap();
    let baseline = written_bytes();
    open_scribe_darwin_fs::preallocate_persistent(&file, BYTES).unwrap();
    let after_allocation = written_bytes();
    file.sync_all().unwrap();
    let after_sync = written_bytes();
    drop(file);
    let mut reopened = File::open(&probe.0).unwrap();
    let meta = reopened.metadata().unwrap();
    assert_eq!(meta.len(), HEADER.len() as u64);
    assert!(meta.blocks() * 512 >= BYTES);
    assert!(
        open_scribe_darwin_fs::private_size(&reopened)
            .unwrap()
            .unwrap()
            >= BYTES
    );
    let mut header = Vec::new();
    reopened.read_to_end(&mut header).unwrap();
    assert_eq!(header, HEADER);
    reopened.sync_all().unwrap();
    let total = written_bytes() - baseline;
    eprintln!(
        "APFS reserve: fcntl +{}, fsync +{}, total through reopen {} bytes",
        after_allocation - baseline,
        after_sync - after_allocation,
        total
    );
    // Accommodate a small metadata charge while ruling out payload zero-fill.
    assert!(
        total < 256 * 1024,
        "kernel charged {total} bytes for a {BYTES}-byte reservation"
    );
}
