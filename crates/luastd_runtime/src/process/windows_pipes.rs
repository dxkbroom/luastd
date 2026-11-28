//! Use overlapped pipes on the host side. Tokio's standard subprocess streams
//! use blocking workers on Windows, which can outlive a cancelled scope when
//! a descendant inherits a standard handle.

use std::fs::File;
use std::io;
use std::os::windows::io::FromRawHandle;
use std::process::Stdio;
use std::ptr::null;

use tokio::net::windows::named_pipe::{ClientOptions, NamedPipeClient};
use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
use windows_sys::Win32::Storage::FileSystem::{
    FILE_FLAG_FIRST_PIPE_INSTANCE, PIPE_ACCESS_INBOUND, PIPE_ACCESS_OUTBOUND,
};
use windows_sys::Win32::System::Pipes::{CreateNamedPipeW, PIPE_REJECT_REMOTE_CLIENTS};

#[allow(unsafe_code)]
pub(super) fn pipe(child_reads: bool) -> io::Result<(Stdio, NamedPipeClient)> {
    let mut random = [0; 16];
    getrandom::fill(&mut random).map_err(|error| io::Error::other(error.to_string()))?;
    let name = format!(r"\\.\pipe\luastd-{:032x}", u128::from_le_bytes(random));
    let wide: Vec<_> = name.encode_utf16().chain([0]).collect();
    let access = if child_reads {
        PIPE_ACCESS_INBOUND
    } else {
        PIPE_ACCESS_OUTBOUND
    };
    // SAFETY: the name is NUL-terminated and the default security attributes
    // are requested with a null pointer. A successful handle is owned by File.
    let child = unsafe {
        let handle = CreateNamedPipeW(
            wide.as_ptr(),
            access | FILE_FLAG_FIRST_PIPE_INSTANCE,
            PIPE_REJECT_REMOTE_CLIENTS,
            1,
            65536,
            65536,
            0,
            null(),
        );
        if handle == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        File::from_raw_handle(handle)
    };
    let parent = ClientOptions::new()
        .read(!child_reads)
        .write(child_reads)
        .open(&name)?;
    Ok((Stdio::from(child), parent))
}
