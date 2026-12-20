//! Safe handle-pinned primitives for the encrypted edit journal.
//!
//! Journal callers use a path only to open a directory with
//! `FILE_FLAG_OPEN_REPARSE_POINT`. The handle denies delete sharing and pins
//! that directory entry for its lifetime. Child file opens also open the
//! reparse point itself and reject reparse/directory attributes before any
//! bytes are read. Unsafe Win32 calls stay in this adapter crate.

use std::{
    ffi::{OsStr, OsString},
    fs::File,
    io::{self, Read, Seek, SeekFrom, Write},
    os::windows::{
        ffi::OsStrExt,
        fs::FileExt as WindowsFileExt,
        io::{AsHandle, AsRawHandle, BorrowedHandle, FromRawHandle, RawHandle},
    },
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};

use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

use windows_sys::Win32::{
    Foundation::{GENERIC_READ, GENERIC_WRITE, HANDLE, INVALID_HANDLE_VALUE, LocalFree},
    Security::Authorization::{
        ConvertStringSecurityDescriptorToSecurityDescriptorW, ConvertStringSidToSidW,
        GetSecurityInfo, SE_FILE_OBJECT,
    },
    Security::{
        ACCESS_ALLOWED_ACE, ACL_SIZE_INFORMATION, AclSizeInformation, CONTAINER_INHERIT_ACE,
        DACL_SECURITY_INFORMATION, EqualSid, GetAce, GetAclInformation, GetLengthSid,
        GetSecurityDescriptorControl, GetSecurityDescriptorDacl, INHERITED_ACE, IsValidSid,
        OBJECT_INHERIT_ACE, OWNER_SECURITY_INFORMATION, SE_DACL_PROTECTED, SECURITY_ATTRIBUTES,
    },
    Storage::FileSystem::{
        BY_HANDLE_FILE_INFORMATION, CREATE_NEW, CreateDirectoryW, CreateFileW,
        FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS,
        FILE_FLAG_OPEN_REPARSE_POINT, FILE_FLAG_WRITE_THROUGH, FILE_SHARE_DELETE, FILE_SHARE_READ,
        FILE_SHARE_WRITE, GetFileInformationByHandle, GetVolumeInformationByHandleW, OPEN_EXISTING,
    },
};

/// Admit a dedicated headless root without changing any existing ACL. Every
/// component is pinned without following reparse points before canonicalizing.
/// Only the final child may be created; all its parents must already exist.
pub(crate) fn admit_headless_root(
    requested: &Path,
    local_app_data: &Path,
) -> io::Result<(PrivateDirectory, String)> {
    validate_local_drive_path(requested)?;
    for component in requested.components() {
        if let std::path::Component::Normal(name) = component {
            let name = name.to_string_lossy();
            let stem = name.split('.').next().unwrap_or("").to_ascii_uppercase();
            if name.ends_with(['.', ' '])
                || name.chars().any(|ch| ch.is_control())
                || matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL")
                || (stem.len() == 4
                    && (stem.starts_with("COM") || stem.starts_with("LPT"))
                    && matches!(stem.as_bytes()[3], b'1'..=b'9'))
            {
                return Err(headless_path_denied());
            }
        }
    }
    let parent_path = requested.parent().ok_or_else(headless_path_denied)?;
    let name = requested.file_name().ok_or_else(headless_path_denied)?;
    let parent = PinnedDirectory::open(parent_path)?;
    let canonical_parent = canonical_dos_path(parent_path)?;
    let candidate = canonical_parent.join(name);
    // Resolve an existing final short-name alias before policy checks. Pin it
    // first so canonicalization cannot follow a reparse point or swapped entry.
    let existing = match PinnedDirectory::open(&candidate) {
        Ok(directory) => Some(directory),
        Err(error) if error.kind() == io::ErrorKind::NotFound => None,
        Err(error) => return Err(error),
    };
    let candidate = if existing.is_some() {
        canonical_dos_path(&candidate)?
    } else {
        candidate
    };
    let local = canonical_dos_path(local_app_data)?;
    // Compare physical volume-GUID names too: a SUBST/drive alias must never
    // admit an existing Desktop child simply because its drive letter differs.
    let physical_candidate = match &existing {
        Some(directory) => PathBuf::from(directory_guid_path(directory)?),
        None => PathBuf::from(directory_guid_path(&parent)?).join(name),
    };
    let desktop = match canonical_guid_path(&local.join("Raiun")) {
        Ok(path) => path,
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            canonical_guid_path(&local)?.join("Raiun")
        }
        Err(error) => return Err(error),
    };
    if paths_overlap(&physical_candidate, &desktop)
        || forbidden_headless_root(&candidate, &physical_candidate)
    {
        return Err(headless_path_denied());
    }
    let drive = candidate.components().take(2).collect::<PathBuf>();
    let wide_drive = wide_extended_path(&drive)?;
    // DRIVE_FIXED excludes mapped network drives and removable state roots.
    if unsafe { windows_sys::Win32::Storage::FileSystem::GetDriveTypeW(wide_drive.as_ptr()) } != 3 {
        return Err(headless_path_denied());
    }
    let canonical_parent_pin = PinnedDirectory::open(&canonical_parent)?;
    if canonical_parent_pin.identity() != parent.identity() {
        return Err(headless_path_denied());
    }
    let directory = PrivateDirectory::create_or_open_under(
        &canonical_parent_pin,
        candidate.file_name().ok_or_else(headless_path_denied)?,
    )?;
    if let Some(existing) = existing {
        if existing.identity() != directory.identity() {
            return Err(headless_path_denied());
        }
    }
    directory.verify_path()?;
    // Use a volume GUID rather than a drive letter so drive aliases route to
    // the same scope. FILE_NAME_NORMALIZED (zero) resolves filesystem names.
    let canonical = directory_guid_path(&directory.directory)?;
    directory.verify_path()?;
    Ok((directory, canonical))
}

fn directory_guid_path(directory: &PinnedDirectory) -> io::Result<String> {
    directory.verify_path()?;
    let handle = directory_handle(directory)?;
    let mut buffer = vec![0u16; 32_768];
    let length = unsafe {
        windows_sys::Win32::Storage::FileSystem::GetFinalPathNameByHandleW(
            handle.as_raw_handle() as HANDLE,
            buffer.as_mut_ptr(),
            buffer.len() as u32,
            windows_sys::Win32::Storage::FileSystem::VOLUME_NAME_GUID,
        )
    };
    if length == 0 {
        return Err(io::Error::last_os_error());
    }
    if length as usize >= buffer.len() {
        return Err(headless_path_denied());
    }
    let canonical =
        String::from_utf16(&buffer[..length as usize]).map_err(|_| headless_path_denied())?;
    directory.verify_path()?;
    Ok(canonical)
}

fn canonical_guid_path(path: &Path) -> io::Result<PathBuf> {
    let pinned = PinnedDirectory::open(&canonical_dos_path(path)?)?;
    directory_guid_path(&pinned).map(PathBuf::from)
}

fn canonical_dos_path(path: &Path) -> io::Result<PathBuf> {
    let canonical = strip_verbatim_disk(std::fs::canonicalize(path)?);
    validate_local_drive_path(&canonical)?;
    Ok(canonical)
}

fn strip_verbatim_disk(path: PathBuf) -> PathBuf {
    use std::os::windows::ffi::OsStringExt;
    if matches!(path.components().next(), Some(std::path::Component::Prefix(prefix))
        if matches!(prefix.kind(), std::path::Prefix::VerbatimDisk(_)))
    {
        let units = path.as_os_str().encode_wide().collect::<Vec<_>>();
        PathBuf::from(OsString::from_wide(&units[4..]))
    } else {
        path
    }
}

fn paths_overlap(first: &Path, second: &Path) -> bool {
    let first = first.to_string_lossy().replace('/', "\\").to_lowercase();
    let second = second.to_string_lossy().replace('/', "\\").to_lowercase();
    first == second
        || first.starts_with(&(second.clone() + "\\"))
        || second.starts_with(&(first + "\\"))
}

fn forbidden_headless_root(path: &Path, physical: &Path) -> bool {
    // Obtain the installed Windows location from the OS, independently of
    // caller-supplied environment values or a nonstandard installation name.
    let mut windows = vec![0u16; 32_768];
    let length = unsafe {
        windows_sys::Win32::System::SystemInformation::GetWindowsDirectoryW(
            windows.as_mut_ptr(),
            windows.len() as u32,
        )
    };
    if length == 0 || length as usize >= windows.len() {
        return true;
    }
    use std::os::windows::ffi::OsStringExt;
    let windows = PathBuf::from(OsString::from_wide(&windows[..length as usize]));
    let windows = match canonical_guid_path(&windows) {
        Ok(windows) => windows,
        Err(_) => return true,
    };
    if paths_overlap(physical, &windows) {
        return true;
    }
    let parts = path.components().collect::<Vec<_>>();
    if parts.len() < 3 {
        return true;
    }
    let first = parts[2].as_os_str().to_string_lossy().to_lowercase();
    if matches!(
        first.as_str(),
        "windows"
            | "program files"
            | "program files (x86)"
            | "programdata"
            | "$recycle.bin"
            | "system volume information"
            | "recovery"
            | "boot"
    ) || (first == "users" && parts.len() <= 4)
    {
        return true;
    }
    for variable in [
        "SystemRoot",
        "WINDIR",
        "ProgramFiles",
        "ProgramFiles(x86)",
        "ProgramData",
        "PUBLIC",
    ] {
        if let Some(root) = std::env::var_os(variable) {
            let root = match canonical_guid_path(Path::new(&root)) {
                Ok(root) => root,
                Err(_) => return true,
            };
            if paths_overlap(physical, &root) {
                return true;
            }
        }
    }
    false
}

fn headless_path_denied() -> io::Error {
    io::Error::new(
        io::ErrorKind::PermissionDenied,
        "Headless state requires a separate private local directory outside Desktop and system roots",
    )
}

const SDDL_REVISION_1: u32 = 1;
const MAX_PRIVATE_ACES: u32 = 1;
const FILE_ALL_ACCESS_MASK: u32 = 0x001F_01FF;
const ACCESS_ALLOWED_ACE_TYPE: u8 = 0;

const DELETE_ACCESS: u32 = 0x0001_0000;
const FILE_DISPOSITION_INFO_CLASS: u32 = 4;
const FILE_RENAME_INFO_CLASS: u32 = 3;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PinnedFileIdentity {
    pub volume_serial: u32,
    pub file_index: u64,
}

/// A directory opened without following its final reparse point and held
/// without delete sharing, preventing rename/replacement while in use.
pub struct PinnedDirectory {
    path: PathBuf,
    // Holding every path component without delete sharing prevents an
    // ancestor swap from redirecting later pathname-based child operations.
    _handles: Vec<File>,
    identity: PinnedFileIdentity,
}

impl PinnedDirectory {
    pub fn open(path: &Path) -> io::Result<Self> {
        let (walked_path, handles) = open_directory_chain(path)?;
        let identity = identity(handles.last().ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::InvalidInput,
                "Journal directory path is empty",
            )
        })?)?;
        Ok(Self {
            // Reuse the exact component-walk spelling used for the held final
            // handle; do not reinterpret the caller's original separators.
            path: walked_path,
            _handles: handles,
            identity,
        })
    }

    /// Create the named child if absent, then open and pin the actual entry.
    /// Reparse points and non-directories are rejected even if another
    /// process wins the create/open race.
    pub fn create_child_directory(&self, name: &OsStr) -> io::Result<Self> {
        self.verify_path()?;
        validate_component(name)?;
        let path = self.path.join(name);
        let wide = wide_extended_path(&path)?;
        let created = unsafe { CreateDirectoryW(wide.as_ptr(), std::ptr::null()) };
        if created == 0 {
            let error = io::Error::last_os_error();
            if error.kind() != io::ErrorKind::AlreadyExists {
                return Err(error);
            }
        }
        let child = Self::open(&path)?;
        self.verify_path()?;
        Ok(child)
    }

    /// Verify the pathname still resolves to this held directory identity.
    pub fn verify_path(&self) -> io::Result<()> {
        self.verified_current_handle().map(|_| ())
    }

    // Retain this invocation's fresh checked handle so identity and directory
    // policy can be verified together without opening the same path twice.
    fn verified_current_handle(&self) -> io::Result<File> {
        self.verified_current_handle_with_info()
            .map(|(file, _)| file)
    }

    fn verified_current_handle_with_info(&self) -> io::Result<(File, BY_HANDLE_FILE_INFORMATION)> {
        let current = open_directory_handle(&self.path)?;
        // Keep checked-open admission separate from this fresh verification.
        let info = file_info(&current)?;
        if identity_from_info(&info) != self.identity {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Pinned directory identity changed",
            ));
        }
        Ok((current, info))
    }

    pub fn identity(&self) -> PinnedFileIdentity {
        self.identity
    }

    /// Duplicate this already-open directory for capability-based traversal.
    /// Keep this owner alive to retain every ancestor pin while using the file.
    pub fn try_clone_directory_file(&self) -> io::Result<File> {
        self.verify_path()?;
        let file = self
            ._handles
            .last()
            .ok_or_else(|| {
                io::Error::new(io::ErrorKind::InvalidInput, "Pinned directory is empty")
            })?
            .try_clone()?;
        if identity(&file)? != self.identity {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Pinned directory identity changed",
            ));
        }
        self.verify_path()?;
        Ok(file)
    }

    /// Create an immutable child file without following an existing reparse
    /// point. The returned handle remains pinned against rename/delete.
    pub fn create_new_file(&self, name: &OsStr) -> io::Result<(File, PinnedFileIdentity)> {
        self.verify_path()?;
        validate_component(name)?;
        let file = open_file_handle(
            &self.path.join(name),
            GENERIC_READ | GENERIC_WRITE,
            CREATE_NEW,
        )?;
        let id = identity(&file)?;
        self.verify_path()?;
        Ok((file, id))
    }

    /// Open one regular child without following its final reparse point.
    pub fn open_regular_file(&self, name: &OsStr) -> io::Result<(File, PinnedFileIdentity)> {
        trace_publish_stage("verify_parent_before_child_open", self.verify_path())?;
        validate_component(name)?;
        let path = self.path.join(name);
        trace_path_shape("child_open", &path);
        let file = trace_publish_stage(
            "open_child_handle",
            open_file_handle(&path, GENERIC_READ, OPEN_EXISTING),
        )?;
        let id = trace_publish_stage("child_handle_identity", identity(&file))?;
        trace_publish_stage("verify_parent_after_child_open", self.verify_path())?;
        Ok((file, id))
    }

    /// Hold one ordinary source file immutable while a path-based backend reads
    /// it. Existing writers, reparse points, replacement and new writers are
    /// refused; this does not require a private application-state ACL.
    pub fn open_immutable_regular_file(
        &self,
        name: &OsStr,
    ) -> io::Result<(File, PinnedFileIdentity)> {
        self.verify_path()?;
        validate_component(name)?;
        let file = open_file_handle_with_share(
            &self.path.join(name),
            GENERIC_READ,
            OPEN_EXISTING,
            FILE_SHARE_READ,
        )?;
        let id = identity(&file)?;
        self.verify_path()?;
        Ok((file, id))
    }

    /// Atomically rename a pinned staging file to an absent child. The rename
    /// is handle-based and does not replace an existing destination; this does
    /// not depend on filesystem hard-link support. The returned identity is
    /// checked by reopening the published entry.
    pub fn publish_staged_file(
        &self,
        source: &OsStr,
        destination: &OsStr,
        expected: PinnedFileIdentity,
    ) -> io::Result<PinnedFileIdentity> {
        self.publish_staged_file_policy(source, destination, expected, false)
    }

    fn publish_staged_file_policy(
        &self,
        source: &OsStr,
        destination: &OsStr,
        expected: PinnedFileIdentity,
        private: bool,
    ) -> io::Result<PinnedFileIdentity> {
        self.publish_staged_file_with_final_flush(
            source,
            destination,
            expected,
            private,
            File::sync_all,
        )
    }

    fn publish_staged_file_with_final_flush(
        &self,
        source: &OsStr,
        destination: &OsStr,
        expected: PinnedFileIdentity,
        private: bool,
        final_flush: impl FnOnce(&File) -> io::Result<()>,
    ) -> io::Result<PinnedFileIdentity> {
        self.verify_path()?;
        validate_component(source)?;
        validate_component(destination)?;
        let source_path = self.path.join(source);
        trace_path_shape("stage_open", &source_path);
        let staged_file = trace_publish_stage(
            "reopen_stage_with_delete",
            open_file_handle_with_share_and_flags(
                &source_path,
                GENERIC_READ | DELETE_ACCESS | if private { GENERIC_WRITE } else { 0 },
                OPEN_EXISTING,
                if private {
                    FILE_SHARE_READ
                } else {
                    FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE
                },
                if private { FILE_FLAG_WRITE_THROUGH } else { 0 },
            ),
        )?;
        if trace_publish_stage("stage_handle_identity", identity(&staged_file))? != expected {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Staged file identity changed",
            ));
        }

        if private {
            validate_private_handle(&staged_file, PrivateEntryKind::File)?;
            require_ntfs(&staged_file)?;
            // Flush bytes on the exact identity-checked handle before making
            // the name visible. WRITE_THROUGH also applies to its rename.
            staged_file.sync_all()?;
        }
        trace_path_shape("rename_destination", &self.path.join(destination));
        trace_publish_stage(
            "rename_by_handle",
            rename_by_handle(&staged_file, &self.path.join(destination), false),
        )?;

        if private {
            // An error here is an uncertain publication: retain both names'
            // possible recovery state; the caller must not delete on error.
            final_flush(&staged_file)?;
        }

        // Keep the rename handle alive through the destination checks. In
        // private mode it denies writes and deletes, including the interval
        // between rename and reopening the destination. The verification
        // handle must share delete access already held by the rename handle.
        let published = trace_publish_stage(
            "reopen_published_entry",
            open_file_handle_with_share(
                &self.path.join(destination),
                GENERIC_READ,
                OPEN_EXISTING,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            ),
        )?;
        let actual = identity(&published)?;
        trace_publish_stage("verify_parent_after_rename", self.verify_path())?;
        if private {
            validate_private_handle(&published, PrivateEntryKind::File)?;
        }
        if actual != expected {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Published file identity changed",
            ));
        }
        Ok(actual)
    }

    /// Delete only the exact file identity previously observed. Disposition
    /// is applied to the opened handle, never to a re-resolved pathname.
    pub fn remove_file_if_identity(
        &self,
        name: &OsStr,
        expected: PinnedFileIdentity,
    ) -> io::Result<bool> {
        self.verify_path()?;
        validate_component(name)?;
        let file = open_file_handle(
            &self.path.join(name),
            DELETE_ACCESS | GENERIC_READ,
            OPEN_EXISTING,
        )?;
        if identity(&file)? != expected {
            return Ok(false);
        }
        let disposition = FileDispositionInfo { delete_file: 1 };
        let ok = unsafe {
            SetFileInformationByHandle(
                file.as_raw_handle() as HANDLE,
                FILE_DISPOSITION_INFO_CLASS,
                (&disposition as *const FileDispositionInfo).cast(),
                std::mem::size_of::<FileDispositionInfo>() as u32,
            )
        };
        if ok == 0 {
            return Err(io::Error::last_os_error());
        }
        self.verify_path()?;
        Ok(true)
    }
}

