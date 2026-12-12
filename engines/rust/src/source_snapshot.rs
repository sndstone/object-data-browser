use crate::SidecarError;
use std::{fs, path::Path, time::SystemTime};

#[derive(Clone, Debug, PartialEq)]
pub struct SourceSnapshot {
    length: u64,
    modified: SystemTime,
    #[cfg(unix)]
    identity: (u64, u64),
    #[cfg(windows)]
    identity: (u32, u64),
}
impl SourceSnapshot {
    pub fn capture(path: &Path) -> Result<Self, SidecarError> {
        #[cfg(windows)]
        let file = {
            use std::os::windows::fs::OpenOptionsExt;
            use windows_sys::Win32::Storage::FileSystem::{
                FILE_FLAG_BACKUP_SEMANTICS, FILE_READ_ATTRIBUTES,
            };

            fs::OpenOptions::new()
                .access_mode(FILE_READ_ATTRIBUTES)
                .custom_flags(FILE_FLAG_BACKUP_SEMANTICS)
                .open(path)
                .map_err(|e| SidecarError::new("invalid_config", e.to_string()))?
        };
        #[cfg(windows)]
        let metadata = file.metadata();
        #[cfg(not(windows))]
        let metadata = fs::metadata(path);
        let metadata = metadata.map_err(|e| SidecarError::new("invalid_config", e.to_string()))?;
        if !metadata.is_file() {
            return Err(SidecarError::new(
                "invalid_config",
                "Upload source is not a file.",
            ));
        }
        Ok(Self {
            length: metadata.len(),
            modified: metadata
                .modified()
                .map_err(|e| SidecarError::new("invalid_config", e.to_string()))?,
            #[cfg(unix)]
            identity: {
                use std::os::unix::fs::MetadataExt;
                (metadata.dev(), metadata.ino())
            },
            #[cfg(windows)]
            identity: windows_file_identity(&file)?,
        })
    }
    pub fn check(&self, path: &Path) -> Result<(), SidecarError> {
        if Self::capture(path).as_ref().ok() != Some(self) {
            return Err(SidecarError::new("object_conflict", "Upload source changed while reading. Verify the destination and re-select the file before retrying."));
        }
        Ok(())
    }
}

#[cfg(windows)]
fn windows_file_identity(file: &fs::File) -> Result<(u32, u64), SidecarError> {
    use std::{io, mem::MaybeUninit, os::windows::io::AsRawHandle};
    use windows_sys::Win32::Storage::FileSystem::{
        GetFileInformationByHandle, BY_HANDLE_FILE_INFORMATION,
    };

    // Rust's stable Windows metadata API does not expose the file index.
    let mut information = MaybeUninit::<BY_HANDLE_FILE_INFORMATION>::uninit();
    // SAFETY: the borrowed file owns a live handle and the output has the required layout.
    if unsafe { GetFileInformationByHandle(file.as_raw_handle(), information.as_mut_ptr()) } == 0 {
        return Err(SidecarError::new(
            "invalid_config",
            io::Error::last_os_error().to_string(),
        ));
    }
    // SAFETY: a successful call initialized the output structure.
    let information = unsafe { information.assume_init() };
    let index =
        (u64::from(information.nFileIndexHigh) << 32) | u64::from(information.nFileIndexLow);
    Ok((information.dwVolumeSerialNumber, index))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn detects_replaced_truncated_and_grown_sources() {
        let path = std::env::temp_dir().join(format!("odb-source-{}", uuid::Uuid::new_v4()));
        fs::write(&path, b"original").unwrap();
        let snapshot = SourceSnapshot::capture(&path).unwrap();
        snapshot.check(&path).unwrap();
        fs::write(&path, b"x").unwrap();
        assert!(snapshot.check(&path).is_err());
        fs::write(&path, b"a much longer file").unwrap();
        assert!(snapshot.check(&path).is_err());
        let replacement = path.with_extension("replacement");
        fs::write(&replacement, b"original").unwrap();
        fs::OpenOptions::new()
            .write(true)
            .open(&replacement)
            .unwrap()
            .set_modified(snapshot.modified)
            .unwrap();
        fs::rename(replacement, &path).unwrap();
        assert!(snapshot.check(&path).is_err());
        fs::remove_file(path).unwrap();
    }
}
