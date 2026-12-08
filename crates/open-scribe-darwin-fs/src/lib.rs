//! Descriptor-based Darwin filesystem attributes used by the native store.
#![cfg(target_os = "macos")]

use std::{fs::File, io, os::fd::AsRawFd};

/// Request private blocks beyond physical EOF, without extending logical
/// EOF. The filesystem may ignore PERSIST, so the caller must sync, close,
/// reopen and verify the allocation before relying on it.
pub fn preallocate_persistent(file: &File, bytes: u64) -> io::Result<()> {
    let size: i64 = bytes.try_into().map_err(|_| io::ErrorKind::InvalidInput)?;
    let mut request = libc::fstore_t {
        fst_flags: libc::F_ALLOCATEALL | libc::F_ALLOCATEPERSIST,
        fst_posmode: libc::F_PEOFPOSMODE,
        fst_offset: 0,
        fst_length: size,
        fst_bytesalloc: 0,
    };
    // SAFETY: F_PREALLOCATE takes a writable fstore_t for the duration of
    // this synchronous call. The borrowed descriptor remains valid.
    if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_PREALLOCATE, &raw mut request) } < 0 {
        return Err(io::Error::last_os_error());
    }
    if request.fst_bytesalloc < size {
        return Err(io::Error::other("short persistent reserve allocation"));
    }
    Ok(())
}

#[repr(C)]
#[derive(Default)]
struct PrivateSizeReply {
    length: u32,
    /// The five attrgroup_t values in Darwin's attribute_set_t.
    common: u32,
    volume: u32,
    directory: u32,
    file: u32,
    extended: u32,
    private_size: i64,
}

/// Bytes immediately released by unlinking this file, excluding storage
/// shared with snapshots and clones. Other filesystems may omit the attribute.
pub fn private_size(file: &File) -> io::Result<Option<u64>> {
    let mut attributes = libc::attrlist {
        bitmapcount: libc::ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: libc::ATTR_CMN_RETURNED_ATTRS,
        volattr: 0,
        dirattr: 0,
        fileattr: 0,
        forkattr: libc::ATTR_CMNEXT_PRIVATESIZE,
    };
    // getattrlist(2) packs a u32 size, five returned u32 bitmaps, then off_t.
    let mut reply = PrivateSizeReply::default();
    // SAFETY: both buffers are valid for the synchronous call, the output size
    // matches the buffer, and the borrowed descriptor stays open throughout.
    let status = unsafe {
        libc::fgetattrlist(
            file.as_raw_fd(),
            (&raw mut attributes).cast(),
            (&raw mut reply).cast(),
            size_of::<PrivateSizeReply>(),
            libc::FSOPT_ATTR_CMN_EXTENDED,
        )
    };
    if status != 0 {
        let error = io::Error::last_os_error();
        return match error.raw_os_error() {
            Some(libc::ENOTSUP | libc::EINVAL | libc::ENOSYS) => Ok(None),
            _ => Err(error),
        };
    }
    if reply.length as usize != size_of::<PrivateSizeReply>()
        || reply.extended & libc::ATTR_CMNEXT_PRIVATESIZE == 0
    {
        return Ok(None);
    }
    Ok(u64::try_from(reply.private_size).ok())
}