/// Read-only metadata accounting for legacy recovery trees. This capability
/// accepts the exact historical protected owner-only directory policy (no
/// inheritance), as well as the modern exact OICI policy. It never repairs ACLs
/// or exposes file data, raw handles, writes, creation, publication or deletion.
/// It cannot authenticate a recovery record or authorize dispatch/completion.
pub struct LegacyRecoveryMetadataDirectory {
    directory: PinnedDirectory,
}
impl LegacyRecoveryMetadataDirectory {
    pub fn open_under(parent: &PinnedDirectory, name: &OsStr) -> io::Result<Self> {
        validate_local_drive_path(&parent.path)?;
        parent.verify_path()?;
        validate_legacy_metadata_component(name)?;
        let directory = PinnedDirectory::open(&parent.path.join(name))?;
        validate_legacy_metadata_directory(&directory_handle(&directory)?)?;
        parent.verify_path()?;
        Ok(Self { directory })
    }
    pub fn open_child_directory(&self, name: &OsStr) -> io::Result<Self> {
        self.verify_path()?;
        let child = Self::open_under(&self.directory, name)?;
        self.verify_path()?;
        Ok(child)
    }
    pub fn path(&self) -> &Path {
        &self.directory.path
    }
    /// Physical directory identity only, with no record or mutation authority.
    pub fn identity(&self) -> PinnedFileIdentity {
        self.directory.identity()
    }

    pub fn verify_path(&self) -> io::Result<()> {
        let (file, info) = self.directory.verified_current_handle_with_info()?;
        validate_legacy_metadata_directory_with_info(&file, &info)
    }
    /// Count one exact regular entry with metadata access only. Default legacy
    /// file DACLs are not modern private-file authority and are never adopted as
    /// such. No FILE_READ_DATA, generic read, write or DELETE access is requested.
    pub fn file_length(&self, name: &OsStr) -> io::Result<u64> {
        const FILE_READ_ATTRIBUTES_ACCESS: u32 = 0x80;
        const READ_CONTROL_ACCESS: u32 = 0x0002_0000;
        self.verify_path()?;
        validate_legacy_metadata_component(name)?;
        let file = open_file_handle_with_share(
            &self.directory.path.join(name),
            FILE_READ_ATTRIBUTES_ACCESS | READ_CONTROL_ACCESS,
            OPEN_EXISTING,
            FILE_SHARE_READ,
        )?;
        let before = legacy_metadata_file_info(&file)?;
        let length = (u64::from(before.nFileSizeHigh) << 32) | u64::from(before.nFileSizeLow);
        self.verify_path()?;
        let after = legacy_metadata_file_info(&file)?;
        if before.dwVolumeSerialNumber != after.dwVolumeSerialNumber
            || before.nFileIndexHigh != after.nFileIndexHigh
            || before.nFileIndexLow != after.nFileIndexLow
            || before.dwFileAttributes != after.dwFileAttributes
            || before.nFileSizeHigh != after.nFileSizeHigh
            || before.nFileSizeLow != after.nFileSizeLow
        {
            return Err(private_policy_error());
        }
        // The same immutable no-write/no-delete-sharing handle is retained
        // through both identity/owner/length checks and parent verification.
        Ok(length)
    }
}
fn validate_legacy_metadata_component(name: &OsStr) -> io::Result<()> {
    if name.encode_wide().take(256).count() > 255 {
        return Err(private_policy_error());
    }
    validate_component(name)
}
fn legacy_metadata_file_info(file: &File) -> io::Result<BY_HANDLE_FILE_INFORMATION> {
    let info = file_info(file)?;
    if info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) != 0
        || info.nNumberOfLinks != 1
        || (info.nFileIndexHigh == 0 && info.nFileIndexLow == 0)
    {
        return Err(private_policy_error());
    }
    let mut owner = std::ptr::null_mut();
    let mut descriptor = std::ptr::null_mut();
    // SAFETY: exact live metadata-only handle; OS allocates the descriptor,
    // which the existing LocalFree guard owns through SID validation.
    let status = unsafe {
        GetSecurityInfo(
            file.as_raw_handle() as HANDLE,
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION,
            &mut owner,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            &mut descriptor,
        )
    };
    if status != 0 {
        return Err(io::Error::from_raw_os_error(status as i32));
    }
    let _descriptor = SecurityDescriptor(descriptor);
    let sid = current_user_sid_ptr()?;
    if owner.is_null()
        || unsafe { IsValidSid(owner) } == 0
        || unsafe { EqualSid(owner, sid.0) } == 0
    {
        return Err(private_policy_error());
    }
    Ok(info)
}
fn legacy_metadata_directory_policy_valid(facts: PrivateAclFacts) -> bool {
    if facts.ace_flags != 0 && facts.ace_flags != (OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE) as u8
    {
        return false;
    }
    // Reuse the exact modern predicate for every other policy fact. The modern
    // predicate itself is unchanged; only this read-only type admits flags0.
    private_acl_policy_valid(
        PrivateEntryKind::Directory,
        PrivateAclFacts {
            ace_flags: (OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE) as u8,
            ..facts
        },
    )
}
fn validate_legacy_metadata_directory(file: &File) -> io::Result<()> {
    let info = file_info(file)?;
    validate_legacy_metadata_directory_with_info(file, &info)
}
// The info must be freshly queried from this exact handle in this verification
// pass; no earlier open/read/pass snapshot may be supplied.
fn validate_legacy_metadata_directory_with_info(
    file: &File,
    info: &BY_HANDLE_FILE_INFORMATION,
) -> io::Result<()> {
    if info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY == 0
        || info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0
    {
        return Err(private_policy_error());
    }
    if !legacy_metadata_directory_policy_valid(legacy_metadata_directory_acl_facts(file)?) {
        return Err(private_policy_error());
    }
    Ok(())
}
// Keep the legacy query separate so the existing modern validator is not
// relaxed. All descriptor/ACL/SID bounds match the modern query.
fn legacy_metadata_directory_acl_facts(file: &File) -> io::Result<PrivateAclFacts> {
    let mut owner = std::ptr::null_mut();
    let mut dacl = std::ptr::null_mut();
    let mut descriptor = std::ptr::null_mut();
    let status = unsafe {
        GetSecurityInfo(
            file.as_raw_handle() as HANDLE,
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &mut owner,
            std::ptr::null_mut(),
            &mut dacl,
            std::ptr::null_mut(),
            &mut descriptor,
        )
    };
    if status != 0 {
        return Err(io::Error::from_raw_os_error(status as i32));
    }
    let descriptor = SecurityDescriptor(descriptor);
    if owner.is_null() || dacl.is_null() || unsafe { IsValidSid(owner) } == 0 {
        return Err(private_policy_error());
    }

    let current_sid = current_user_sid_ptr()?;
    let owner_matches = unsafe { EqualSid(owner, current_sid.0) } != 0;

    let mut dacl_present = 0;
    let mut actual_dacl = std::ptr::null_mut();
    let mut dacl_defaulted = 0;
    if unsafe {
        GetSecurityDescriptorDacl(
            descriptor.0,
            &mut dacl_present,
            &mut actual_dacl,
            &mut dacl_defaulted,
        )
    } == 0
        || dacl_present == 0
        || actual_dacl.is_null()
        || dacl_defaulted != 0
    {
        return Err(private_policy_error());
    }

    let mut control = 0;
    let mut revision = 0;
    if unsafe { GetSecurityDescriptorControl(descriptor.0, &mut control, &mut revision) } == 0 {
        return Err(private_policy_error());
    }
    let dacl_protected = control & SE_DACL_PROTECTED != 0;

    let mut acl_size = ACL_SIZE_INFORMATION::default();
    if unsafe {
        GetAclInformation(
            actual_dacl,
            (&mut acl_size as *mut ACL_SIZE_INFORMATION).cast(),
            std::mem::size_of::<ACL_SIZE_INFORMATION>() as u32,
            AclSizeInformation,
        )
    } == 0
        || acl_size.AceCount != MAX_PRIVATE_ACES
    {
        return Err(private_policy_error());
    }

    let mut ace = std::ptr::null_mut();
    if unsafe { GetAce(actual_dacl, 0, &mut ace) } == 0 || ace.is_null() {
        return Err(private_policy_error());
    }
    let header = unsafe { &*ace.cast::<windows_sys::Win32::Security::ACE_HEADER>() };
    let sid_offset = std::mem::offset_of!(ACCESS_ALLOWED_ACE, SidStart);
    if header.AceType != ACCESS_ALLOWED_ACE_TYPE || usize::from(header.AceSize) < sid_offset + 8 {
        return Err(private_policy_error());
    }
    let allowed = unsafe { &*ace.cast::<ACCESS_ALLOWED_ACE>() };
    let sid_in_ace: *mut std::ffi::c_void = std::ptr::addr_of!(allowed.SidStart).cast_mut().cast();
    // The standard allowed ACE has at least the fixed SID header above.
    // Bound its variable subauthorities inside this ACE before any SID API.
    let subauthorities = unsafe { *sid_in_ace.cast::<u8>().add(1) } as usize;
    let bounded_sid_bytes = subauthorities
        .checked_mul(4)
        .and_then(|n| n.checked_add(8))
        .ok_or_else(private_policy_error)?;
    if bounded_sid_bytes > usize::from(header.AceSize).saturating_sub(sid_offset)
        || unsafe { IsValidSid(sid_in_ace) } == 0
    {
        return Err(private_policy_error());
    }
    // GetLengthSid requires an already valid SID. Never reinterpret object or
    // resource ACE payloads as a standard SID or call this before validation.
    let sid_length = unsafe { GetLengthSid(sid_in_ace) } as usize;
    if sid_length != bounded_sid_bytes {
        return Err(private_policy_error());
    }
    let facts = PrivateAclFacts {
        owner_matches,
        dacl_present: dacl_present != 0,
        dacl_non_null: !actual_dacl.is_null(),
        dacl_defaulted: dacl_defaulted != 0,
        dacl_protected,
        ace_count: acl_size.AceCount,
        ace_type: header.AceType,
        ace_flags: header.AceFlags,
        access_mask: allowed.Mask,
        ace_sid_matches: unsafe { EqualSid(sid_in_ace, current_sid.0) } != 0,
    };
    Ok(facts)
}

/// A handle-pinned directory whose owner and protected DACL have been
/// validated against the current Windows user. This API is deliberately
/// separate from the journal directory primitives: callers must opt in to
/// the stricter private-state policy explicitly.
pub struct PrivateDirectory {
    directory: PinnedDirectory,
}

/// Access requested for an existing pinned private file. Both modes omit
/// `FILE_SHARE_DELETE`, so the opened entry cannot be renamed or replaced
/// while the returned handle is alive.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PinnedPrivateFileAccess {
    ReadOnly,
    /// Deny write and delete sharing while verified immutable content is read.
    ImmutableRead,
    ReadWrite,
}

#[derive(Clone, Copy)]
enum PrivateChildAccess {
    Pinned(PinnedPrivateFileAccess),
    MetadataSizing,
    ExclusiveLedger,
}

/// Bounded metadata-read failures, kept separate from caller budget refusal.
#[derive(Debug)]
pub enum PrivateMetadataReadError {
    InvalidLength,
    Budget,
    Io(io::Error),
}
impl From<io::Error> for PrivateMetadataReadError {
    fn from(error: io::Error) -> Self {
        Self::Io(error)
    }
}

impl PrivateDirectory {
    /// Maximum simultaneous immutable file pins in one metadata-only batch.
    pub const MAX_METADATA_SIZE_BATCH: usize = 64;
    /// Hard allocation bound for one protected serialized metadata read.
    pub const MAX_METADATA_READ_BYTES: u64 = 512 * 1024;

    /// Read one exact immutable metadata file under a nonescaping parent proof.
    /// Debit its exact length before reading, retaining the debit on later IO
    /// failure. No partial bytes, handles or reusable proof escape.
    pub fn read_metadata_checked(
        &self,
        name: &OsStr,
        metadata_limit: u64,
        remaining: &mut u64,
    ) -> Result<Vec<u8>, PrivateMetadataReadError> {
        self.read_metadata_with_debit(name, metadata_limit, &mut |length| {
            *remaining = (*remaining)
                .checked_sub(length)
                .ok_or(PrivateMetadataReadError::Budget)?;
            Ok(())
        })
    }

    /// Debit the exact freshly checked length before allocating or reading.
    /// The callback may share one bounded allowance across read-only workers.
    pub fn read_metadata_with_debit(
        &self,
        name: &OsStr,
        metadata_limit: u64,
        debit: &mut dyn FnMut(u64) -> Result<(), PrivateMetadataReadError>,
    ) -> Result<Vec<u8>, PrivateMetadataReadError> {
        let (bytes, _file, _identity, _ancestors) =
            self.read_metadata_file_checked(name, metadata_limit, debit)?;
        Ok(bytes)
    }

    /// Perform the same complete checked metadata read while retaining its
    /// exact immutable file and directory pins. The reader is positioned at EOF;
    /// it denies write/delete sharing until dropped and grants no mutation API.
    /// Query-local reuse must still verify the reader and preserve each logical
    /// read's original budget debit; this is not a cross-query health cache.
    pub fn read_metadata_pinned_checked(
        self: &Arc<Self>,
        name: &OsStr,
        metadata_limit: u64,
        remaining: &mut u64,
    ) -> Result<(Vec<u8>, OwnedPrivateReader), PrivateMetadataReadError> {
        self.read_metadata_pinned_with_debit(name, metadata_limit, &mut |length| {
            *remaining = (*remaining)
                .checked_sub(length)
                .ok_or(PrivateMetadataReadError::Budget)?;
            Ok(())
        })
    }

    /// The same complete pinned read with a shared exact pre-read debit.
    pub fn read_metadata_pinned_with_debit(
        self: &Arc<Self>,
        name: &OsStr,
        metadata_limit: u64,
        debit: &mut dyn FnMut(u64) -> Result<(), PrivateMetadataReadError>,
    ) -> Result<(Vec<u8>, OwnedPrivateReader), PrivateMetadataReadError> {
        let (bytes, file, identity, ancestors) =
            self.read_metadata_file_checked(name, metadata_limit, debit)?;
        Ok((
            bytes,
            OwnedPrivateReader {
                file,
                directory: Arc::clone(self),
                identity,
                metadata_ancestors: Some(ancestors),
            },
        ))
    }

    // Keep one checked-read sequence for both public APIs. The raw file stays
    // inside this adapter and is returned only after final parent verification.
    fn read_metadata_file_checked(
        &self,
        name: &OsStr,
        metadata_limit: u64,
        debit: &mut dyn FnMut(u64) -> Result<(), PrivateMetadataReadError>,
    ) -> Result<
        (Vec<u8>, File, PinnedFileIdentity, Vec<PinnedFileIdentity>),
        PrivateMetadataReadError,
    > {
        if metadata_limit > Self::MAX_METADATA_READ_BYTES {
            return Err(PrivateMetadataReadError::InvalidLength);
        }
        let parent = PrivateMetadataSizeParent::new(self)?;
        let (mut file, expected, length) = parent.open_read(name)?;
        if length == 0 || length > metadata_limit {
            return Err(PrivateMetadataReadError::InvalidLength);
        }
        debit(length)?;
        let mut bytes = vec![0; length as usize];
        file.read_exact(&mut bytes)?;
        let mut end = [0];
        if file.read(&mut end)? != 0 {
            return Err(PrivateMetadataReadError::InvalidLength);
        }
        // This is a new final proof after both the exact read and EOF check.
        let info = file_info(&file)?;
        validate_private_handle_with_info(&file, PrivateEntryKind::File, &info)?;
        if identity_from_info(&info) != expected {
            return Err(private_policy_error().into());
        }
        if length_from_info(&info) != length {
            return Err(PrivateMetadataReadError::InvalidLength);
        }
        parent.verify()?;
        Ok((bytes, file, expected, parent.ancestors))
    }

    /// Measure exactly these direct children without reading their contents.
    /// Parent/ancestor pins remain owned throughout; no partial sizes or
    /// handles escape if any file or final parent verification fails.
    pub fn metadata_sizes_checked(&self, names: &[&OsStr]) -> io::Result<Vec<u64>> {
        if names.len() > Self::MAX_METADATA_SIZE_BATCH {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Private metadata batch exceeds its bound",
            ));
        }
        let parent = PrivateMetadataSizeParent::new(self)?;
        let mut files = Vec::with_capacity(names.len());
        let mut sizes = Vec::with_capacity(names.len());
        for name in names {
            let (file, expected, size) = parent.open(name)?;
            files.push((file, expected, size));
            sizes.push(size);
        }
        for (file, expected, size) in &files {
            // Keep this final observation distinct from the checked open.
            let info = file_info(file)?;
            validate_private_handle_with_info(file, PrivateEntryKind::File, &info)?;
            if identity_from_info(&info) != *expected || length_from_info(&info) != *size {
                return Err(private_policy_error());
            }
        }
        parent.verify()?;
        Ok(sizes)
    }

    /// Preserve both complete fresh passes and every held file/ancestor pin,
    /// while checking independent children with bounded verification workers.
    pub fn metadata_sizes_checked_parallel(&self, names: &[&OsStr]) -> io::Result<Vec<u64>> {
        if names.len() > Self::MAX_METADATA_SIZE_BATCH {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Private metadata batch exceeds its bound",
            ));
        }
        let parent = PrivateMetadataSizeParent::new(self)?;
        let cancelled = std::sync::atomic::AtomicBool::new(false);
        let files = crate::bounded_verification::map(names.len(), &cancelled, |index| {
            parent.open(names[index])
        })
        .map_err(|error| match error {
            crate::bounded_verification::BatchError::Work(error)
            | crate::bounded_verification::BatchError::Execution(error) => error,
        })?;
        // The first pass has fully joined. All opened immutable files remain
        // held through this distinct final pass and final parent verification.
        crate::bounded_verification::map(files.len(), &cancelled, |index| {
            let (file, expected, size) = &files[index];
            let info = file_info(file)?;
            validate_private_handle_with_info(file, PrivateEntryKind::File, &info)?;
            if identity_from_info(&info) != *expected || length_from_info(&info) != *size {
                return Err(private_policy_error());
            }
            Ok(())
        })
        .map_err(|error| match error {
            crate::bounded_verification::BatchError::Work(error)
            | crate::bounded_verification::BatchError::Execution(error) => error,
        })?;
        parent.verify()?;
        Ok(files.iter().map(|(_, _, size)| *size).collect())
    }

    /// Publish a private staged file without replacing an existing child.
    /// Close the staging writer first. The same rename handle is checked for
    /// private ownership/ACL and expected identity before publication.
    /// Requires NTFS; flushes the exact file before and after a write-through
    /// rename. Device durability still depends on honoring flush requests.
    /// An error may occur after rename: preserve recovery data on failure.
    pub fn publish_staged_file(
        &self,
        source: &OsStr,
        destination: &OsStr,
        expected: PinnedFileIdentity,
    ) -> io::Result<PinnedFileIdentity> {
        self.verify_path()?;
        self.directory
            .publish_staged_file_policy(source, destination, expected, true)
    }

    /// Write `bytes` to a new private stage file, then rename it to
    /// `destination` (replacing it only when `replace`), holding one handle
    /// that admits no other writer or deleter from creation through the
    /// rename. `check` receives the bytes read back through that handle and
    /// runs any caller checks immediately before the rename. The published
    /// name is confirmed by identity with an attribute-only open, so nothing
    /// reopens the new file for data and a real-time scan of it cannot block
    /// this call. Requires NTFS; the file is flushed before and after its
    /// write-through rename. An error may follow the rename: treat any error
    /// as an uncertain publication and preserve both names' recovery state.
    pub fn publish_new_file(
        &self,
        stage: &OsStr,
        destination: &OsStr,
        replace: bool,
        bytes: &[u8],
        check: impl FnOnce(&[u8], PinnedFileIdentity) -> io::Result<()>,
    ) -> io::Result<PinnedFileIdentity> {
        const FILE_READ_ATTRIBUTES_ACCESS: u32 = 0x80;
        self.verify_path()?;
        validate_component(stage)?;
        validate_component(destination)?;
        if stage == destination || bytes.is_empty() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Invalid private publication",
            ));
        }
        let descriptor = private_security_descriptor(false)?;
        let attributes = security_attributes(&descriptor);
        let wide = wide_extended_path(&self.directory.path.join(stage))?;
        let raw = unsafe {
            CreateFileW(
                wide.as_ptr(),
                GENERIC_READ | GENERIC_WRITE | DELETE_ACCESS,
                FILE_SHARE_READ,
                &attributes,
                CREATE_NEW,
                FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_WRITE_THROUGH,
                std::ptr::null_mut(),
            )
        };
        let mut file = checked_handle(raw, false)?;
        let id = identity(&file)?;
        if let Err(error) = validate_private_handle(&file, PrivateEntryKind::File)
            .and_then(|()| require_ntfs(&file))
        {
            drop(file);
            let _ = self.directory.remove_file_if_identity(stage, id);
            return Err(error);
        }
        file.write_all(bytes)?;
        file.sync_all()?;
        let mut back = vec![0u8; bytes.len()];
        let mut read = 0usize;
        while read < back.len() {
            let count = file.seek_read(&mut back[read..], read as u64)?;
            if count == 0 {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "Short private stage readback",
                ));
            }
            read += count;
        }
        if back != bytes || length_from_info(&file_info(&file)?) != bytes.len() as u64 {
            return Err(private_policy_error());
        }
        check(&back, id)?;
        self.verify_path()?;
        rename_by_handle(&file, &self.directory.path.join(destination), replace)?;
        file.sync_all()?;
        let published = open_file_handle_with_share(
            &self.directory.path.join(destination),
            FILE_READ_ATTRIBUTES_ACCESS,
            OPEN_EXISTING,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        )?;
        let info = file_info(&file)?;
        if identity(&published)? != id
            || identity_from_info(&info) != id
            || length_from_info(&info) != bytes.len() as u64
        {
            return Err(private_policy_error());
        }
        self.verify_path()?;
        drop(published);
        drop(file);
        Ok(id)
    }

    /// Create a current-user-only child directory, or validate an existing
    /// child without changing its owner or ACL. The child DACL is protected
    /// from inheritance and contains one inheritable full-control ACE for the
    /// current user only.
    pub fn create_or_open_under(parent: &PinnedDirectory, name: &OsStr) -> io::Result<Self> {
        Self::create_directory_under(parent, name, true)
    }

    /// Create a private child and refuse an occupied name, including a directory
    /// with the correct ACL that may contain evidence from an earlier attempt.
    pub fn create_new_under(parent: &PinnedDirectory, name: &OsStr) -> io::Result<Self> {
        Self::create_directory_under(parent, name, false)
    }

    fn create_directory_under(
        parent: &PinnedDirectory,
        name: &OsStr,
        permit_existing: bool,
    ) -> io::Result<Self> {
        validate_local_drive_path(&parent.path)?;
        parent.verify_path()?;
        validate_component(name)?;
        let path = parent.path.join(name);
        let descriptor = private_security_descriptor(true)?;
        let attributes = security_attributes(&descriptor);
        let wide = wide_extended_path(&path)?;
        let created = unsafe { CreateDirectoryW(wide.as_ptr(), &attributes) };
        if created == 0 {
            let error = io::Error::last_os_error();
            if !permit_existing || error.kind() != io::ErrorKind::AlreadyExists {
                return Err(error);
            }
        }

        let directory = PinnedDirectory::open(&path)?;
        validate_private_handle(&directory_handle(&directory)?, PrivateEntryKind::Directory)?;
        parent.verify_path()?;
        Ok(Self { directory })
    }

    /// Open and validate an existing current-user-only child without repairing
    /// its ACL or following any reparse point in the child path.
    pub fn open_under(parent: &PinnedDirectory, name: &OsStr) -> io::Result<Self> {
        validate_local_drive_path(&parent.path)?;
        parent.verify_path()?;
        validate_component(name)?;
        let directory = PinnedDirectory::open(&parent.path.join(name))?;
        validate_private_handle(&directory_handle(&directory)?, PrivateEntryKind::Directory)?;
        parent.verify_path()?;
        Ok(Self { directory })
    }

    /// Open an existing private child using this exact retained parent. The
    /// original ancestor pins prevent parent replacement; open_under still
    /// freshly walks the complete child chain and validates its private ACL.
    /// Both parent checks retain current pathname, identity and private policy.
    pub fn open_existing_child(&self, name: &OsStr) -> io::Result<Self> {
        self.verify_path()?;
        let child = Self::open_under(&self.directory, name)?;
        self.verify_path()?;
        Ok(child)
    }

    pub fn path(&self) -> &Path {
        &self.directory.path
    }

    pub fn identity(&self) -> PinnedFileIdentity {
        self.directory.identity()
    }

    pub fn verify_path(&self) -> io::Result<()> {
        validate_local_drive_path(&self.directory.path)?;
        let (file, info) = self.directory.verified_current_handle_with_info()?;
        validate_private_handle_with_info(&file, PrivateEntryKind::Directory, &info)
    }

    /// Create a new protected regular child file. Existing files are never
    /// replaced. File and directory handles reject reparse points, and the
    /// opened file must have one link and the exact current-user-only DACL.
    pub fn create_new_file(&self, name: &OsStr) -> io::Result<(File, PinnedFileIdentity)> {
        self.verify_path()?;
        validate_component(name)?;
        let path = self.directory.path.join(name);
        let descriptor = private_security_descriptor(false)?;
        let attributes = security_attributes(&descriptor);
        let wide = wide_extended_path(&path)?;
        let raw = unsafe {
            CreateFileW(
                wide.as_ptr(),
                GENERIC_READ | GENERIC_WRITE,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                &attributes,
                CREATE_NEW,
                FILE_FLAG_OPEN_REPARSE_POINT,
                std::ptr::null_mut(),
            )
        };
        let file = checked_handle(raw, false)?;
        let identity = identity(&file)?;
        if let Err(error) = validate_private_handle(&file, PrivateEntryKind::File) {
            let _ = self.directory.remove_file_if_identity(name, identity);
            return Err(error);
        }
        self.verify_path()?;
        Ok((file, identity))
    }

    /// Open and validate one existing regular child with either the exact
    /// protected file policy or the exact current-user-only inherited policy
    /// produced by ordinary sidecar creation. The no-delete share mode pins
    /// the entry while it is being read.
    pub fn open_regular_file(&self, name: &OsStr) -> io::Result<(File, PinnedFileIdentity)> {
        self.verify_path()?;
        validate_component(name)?;
        let file = open_file_handle(&self.directory.path.join(name), GENERIC_READ, OPEN_EXISTING)?;
        validate_private_handle(&file, PrivateEntryKind::File)?;
        let identity = identity(&file)?;
        self.verify_path()?;
        Ok((file, identity))
    }

    /// Create a new current-user-only child and retain a no-delete-sharing
    /// handle to the exact file. Existing names are never followed or
    /// replaced. The file is opened read/write to support a caller's atomic
    /// create/open handoff.
    pub fn create_new_pinned_file(&self, name: &OsStr) -> io::Result<PinnedPrivateFile<'_>> {
        self.create_new_pinned_file_with_share(name, FILE_SHARE_READ | FILE_SHARE_WRITE, true)
    }

    fn create_new_pinned_file_with_share(
        &self,
        name: &OsStr,
        share_mode: u32,
        cleanup_on_policy_error: bool,
    ) -> io::Result<PinnedPrivateFile<'_>> {
        self.verify_path()?;
        validate_component(name)?;
        let path = self.directory.path.join(name);
        let descriptor = private_security_descriptor(false)?;
        let attributes = security_attributes(&descriptor);
        let wide = wide_extended_path(&path)?;
        let raw = unsafe {
            CreateFileW(
                wide.as_ptr(),
                GENERIC_READ | GENERIC_WRITE,
                share_mode,
                &attributes,
                CREATE_NEW,
                FILE_FLAG_OPEN_REPARSE_POINT,
                std::ptr::null_mut(),
            )
        };
        let file = checked_handle(raw, false)?;
        let identity = identity(&file)?;
        if let Err(error) = validate_private_handle(&file, PrivateEntryKind::File) {
            drop(file);
            if cleanup_on_policy_error {
                let _ = self.directory.remove_file_if_identity(name, identity);
            }
            return Err(error);
        }
        self.verify_path()?;
        Ok(PinnedPrivateFile {
            directory: self,
            file,
            identity,
            delete_authorized: false,
        })
    }

    /// Fill a new private file, then admit an immutable reader only after its
    /// exact identity, length and complete SHA-256 match the sequential writes.
    /// This closes the write-sharing handoff gap without trusting a pathname.
    /// The callback must not publish its staging output. Partial files on error
    /// are removed by exact identity when possible; no secure erasure is claimed.
    pub fn stage_immutable_file<T>(
        self: &Arc<Self>,
        name: &OsStr,
        maximum_bytes: u64,
        fill: impl FnOnce(&mut dyn Write) -> io::Result<T>,
    ) -> io::Result<(OwnedPrivateStagedReader, T)> {
        let mut writer = Some(self.create_new_pinned_file(name)?);
        let expected_identity = writer.as_ref().expect("created stage").identity();
        let result = (|| {
            let pin = writer.as_mut().expect("held stage");
            let mut sink = StagedDigestWriter {
                writer: pin,
                digest: Sha256::new(),
                bytes: 0,
                maximum_bytes,
            };
            let value = fill(&mut sink)?;
            sink.flush()?;
            let expected_bytes = sink.bytes;
            let expected_digest = sink.digest.finalize();
            pin.verify()?;
            pin.file.sync_all()?;
            // Immutable sharing cannot coexist with our write handle. Reopen
            // before publication, then validate the complete pinned contents.
            drop(writer.take());
            let mut reader = self.open_owned_immutable_file(name)?;
            if reader.identity() != expected_identity || reader.metadata()?.len() != expected_bytes
            {
                return Err(private_stage_changed());
            }
            let mut digest = Sha256::new();
            let mut buffer = Zeroizing::new(vec![0u8; 1024 * 1024]);
            let mut bytes = 0u64;
            loop {
                let count = reader.read(&mut buffer)?;
                if count == 0 {
                    break;
                }
                bytes = bytes
                    .checked_add(count as u64)
                    .ok_or_else(private_stage_changed)?;
                if bytes > expected_bytes {
                    return Err(private_stage_changed());
                }
                digest.update(&buffer[..count]);
            }
            if bytes != expected_bytes || digest.finalize() != expected_digest {
                return Err(private_stage_changed());
            }
            reader.seek(SeekFrom::Start(0))?;
            reader.verify()?;
            Ok((
                OwnedPrivateStagedReader {
                    reader: Some(reader),
                    directory: Arc::clone(self),
                    name: name.to_owned(),
                    identity: expected_identity,
                },
                value,
            ))
        })();
        drop(writer);
        if result.is_err() {
            if let Ok(file) = self.open_delete_candidate(name, expected_identity) {
                let _ = file.delete();
            }
        }
        result
    }

    /// Open one validated private child and retain its no-delete-sharing
    /// handle. This pins the file entry against replacement for the handle's
    /// lifetime. It does not make SQLite's own sidecar lifecycle safe; a VFS
    /// must explicitly mediate every open and delete operation.
    pub fn open_pinned_file(
        &self,
        name: &OsStr,
        access: PinnedPrivateFileAccess,
    ) -> io::Result<PinnedPrivateFile<'_>> {
        self.verify_path()?;
        let (file, identity) = self.open_private_child(name, PrivateChildAccess::Pinned(access))?;
        self.verify_path()?;
        Ok(PinnedPrivateFile {
            directory: self,
            file,
            identity,
            delete_authorized: false,
        })
    }

    // Shared component, access, no-follow, type, owner/DACL and FileID checks.
    // Only the original before/after checked open or the private batch-parent
    // proof below may call this; it is not an unchecked public entrypoint.
    fn open_private_child(
        &self,
        name: &OsStr,
        access: PrivateChildAccess,
    ) -> io::Result<(File, PinnedFileIdentity)> {
        self.open_private_child_with_length(name, access)
            .map(|(file, identity, _length)| (file, identity))
    }

    // Size, type/link and identity come from this exact checked-open pass.
    // A later read or sizing proof must obtain its own fresh final info.
    fn open_private_child_with_length(
        &self,
        name: &OsStr,
        access: PrivateChildAccess,
    ) -> io::Result<(File, PinnedFileIdentity, u64)> {
        validate_component(name)?;
        let desired_access = match access {
            // Attribute-only access does not establish the sharing exclusion
            // needed for immutable sizes. Retain the original reader's access
            // and sharing mode even though this batch never reads file data.
            PrivateChildAccess::MetadataSizing => GENERIC_READ,
            PrivateChildAccess::Pinned(
                PinnedPrivateFileAccess::ReadOnly | PinnedPrivateFileAccess::ImmutableRead,
            ) => GENERIC_READ,
            PrivateChildAccess::ExclusiveLedger
            | PrivateChildAccess::Pinned(PinnedPrivateFileAccess::ReadWrite) => {
                GENERIC_READ | GENERIC_WRITE
            }
        };
        let share = match access {
            PrivateChildAccess::MetadataSizing
            | PrivateChildAccess::ExclusiveLedger
            | PrivateChildAccess::Pinned(PinnedPrivateFileAccess::ImmutableRead) => FILE_SHARE_READ,
            _ => FILE_SHARE_READ | FILE_SHARE_WRITE,
        };
        let file = open_file_handle_with_share(
            &self.directory.path.join(name),
            desired_access,
            OPEN_EXISTING,
            share,
        )?;
        let info = file_info(&file)?;
        validate_private_handle_with_info(&file, PrivateEntryKind::File, &info)?;
        let identity = identity_from_info(&info);
        Ok((file, identity, length_from_info(&info)))
    }

    /// Open an immutable reader that owns its validated directory lifetime.
    /// The exact file denies both write and delete sharing. No borrowed
    /// self-reference or raw-handle transfer escapes this adapter.
    pub fn open_owned_immutable_file(
        self: &Arc<Self>,
        name: &OsStr,
    ) -> io::Result<OwnedPrivateReader> {
        let pin = self.open_pinned_file(name, PinnedPrivateFileAccess::ImmutableRead)?;
        Ok(OwnedPrivateReader {
            file: pin.file,
            directory: Arc::clone(self),
            identity: pin.identity,
            metadata_ancestors: None,
        })
    }

    /// Create an empty, exclusively writable private ledger. Existing names
    /// are never followed or replaced. The caller supplies its unchanged
    /// physical-storage allowance, separate from per-record logical debits.
    pub fn create_owned_exclusive_ledger(
        self: &Arc<Self>,
        name: &OsStr,
        maximum_bytes: u64,
    ) -> io::Result<OwnedExclusiveLedgerFile> {
        self.admit_owned_exclusive_ledger(name, maximum_bytes, true)
    }

    /// Open only an existing exact private ledger. The single write handle
    /// denies other data writers and deletion for its entire owned lifetime.
    pub fn open_owned_exclusive_ledger(
        self: &Arc<Self>,
        name: &OsStr,
        maximum_bytes: u64,
    ) -> io::Result<OwnedExclusiveLedgerFile> {
        self.admit_owned_exclusive_ledger(name, maximum_bytes, false)
    }

    fn admit_owned_exclusive_ledger(
        self: &Arc<Self>,
        name: &OsStr,
        maximum_bytes: u64,
        create: bool,
    ) -> io::Result<OwnedExclusiveLedgerFile> {
        if maximum_bytes == 0 || maximum_bytes > i64::MAX as u64 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Invalid ledger capacity",
            ));
        }
        let parent = PrivateMetadataSizeParent::new(self)?;
        let (file, expected, length) = if create {
            let pin = self.create_new_pinned_file_with_share(name, FILE_SHARE_READ, false)?;
            let length = length_from_info(&file_info(&pin.file)?);
            if length != 0 {
                return Err(private_policy_error());
            }
            (pin.file, pin.identity, length)
        } else {
            self.open_private_child_with_length(name, PrivateChildAccess::ExclusiveLedger)?
        };
        if length > maximum_bytes {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Ledger exceeds its capacity",
            ));
        }
        parent.verify()?;
        let mut owner = OwnedExclusiveLedgerFile {
            file,
            directory: Arc::clone(self),
            identity: expected,
            ancestors: parent.ancestors,
            expected_length: length,
            maximum_bytes,
            poisoned: false,
            active_stage: None,
        };
        owner.verify()?;
        Ok(owner)
    }

    /// Open a validated file for deletion by its exact handle. The expected
    /// identity prevents deleting a replacement at the same name. The caller
    /// must first close any read/write pin: Windows sharing rules correctly
    /// reject DELETE access while such a no-delete-sharing handle is open.
    pub fn open_delete_candidate(
        &self,
        name: &OsStr,
        expected: PinnedFileIdentity,
    ) -> io::Result<PinnedPrivateFile<'_>> {
        self.verify_path()?;
        validate_component(name)?;
        let file = open_file_handle(
            &self.directory.path.join(name),
            DELETE_ACCESS | GENERIC_READ,
            OPEN_EXISTING,
        )?;
        validate_private_handle(&file, PrivateEntryKind::File)?;
        let identity = identity(&file)?;
        if identity != expected {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Private file identity changed before delete",
            ));
        }
        self.verify_path()?;
        Ok(PinnedPrivateFile {
            directory: self,
            file,
            identity,
            delete_authorized: true,
        })
    }
}

fn private_stage_changed() -> io::Error {
    io::Error::new(
        io::ErrorKind::PermissionDenied,
        "Private stage changed before admission",
    )
}

struct StagedDigestWriter<'a, 'directory> {
    writer: &'a mut PinnedPrivateFile<'directory>,
    digest: Sha256,
    bytes: u64,
    maximum_bytes: u64,
}
impl Write for StagedDigestWriter<'_, '_> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if bytes.len() as u64 > self.maximum_bytes.saturating_sub(self.bytes) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Private stage size limit exceeded",
            ));
        }
        let count = self.writer.write(bytes)?;
        self.digest.update(&bytes[..count]);
        self.bytes += count as u64;
        Ok(count)
    }
    fn flush(&mut self) -> io::Result<()> {
        self.writer.flush()
    }
}

/// An immutable stage that attempts exact-identity cleanup when closed.
/// It never exposes its path or a writable/raw handle. Cleanup failure retains
/// a private local file; it never deletes a replacement or any remote resource.
pub struct OwnedPrivateStagedReader {
    reader: Option<OwnedPrivateReader>,
    directory: Arc<PrivateDirectory>,
    name: OsString,
    identity: PinnedFileIdentity,
}
impl OwnedPrivateStagedReader {
    pub fn verify(&self) -> io::Result<()> {
        self.reader.as_ref().expect("open stage").verify()
    }
    pub fn metadata(&self) -> io::Result<std::fs::Metadata> {
        self.reader.as_ref().expect("open stage").metadata()
    }
}
impl Read for OwnedPrivateStagedReader {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        self.reader.as_mut().expect("open stage").read(output)
    }
}
impl Seek for OwnedPrivateStagedReader {
    fn seek(&mut self, position: SeekFrom) -> io::Result<u64> {
        self.reader.as_mut().expect("open stage").seek(position)
    }
}
impl Drop for OwnedPrivateStagedReader {
    fn drop(&mut self) {
        drop(self.reader.take());
        if let Ok(file) = self
            .directory
            .open_delete_candidate(&self.name, self.identity)
        {
            let _ = file.delete();
        }
    }
}

/// A private file whose exact handle remains open without delete sharing.
/// The borrow keeps its validated parent directory and ancestor handles alive.
pub struct PinnedPrivateFile<'directory> {
    directory: &'directory PrivateDirectory,
    file: File,
    identity: PinnedFileIdentity,
    delete_authorized: bool,
}

impl PinnedPrivateFile<'_> {
    /// Lock the exact validated file; closing this pin releases the OS lock.
    /// Persistent generation-lock files must never be deleted/recreated.
    pub fn try_lock_exclusive(&mut self) -> io::Result<()> {
        self.verify()?;
        fs2::FileExt::try_lock_exclusive(&self.file)
    }

    pub fn unlock(&mut self) -> io::Result<()> {
        fs2::FileExt::unlock(&self.file)
    }

    pub fn identity(&self) -> PinnedFileIdentity {
        self.identity
    }

    /// Borrow the operating-system handle only for the lifetime of this pin.
    /// This does not transfer ownership or grant delete access.
    pub fn borrowed_handle(&self) -> io::Result<BorrowedHandle<'_>> {
        self.verify()?;
        Ok(self.file.as_handle())
    }

    /// Revalidate the held file and its private parent path.
    pub fn verify(&self) -> io::Result<()> {
        self.directory.verify_path()?;
        if identity(&self.file)? != self.identity {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Pinned private file identity changed",
            ));
        }
        validate_private_handle(&self.file, PrivateEntryKind::File)
    }

    /// Delete the exact currently pinned entry. Only handles opened through
    /// `open_delete_candidate` carry DELETE access; disposition is applied to
    /// that same handle and never re-resolves the path.
    pub fn delete(self) -> io::Result<()> {
        if !self.delete_authorized {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Pinned private file was not opened for deletion",
            ));
        }
        self.verify()?;
        let disposition = FileDispositionInfo { delete_file: 1 };
        let ok = unsafe {
            SetFileInformationByHandle(
                self.file.as_raw_handle() as HANDLE,
                FILE_DISPOSITION_INFO_CLASS,
                (&disposition as *const FileDispositionInfo).cast(),
                std::mem::size_of::<FileDispositionInfo>() as u32,
            )
        };
        if ok == 0 {
            return Err(io::Error::last_os_error());
        }
        self.directory.verify_path()
    }
}

impl Read for PinnedPrivateFile<'_> {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        self.verify()?;
        self.file.read(buffer)
    }
}

impl Write for PinnedPrivateFile<'_> {
    fn write(&mut self, buffer: &[u8]) -> io::Result<usize> {
        self.verify()?;
        self.file.write(buffer)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.verify()?;
        self.file.flush()
    }
}

impl Seek for PinnedPrivateFile<'_> {
    fn seek(&mut self, position: SeekFrom) -> io::Result<u64> {
        self.verify()?;
        self.file.seek(position)
    }
}

/// Linear write key for one already-precharged bounded ciphertext append.
/// Dropping an unfinished key only reduces authority: every later native
/// operation on its owner fails, retaining all written or uncertain bytes.
/// No Clone/Deserialize, public fields, raw handle or write capability escape.
pub struct NativeStagedAppendKey {
    abandoned: Arc<AtomicBool>,
    finished: bool,
}
impl Drop for NativeStagedAppendKey {
    fn drop(&mut self) {
        if !self.finished {
            self.abandoned.store(true, Ordering::Release);
        }
    }
}

/// Receipt of one completely synced native ciphertext append, not a quota,
/// record, crypto or publication permit. Only this module can construct it.
pub struct NativeStagedAppendReceipt {
    native_identity: PinnedFileIdentity,
    start: u64,
    length: u64,
    ciphertext_sha256: [u8; 32],
}
impl NativeStagedAppendReceipt {
    pub fn native_identity(&self) -> PinnedFileIdentity {
        self.native_identity
    }
    pub fn start(&self) -> u64 {
        self.start
    }
    pub fn length(&self) -> u64 {
        self.length
    }
    pub fn ciphertext_sha256(&self) -> [u8; 32] {
        self.ciphertext_sha256
    }
}

/// Borrowed read-only pass over one exclusive ledger; see
/// `OwnedExclusiveLedgerFile::begin_read_scan`. Any read error poisons the
/// owner exactly like `read_at`; dropping without `finish` also poisons it.
pub struct LedgerReadScan<'a> {
    owner: &'a mut OwnedExclusiveLedgerFile,
    finished: bool,
}
impl LedgerReadScan<'_> {
    /// Cached identity only; the scan's proof pair is begin + finish.
    pub fn identity(&self) -> PinnedFileIdentity {
        self.owner.identity
    }
    /// Read this exact bounded range (same bounds as `read_at`). Callers must
    /// debit before invoking and authenticate the complete selected frame.
    pub fn read_at(&mut self, offset: u64, length: usize) -> io::Result<Vec<u8>> {
        if self.finished {
            return Err(private_policy_error());
        }
        self.owner
            .operation(|owner| owner.read_range(offset, length))
    }
    /// The closing complete native proof for every range read by this scan.
    pub fn finish(mut self) -> io::Result<()> {
        self.finished = true;
        self.owner
            .operation(|owner| owner.verify_length(owner.expected_length))
    }
}
impl Drop for LedgerReadScan<'_> {
    fn drop(&mut self) {
        if !self.finished {
            self.owner.poisoned = true;
        }
    }
}

struct ActiveLedgerStage {
    abandoned: Arc<AtomicBool>,
    start: u64,
    maximum_end: u64,
    hash: Sha256,
}

/// Single native writer for a private append-only ciphertext ledger.
///
/// No File/handle, clone, seek, overwrite, truncate, delete or generic Write
/// capability escapes. Every operation freshly checks the original complete
/// parent/path/ancestor and file security/identity/length proof. Crypto, logical
/// debits, frame parsing and record authority belong to the typed caller.
/// Any operation error permanently poisons this owner; partial/uncertain bytes
/// stay on disk and cannot be overwritten or appended past through this owner.
/// The file drops before the Arc retaining every original directory pin.
pub struct OwnedExclusiveLedgerFile {
    file: File,
    directory: Arc<PrivateDirectory>,
    identity: PinnedFileIdentity,
    ancestors: Vec<PinnedFileIdentity>,
    expected_length: u64,
    maximum_bytes: u64,
    poisoned: bool,
    active_stage: Option<ActiveLedgerStage>,
}

impl OwnedExclusiveLedgerFile {
    /// Reuse the existing native metadata allocation bound, not a quota raise.
    pub const MAX_IO_BYTES: usize = PrivateDirectory::MAX_METADATA_READ_BYTES as usize;

    /// Cached identity only; obtaining it is not a fresh authority proof.
    pub fn identity(&self) -> PinnedFileIdentity {
        self.identity
    }

    pub fn is_poisoned(&self) -> bool {
        self.poisoned || self.stage_abandoned()
    }

    fn stage_abandoned(&self) -> bool {
        self.active_stage
            .as_ref()
            .is_some_and(|stage| stage.abandoned.load(Ordering::Acquire))
    }

    fn operation<T>(&mut self, run: impl FnOnce(&mut Self) -> io::Result<T>) -> io::Result<T> {
        if self.is_poisoned() {
            self.poisoned = true;
            return Err(io::Error::other("Exclusive ledger owner is poisoned"));
        }
        let result = run(self);
        if result.is_err() {
            self.poisoned = true;
        } else if self.stage_abandoned() {
            self.poisoned = true;
            return Err(io::Error::other("Exclusive ledger stage was abandoned"));
        }
        result
    }

    fn require_no_stage(&self) -> io::Result<()> {
        if self.active_stage.is_some() {
            return Err(io::Error::other("Exclusive ledger stage is active"));
        }
        Ok(())
    }

    fn require_stage(&self, key: &NativeStagedAppendKey) -> io::Result<()> {
        let stage = self
            .active_stage
            .as_ref()
            .ok_or_else(private_policy_error)?;
        if key.finished || !Arc::ptr_eq(&stage.abandoned, &key.abandoned) {
            return Err(private_policy_error());
        }
        Ok(())
    }

    fn verify_length(&self, expected_length: u64) -> io::Result<()> {
        self.directory.verify_path()?;
        verify_metadata_ancestors(&self.directory, &self.ancestors)?;
        let info = file_info(&self.file)?;
        validate_private_handle_with_info(&self.file, PrivateEntryKind::File, &info)?;
        if identity_from_info(&info) != self.identity
            || length_from_info(&info) != expected_length
            || expected_length > self.maximum_bytes
        {
            return Err(private_policy_error());
        }
        Ok(())
    }

    pub fn verify(&mut self) -> io::Result<()> {
        self.operation(|owner| owner.verify_length(owner.expected_length))
    }

    /// Freshly checked physical length, never a clean-history assertion.
    pub fn checked_len(&mut self) -> io::Result<u64> {
        self.operation(|owner| {
            owner.verify_length(owner.expected_length)?;
            Ok(owner.expected_length)
        })
    }

    /// Read only this exact bounded range. Callers must debit before invoking
    /// this allocation/read and authenticate the complete selected frame.
    pub fn read_at(&mut self, offset: u64, length: usize) -> io::Result<Vec<u8>> {
        self.operation(|owner| {
            owner.verify_length(owner.expected_length)?;
            let bytes = owner.read_range(offset, length)?;
            owner.verify_length(owner.expected_length)?;
            Ok(bytes)
        })
    }

    fn read_range(&mut self, offset: u64, length: usize) -> io::Result<Vec<u8>> {
        let end = offset
            .checked_add(length as u64)
            .ok_or_else(private_policy_error)?;
        // Old immutable extents remain readable during a live stage;
        // the unfinished tail has no readable receipt yet.
        let readable_end = self
            .active_stage
            .as_ref()
            .map_or(self.expected_length, |stage| stage.start);
        if length > Self::MAX_IO_BYTES || end > readable_end {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Invalid ledger read range",
            ));
        }
        let mut bytes = vec![0; length];
        let mut read = 0usize;
        while read < length {
            let count = self
                .file
                .seek_read(&mut bytes[read..], offset + read as u64)?;
            if count == 0 {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "Short ledger read",
                ));
            }
            read += count;
        }
        Ok(bytes)
    }

    /// Crash recovery only: remove bytes past `committed_length` that no
    /// durable head witness ever published (one interrupted append, complete
    /// or torn, at most one I/O unit). The caller must first have
    /// authenticated the complete chain `[0, committed_length)` against that
    /// witness. Nothing at or below `committed_length` is touched; the length
    /// change is synced before the new expected length is adopted.
    pub fn discard_unwitnessed_tail(&mut self, committed_length: u64) -> io::Result<()> {
        self.operation(|owner| {
            owner.require_no_stage()?;
            owner.verify_length(owner.expected_length)?;
            let tail = owner
                .expected_length
                .checked_sub(committed_length)
                .ok_or_else(private_policy_error)?;
            if tail == 0 || tail > Self::MAX_IO_BYTES as u64 {
                return Err(private_policy_error());
            }
            owner.file.set_len(committed_length)?;
            owner.file.sync_all()?;
            owner.expected_length = committed_length;
            owner.verify_length(committed_length)
        })
    }

    /// One contiguous read-only pass (e.g. a reopen frame scan) under ONE
    /// complete native proof pair instead of two per range: the full
    /// parent/path/ancestor/security/identity/length proof runs here and again
    /// in `LedgerReadScan::finish`. This exclusive owner admits no other
    /// writer, and no append/stage can run while the scan borrows it. A scan
    /// dropped without a successful `finish` poisons this owner, so bytes read
    /// by an unfinished scan never pair with a later authority.
    pub fn begin_read_scan(&mut self) -> io::Result<LedgerReadScan<'_>> {
        self.operation(|owner| owner.verify_length(owner.expected_length))?;
        Ok(LedgerReadScan {
            owner: self,
            finished: false,
        })
    }

    /// Append only at the exact observed head and synchronously flush it.
    /// An error can follow a partial or complete durable write: this owner is
    /// then poisoned and retains all bytes, granting no commit/retry authority.
    pub fn append_and_sync(&mut self, expected_offset: u64, bytes: &[u8]) -> io::Result<()> {
        self.operation(|owner| {
            owner.require_no_stage()?;
            owner.verify_length(owner.expected_length)?;
            let end = expected_offset
                .checked_add(bytes.len() as u64)
                .ok_or_else(private_policy_error)?;
            if expected_offset != owner.expected_length
                || bytes.is_empty()
                || bytes.len() > Self::MAX_IO_BYTES
                || end > owner.maximum_bytes
            {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "Invalid ledger append range",
                ));
            }
            let mut written = 0usize;
            while written < bytes.len() {
                let count = owner
                    .file
                    .seek_write(&bytes[written..], expected_offset + written as u64)?;
                if count == 0 {
                    return Err(io::Error::new(
                        io::ErrorKind::WriteZero,
                        "Short ledger append",
                    ));
                }
                written += count;
            }
            owner.file.sync_all()?;
            owner.verify_length(end)?;
            owner.expected_length = end;
            Ok(())
        })
    }

    /// Append one precharged ciphertext extent with bounded memory. Each
    /// bounded write retains the full fresh native checks; durability is one
    /// sync after exact length/hash/EOF, rather than a sync for every chunk.
    /// No success or mutable handle escapes before the final native proof.
    pub fn append_stream_and_sync(
        &mut self,
        expected_offset: u64,
        length: u64,
        expected_sha256: [u8; 32],
        source: &mut dyn Read,
    ) -> io::Result<()> {
        self.operation(|owner| {
            owner.require_no_stage()?;
            owner.verify_length(owner.expected_length)?;
            let end = expected_offset
                .checked_add(length)
                .ok_or_else(private_policy_error)?;
            if expected_offset != owner.expected_length
                || length == 0
                || expected_sha256 == [0; 32]
                || end > owner.maximum_bytes
            {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "Invalid ledger stream range",
                ));
            }
            let mut buffer = Zeroizing::new(vec![0; Self::MAX_IO_BYTES]);
            let mut hash = Sha256::new();
            let mut offset = expected_offset;
            while offset < end {
                let count = (end - offset).min(Self::MAX_IO_BYTES as u64) as usize;
                source.read_exact(&mut buffer[..count])?;
                owner.verify_length(offset)?;
                let mut written = 0;
                while written < count {
                    let next = owner
                        .file
                        .seek_write(&buffer[written..count], offset + written as u64)?;
                    if next == 0 {
                        return Err(io::Error::new(
                            io::ErrorKind::WriteZero,
                            "Short ledger stream append",
                        ));
                    }
                    written += next;
                }
                hash.update(&buffer[..count]);
                offset += count as u64;
                owner.verify_length(offset)?;
            }
            let mut extra = [0];
            if source.read(&mut extra)? != 0 || <[u8; 32]>::from(hash.finalize()) != expected_sha256
            {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "Ledger stream commitment mismatch",
                ));
            }
            owner.file.sync_all()?;
            owner.verify_length(end)?;
            owner.expected_length = end;
            Ok(())
        })
    }
    /// Begin ONLY after the typed owner consumed a separate precharged claim
    /// covering maximum_length. This primitive cannot mint that quota claim.
    pub fn begin_staged_append(
        &mut self,
        expected_offset: u64,
        maximum_length: u64,
    ) -> io::Result<NativeStagedAppendKey> {
        self.operation(|owner| {
            owner.require_no_stage()?;
            owner.verify_length(owner.expected_length)?;
            let maximum_end = expected_offset
                .checked_add(maximum_length)
                .ok_or_else(private_policy_error)?;
            if expected_offset != owner.expected_length
                || maximum_length == 0
                || maximum_end > owner.maximum_bytes
            {
                return Err(private_policy_error());
            }
            owner.verify_length(owner.expected_length)?;
            let abandoned = Arc::new(AtomicBool::new(false));
            owner.active_stage = Some(ActiveLedgerStage {
                abandoned: Arc::clone(&abandoned),
                start: expected_offset,
                maximum_end,
                hash: Sha256::new(),
            });
            Ok(NativeStagedAppendKey {
                abandoned,
                finished: false,
            })
        })
    }

    /// One bounded ciphertext chunk at the exact stage tail. Full fresh native
    /// pre/post checks remain per chunk; no sync/publication occurs here.
    pub fn write_staged_append(
        &mut self,
        key: &NativeStagedAppendKey,
        bytes: &[u8],
    ) -> io::Result<()> {
        self.operation(|owner| {
            owner.require_stage(key)?;
            owner.verify_length(owner.expected_length)?;
            let end = owner
                .expected_length
                .checked_add(bytes.len() as u64)
                .ok_or_else(private_policy_error)?;
            let maximum_end = owner
                .active_stage
                .as_ref()
                .ok_or_else(private_policy_error)?
                .maximum_end;
            if bytes.len() > Self::MAX_IO_BYTES || end > maximum_end {
                return Err(private_policy_error());
            }
            let offset = owner.expected_length;
            let mut written = 0;
            while written < bytes.len() {
                let count = owner
                    .file
                    .seek_write(&bytes[written..], offset + written as u64)?;
                if count == 0 {
                    return Err(io::Error::new(
                        io::ErrorKind::WriteZero,
                        "Short staged ledger append",
                    ));
                }
                written += count;
            }
            owner.verify_length(end)?;
            owner
                .active_stage
                .as_mut()
                .ok_or_else(private_policy_error)?
                .hash
                .update(bytes);
            owner.expected_length = end;
            Ok(())
        })
    }

    /// Consume the unique key, sync once and return only the freshly verified
    /// actual length/hash. Any failure keeps the owner and tail held forever.
    pub fn finish_staged_append(
        &mut self,
        mut key: NativeStagedAppendKey,
    ) -> io::Result<NativeStagedAppendReceipt> {
        self.operation(|owner| {
            owner.require_stage(&key)?;
            owner.verify_length(owner.expected_length)?;
            owner.file.sync_all()?;
            owner.verify_length(owner.expected_length)?;
            let stage = owner
                .active_stage
                .as_ref()
                .ok_or_else(private_policy_error)?;
            let receipt = NativeStagedAppendReceipt {
                native_identity: owner.identity,
                start: stage.start,
                length: owner.expected_length - stage.start,
                ciphertext_sha256: stage.hash.clone().finalize().into(),
            };
            // Retain abandonment custody until all receipt computation is done.
            key.finished = true;
            owner.active_stage = None;
            Ok(receipt)
        })
    }

    /// Explicit cancellation is reduce-only, with no cleanup, refund or retry.
    pub fn abort_staged_append(&mut self, key: NativeStagedAppendKey) {
        self.poisoned = true;
        drop(key);
    }
}

/// An immutable private reader owning both its file and directory pins.
/// The file field drops first, before the directory's ancestor handle chain.
/// There is deliberately no raw File extraction, cloning, Write or delete API.
pub struct OwnedPrivateReader {
    file: File,
    directory: Arc<PrivateDirectory>,
    identity: PinnedFileIdentity,
    // Only checked metadata reads retain the original full ancestor proof.
    metadata_ancestors: Option<Vec<PinnedFileIdentity>>,
}

/// Private, nonescaping proof for one bounded metadata observation. The
/// borrowed directory owns every original no-delete-sharing ancestor pin.
struct PrivateMetadataSizeParent<'a> {
    directory: &'a PrivateDirectory,
    ancestors: Vec<PinnedFileIdentity>,
}
impl<'a> PrivateMetadataSizeParent<'a> {
    fn new(directory: &'a PrivateDirectory) -> io::Result<Self> {
        directory.verify_path()?;
        let ancestors = directory
            .directory
            ._handles
            .iter()
            .map(|file| {
                let info = file_info(file)?;
                if info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY == 0
                    || info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0
                {
                    return Err(private_policy_error());
                }
                Ok(identity_from_info(&info))
            })
            .collect::<io::Result<Vec<_>>>()?;
        if ancestors.last().copied() != Some(directory.identity()) {
            return Err(private_policy_error());
        }
        Ok(Self {
            directory,
            ancestors,
        })
    }
    fn open(&self, name: &OsStr) -> io::Result<(File, PinnedFileIdentity, u64)> {
        self.directory
            .open_private_child_with_length(name, PrivateChildAccess::MetadataSizing)
    }
    fn open_read(&self, name: &OsStr) -> io::Result<(File, PinnedFileIdentity, u64)> {
        self.directory.open_private_child_with_length(
            name,
            PrivateChildAccess::Pinned(PinnedPrivateFileAccess::ImmutableRead),
        )
    }
    fn verify(&self) -> io::Result<()> {
        self.directory.verify_path()?;
        verify_metadata_ancestors(self.directory, &self.ancestors)
    }
}

fn verify_metadata_ancestors(
    directory: &PrivateDirectory,
    ancestors: &[PinnedFileIdentity],
) -> io::Result<()> {
    if ancestors.len() != directory.directory._handles.len() {
        return Err(private_policy_error());
    }
    for (file, expected) in directory.directory._handles.iter().zip(ancestors) {
        let info = file_info(file)?;
        if info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY == 0
            || info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0
            || identity_from_info(&info) != *expected
        {
            return Err(private_policy_error());
        }
    }
    Ok(())
}

impl OwnedPrivateReader {
    /// Retain a process-lifetime exclusion lock on this exact immutable file.
    /// Closing the reader releases the OS lock. Persistent lock entries must
    /// never be deleted/recreated; replacement is denied by this reader's pin.
    pub fn try_lock_exclusive(&mut self) -> io::Result<()> {
        self.verify()?;
        fs2::FileExt::try_lock_exclusive(&self.file)
    }

    pub fn identity(&self) -> PinnedFileIdentity {
        self.identity
    }

    pub fn verify(&self) -> io::Result<()> {
        self.verify_with_info().map(|_| ())
    }

    fn verify_with_info(&self) -> io::Result<BY_HANDLE_FILE_INFORMATION> {
        self.directory.verify_path()?;
        if let Some(ancestors) = &self.metadata_ancestors {
            verify_metadata_ancestors(&self.directory, ancestors)?;
        }
        let info = file_info(&self.file)?;
        if identity_from_info(&info) != self.identity {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Owned private reader identity changed",
            ));
        }
        validate_private_handle_with_info(&self.file, PrivateEntryKind::File, &info)?;
        Ok(info)
    }

    /// Return the length from this invocation's complete fresh verification.
    /// No metadata or ancestor proof is reused from an earlier call.
    pub fn checked_len(&self) -> io::Result<u64> {
        self.verify_with_info().map(|info| length_from_info(&info))
    }

    pub fn metadata(&self) -> io::Result<std::fs::Metadata> {
        self.verify()?;
        self.file.metadata()
    }
}

impl Read for OwnedPrivateReader {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        self.verify()?;
        self.file.read(buffer)
    }
}

impl Seek for OwnedPrivateReader {
    fn seek(&mut self, position: SeekFrom) -> io::Result<u64> {
        self.verify()?;
        self.file.seek(position)
    }
}

/// Validate an already immutably pinned metadata file without repairing ACLs.
/// Kept crate-private for the fixed legacy root-configuration inventory.
pub(crate) fn verify_private_metadata_file(file: &File) -> io::Result<()> {
    validate_private_handle(file, PrivateEntryKind::File)
}

#[derive(Clone, Copy)]
enum PrivateEntryKind {
    Directory,
    File,
}

#[derive(Clone, Copy)]
struct PrivateAclFacts {
    owner_matches: bool,
    dacl_present: bool,
    dacl_non_null: bool,
    dacl_defaulted: bool,
    dacl_protected: bool,
    ace_count: u32,
    ace_type: u8,
    ace_flags: u8,
    access_mask: u32,
    ace_sid_matches: bool,
}

fn private_acl_policy_valid(kind: PrivateEntryKind, facts: PrivateAclFacts) -> bool {
    if !facts.owner_matches
        || !facts.dacl_present
        || !facts.dacl_non_null
        || facts.dacl_defaulted
        || facts.ace_count != MAX_PRIVATE_ACES
        || facts.ace_type != ACCESS_ALLOWED_ACE_TYPE
        || facts.access_mask != FILE_ALL_ACCESS_MASK
        || !facts.ace_sid_matches
    {
        return false;
    }
    match kind {
        PrivateEntryKind::Directory => {
            facts.dacl_protected
                && facts.ace_flags == (OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE) as u8
        }
        PrivateEntryKind::File => {
            (facts.dacl_protected && facts.ace_flags == 0)
                || (!facts.dacl_protected
                    && (facts.ace_flags == INHERITED_ACE as u8
                        || facts.ace_flags == (OBJECT_INHERIT_ACE | INHERITED_ACE) as u8
                        || facts.ace_flags
                            == (OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE | INHERITED_ACE) as u8))
        }
    }
}

fn directory_handle(directory: &PinnedDirectory) -> io::Result<File> {
    open_directory_handle(&directory.path)
}

fn security_attributes(descriptor: &SecurityDescriptor) -> SECURITY_ATTRIBUTES {
    SECURITY_ATTRIBUTES {
        nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: descriptor.0,
        bInheritHandle: 0,
    }
}

struct SecurityDescriptor(*mut std::ffi::c_void);

impl SecurityDescriptor {
    fn new(sddl: &str) -> io::Result<Self> {
        let wide: Vec<u16> = sddl.encode_utf16().chain(Some(0)).collect();
        let mut descriptor = std::ptr::null_mut();
        let ok = unsafe {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(
                wide.as_ptr(),
                SDDL_REVISION_1,
                &mut descriptor,
                std::ptr::null_mut(),
            )
        };
        if ok == 0 || descriptor.is_null() {
            return Err(io::Error::last_os_error());
        }
        Ok(Self(descriptor))
    }
}

impl Drop for SecurityDescriptor {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { LocalFree(self.0) };
        }
    }
}

fn private_security_descriptor(directory: bool) -> io::Result<SecurityDescriptor> {
    let sid = super::win32::current_user_sid_for_storage()?;
    let inheritance = if directory { "OICI" } else { "" };
    // Set OWNER explicitly to the token user. Relying on Windows' default
    // owner group can produce an Administrators owner for service/elevated
    // tokens even though the private DACL is scoped to the token SID.
    SecurityDescriptor::new(&format!("O:{sid}D:P(A;{inheritance};FA;;;{sid})"))
}

fn validate_private_handle(file: &File, kind: PrivateEntryKind) -> io::Result<()> {
    let info = file_info(file)?;
    validate_private_handle_with_info(file, kind, &info)
}

// Caller must query this exact handle freshly in the same verification pass.
// Only the type/link and identity predicates share info; ACL/SID queries remain
// fresh here, and final proofs must query again after any intervening IO.
fn validate_private_handle_with_info(
    file: &File,
    kind: PrivateEntryKind,
    info: &BY_HANDLE_FILE_INFORMATION,
) -> io::Result<()> {
    let is_directory = info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY != 0;
    let is_reparse = info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0;
    if is_reparse
        || is_directory != matches!(kind, PrivateEntryKind::Directory)
        || (matches!(kind, PrivateEntryKind::File) && info.nNumberOfLinks != 1)
    {
        return Err(private_policy_error());
    }

    let mut owner = std::ptr::null_mut();
    let mut dacl = std::ptr::null_mut();
    let mut descriptor = std::ptr::null_mut();
    let status = unsafe {
        GetSecurityInfo(
            file.as_raw_handle() as HANDLE,
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &mut owner,
            std::ptr::null_mut(),
            &mut dacl,
            std::ptr::null_mut(),
            &mut descriptor,
        )
    };
    if status != 0 {
        return Err(io::Error::from_raw_os_error(status as i32));
    }
    let descriptor = SecurityDescriptor(descriptor);
    if owner.is_null() || dacl.is_null() {
        return Err(private_policy_error());
    }

    let current_sid = current_user_sid_ptr()?;
    let owner_matches = unsafe { EqualSid(owner, current_sid.0) } != 0;

    let mut dacl_present = 0;
    let mut actual_dacl = std::ptr::null_mut();
    let mut dacl_defaulted = 0;
    if unsafe {
        GetSecurityDescriptorDacl(
            descriptor.0,
            &mut dacl_present,
            &mut actual_dacl,
            &mut dacl_defaulted,
        )
    } == 0
        || dacl_present == 0
        || actual_dacl.is_null()
        || dacl_defaulted != 0
    {
        return Err(private_policy_error());
    }

    let mut control = 0;
    let mut revision = 0;
    if unsafe { GetSecurityDescriptorControl(descriptor.0, &mut control, &mut revision) } == 0 {
        return Err(private_policy_error());
    }
    let dacl_protected = control & SE_DACL_PROTECTED != 0;

    let mut acl_size = ACL_SIZE_INFORMATION::default();
    if unsafe {
        GetAclInformation(
            actual_dacl,
            (&mut acl_size as *mut ACL_SIZE_INFORMATION).cast(),
            std::mem::size_of::<ACL_SIZE_INFORMATION>() as u32,
            AclSizeInformation,
        )
    } == 0
        || acl_size.AceCount != MAX_PRIVATE_ACES
    {
        return Err(private_policy_error());
    }

    let mut ace = std::ptr::null_mut();
    if unsafe { GetAce(actual_dacl, 0, &mut ace) } == 0 || ace.is_null() {
        return Err(private_policy_error());
    }
    let header = unsafe { &*ace.cast::<windows_sys::Win32::Security::ACE_HEADER>() };
    let sid_offset = std::mem::offset_of!(ACCESS_ALLOWED_ACE, SidStart);
    if usize::from(header.AceSize) < sid_offset + 8 {
        return Err(private_policy_error());
    }
    let allowed = unsafe { &*ace.cast::<ACCESS_ALLOWED_ACE>() };
    let sid_in_ace = std::ptr::addr_of!(allowed.SidStart).cast_mut().cast();
    let sid_length = unsafe { GetLengthSid(sid_in_ace) } as usize;
    if sid_length > usize::from(header.AceSize).saturating_sub(sid_offset)
        || unsafe { IsValidSid(sid_in_ace) } == 0
    {
        return Err(private_policy_error());
    }
    let facts = PrivateAclFacts {
        owner_matches,
        dacl_present: dacl_present != 0,
        dacl_non_null: !actual_dacl.is_null(),
        dacl_defaulted: dacl_defaulted != 0,
        dacl_protected,
        ace_count: acl_size.AceCount,
        ace_type: header.AceType,
        ace_flags: header.AceFlags,
        access_mask: allowed.Mask,
        ace_sid_matches: unsafe { EqualSid(sid_in_ace, current_sid.0) } != 0,
    };
    if !private_acl_policy_valid(kind, facts) {
        return Err(private_policy_error());
    }
    Ok(())
}

struct Sid(*mut std::ffi::c_void);

impl Drop for Sid {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { LocalFree(self.0) };
        }
    }
}

fn current_user_sid_ptr() -> io::Result<Sid> {
    let sid = super::win32::current_user_sid_for_storage()?;
    let wide: Vec<u16> = sid.encode_utf16().chain(Some(0)).collect();
    let mut pointer = std::ptr::null_mut();
    let ok = unsafe { ConvertStringSidToSidW(wide.as_ptr(), &mut pointer) };
    if ok == 0 || pointer.is_null() {
        return Err(io::Error::last_os_error());
    }
    Ok(Sid(pointer))
}

fn private_policy_error() -> io::Error {
    io::Error::new(
        io::ErrorKind::PermissionDenied,
        "Private directory or file security policy is not satisfied",
    )
}

fn validate_local_drive_path(path: &Path) -> io::Result<()> {
    use std::path::Component;

    let mut units = path.as_os_str().encode_wide();
    let drive = units.next();
    let colon = units.next();
    let separator = units.next();
    let has_extra_colon = units.any(|unit| unit == b':' as u16);
    if !drive.is_some_and(|unit| {
        (u16::from(b'A')..=u16::from(b'Z')).contains(&unit)
            || (u16::from(b'a')..=u16::from(b'z')).contains(&unit)
    }) || colon != Some(b':' as u16)
        || !matches!(separator, Some(0x5c | 0x2f))
        || has_extra_colon
        || path
            .components()
            .any(|component| matches!(component, Component::ParentDir))
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Private state must use a local drive-absolute path",
        ));
    }
    Ok(())
}

#[repr(C)]
struct FileDispositionInfo {
    delete_file: u8,
}

#[repr(C)]
struct FileRenameInfo {
    replace_if_exists: u8,
    root_directory: HANDLE,
    file_name_length: u32,
    file_name: [u16; 1],
}

#[link(name = "kernel32")]
unsafe extern "system" {
    fn SetFileInformationByHandle(
        file: HANDLE,
        class: u32,
        info: *const std::ffi::c_void,
        size: u32,
    ) -> i32;
}

fn open_directory_handle(path: &Path) -> io::Result<File> {
    let wide = wide_extended_path(path)?;
    let raw = unsafe {
        CreateFileW(
            wide.as_ptr(),
            GENERIC_READ,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            std::ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
            std::ptr::null_mut(),
        )
    };
    checked_handle(raw, true)
}

fn open_directory_chain(path: &Path) -> io::Result<(PathBuf, Vec<File>)> {
    use std::path::Component;

    let mut current = PathBuf::new();
    let mut handles = Vec::new();
    for component in path.components() {
        match component {
            Component::Prefix(prefix) => current.push(prefix.as_os_str()),
            Component::RootDir => {
                current.push(component.as_os_str());
                handles.push(open_directory_handle(&current)?);
            }
            Component::Normal(name) => {
                current.push(name);
                handles.push(open_directory_handle(&current)?);
            }
            Component::CurDir => {}
            Component::ParentDir => {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "Journal directory path must not contain parent components",
                ));
            }
        }
    }
    if handles.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Journal directory path is not rooted",
        ));
    }
    Ok((current, handles))
}

fn open_file_handle(path: &Path, access: u32, disposition: u32) -> io::Result<File> {
    open_file_handle_with_share(
        path,
        access,
        disposition,
        FILE_SHARE_READ | FILE_SHARE_WRITE,
    )
}

fn open_file_handle_with_share(
    path: &Path,
    access: u32,
    disposition: u32,
    share_mode: u32,
) -> io::Result<File> {
    open_file_handle_with_share_and_flags(path, access, disposition, share_mode, 0)
}

fn open_file_handle_with_share_and_flags(
    path: &Path,
    access: u32,
    disposition: u32,
    share_mode: u32,
    flags: u32,
) -> io::Result<File> {
    let wide = wide_extended_path(path)?;
    let raw = unsafe {
        CreateFileW(
            wide.as_ptr(),
            access,
            share_mode,
            std::ptr::null(),
            disposition,
            FILE_FLAG_OPEN_REPARSE_POINT | flags,
            std::ptr::null_mut(),
        )
    };
    checked_handle(raw, false)
}

/// Rename the file behind `file` (opened with DELETE access) to `destination`.
/// The handle, not a re-resolved source path, names the renamed file.
fn rename_by_handle(file: &File, destination: &Path, replace: bool) -> io::Result<()> {
    let destination_path = wide_extended_path(destination)?;
    let filename_len = destination_path
        .len()
        .checked_sub(1)
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "Path is empty"))?
        .checked_mul(std::mem::size_of::<u16>())
        .and_then(|bytes| u32::try_from(bytes).ok())
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "Path is too long"))?;
    let header_len = std::mem::offset_of!(FileRenameInfo, file_name);
    let buffer_len = header_len
        .checked_add(filename_len as usize)
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "Path is too long"))?;
    // `SetFileInformationByHandle` validates a buffer at least as large
    // as sizeof(FILE_RENAME_INFO) plus the variable name bytes. The
    // flexible one-WCHAR tail and structure padding make that larger than
    // offsetof(FileName) + FileNameLength on Windows.
    let buffer_len = buffer_len.max(
        std::mem::size_of::<FileRenameInfo>()
            .checked_add(filename_len as usize)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "Path is too long"))?,
    );
    let word_len = buffer_len.div_ceil(std::mem::size_of::<usize>());
    let mut buffer = vec![0usize; word_len];
    let info = buffer.as_mut_ptr().cast::<FileRenameInfo>();
    unsafe {
        (*info).replace_if_exists = u8::from(replace);
        (*info).root_directory = std::ptr::null_mut();
        (*info).file_name_length = filename_len;
        std::ptr::copy_nonoverlapping(
            destination_path.as_ptr(),
            (*info).file_name.as_mut_ptr(),
            filename_len as usize / std::mem::size_of::<u16>(),
        );
    }
    let renamed = unsafe {
        SetFileInformationByHandle(
            file.as_raw_handle() as HANDLE,
            FILE_RENAME_INFO_CLASS,
            buffer.as_ptr().cast(),
            u32::try_from(buffer_len)
                .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "Path is too long"))?,
        )
    };
    if renamed == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

// Query the pinned file's volume, never a path that could resolve elsewhere.
fn require_ntfs(file: &File) -> io::Result<()> {
    let mut filesystem = [0u16; 32];
    let ok = unsafe {
        GetVolumeInformationByHandleW(
            file.as_raw_handle() as HANDLE,
            std::ptr::null_mut(),
            0,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            filesystem.as_mut_ptr(),
            filesystem.len() as u32,
        )
    };
    if ok == 0 {
        return Err(io::Error::last_os_error());
    }
    let end = filesystem
        .iter()
        .position(|unit| *unit == 0)
        .unwrap_or(filesystem.len());
    if !String::from_utf16_lossy(&filesystem[..end]).eq_ignore_ascii_case("NTFS") {
        return Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "Private durable publication requires NTFS",
        ));
    }
    Ok(())
}

fn checked_handle(raw: HANDLE, directory: bool) -> io::Result<File> {
    if raw == INVALID_HANDLE_VALUE {
        return Err(io::Error::last_os_error());
    }
    let file = unsafe { File::from_raw_handle(raw as RawHandle) };
    let info = file_info(&file)?;
    let is_directory = info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY != 0;
    let is_reparse = info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0;
    if is_reparse || is_directory != directory {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "Journal entry is not a plain expected file type",
        ));
    }
    Ok(file)
}

fn identity(file: &File) -> io::Result<PinnedFileIdentity> {
    let info = file_info(file)?;
    Ok(identity_from_info(&info))
}

fn identity_from_info(info: &BY_HANDLE_FILE_INFORMATION) -> PinnedFileIdentity {
    PinnedFileIdentity {
        volume_serial: info.dwVolumeSerialNumber,
        file_index: (u64::from(info.nFileIndexHigh) << 32) | u64::from(info.nFileIndexLow),
    }
}

fn length_from_info(info: &BY_HANDLE_FILE_INFORMATION) -> u64 {
    (u64::from(info.nFileSizeHigh) << 32) | u64::from(info.nFileSizeLow)
}

fn file_info(file: &File) -> io::Result<BY_HANDLE_FILE_INFORMATION> {
    let mut info = unsafe { std::mem::zeroed() };
    let ok = unsafe { GetFileInformationByHandle(file.as_raw_handle() as HANDLE, &mut info) };
    if ok == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(info)
}

fn validate_component(name: &OsStr) -> io::Result<()> {
    let value = name.to_string_lossy();
    if value.is_empty()
        || value == "."
        || value == ".."
        || value.contains(['\\', '/', ':'])
        || value.contains('\0')
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Journal child name is invalid",
        ));
    }
    Ok(())
}

pub(crate) fn wide_extended_path(path: &Path) -> io::Result<Vec<u16>> {
    let encoded: Vec<u16> = path.as_os_str().encode_wide().collect();
    if encoded.starts_with(&"\\\\?\\".encode_utf16().collect::<Vec<_>>()) {
        return Ok(encoded.into_iter().chain(Some(0)).collect());
    }
    let mut result: Vec<u16> = if encoded.starts_with(&[b'\\' as u16, b'\\' as u16]) {
        let mut prefixed: Vec<u16> = "\\\\?\\UNC\\".encode_utf16().collect();
        prefixed.extend_from_slice(&encoded[2..]);
        prefixed
    } else if encoded.len() >= 3
        && encoded[1] == b':' as u16
        && (encoded[2] == b'\\' as u16 || encoded[2] == b'/' as u16)
    {
        let mut prefixed: Vec<u16> = "\\\\?\\".encode_utf16().collect();
        prefixed.extend_from_slice(&encoded);
        prefixed
    } else {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Rename destination must be absolute",
        ));
    };
    result.push(0);
    Ok(result)
}

fn trace_publish_stage<T>(stage: &'static str, result: io::Result<T>) -> io::Result<T> {
    #[cfg(any(test, feature = "synthetic-agent-integration"))]
    if let Err(error) = &result {
        eprintln!(
            "pinned_publish_error_stage={stage} kind={:?} code={:?}",
            error.kind(),
            error.raw_os_error()
        );
    }
    #[cfg(not(any(test, feature = "synthetic-agent-integration")))]
    let _ = stage;
    result
}

fn trace_path_shape(stage: &'static str, path: &Path) {
    #[cfg(any(test, feature = "synthetic-agent-integration"))]
    {
        let encoded: Vec<u16> = path.as_os_str().encode_wide().collect();
        let prefix = if encoded.starts_with(&"\\\\?\\".encode_utf16().collect::<Vec<_>>()) {
            "extended"
        } else if encoded.starts_with(&[b'\\' as u16, b'\\' as u16]) {
            "unc"
        } else if encoded.len() >= 3
            && encoded[1] == b':' as u16
            && (encoded[2] == b'\\' as u16 || encoded[2] == b'/' as u16)
        {
            "drive"
        } else {
            "other"
        };
        eprintln!(
            "pinned_path_shape={stage} utf16_len={} prefix={prefix}",
            encoded.len()
        );
    }
    #[cfg(not(any(test, feature = "synthetic-agent-integration")))]
    let _ = (stage, path);
}

#[cfg(all(test, windows))]
mod tests {
    use super::*;
    use std::{
        io::{Read, Write},
        os::windows::ffi::OsStrExt,
        sync::atomic::{AtomicU64, Ordering},
        time::{SystemTime, UNIX_EPOCH},
    };
    use windows_sys::Win32::{
        Security::Authorization::{SE_FILE_OBJECT, SetSecurityInfo},
        Security::{
            DACL_SECURITY_INFORMATION, GetSecurityDescriptorControl, GetSecurityDescriptorDacl,
            GetSecurityDescriptorLength, OWNER_SECURITY_INFORMATION,
            PROTECTED_DACL_SECURITY_INFORMATION, SE_DACL_PROTECTED,
            UNPROTECTED_DACL_SECURITY_INFORMATION,
        },
        Storage::FileSystem::{
            FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT, WRITE_DAC, WRITE_OWNER,
        },
    };

    static NEXT_TEMP: AtomicU64 = AtomicU64::new(0);

    fn valid_private_acl_facts(kind: PrivateEntryKind) -> PrivateAclFacts {
        let (dacl_protected, ace_flags) = match kind {
            PrivateEntryKind::Directory => {
                (true, (OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE) as u8)
            }
            PrivateEntryKind::File => (true, 0),
        };
        PrivateAclFacts {
            owner_matches: true,
            dacl_present: true,
            dacl_non_null: true,
            dacl_defaulted: false,
            dacl_protected,
            ace_count: MAX_PRIVATE_ACES,
            ace_type: ACCESS_ALLOWED_ACE_TYPE,
            ace_flags,
            access_mask: FILE_ALL_ACCESS_MASK,
            ace_sid_matches: true,
        }
    }

    #[test]
    fn legacy_metadata_directory_policy_keeps_modern_policy_strict() {
        let modern = valid_private_acl_facts(PrivateEntryKind::Directory);
        assert!(private_acl_policy_valid(
            PrivateEntryKind::Directory,
            modern
        ));
        assert!(legacy_metadata_directory_policy_valid(modern));
        let legacy = PrivateAclFacts {
            ace_flags: 0,
            ..modern
        };
        assert!(!private_acl_policy_valid(
            PrivateEntryKind::Directory,
            legacy
        ));
        assert!(legacy_metadata_directory_policy_valid(legacy));
        for flags in [
            OBJECT_INHERIT_ACE as u8,
            CONTAINER_INHERIT_ACE as u8,
            INHERITED_ACE as u8,
            0x08,
            0x10,
            0xff,
        ] {
            assert!(!legacy_metadata_directory_policy_valid(PrivateAclFacts {
                ace_flags: flags,
                ..legacy
            }));
        }
        for facts in [
            PrivateAclFacts {
                owner_matches: false,
                ..legacy
            },
            PrivateAclFacts {
                dacl_present: false,
                ..legacy
            },
            PrivateAclFacts {
                dacl_non_null: false,
                ..legacy
            },
            PrivateAclFacts {
                dacl_defaulted: true,
                ..legacy
            },
            PrivateAclFacts {
                dacl_protected: false,
                ..legacy
            },
            PrivateAclFacts {
                ace_count: 2,
                ..legacy
            },
            PrivateAclFacts {
                ace_type: 1,
                ..legacy
            },
            PrivateAclFacts {
                access_mask: FILE_ALL_ACCESS_MASK - 1,
                ..legacy
            },
            PrivateAclFacts {
                ace_sid_matches: false,
                ..legacy
            },
        ] {
            assert!(!legacy_metadata_directory_policy_valid(facts));
        }
        // Ordinary process-default flags0/unprotected file policy is NOT
        // promoted into modern private-file admission by this compatibility API.
        let default_file = PrivateAclFacts {
            dacl_protected: false,
            ace_flags: 0,
            ..valid_private_acl_facts(PrivateEntryKind::File)
        };
        assert!(!private_acl_policy_valid(
            PrivateEntryKind::File,
            default_file
        ));
    }

    #[test]
    fn legacy_metadata_child_components_are_bounded_without_relaxing_names() {
        for name in ["", ".", "..", "a/b", "a\\b", "a:b", "a\0b"] {
            assert!(validate_legacy_metadata_component(OsStr::new(name)).is_err());
        }
        assert!(validate_legacy_metadata_component(OsStr::new(&"x".repeat(255))).is_ok());
        assert!(validate_legacy_metadata_component(OsStr::new(&"x".repeat(256))).is_err());
        assert!(validate_legacy_metadata_component(OsStr::new(&"😀".repeat(128))).is_err());
    }

    #[test]
    #[ignore = "explicit isolated child-process real legacy producer fixture; RAIUN_RUN_LEGACY_METADATA_FIXTURE=fresh-owned-state; no real state or CF provider"]
    fn legacy_metadata_actual_producer_isolated_child() {
        const TEST: &str =
            "private_directory::tests::legacy_metadata_actual_producer_isolated_child";
        const OWNER: &[u8] = b"raiun-legacy-metadata-owned-v1\n";
        assert_eq!(
            std::env::var("RAIUN_RUN_LEGACY_METADATA_FIXTURE").as_deref(),
            Ok("fresh-owned-state")
        );
        let args = std::env::args().collect::<Vec<_>>();
        assert!(
            args.iter().any(|a| a == "--ignored")
                && args.windows(2).any(|p| p[0] == "--exact" && p[1] == TEST)
        );
        if std::env::var("RAIUN_LEGACY_METADATA_FIXTURE_CHILD").as_deref() != Ok("1") {
            let root = private_test_directory(); // retained on success and failure
            std::fs::write(root.join("OWNER.txt"), OWNER).unwrap();
            let stdout = std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(root.join("child.stdout.log"))
                .unwrap();
            let stderr = std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(root.join("child.stderr.log"))
                .unwrap();
            // Fresh process avoids immutable global context and changes no parent
            // environment. Waiting does not kill or drop a pending child owner.
            let mut child = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--ignored",
                    "--exact",
                    TEST,
                    "--nocapture",
                    "--test-threads=1",
                ])
                .env("RAIUN_LEGACY_METADATA_FIXTURE_CHILD", "1")
                .env("RAIUN_LEGACY_METADATA_FIXTURE_DIR", &root)
                .env("RAIUN_HEADLESS_CONTEXT", "1")
                .env("RAIUN_STATE_DIR", root.join("state"))
                .env_remove("RAIUN_HEADLESS_CONFIG")
                .stdout(stdout)
                .stderr(stderr)
                .spawn()
                .unwrap();
            let mut wait_failed = false;
            let status = loop {
                match child.wait() {
                    Ok(status) => break status,
                    Err(_) => {
                        wait_failed = true;
                        std::thread::sleep(std::time::Duration::from_secs(1));
                    }
                }
            };
            assert!(
                status.success() && !wait_failed,
                "isolated legacy metadata producer fixture failed; all files retained"
            );
            return;
        }
        let root = PathBuf::from(std::env::var_os("RAIUN_LEGACY_METADATA_FIXTURE_DIR").unwrap());
        assert!(root.is_absolute());
        let marker = root.join("OWNER.txt");
        let metadata = std::fs::symlink_metadata(&marker).unwrap();
        use std::os::windows::fs::MetadataExt;
        assert!(
            metadata.is_file() && metadata.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT == 0
        );
        assert_eq!(std::fs::read(&marker).unwrap(), OWNER);
        let context = crate::headless_context()
            .unwrap()
            .expect("mandatory fresh child headless context");
        assert_eq!(
            std::fs::canonicalize(context.state_root()).unwrap(),
            std::fs::canonicalize(root.join("state")).unwrap()
        );
        // Only AFTER mandatory isolated-context verification may current_user run.
        let store = crate::DpapiSessionStore::current_user().unwrap();
        assert!(
            store
                .local_edit_state_directory()
                .starts_with(context.state_root())
        );
        let path = store
            .local_edit_state_directory()
            .join("cloud-files-edit-scopes-v1");
        std::fs::create_dir(&path).unwrap();
        store.protect_local_edit_directory(&path).unwrap(); // actual historical writer
        let entry = path.join("default-created.bin");
        let mut writer = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&entry)
            .unwrap();
        writer.write_all(b"retained-synthetic-bytes").unwrap();
        writer.sync_all().unwrap();
        drop(writer);
        let parent = PinnedDirectory::open(store.local_edit_state_directory()).unwrap();
        assert!(
            PrivateDirectory::open_under(&parent, OsStr::new("cloud-files-edit-scopes-v1"))
                .is_err()
        );
        let before_dir = security_descriptor_bytes(&path);
        let before_file = security_descriptor_bytes(&entry);
        let legacy = LegacyRecoveryMetadataDirectory::open_under(
            &parent,
            OsStr::new("cloud-files-edit-scopes-v1"),
        )
        .unwrap();
        assert_eq!(
            legacy
                .file_length(OsStr::new("default-created.bin"))
                .unwrap(),
            24
        );
        let _modern_no_data =
            open_file_handle_with_share(&entry, 0x80 | 0x0002_0000, OPEN_EXISTING, FILE_SHARE_READ)
                .unwrap();
        assert!(validate_private_handle(&_modern_no_data, PrivateEntryKind::File).is_err());
        drop(_modern_no_data);
        std::fs::hard_link(&entry, path.join("alias.bin")).unwrap();
        assert!(
            legacy
                .file_length(OsStr::new("default-created.bin"))
                .is_err()
        );
        assert!(legacy.file_length(OsStr::new("alias.bin")).is_err());
        // Preserve aliases too; no implicit deletion even in a successful test.
        assert_eq!(security_descriptor_bytes(&path), before_dir);
        assert_eq!(security_descriptor_bytes(&entry), before_file);
        assert_eq!(std::fs::read(&entry).unwrap(), b"retained-synthetic-bytes");
        std::fs::write(
            root.join("RESULT.txt"),
            b"PASS metadata-only compatibility; ACLs and bytes retained\n",
        )
        .unwrap();
    }

    fn private_test_directory() -> PathBuf {
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("clock before unix epoch")
            .as_nanos();
        let path = std::env::temp_dir().join(format!(
            "raiun-pinned-publication-{}-{now}-{}",
            std::process::id(),
            NEXT_TEMP.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir(&path).expect("create isolated test directory");
        path
    }

    fn private_directory_under(parent_path: &Path) -> (PinnedDirectory, PrivateDirectory) {
        let parent = PinnedDirectory::open(parent_path).expect("pin private test parent");
        let name = format!(
            "private-{}-{}",
            std::process::id(),
            NEXT_TEMP.fetch_add(1, Ordering::Relaxed)
        );
        let private = PrivateDirectory::create_or_open_under(&parent, OsStr::new(&name))
            .expect("create current-user-only child");
        (parent, private)
    }

    #[test]
    #[ignore = "isolated ordinary lab Windows only; RAIUN_PINNED_PATH_PROBE=public-temp-only; fresh temp directories only"]
    fn pinned_directory_normal_and_doubled_separator_probe() {
        assert_eq!(
            std::env::var("RAIUN_PINNED_PATH_PROBE").as_deref(),
            Ok("public-temp-only"),
            "explicit public sandbox opt-in required"
        );
        assert_eq!(std::env::var("USERNAME").as_deref(), Ok("RaiunLabUser"));
        let token = std::process::Command::new("powershell.exe")
            .env_remove("PSModulePath")
            .args(["-NoProfile", "-NonInteractive", "-Command",
                "$i=[Security.Principal.WindowsIdentity]::GetCurrent();$p=[Security.Principal.WindowsPrincipal]::new($i);if($i.User.Value-cne'S-1-5-21-1397333782-1256641849-3475801233-1001'-or$p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){exit 7};exit 0"])
            .output().expect("read inherited token");
        assert!(token.status.success(), "exact ordinary lab token required");
        assert_eq!(
            std::env::temp_dir(),
            PathBuf::from(r"C:\Users\RaiunLabUser\AppData\Local\Temp"),
            "fixed public temporary sandbox required"
        );
        let root = private_test_directory();
        let path = root.join("plain-child");
        std::fs::create_dir(&path).expect("create fresh owned public child");
        let normal = PinnedDirectory::open(&path);
        eprintln!(
            "PINNED_PATH_NORMAL open={} kind={:?} raw={:?}",
            normal.is_ok(),
            normal.as_ref().err().map(io::Error::kind),
            normal.as_ref().err().and_then(io::Error::raw_os_error)
        );
        let normal = normal.expect("normal public path must open");
        let normal_verify = normal.verify_path();
        eprintln!(
            "PINNED_PATH_NORMAL verify={} kind={:?} raw={:?}",
            normal_verify.is_ok(),
            normal_verify.as_ref().err().map(io::Error::kind),
            normal_verify
                .as_ref()
                .err()
                .and_then(io::Error::raw_os_error)
        );
        assert!(normal_verify.is_ok(), "normal public path must verify");
        // Change spelling only, preserving the drive-absolute prefix. No
        // filesystem object, registration, ACL or application store is changed.
        let spelling = path
            .to_str()
            .expect("synthetic path UTF8")
            .replace('\\', "\\\\");
        let doubled = PinnedDirectory::open(Path::new(&spelling));
        eprintln!(
            "PINNED_PATH_DOUBLED open={} kind={:?} raw={:?}",
            doubled.is_ok(),
            doubled.as_ref().err().map(io::Error::kind),
            doubled.as_ref().err().and_then(io::Error::raw_os_error)
        );
        assert!(
            doubled.is_ok(),
            "walked doubled-separator public path must open"
        );
        let mut both_verified = false;
        if let Ok(held) = &doubled {
            let equal = held.identity() == normal.identity();
            eprintln!("PINNED_PATH_DOUBLED identity_equal={equal}");
            assert!(equal, "same public object must retain exact identity");
            let verified = held.verify_path();
            eprintln!(
                "PINNED_PATH_DOUBLED verify={} kind={:?} raw={:?}",
                verified.is_ok(),
                verified.as_ref().err().map(io::Error::kind),
                verified.as_ref().err().and_then(io::Error::raw_os_error)
            );
            both_verified = verified.is_ok();
        }
        assert!(
            both_verified,
            "walked doubled-separator public path must verify"
        );
        drop(doubled);
        drop(normal);
        // Preserve the small, wholly owned namespace on any diagnostic refusal.
        // The operator can locate it by the existing synthetic temp prefix.
        if both_verified {
            std::fs::remove_dir(&path).expect("remove only owned empty child");
            std::fs::remove_dir(&root).expect("remove only owned empty root");
        }
        eprintln!(
            "PINNED_PATH_PROBE_COMPLETE=true both_verified={both_verified} retained={}",
            !both_verified
        );
    }

    #[test]
    #[ignore = "requires isolated ordinary-user Windows synthetic private storage; no credentials, provider registration or GUI"]
    fn private_staged_reader_admits_complete_bytes_and_cleans_only_owned_stages() {
        assert!(
            std::env::var("USERNAME")
                .unwrap_or_default()
                .eq_ignore_ascii_case("RaiunLabUser"),
            "requires the isolated synthetic ordinary-user task"
        );
        let root = private_test_directory();
        println!("PRIVATE_STAGED_READER_FIXTURE={}", root.display());
        let (parent, private) = private_directory_under(&root);
        let private = Arc::new(private);
        let bytes: Vec<u8> = (0..131073).map(|index| (index * 31 + 7) as u8).collect();
        let path = private.path().join("unpublished-stage");
        let (mut reader, metadata) = private
            .stage_immutable_file(
                OsStr::new("unpublished-stage"),
                bytes.len() as u64,
                |writer| {
                    for chunk in bytes.chunks(8191) {
                        writer.write_all(chunk)?;
                    }
                    Ok((bytes.len(), "complete synthetic callback"))
                },
            )
            .unwrap();
        assert_eq!(metadata, (bytes.len(), "complete synthetic callback"));
        reader.verify().unwrap();
        assert_eq!(reader.metadata().unwrap().len(), bytes.len() as u64);
        let mut received = Vec::new();
        reader.read_to_end(&mut received).unwrap();
        assert_eq!(received, bytes);
        reader.seek(SeekFrom::Start(65530)).unwrap();
        let mut middle = [0u8; 17];
        reader.read_exact(&mut middle).unwrap();
        assert_eq!(middle.as_slice(), &bytes[65530..65547]);
        assert!(std::fs::OpenOptions::new().write(true).open(&path).is_err());
        assert!(std::fs::remove_file(&path).is_err());
        reader.verify().unwrap();
        drop(reader);
        assert!(!path.exists());

        let failed = private
            .stage_immutable_file(OsStr::new("callback-error"), 32, |writer| {
                writer.write_all(b"unpublished prefix")?;
                Err::<(), _>(io::Error::other("synthetic callback refusal"))
            })
            .err()
            .expect("callback failure must not admit a reader");
        assert_eq!(failed.to_string(), "synthetic callback refusal");
        assert!(!private.path().join("callback-error").exists());
        assert!(
            private
                .stage_immutable_file(OsStr::new("over-bound"), 4, |writer| {
                    writer.write_all(b"abc")?;
                    writer.write_all(b"de")
                })
                .is_err()
        );
        assert!(!private.path().join("over-bound").exists());
        assert_eq!(std::fs::read_dir(private.path()).unwrap().count(), 0);
        drop(private);
        drop(parent);
        // This exclusively owned synthetic root is retained on any earlier panic.
        std::fs::remove_dir_all(root).unwrap();
    }

    fn replace_dacl(path: &Path, sddl: Option<&str>) {
        let wide_path = wide_extended_path(path).expect("encode test path");
        let handle = unsafe {
            CreateFileW(
                wide_path.as_ptr(),
                GENERIC_READ | WRITE_DAC,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                std::ptr::null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                std::ptr::null_mut(),
            )
        };
        assert_ne!(handle, INVALID_HANDLE_VALUE, "open ACL test handle");
        let file = unsafe { File::from_raw_handle(handle as RawHandle) };
        let descriptor = sddl.map(|value| SecurityDescriptor::new(value).expect("build test ACL"));
        let (dacl, protection_information) = if let Some(descriptor) = &descriptor {
            let mut present = 0;
            let mut dacl = std::ptr::null_mut();
            let mut defaulted = 0;
            assert_ne!(
                unsafe {
                    GetSecurityDescriptorDacl(descriptor.0, &mut present, &mut dacl, &mut defaulted)
                },
                0
            );
            assert_ne!(present, 0);
            assert!(!dacl.is_null());
            let mut control = 0;
            let mut revision = 0;
            assert_ne!(
                unsafe { GetSecurityDescriptorControl(descriptor.0, &mut control, &mut revision) },
                0
            );
            let protection = if control & SE_DACL_PROTECTED != 0 {
                PROTECTED_DACL_SECURITY_INFORMATION
            } else {
                UNPROTECTED_DACL_SECURITY_INFORMATION
            };
            (dacl, protection)
        } else {
            (std::ptr::null_mut(), PROTECTED_DACL_SECURITY_INFORMATION)
        };
        let status = unsafe {
            SetSecurityInfo(
                file.as_raw_handle() as HANDLE,
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION | protection_information,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                dacl,
                std::ptr::null_mut(),
            )
        };
        assert_eq!(status, 0, "set test ACL");
    }

    fn security_descriptor_bytes(path: &Path) -> Vec<u8> {
        let wide_path = wide_extended_path(path).expect("encode security descriptor path");
        let handle = unsafe {
            CreateFileW(
                wide_path.as_ptr(),
                GENERIC_READ,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                std::ptr::null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                std::ptr::null_mut(),
            )
        };
        assert_ne!(
            handle, INVALID_HANDLE_VALUE,
            "open security descriptor handle"
        );
        let file = unsafe { File::from_raw_handle(handle as RawHandle) };
        let mut owner = std::ptr::null_mut();
        let mut dacl = std::ptr::null_mut();
        let mut descriptor = std::ptr::null_mut();
        let status = unsafe {
            GetSecurityInfo(
                file.as_raw_handle() as HANDLE,
                SE_FILE_OBJECT,
                OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
                &mut owner,
                std::ptr::null_mut(),
                &mut dacl,
                std::ptr::null_mut(),
                &mut descriptor,
            )
        };
        assert_eq!(status, 0, "read security descriptor");
        let descriptor = SecurityDescriptor(descriptor);
        let length = unsafe { GetSecurityDescriptorLength(descriptor.0) } as usize;
        assert!(length > 0);
        unsafe { std::slice::from_raw_parts(descriptor.0.cast::<u8>(), length).to_vec() }
    }

    fn set_test_file_owner_to_token_user(path: &Path) {
        let wide_path = wide_extended_path(path).expect("encode test file path");
        let raw = unsafe {
            CreateFileW(
                wide_path.as_ptr(),
                GENERIC_READ | WRITE_OWNER,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                std::ptr::null(),
                OPEN_EXISTING,
                FILE_FLAG_OPEN_REPARSE_POINT,
                std::ptr::null_mut(),
            )
        };
        let file = checked_handle(raw, false).expect("open test file for owner setup");
        let owner = current_user_sid_ptr().expect("get current test token SID");
        let status = unsafe {
            SetSecurityInfo(
                file.as_raw_handle() as HANDLE,
                SE_FILE_OBJECT,
                OWNER_SECURITY_INFORMATION,
                owner.0,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            )
        };
        assert_eq!(status, 0, "set test file owner to current token SID");
    }

    #[test]
    fn extended_rename_paths_preserve_drive_and_unc_roots() {
        let drive = wide_extended_path(Path::new(r"C:\Users\test\journal\record.bin"))
            .expect("extended drive path");
        assert_eq!(
            drive,
            r"\\?\C:\Users\test\journal\record.bin"
                .encode_utf16()
                .chain(Some(0))
                .collect::<Vec<_>>()
        );
        let unc = wide_extended_path(Path::new(r"\\server\share\journal\record.bin"))
            .expect("extended UNC path");
        assert_eq!(
            unc,
            r"\\?\UNC\server\share\journal\record.bin"
                .encode_utf16()
                .chain(Some(0))
                .collect::<Vec<_>>()
        );
    }

    #[test]
    fn staged_publish_renames_atomically_without_replacing_existing_child() {
        let path = private_test_directory();
        {
            let directory = PinnedDirectory::open(&path).expect("pin test directory");
            let (mut first, first_identity) = directory
                .create_new_file(OsStr::new(".stage-first"))
                .expect("create first stage file");
            first
                .write_all(b"first snapshot")
                .expect("write first stage");
            first.sync_all().expect("sync first stage");
            drop(first);
            let published = directory
                .publish_staged_file(
                    OsStr::new(".stage-first"),
                    OsStr::new("record.bin"),
                    first_identity,
                )
                .expect("publish first record");
            assert_eq!(published, first_identity);
            assert_eq!(
                std::fs::read(path.join("record.bin")).expect("read published record"),
                b"first snapshot"
            );

            let (mut second, second_identity) = directory
                .create_new_file(OsStr::new(".stage-second"))
                .expect("create second stage file");
            second
                .write_all(b"replacement")
                .expect("write second stage");
            second.sync_all().expect("sync second stage");
            drop(second);
            assert!(
                directory
                    .publish_staged_file(
                        OsStr::new(".stage-second"),
                        OsStr::new("record.bin"),
                        second_identity,
                    )
                    .is_err()
            );
            assert_eq!(
                std::fs::read(path.join("record.bin")).expect("read original record"),
                b"first snapshot"
            );
            assert!(path.join(".stage-second").exists());
        }
        std::fs::remove_dir_all(path).expect("remove test directory");
    }

    #[test]
    fn staged_publish_supports_long_pinned_directory_paths() {
        let root = private_test_directory();
        let mut directory = PinnedDirectory::open(&root).expect("pin test directory");
        let mut suffix = 0_u32;
        while directory.path.as_os_str().encode_wide().count() < 300 {
            let name = format!("long-journal-component-{suffix:02}-xxxxxxxxxxxxxxxx");
            directory = directory
                .create_child_directory(OsStr::new(&name))
                .expect("create long-path child");
            suffix += 1;
        }

        let (mut stage, stage_id) = directory
            .create_new_file(OsStr::new(".stage-record"))
            .expect("create long-path stage");
        stage.write_all(b"long path snapshot").expect("write stage");
        stage.sync_all().expect("sync stage");
        drop(stage);

        let published = directory
            .publish_staged_file(
                OsStr::new(".stage-record"),
                OsStr::new("record.bin"),
                stage_id,
            )
            .expect("publish long-path record");
        assert_eq!(published, stage_id);
        assert_eq!(
            std::fs::read(directory.path.join("record.bin")).expect("read published record"),
            b"long path snapshot"
        );

        drop(directory);
        std::fs::remove_dir_all(root).expect("remove long-path test tree");
    }

    #[test]
    fn held_ancestor_handle_prevents_parent_swap_during_publication() {
        let root = private_test_directory();
        let parent_path = root.join("parent");
        let child_path = parent_path.join("child");
        std::fs::create_dir(&parent_path).expect("create parent");
        std::fs::create_dir(&child_path).expect("create child");
        let directory = PinnedDirectory::open(&child_path).expect("pin child and ancestors");

        let replacement_path = root.join("replacement");
        let swap = std::fs::rename(&parent_path, &replacement_path);
        assert!(swap.is_err(), "held ancestor must deny rename/replacement");
        assert!(!replacement_path.exists());
        directory
            .verify_path()
            .expect("original pinned path still resolves to its identity");

        let (mut stage, stage_id) = directory
            .create_new_file(OsStr::new(".stage-record"))
            .expect("create stage under pinned parent");
        stage.write_all(b"parent identity").expect("write stage");
        stage.sync_all().expect("sync stage");
        drop(stage);
        assert_eq!(
            directory
                .publish_staged_file(
                    OsStr::new(".stage-record"),
                    OsStr::new("record.bin"),
                    stage_id,
                )
                .expect("publish in the pinned parent"),
            stage_id
        );
        directory
            .verify_path()
            .expect("verify pinned parent after publish");

        drop(directory);
        std::fs::remove_dir_all(root).expect("remove isolated test directory");
    }

    #[test]
    fn private_generation_lock_serializes_independent_handles() {
        let root = private_test_directory();
        let (parent, private) = private_directory_under(&root);
        let mut first = private
            .create_new_pinned_file(OsStr::new("generation.lock"))
            .unwrap();
        let expected = first.identity();
        let mut second = private
            .open_pinned_file(
                OsStr::new("generation.lock"),
                super::PinnedPrivateFileAccess::ReadWrite,
            )
            .unwrap();
        first.try_lock_exclusive().unwrap();
        assert!(second.try_lock_exclusive().is_err());
        first.unlock().unwrap();
        second.try_lock_exclusive().unwrap();
        drop(second);
        first.try_lock_exclusive().unwrap();
        assert_eq!(first.identity(), expected);
        drop(first);
        assert!(private.path().join("generation.lock").is_file());
        drop(private);
        drop(parent);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn immutable_private_read_denies_writers_until_pin_closes() {
        let root = private_test_directory();
        let (parent, private) = private_directory_under(&root);
        let (mut writer, _) = private.create_new_file(OsStr::new("blob")).unwrap();
        writer.write_all(b"verified content").unwrap();
        writer.sync_all().unwrap();
        assert!(
            private
                .open_pinned_file(
                    OsStr::new("blob"),
                    super::PinnedPrivateFileAccess::ImmutableRead
                )
                .is_err()
        );
        drop(writer);
        let reader = private
            .open_pinned_file(
                OsStr::new("blob"),
                super::PinnedPrivateFileAccess::ImmutableRead,
            )
            .unwrap();
        assert!(
            std::fs::OpenOptions::new()
                .write(true)
                .open(private.path().join("blob"))
                .is_err()
        );
        let second = private
            .open_pinned_file(
                OsStr::new("blob"),
                super::PinnedPrivateFileAccess::ImmutableRead,
            )
            .unwrap();
        assert_eq!(reader.identity(), second.identity());
        drop(second);
        drop(reader);
        let writer = std::fs::OpenOptions::new()
            .write(true)
            .open(private.path().join("blob"))
            .unwrap();
        drop(writer);
        drop(private);
        drop(parent);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn private_publication_failed_final_flush_preserves_published_recovery() {
        let root = private_test_directory();
        let (parent, private) = private_directory_under(&root);
        let (mut stage, expected) = private.create_new_file(OsStr::new("stage")).unwrap();
        stage
            .write_all(b"recover after uncertain publication")
            .unwrap();
        stage.sync_all().unwrap();
        drop(stage);
        let failure = private
            .directory
            .publish_staged_file_with_final_flush(
                OsStr::new("stage"),
                OsStr::new("blob"),
                expected,
                true,
                |rename_handle| {
                    assert_eq!(identity(rename_handle).unwrap(), expected);
                    // The post-rename interval must still exclude writers and
                    // deleters even though the destination name is now visible.
                    for access in [GENERIC_WRITE, DELETE_ACCESS] {
                        let error = open_file_handle_with_share(
                            &private.path().join("blob"),
                            access,
                            OPEN_EXISTING,
                            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                        )
                        .unwrap_err();
                        assert_eq!(error.raw_os_error(), Some(32)); // sharing violation
                    }
                    Err(io::Error::other("injected post-rename flush failure"))
                },
            )
            .unwrap_err();
        assert_eq!(failure.to_string(), "injected post-rename flush failure");
        assert!(!private.path().join("stage").exists());
        let (mut published, actual) = private.open_regular_file(OsStr::new("blob")).unwrap();
        assert_eq!(actual, expected);
        let mut bytes = Vec::new();
        published.read_to_end(&mut bytes).unwrap();
        assert_eq!(bytes, b"recover after uncertain publication");
        drop(published);
        drop(private);
        drop(parent);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn private_publication_preserves_identity_and_existing_destination() {
        let root = private_test_directory();
        let (parent, private) = private_directory_under(&root);
        let (mut stage, expected) = private.create_new_file(OsStr::new("stage")).unwrap();
        stage.write_all(b"original").unwrap();
        stage.sync_all().unwrap();
        drop(stage);
        assert_eq!(
            private
                .publish_staged_file(OsStr::new("stage"), OsStr::new("blob"), expected)
                .unwrap(),
            expected
        );
        let (mut other, other_id) = private.create_new_file(OsStr::new("other")).unwrap();
        other.write_all(b"replacement").unwrap();
        other.sync_all().unwrap();
        drop(other);
        assert!(
            private
                .publish_staged_file(OsStr::new("other"), OsStr::new("blob"), other_id)
                .is_err()
        );
        assert_eq!(
            std::fs::read(private.path().join("blob")).unwrap(),
            b"original"
        );
        assert_eq!(
            std::fs::read(private.path().join("other")).unwrap(),
            b"replacement"
        );
        let (opened, actual) = private.open_regular_file(OsStr::new("blob")).unwrap();
        assert_eq!(actual, expected);
        drop(opened);
        drop(private);
        drop(parent);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn private_directory_creates_and_reopens_exact_current_user_policy() {
        let root = private_test_directory();
        let (parent, private) = private_directory_under(&root);
        let (mut file, expected) = private
            .create_new_file(OsStr::new("record.bin"))
            .expect("create protected file");
        file.write_all(b"private cache record")
            .expect("write protected file");
        file.sync_all().expect("flush protected file");
        drop(file);

        let (opened, actual) = private
            .open_regular_file(OsStr::new("record.bin"))
            .expect("open protected file");
        assert_eq!(expected, actual);
        assert_eq!(
            std::fs::read(private.path().join("record.bin")).unwrap(),
            b"private cache record"
        );
        drop(opened);

        let child_name = private.path().file_name().unwrap();
        let reopened = PrivateDirectory::open_under(&parent, child_name)
            .expect("reopen and validate, without ACL repair");
        assert_eq!(reopened.identity(), private.identity());

        drop(reopened);
        drop(private);
        drop(parent);
        std::fs::remove_dir_all(root).expect("remove private test tree");
    }

    #[test]
    fn pinned_private_file_keeps_identity_and_blocks_path_replacement() {
        let root = private_test_directory();
        let (parent, private) = private_directory_under(&root);
        let file_path = private.path().join("record.bin");
        let replacement_path = private.path().join("replacement.bin");
        let mut created = private
            .create_new_pinned_file(OsStr::new("record.bin"))
            .expect("create and pin a private child");
        let expected = created.identity();
        created
            .write_all(b"pinned bytes")
            .expect("write through pin");
        created.flush().expect("flush through pin");
        assert!(
            private
                .open_delete_candidate(OsStr::new("record.bin"), expected)
                .is_err(),
            "DELETE open must fail while a no-delete-sharing pin is alive"
        );
        assert!(std::fs::rename(&file_path, &replacement_path).is_err());
        let _borrowed = created.borrowed_handle().expect("borrow checked handle");
        created.verify().expect("verify same held identity");
        drop(created);

        let mut opened = private
            .open_pinned_file(OsStr::new("record.bin"), PinnedPrivateFileAccess::ReadOnly)
            .expect("open a read-only pin");
        assert_eq!(opened.identity(), expected);
        let mut bytes = Vec::new();
        opened.read_to_end(&mut bytes).expect("read through pin");
        assert_eq!(bytes, b"pinned bytes");
        assert!(opened.write(b"x").is_err(), "read-only pin cannot write");
        drop(opened);

        let delete = private
            .open_delete_candidate(OsStr::new("record.bin"), expected)
            .expect("open exact delete candidate after pins close");
        assert_eq!(delete.identity(), expected);
        delete.delete().expect("delete by the exact pinned handle");
        assert!(!file_path.exists());

        drop(private);
        drop(parent);
        std::fs::remove_dir_all(root).expect("remove private test tree");
    }

    #[test]
    fn private_delete_candidate_rejects_replaced_identity_without_deleting_it() {
        let root = private_test_directory();
        let (parent, private) = private_directory_under(&root);
        let file_path = private.path().join("record.bin");
        let first = private
            .create_new_pinned_file(OsStr::new("record.bin"))
            .expect("create original file");
        let original_identity = first.identity();
        drop(first);
        std::fs::remove_file(&file_path).expect("remove original after pin closes");
        let replacement = private
            .create_new_pinned_file(OsStr::new("record.bin"))
            .expect("create replacement at same name");
        let replacement_identity = replacement.identity();
        assert_ne!(replacement_identity, original_identity);
        drop(replacement);

        assert!(
            private
                .open_delete_candidate(OsStr::new("record.bin"), original_identity)
                .is_err()
        );
        assert_eq!(
            private
                .open_pinned_file(OsStr::new("record.bin"), PinnedPrivateFileAccess::ReadOnly,)
                .expect("replacement remains present")
                .identity(),
            replacement_identity
        );

        drop(private);
        drop(parent);
        std::fs::remove_dir_all(root).expect("remove private test tree");
    }

    #[test]
    fn pinned_private_file_rejects_reparse_entries_without_following_them() {
        let root = private_test_directory();
        let (parent, private) = private_directory_under(&root);
        let target = root.join("target");
        std::fs::create_dir(&target).expect("create isolated reparse target");
        let name = format!("junction-{}", NEXT_TEMP.fetch_add(1, Ordering::Relaxed));
        let link = private.path().join(&name);
        let result = std::process::Command::new("cmd")
            .args(["/C", "mklink", "/J"])
            .arg(&link)
            .arg(&target)
            .output()
            .expect("run standard-user junction creator");
        assert!(
            result.status.success(),
            "create synthetic reparse entry: {}",
            String::from_utf8_lossy(&result.stderr)
        );

        assert!(
            private
                .open_pinned_file(OsStr::new(&name), PinnedPrivateFileAccess::ReadOnly)
                .is_err()
        );
        assert!(
            private
                .open_delete_candidate(
                    OsStr::new(&name),
                    PinnedFileIdentity {
                        volume_serial: 0,
                        file_index: 0,
                    },
                )
                .is_err()
        );

        drop(private);
        drop(parent);
        let _ = std::fs::remove_dir(&link);
        std::fs::remove_dir_all(root).expect("remove private test tree");
    }

    #[test]
    fn private_directory_accepts_ordinary_sqlite_sidecar_inheritance() {
        let root = private_test_directory();
        let (parent, private) = private_directory_under(&root);
        for name in ["cache.sqlite", "cache.sqlite-wal", "cache.sqlite-shm"] {
            let path = private.path().join(name);
            let mut ordinary = std::fs::OpenOptions::new()
                .create_new(true)
                .write(true)
                .open(&path)
                .expect("create ordinary SQLite sidecar with inherited DACL");
            ordinary.write_all(b"test").unwrap();
            ordinary.sync_all().unwrap();
            drop(ordinary);
            // SYSTEM and elevated CI tokens may default to an Administrators
            // owner. Set only this synthetic file's owner to the token user;
            // the owner-only API leaves the inherited DACL under test intact.
            // Production validation never repairs ownership or access rules.
            set_test_file_owner_to_token_user(&path);
            let (mut opened, _) = private
                .open_regular_file(OsStr::new(name))
                .expect("accept exact current-user-only inherited ACL");
            let mut bytes = Vec::new();
            opened.read_to_end(&mut bytes).unwrap();
            assert_eq!(bytes, b"test");
        }
        drop(private);
        drop(parent);
        std::fs::remove_dir_all(root).expect("remove private test tree");
    }

    #[test]
    fn private_acl_policy_rejects_wrong_owner_mask_flags_and_type_facts() {
        let valid_directory = valid_private_acl_facts(PrivateEntryKind::Directory);
        assert!(private_acl_policy_valid(
            PrivateEntryKind::Directory,
            valid_directory
        ));

        let mut wrong_owner = valid_directory;
        wrong_owner.owner_matches = false;
        assert!(!private_acl_policy_valid(
            PrivateEntryKind::Directory,
            wrong_owner
        ));

        let mut wrong_sid = valid_directory;
        wrong_sid.ace_sid_matches = false;
        assert!(!private_acl_policy_valid(
            PrivateEntryKind::Directory,
            wrong_sid
        ));

        let mut wrong_mask = valid_directory;
        wrong_mask.access_mask = 0x0012_0089;
        assert!(!private_acl_policy_valid(
            PrivateEntryKind::Directory,
            wrong_mask
        ));

        let mut wrong_type = valid_directory;
        wrong_type.ace_type = 1;
        assert!(!private_acl_policy_valid(
            PrivateEntryKind::Directory,
            wrong_type
        ));

        let mut wrong_flags = valid_directory;
        wrong_flags.ace_flags = 0;
        assert!(!private_acl_policy_valid(
            PrivateEntryKind::Directory,
            wrong_flags
        ));

        let mut inherited_sidecar = valid_private_acl_facts(PrivateEntryKind::File);
        inherited_sidecar.dacl_protected = false;
        inherited_sidecar.ace_flags =
            (OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE | INHERITED_ACE) as u8;
        assert!(private_acl_policy_valid(
            PrivateEntryKind::File,
            inherited_sidecar
        ));

        inherited_sidecar.ace_flags = OBJECT_INHERIT_ACE as u8;
        assert!(!private_acl_policy_valid(
            PrivateEntryKind::File,
            inherited_sidecar
        ));
    }

    #[test]
    fn private_directory_rejects_broad_null_and_unknown_dacls_without_repair() {
        let root = private_test_directory();
        let (parent, private) = private_directory_under(&root);
        let owner_sid = super::super::win32::current_user_sid_for_storage().unwrap();

        let protected_name = private.path().file_name().unwrap();
        for sddl in [
            Some("D:P(A;OICI;FA;;;WD)".to_owned()),
            None,
            Some(format!("D:P(A;OICI;FA;;;{owner_sid})(A;OICI;FA;;;BU)")),
            Some(format!("D:(A;OICI;FA;;;{owner_sid})")),
            Some(format!("D:P(A;OICI;FR;;;{owner_sid})")),
            Some(format!("D:P(A;;FA;;;{owner_sid})")),
        ] {
            replace_dacl(private.path(), sddl.as_deref());
            let before = security_descriptor_bytes(private.path());
            assert!(PrivateDirectory::open_under(&parent, protected_name).is_err());
            assert!(admit_headless_root(private.path(), &root).is_err());
            assert_eq!(
                before,
                security_descriptor_bytes(private.path()),
                "validation must not repair the existing descriptor"
            );
        }

        // Restore only for test cleanup after proving every failed open left
        // the malformed descriptor untouched.
        replace_dacl(
            private.path(),
            Some(&format!("D:P(A;OICI;FA;;;{owner_sid})")),
        );

        drop(private);
        drop(parent);
        std::fs::remove_dir_all(root).expect("remove private test tree");
    }

    #[test]
    fn private_file_rejects_hard_links() {
        let root = private_test_directory();
        let (parent, private) = private_directory_under(&root);
        let (file, _) = private
            .create_new_file(OsStr::new("record.bin"))
            .expect("create protected file");
        drop(file);
        std::fs::hard_link(private.path().join("record.bin"), root.join("alias.bin"))
            .expect("create same-volume hard link");
        assert!(private.open_regular_file(OsStr::new("record.bin")).is_err());

        drop(private);
        drop(parent);
        std::fs::remove_dir_all(root).expect("remove private test tree");
    }

    #[test]
    fn private_api_rejects_nonlocal_and_device_path_prefixes() {
        for invalid in [
            r"\\server\share\state",
            r"\\?\C:\state",
            r"\\.\pipe\state",
            r"\??\C:\state",
            r"C:relative\state",
            r"C:\state:stream",
            r"relative\state",
            r"C:\state\..\other",
        ] {
            assert!(
                validate_local_drive_path(Path::new(invalid)).is_err(),
                "{invalid}"
            );
        }
        assert!(validate_local_drive_path(Path::new(r"C:\Users\test\state")).is_ok());
    }

    #[test]
    fn private_api_rejects_wrong_entry_types() {
        let root = private_test_directory();
        let (parent, private) = private_directory_under(&root);
        let ordinary_file = private.path().join("not-a-directory");
        std::fs::write(&ordinary_file, b"x").expect("create file in private directory");
        assert!(
            PrivateDirectory::open_under(&parent, OsStr::new("private-does-not-exist")).is_err()
        );
        assert!(PrivateDirectory::open_under(&parent, ordinary_file.file_name().unwrap()).is_err());
        std::fs::create_dir(private.path().join("not-a-file")).expect("create child directory");
        assert!(private.open_regular_file(OsStr::new("not-a-file")).is_err());
        drop(private);
        drop(parent);
        std::fs::remove_dir_all(root).expect("remove private test tree");
    }

    #[test]
    fn private_directory_rejects_reparse_child_and_holds_ancestor_chain() {
        let root = private_test_directory();
        let outer = root.join("outer");
        std::fs::create_dir(&outer).expect("create outer parent");
        let (parent, private) = private_directory_under(&outer);
        let target = root.join("target");
        std::fs::create_dir(&target).expect("create reparse target");
        let link_name = format!("link-{}", NEXT_TEMP.fetch_add(1, Ordering::Relaxed));
        let link_path = outer.join(&link_name);
        let junction = std::process::Command::new("cmd")
            .args(["/C", "mklink", "/J"])
            .arg(&link_path)
            .arg(&target)
            .output()
            .expect("run standard-user junction creator");
        assert!(
            junction.status.success(),
            "create synthetic reparse directory: {}",
            String::from_utf8_lossy(&junction.stderr)
        );
        assert!(PrivateDirectory::open_under(&parent, OsStr::new(&link_name)).is_err());
        assert!(admit_headless_root(&link_path, &root).is_err());
        assert!(admit_headless_root(&link_path.join("state"), &root).is_err());

        assert!(
            std::fs::rename(&outer, root.join("outer-renamed")).is_err(),
            "pinned ancestor chain must prevent replacement"
        );
        private.verify_path().expect("private path remains pinned");

        drop(private);
        drop(parent);
        let _ = std::fs::remove_dir(&link_path);
        std::fs::remove_dir_all(root).expect("remove private test tree");
    }

    #[test]
    fn headless_admission_is_private_pinned_canonical_and_outside_desktop() {
        let root = private_test_directory();
        let state = root.join("headless");
        let (directory, canonical) = admit_headless_root(&state, &root).unwrap();
        assert!(canonical.to_ascii_lowercase().starts_with(r"\\?\volume{"));
        let alias = PathBuf::from(state.to_string_lossy().to_lowercase());
        let (same, alias_canonical) = admit_headless_root(&alias, &root).unwrap();
        assert_eq!(directory.identity(), same.identity());
        assert_eq!(canonical.to_lowercase(), alias_canonical.to_lowercase());
        assert!(std::fs::rename(&state, root.join("replacement")).is_err());
        assert!(std::fs::rename(&root, root.with_extension("replacement")).is_err());
        assert!(admit_headless_root(&root, &root).is_err());
        assert!(admit_headless_root(&root.join("Raiun"), &root).is_err());
        assert!(
            !root.join("Raiun").exists(),
            "denial precedes directory creation"
        );
        assert!(admit_headless_root(&root.join("missing").join("state"), &root).is_err());
        assert!(!root.join("missing").exists());
        assert!(admit_headless_root(&root.join("state."), &root).is_err());
        assert!(admit_headless_root(&root.join("CON"), &root).is_err());
        drop((directory, same));
        std::fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn immutable_regular_file_pin_denies_writes_and_replacement_until_drop() {
        let root = private_test_directory();
        let path = root.join("source.bin");
        let renamed = root.join("renamed.bin");
        let expected = b"ordinary synthetic source";
        std::fs::write(&path, expected).expect("create ordinary source");
        let parent = PinnedDirectory::open(&root).expect("hold ordinary parent");
        let (mut pinned, captured) = parent
            .open_immutable_regular_file(OsStr::new("source.bin"))
            .expect("pin immutable ordinary file");
        assert_eq!(identity(&pinned).unwrap(), captured);
        let mut actual = Vec::new();
        pinned.read_to_end(&mut actual).unwrap();
        assert_eq!(actual, expected);
        assert!(std::fs::OpenOptions::new().write(true).open(&path).is_err());
        assert!(std::fs::rename(&path, &renamed).is_err());
        assert!(std::fs::remove_file(&path).is_err());
        assert_eq!(std::fs::read(&path).unwrap(), expected);
        assert!(!renamed.exists());
        drop(pinned);
        let mut writer = std::fs::OpenOptions::new()
            .write(true)
            .open(&path)
            .expect("ordinary write allowed after immutable pin drops");
        assert_eq!(std::fs::read(&path).unwrap(), expected);
        writer.write_all(b"controlled").unwrap();
        writer.flush().unwrap();
        drop(writer);
        let after = std::fs::read(&path).unwrap();
        assert_eq!(&after[..10], b"controlled");
        assert_eq!(&after[10..], &expected[10..]);
        drop(parent);
        std::fs::remove_dir_all(root).unwrap();
    }
}
