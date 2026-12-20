//! Current-user DPAPI session persistence for Windows.
//!
//! The payload stays opaque to this crate. Callers must serialize and validate
//! sessions with their existing format and enforce the same 65,536-byte bound.

use std::{
    env,
    ffi::c_void,
    fs::File,
    io::{self, Read, Write},
    os::windows::{
        ffi::{OsStrExt, OsStringExt},
        io::{AsRawHandle, FromRawHandle, OwnedHandle, RawHandle},
    },
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
};

use sha2::{Digest, Sha256};
use windows_sys::Win32::{
    Foundation::{
        ERROR_ALREADY_EXISTS, GENERIC_READ, GENERIC_WRITE, HANDLE, INVALID_HANDLE_VALUE, LocalFree,
    },
    Security::{
        ACE_HEADER,
        Authorization::{
            ConvertStringSecurityDescriptorToSecurityDescriptorW, GetSecurityInfo, SE_FILE_OBJECT,
            SetSecurityInfo,
        },
        Cryptography::{
            CRYPT_INTEGER_BLOB, CRYPTPROTECT_UI_FORBIDDEN, CryptProtectData, CryptUnprotectData,
        },
        DACL_SECURITY_INFORMATION, GetAce, GetSecurityDescriptorControl, GetSecurityDescriptorDacl,
        PROTECTED_DACL_SECURITY_INFORMATION, SE_DACL_DEFAULTED, SE_DACL_PROTECTED,
        SECURITY_ATTRIBUTES,
    },
    Storage::FileSystem::{
        BY_HANDLE_FILE_INFORMATION, CREATE_NEW, CreateDirectoryW, CreateFileW, DeleteFileW,
        FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS,
        FILE_FLAG_OPEN_REPARSE_POINT, FILE_FLAG_WRITE_THROUGH, FILE_SHARE_DELETE, FILE_SHARE_READ,
        FILE_SHARE_WRITE, GetFileInformationByHandle, MOVEFILE_REPLACE_EXISTING,
        MOVEFILE_WRITE_THROUGH, MoveFileExW, OPEN_EXISTING,
    },
};

use zeroize::Zeroizing;

mod sqlite_recovery_checkpoint;
pub use sqlite_recovery_checkpoint::{DesktopRecoveryBrokerLease, SqliteRecoveryCheckpoint};

const MAX_SESSION_BYTES: usize = 65_536;
const MAX_CIPHERTEXT_BYTES: usize = 256 * 1024;
const ENVELOPE_MAGIC: &[u8] = b"RAIUN-DPAPI-SESSION\0\x01";
const ACTIVE_POINTER_MAGIC: &[u8] = b"RAIUN-DPAPI-ACTIVE\0\x01";
const MAX_ACTIVE_POINTER_BYTES: usize = 16 * 1024;
const MAX_ROOT_CONFIG_BYTES: usize = 16 * 1024;
const MAX_PROFILE_REGISTRY_BYTES: usize = 1024 * 1024;
const MAX_EDIT_RECORD_PLAINTEXT_BYTES: usize = 17 * 1024 * 1024;
const MAX_EDIT_RECORD_CIPHERTEXT_BYTES: usize = 18 * 1024 * 1024;
const SDDL_REVISION_1: u32 = 1;
const WRITE_DAC_ACCESS: u32 = 0x0004_0000;
static TEMP_SEQUENCE: AtomicU64 = AtomicU64::new(0);

/// Stores opaque serialized sessions encrypted by Windows DPAPI for the
/// current user. It never uses machine-wide DPAPI protection.
#[derive(Clone)]
pub struct DpapiSessionStore {
    root: PathBuf,
    // Explicitly admitted bases keep their directory and ancestor pins.
    base_directory: Option<BaseDirectory>,
    // Terminal explicit bindings and derived profiles cannot derive profiles
    // or access the base registry; retain their exact directory/ancestor pins.
    // Their OI/CI policy is verified, never rewritten by legacy root repair.
    profile_directory: Option<Arc<crate::PrivateDirectory>>,
}

#[derive(Clone)]
enum BaseDirectory {
    Private(Arc<crate::PrivateDirectory>),
    DesktopRecovery(ExistingDesktopRecovery),
}

impl BaseDirectory {
    fn verify_path(&self) -> io::Result<()> {
        match self {
            Self::Private(directory) => directory.verify_path(),
            Self::DesktopRecovery(recovery) => recovery.verify_path(),
        }
    }
}

#[derive(Clone)]
struct ExistingDesktopRecovery {
    state: Arc<crate::LegacyRecoveryMetadataDirectory>,
    profiles: Arc<crate::PrivateDirectory>,
}

impl ExistingDesktopRecovery {
    fn verify_path(&self) -> io::Result<()> {
        self.state.verify_path()?;
        self.profiles.verify_path()
    }
}

impl DpapiSessionStore {
    /// Bind protection to an already admitted private directory without
    /// consulting environment paths, creating directories or repairing ACLs.
    /// This terminal recovery binding cannot derive profiles or use the
    /// base session registry; it grants only the admitted directory's storage.
    pub fn from_existing_private_directory(
        directory: Arc<crate::PrivateDirectory>,
    ) -> io::Result<Self> {
        directory.verify_path()?;
        Ok(Self {
            root: directory.path().to_path_buf(),
            base_directory: None,
            profile_directory: Some(directory),
        })
    }

    /// Prepare private sessions in the admitted headless process context, or
    /// preserve Desktop's `%LOCALAPPDATA%/Raiun/sessions` default. Paths come
    /// from the process environment, never IPC.
    pub fn current_user() -> io::Result<Self> {
        if let Some(context) = crate::headless_context()? {
            let directory = context.session_directory()?;
            return Ok(Self {
                root: directory.path().to_path_buf(),
                base_directory: Some(BaseDirectory::Private(directory)),
                profile_directory: None,
            });
        }
        let store = Self {
            root: desktop_session_root_path()?,
            base_directory: None,
            profile_directory: None,
        };
        store.ensure_private_root()?;
        Ok(store)
    }

    /// Pin the existing Desktop state and profiles for an offline recovery
    /// precheck, accepting the original protected Desktop ACL as well as the
    /// modern private ACL. This path never initializes or repairs either.
    pub fn current_user_existing_desktop_recovery() -> io::Result<Self> {
        if env::var_os("RAIUN_HEADLESS_CONTEXT").is_some() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "The recovery precheck requires the desktop state directory",
            ));
        }
        let root = desktop_session_root_path()?;
        let parent = crate::PinnedDirectory::open(
            root.parent()
                .ok_or_else(|| io::Error::other("Missing Desktop state parent"))?,
        )?;
        let state = Arc::new(crate::LegacyRecoveryMetadataDirectory::open_under(
            &parent,
            std::ffi::OsStr::new("sessions"),
        )?);
        let pinned = crate::PinnedDirectory::open(state.path())?;
        if pinned.identity() != state.identity() {
            return Err(io::Error::other("Desktop recovery state directory changed"));
        }
        let profiles = Arc::new(crate::PrivateDirectory::open_under(
            &pinned,
            std::ffi::OsStr::new("profiles"),
        )?);
        let recovery = ExistingDesktopRecovery { state, profiles };
        recovery.verify_path()?;
        Ok(Self {
            root,
            base_directory: Some(BaseDirectory::DesktopRecovery(recovery)),
            profile_directory: None,
        })
    }

    pub fn verify_existing_desktop_recovery(&self) -> io::Result<()> {
        self.desktop_recovery()?.verify_path()
    }

    fn desktop_recovery(&self) -> io::Result<&ExistingDesktopRecovery> {
        match &self.base_directory {
            Some(BaseDirectory::DesktopRecovery(recovery)) => Ok(recovery),
            _ => Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Existing Desktop recovery storage is required",
            )),
        }
    }

    /// Derive independent private storage for a trusted registry profile.
    /// Default retains the existing location for upgrade compatibility. This
    /// only creates/validates storage; it does not select, restore or sign in.
    /// Callers must still pass the same trusted profile to identity-scoped
    /// session/root APIs and validate restored account identity; directory
    /// separation does not replace those checks.
    pub fn for_profile(&self, profile: &str) -> io::Result<Self> {
        if self.profile_directory.is_some()
            || matches!(
                &self.base_directory,
                Some(BaseDirectory::DesktopRecovery(_))
            )
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Derive profiles from the base store",
            ));
        }
        if let Some(directory) = &self.base_directory {
            directory.verify_path()?;
        }
        if profile == "default" {
            return Ok(self.clone());
        }
        if !profile.strip_prefix("profile-").is_some_and(|suffix| {
            suffix.len() == 32
                && suffix
                    .bytes()
                    .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        }) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Invalid profile identity",
            ));
        }
        // Reuse pinned private-directory admission. Existing children must
        // already have the exact private policy; never repair them here.
        let parent = crate::PinnedDirectory::open(&self.root)?;
        let child =
            crate::PrivateDirectory::create_or_open_under(&parent, std::ffi::OsStr::new(profile))?;
        child.verify_path()?;
        Ok(Self {
            root: child.path().to_path_buf(),
            base_directory: self.base_directory.clone(),
            profile_directory: Some(Arc::new(child)),
        })
    }

    /// Inventory only bounded, protected root-configuration metadata for a trusted
    /// profile. This preserves reservations after logout removes the active
    /// session pointer. It never reads/decrypts session files or grants account
    /// authority; the broker must fully decode ownership before using a record.
    /// The broker must serialize inventory with root-config mutations (normally
    /// before starting runtimes). Any malformed, foreign, unreadable or excessive
    /// inventory fails closed.
    pub fn load_root_config_inventory(&self, expected_profile: &str) -> io::Result<Vec<Vec<u8>>> {
        validate_identity(Some(expected_profile), "inventory", "inventory")?;
        if !self.ensure_existing_private_root()? {
            return Ok(Vec::new());
        }
        let parent = crate::PinnedDirectory::open(&self.root)?;
        let mut records = Vec::new();
        for (index, entry) in std::fs::read_dir(&self.root)?.enumerate() {
            if index >= 4096 {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "Root metadata inventory exceeds its entry limit",
                ));
            }
            let entry = entry?;
            let name = entry.file_name();
            let Some(name_text) = name.to_str() else {
                continue;
            };
            if !name_text.to_ascii_lowercase().ends_with(".root-config") {
                continue;
            }
            let digest = name_text.strip_suffix(".root-config").ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    "Root metadata filename is not canonical",
                )
            })?;
            if records.len() >= 64
                || digest.len() != 64
                || !digest
                    .bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "Root metadata inventory is invalid",
                ));
            }
            let (mut file, _) = parent.open_immutable_regular_file(&name)?;
            crate::private_directory::verify_private_metadata_file(&file)?;
            if file.metadata()?.len() > MAX_ROOT_CONFIG_BYTES as u64 {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "Stored root configuration exceeds the storage limit",
                ));
            }
            let mut bytes = Vec::new();
            Read::by_ref(&mut file)
                .take((MAX_ROOT_CONFIG_BYTES + 1) as u64)
                .read_to_end(&mut bytes)?;
            if bytes.is_empty() || bytes.len() > MAX_ROOT_CONFIG_BYTES {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "Stored root configuration has an invalid size",
                ));
            }
            let metadata: serde_json::Value = serde_json::from_slice(&bytes).map_err(|_| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    "Stored root configuration is invalid",
                )
            })?;
            let scope = metadata
                .get("profile_scope")
                .and_then(serde_json::Value::as_str);
            let server = metadata.get("server").and_then(serde_json::Value::as_str);
            let client = metadata
                .get("client_id")
                .and_then(serde_json::Value::as_str);
            let (Some(scope), Some(server), Some(client)) = (scope, server, client) else {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "Root metadata identity is invalid",
                ));
            };
            validate_identity(Some(scope), server, client)?;
            if scope != expected_profile
                || hex(&identity_digest(Some(scope), server, client)) != digest
            {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "Root metadata identity does not match",
                ));
            }
            crate::private_directory::verify_private_metadata_file(&file)?;
            parent.verify_path()?;
            records.push(bytes);
        }
        parent.verify_path()?;
        Ok(records)
    }

    /// Acquire the persistent broker ownership lock before registry access.
    /// The returned exact-file/directory lease must outlive every account
    /// runtime and all shutdown joins. Existing lock files are never reset.
    pub fn lock_profile_registry(&self) -> io::Result<crate::OwnedPrivateReader> {
        let directory = self.profile_registry_directory()?;
        match directory.create_new_file(std::ffi::OsStr::new("broker.lock")) {
            Ok((file, _)) => drop(file),
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => (),
            Err(error) => return Err(error),
        }
        let mut lease = directory.open_owned_immutable_file(std::ffi::OsStr::new("broker.lock"))?;
        lease.try_lock_exclusive()?;
        Ok(lease)
    }

    /// Read the fixed non-secret account registry without scanning credentials.
    /// Only verified absence returns None; malformed content remains the caller's
    /// responsibility and must never be interpreted as a default migration.
    pub fn load_profile_registry(&self) -> io::Result<Option<Vec<u8>>> {
        let directory = self.profile_registry_directory()?;
        let mut reader =
            match directory.open_owned_immutable_file(std::ffi::OsStr::new("registry.json")) {
                Ok(reader) => reader,
                Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
                Err(error) => return Err(error),
            };
        if reader.metadata()?.len() > MAX_PROFILE_REGISTRY_BYTES as u64 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Account registry exceeds the storage limit",
            ));
        }
        let mut bytes = Vec::new();
        reader
            .by_ref()
            .take((MAX_PROFILE_REGISTRY_BYTES + 1) as u64)
            .read_to_end(&mut bytes)?;
        reader.verify()?;
        if bytes.is_empty() || bytes.len() > MAX_PROFILE_REGISTRY_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Account registry has an invalid size",
            ));
        }
        Ok(Some(bytes))
    }

    /// Atomically replace only the fixed non-secret account registry. The broker
    /// must validate the document and serialize mutations before this call, and
    /// publish its in-memory selection only after success. No session is moved.
    pub fn save_profile_registry(&self, bytes: &[u8]) -> io::Result<()> {
        if matches!(
            &self.base_directory,
            Some(BaseDirectory::DesktopRecovery(_))
        ) {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "The recovery precheck cannot replace the profile registry",
            ));
        }
        if bytes.is_empty() || bytes.len() > MAX_PROFILE_REGISTRY_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Account registry has an invalid size",
            ));
        }
        let directory = self.profile_registry_directory()?;
        // Validate any existing destination without repairing its ACL. Release
        // the immutable pin before atomic replacement, retaining directory pins.
        match directory.open_owned_immutable_file(std::ffi::OsStr::new("registry.json")) {
            Ok(reader) => reader.verify()?,
            Err(error) if error.kind() == io::ErrorKind::NotFound => (),
            Err(error) => return Err(error),
        }
        let destination = directory.path().join("registry.json");
        let temporary = self.write_temp(&destination, bytes)?;
        let result = (|| {
            directory.verify_path()?;
            move_through(&temporary, &destination, true)?;
            directory.verify_path()
        })();
        if result.is_err() {
            let _ = remove_exact_file(&temporary);
        }
        result
    }

    fn profile_registry_directory(&self) -> io::Result<Arc<crate::PrivateDirectory>> {
        if let Some(BaseDirectory::DesktopRecovery(recovery)) = &self.base_directory {
            recovery.verify_path()?;
            return Ok(Arc::clone(&recovery.profiles));
        }
        if self.profile_directory.is_some() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Account registry belongs to the base store",
            ));
        }
        self.ensure_private_root()?;
        let parent = crate::PinnedDirectory::open(&self.root)?;
        let directory = crate::PrivateDirectory::create_or_open_under(
            &parent,
            std::ffi::OsStr::new("profiles"),
        )?;
        directory.verify_path()?;
        Ok(Arc::new(directory))
    }

    /// Opt-in secret document, separated from durable sensitive vault custody.
    pub fn load_vault_credentials(&self, profile: &str) -> io::Result<Option<Zeroizing<Vec<u8>>>> {
        self.load_vault_document(VaultDocumentKind::Credentials, profile.as_bytes())
    }
    pub fn compare_exchange_vault_credentials(
        &self,
        profile: &str,
        expected: Option<&[u8]>,
        next: &[u8],
    ) -> io::Result<()> {
        self.compare_exchange_vault_document(
            VaultDocumentKind::Credentials,
            profile.as_bytes(),
            expected,
            next,
        )
    }
    /// Protected sensitive metadata only: never a password, key, or unlock grant.
    /// Caller supplies and validates the canonical full account/vault/root scope.
    /// A missing read creates no directory and must not be treated as clean history.
    pub fn load_vault_custody(&self, scope: &[u8]) -> io::Result<Option<Zeroizing<Vec<u8>>>> {
        self.load_vault_document(VaultDocumentKind::Custody, scope)
    }
    /// Durable full-byte CAS; failure may mean publication is uncertain. Custody
    /// survives Forget saved key and is never stored in the credential document.
    pub fn compare_exchange_vault_custody(
        &self,
        scope: &[u8],
        expected: Option<&[u8]>,
        next: &[u8],
    ) -> io::Result<()> {
        self.compare_exchange_vault_document(VaultDocumentKind::Custody, scope, expected, next)
    }

    /// Protected immutable existing-edit capture bytes. The caller supplies and
    /// validates the exact opaque account/vault/root/capture scope and document;
    /// a stored capture alone never authorizes upload, recovery or cleanup.
    /// A missing read creates no directory.
    pub fn load_vault_existing_edit_capture(
        &self,
        scope: &[u8],
    ) -> io::Result<Option<Zeroizing<Vec<u8>>>> {
        self.load_vault_document(VaultDocumentKind::ExistingEditCapture, scope)
    }

    /// Publish a new capture only if its exact scope has no document. There is
    /// deliberately no replacement or deletion API, including for equal bytes.
    /// An error after publication may leave the capture stored and must never be
    /// interpreted as success or proof that no capture exists.
    pub fn put_new_vault_existing_edit_capture(&self, scope: &[u8], next: &[u8]) -> io::Result<()> {
        self.compare_exchange_vault_document(
            VaultDocumentKind::ExistingEditCapture,
            scope,
            None,
            next,
        )
    }

    /// Immutable completed-history segment, addressable only through the
    /// authenticated per-vault child tip. This store never enumerates segments.
    pub fn load_vault_completed_history_segment(
        &self,
        binding: &[u8],
    ) -> io::Result<Option<Zeroizing<Vec<u8>>>> {
        self.load_vault_document(VaultDocumentKind::CompletedHistorySegment, binding)
    }
    pub fn put_new_vault_completed_history_segment(
        &self,
        binding: &[u8],
        next: &[u8],
    ) -> io::Result<()> {
        self.compare_exchange_vault_document(
            VaultDocumentKind::CompletedHistorySegment,
            binding,
            None,
            next,
        )
    }

    /// Private protected document read. The caller validates embedded authority;
    /// these bytes alone never authorize a session, history, or native cleanup.
    fn load_vault_document(
        &self,
        kind: VaultDocumentKind,
        scope: &[u8],
    ) -> io::Result<Option<Zeroizing<Vec<u8>>>> {
        let digest = kind.digest(scope)?;
        let Some(directory) = self.vault_document_directory(kind, &digest, false)? else {
            return Ok(None);
        };
        read_vault_document(&directory, kind, &digest)
    }

    /// Durable full-byte protected document CAS. The private lease spans read/decrypt,
    /// comparison, sealing and write-through publication. No user callback is
    /// invoked while it is held. A failed postcheck can mean publication was
    /// completed; callers must not claim the old state was preserved.
    fn compare_exchange_vault_document(
        &self,
        kind: VaultDocumentKind,
        scope: &[u8],
        expected: Option<&[u8]>,
        next: &[u8],
    ) -> io::Result<()> {
        let digest = kind.digest(scope)?;
        if next.is_empty()
            || next.len() > VAULT_DOCUMENT_MAX_PLAIN
            || expected.is_some_and(|v| v.is_empty() || v.len() > VAULT_DOCUMENT_MAX_PLAIN)
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Invalid protected vault document size",
            ));
        }
        let directory = self
            .vault_document_directory(kind, &digest, true)?
            .ok_or_else(|| io::Error::other("Protected vault document storage unavailable"))?;
        let lock_name = std::ffi::OsStr::new(kind.lock_name());
        match directory.create_new_file(lock_name) {
            Ok((file, _)) => drop(file),
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => (),
            Err(error) => return Err(error),
        }
        let mut lease = directory.open_owned_immutable_file(lock_name)?;
        lease.try_lock_exclusive()?;
        let current = read_vault_document(&directory, kind, &digest)?;
        if current.as_ref().map(|v| v.as_slice()) != expected {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Protected vault document changed",
            ));
        }
        let sealed = protect_bounded(next, &digest, VAULT_DOCUMENT_MAX_CIPHER)?;
        let mut envelope = Vec::with_capacity(kind.envelope().len() + sealed.len());
        envelope.extend_from_slice(kind.envelope());
        envelope.extend_from_slice(&sealed);
        let destination = directory.path().join(kind.file_name());
        let temporary = self.write_temp(&destination, &envelope)?;
        let result = (|| {
            directory.verify_path()?;
            let from = wide_path(&temporary)?;
            let to = wide_path(&destination)?;
            // SAFETY: same fixed private directory retained throughout CAS;
            // temporary is created by write_temp and destination never traversed.
            if unsafe {
                MoveFileExW(
                    from.as_ptr(),
                    to.as_ptr(),
                    MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
                )
            } == 0
            {
                return Err(io::Error::last_os_error());
            }
            directory.verify_path()?;
            let published = read_vault_document(&directory, kind, &digest)?;
            if published.as_ref().map(|v| v.as_slice()) != Some(next) {
                return Err(io::Error::other(
                    "Protected vault document publication is uncertain",
                ));
            }
            Ok(())
        })();
        if result.is_err() {
            let _ = remove_exact_file(&temporary);
        }
        result
    }

    fn vault_document_directory(
        &self,
        kind: VaultDocumentKind,
        digest: &[u8; 32],
        create: bool,
    ) -> io::Result<Option<Arc<crate::PrivateDirectory>>> {
        if create {
            self.ensure_private_root()?;
        } else if !self.ensure_existing_private_root()? {
            return Ok(None);
        }
        let parent = crate::PinnedDirectory::open(&self.root)?;
        let name = std::ffi::OsStr::new(kind.directory());
        let first = if create {
            crate::PrivateDirectory::create_or_open_under(&parent, name)
        } else {
            crate::PrivateDirectory::open_under(&parent, name)
        };
        let first = match first {
            Ok(v) => v,
            Err(e) if !create && e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(e),
        };
        let pinned = crate::PinnedDirectory::open(first.path())?;
        let name = hex(digest);
        let directory = if create {
            crate::PrivateDirectory::create_or_open_under(&pinned, std::ffi::OsStr::new(&name))
        } else {
            crate::PrivateDirectory::open_under(&pinned, std::ffi::OsStr::new(&name))
        };
        let directory = match directory {
            Ok(v) => v,
            Err(e) if !create && e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(e),
        };
        first.verify_path()?;
        directory.verify_path()?;
        Ok(Some(Arc::new(directory)))
    }

    pub fn load_bandwidth_settings(&self, scope: &[u8]) -> io::Result<Option<Vec<u8>>> {
        self.load_preferences(PreferenceKind::Bandwidth, scope)
    }
    pub fn compare_exchange_bandwidth_settings(
        &self,
        scope: &[u8],
        expected: Option<&[u8]>,
        next: &[u8],
    ) -> io::Result<()> {
        self.compare_exchange_preferences(PreferenceKind::Bandwidth, scope, expected, next)
    }
    /// Nonsecret reconnect-only proxy policy, separated from account rate limits.
    /// Caller must validate this exact trusted local profile before invoking it.
    pub fn load_proxy_settings(&self, profile: &str) -> io::Result<Option<Vec<u8>>> {
        self.load_preferences(PreferenceKind::Proxy, profile.as_bytes())
    }
    pub fn compare_exchange_proxy_settings(
        &self,
        profile: &str,
        expected: Option<&[u8]>,
        next: &[u8],
    ) -> io::Result<()> {
        self.compare_exchange_preferences(PreferenceKind::Proxy, profile.as_bytes(), expected, next)
    }

    /// Bounded preferences for the caller-validated full account scope. Missing
    /// data does not create directories; malformed protected data is an error.
    fn load_preferences(&self, kind: PreferenceKind, scope: &[u8]) -> io::Result<Option<Vec<u8>>> {
        let digest = preferences_digest(kind, scope)?;
        let Some(directory) = self.preferences_directory(kind, &digest, false)? else {
            return Ok(None);
        };
        read_preferences(&directory, kind, &digest)
    }

    /// Full-byte CAS under the existing private-file locking policy. The scope
    /// must be canonical authenticated AccountScope bytes, never request data.
    fn compare_exchange_preferences(
        &self,
        kind: PreferenceKind,
        scope: &[u8],
        expected: Option<&[u8]>,
        next: &[u8],
    ) -> io::Result<()> {
        let digest = preferences_digest(kind, scope)?;
        if next.is_empty()
            || next.len() > 16 * 1024
            || expected.is_some_and(|b| b.is_empty() || b.len() > 16 * 1024)
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Invalid transport preferences size",
            ));
        }
        let directory = self
            .preferences_directory(kind, &digest, true)?
            .ok_or_else(|| io::Error::other("Private transport directory unavailable"))?;
        let lock_name = std::ffi::OsStr::new("preferences.lock");
        match directory.create_new_file(lock_name) {
            Ok((file, _)) => drop(file),
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => (),
            Err(error) => return Err(error),
        }
        let mut lease = directory.open_owned_immutable_file(lock_name)?;
        lease.try_lock_exclusive()?;
        if read_preferences(&directory, kind, &digest)?.as_deref() != expected {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Transport preferences changed",
            ));
        }
        let sealed = protect(next, &digest)?;
        if sealed.is_empty() || sealed.len() > 64 * 1024 {
            return Err(io::Error::other(
                "Protected transport preferences exceed limit",
            ));
        }
        let mut envelope = kind.envelope().to_vec();
        envelope.extend_from_slice(&sealed);
        let destination = directory.path().join("preferences.bin");
        let temporary = self.write_temp(&destination, &envelope)?;
        let result = (|| {
            directory.verify_path()?;
            let from = wide_path(&temporary)?;
            let to = wide_path(&destination)?;
            // SAFETY: fixed sibling entries below the retained private scope
            // directory; exact CAS lease held; rename replaces without traversal.
            if unsafe {
                MoveFileExW(
                    from.as_ptr(),
                    to.as_ptr(),
                    MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
                )
            } == 0
            {
                return Err(io::Error::last_os_error());
            }
            directory.verify_path()?;
            if read_preferences(&directory, kind, &digest)?.as_deref() != Some(next) {
                return Err(io::Error::other(
                    "Transport preferences publication is uncertain",
                ));
            }
            Ok(())
        })();
        if result.is_err() {
            let _ = remove_exact_file(&temporary);
        }
        result
    }

    fn preferences_directory(
        &self,
        kind: PreferenceKind,
        digest: &[u8; 32],
        create: bool,
    ) -> io::Result<Option<Arc<crate::PrivateDirectory>>> {
        if create {
            self.ensure_private_root()?;
        } else if !self.ensure_existing_private_root()? {
            return Ok(None);
        }
        let parent = crate::PinnedDirectory::open(&self.root)?;
        let first = if create {
            crate::PrivateDirectory::create_or_open_under(
                &parent,
                std::ffi::OsStr::new(kind.directory()),
            )
        } else {
            crate::PrivateDirectory::open_under(&parent, std::ffi::OsStr::new(kind.directory()))
        };
        let first = match first {
            Ok(value) => value,
            Err(error) if !create && error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(error),
        };
        let pinned = crate::PinnedDirectory::open(first.path())?;
        let name = hex(digest);
        let directory = if create {
            crate::PrivateDirectory::create_or_open_under(&pinned, std::ffi::OsStr::new(&name))
        } else {
            crate::PrivateDirectory::open_under(&pinned, std::ffi::OsStr::new(&name))
        };
        let directory = match directory {
            Ok(value) => value,
            Err(error) if !create && error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(error),
        };
        first.verify_path()?;
        directory.verify_path()?;
        Ok(Some(Arc::new(directory)))
    }

    /// Private per-user application state directory used for protected local
    /// recovery records. The returned path is trusted local state, never IPC.
    pub fn local_edit_state_directory(&self) -> &Path {
        &self.root
    }

    /// Apply the current user's protected DACL to a directory below the
    /// private local edit root. Journal callers first pin the complete path
    /// chain without delete sharing, so this path-based handle open cannot be
    /// redirected to a replacement while the ACL is applied.
    pub fn protect_local_edit_directory(&self, path: &Path) -> io::Result<()> {
        if matches!(
            &self.base_directory,
            Some(BaseDirectory::DesktopRecovery(_))
        ) {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "The recovery precheck cannot change directory permissions",
            ));
        }
        if !path.starts_with(&self.root) {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Local edit directory is outside the private state root",
            ));
        }
        // Headless and derived profile roots already have an admitted,
        // inheritable private policy. Legacy journal protection must not
        // replace it with a non-inheritable DACL and invalidate later opens.
        if path == self.root {
            if let Some(directory) = &self.base_directory {
                directory.verify_path()?;
            }
            if let Some(directory) = &self.profile_directory {
                return directory.verify_path();
            }
            if self.base_directory.is_some() {
                return Ok(());
            }
        }
        let sid = super::win32::current_user_sid_for_storage()?;
        let descriptor = security_descriptor(&wide(&format!("D:P(A;;FA;;;{sid})")))?;
        let handle = open_directory(path)?;
        let raw = handle.as_raw_handle() as HANDLE;
        // SetSecurityInfo walks every existing child even when nothing would
        // change, so its cost grows with the directory. Skip only an exact
        // match read from this same handle; anything else is rewritten.
        if handle_has_exact_dacl(raw, descriptor.dacl) {
            return Ok(());
        }
        secure_handle_dacl(raw, descriptor.dacl)
    }

    /// Protect one bounded local recovery record for the current Windows
    /// user. The caller-supplied associated data is hashed and supplied to
    /// DPAPI as optional entropy so ciphertext cannot be moved between edit
    /// scopes or record IDs. This does not persist or expose a session token.
    pub fn protect_local_edit_record(
        &self,
        associated_data: &[u8],
        plaintext: &[u8],
    ) -> io::Result<Vec<u8>> {
        if associated_data.is_empty()
            || associated_data.len() > 64 * 1024
            || plaintext.is_empty()
            || plaintext.len() > MAX_EDIT_RECORD_PLAINTEXT_BYTES
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Local edit record exceeds the secure storage limit",
            ));
        }
        let entropy: [u8; 32] = Sha256::digest(associated_data).into();
        let ciphertext = protect_bounded(plaintext, &entropy, MAX_EDIT_RECORD_CIPHERTEXT_BYTES)?;
        if let Some(key) = record_memo_key(&entropy, &ciphertext) {
            record_memo_put(key, plaintext);
        }
        Ok(ciphertext)
    }

    /// Unprotect a local edit record for the current Windows user and exact
    /// associated-data binding. Returned plaintext is zeroized on drop.
    pub fn unprotect_local_edit_record(
        &self,
        associated_data: &[u8],
        ciphertext: &[u8],
    ) -> io::Result<Zeroizing<Vec<u8>>> {
        if associated_data.is_empty() || associated_data.len() > 64 * 1024 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Local edit record binding is invalid",
            ));
        }
        let entropy: [u8; 32] = Sha256::digest(associated_data).into();
        let key = record_memo_key(&entropy, ciphertext);
        if let Some(plaintext) = key.as_ref().and_then(record_memo_get) {
            return Ok(plaintext);
        }
        let plaintext = unprotect_bounded(
            ciphertext,
            &entropy,
            MAX_EDIT_RECORD_CIPHERTEXT_BYTES,
            MAX_EDIT_RECORD_PLAINTEXT_BYTES,
        )?;
        if let Some(key) = key {
            record_memo_put(key, &plaintext);
        }
        Ok(plaintext)
    }

    /// Encrypt and atomically replace a session scoped to one profile, server,
    /// and OAuth client identity.
    pub fn save(
        &self,
        profile_scope: Option<&str>,
        server: &str,
        client_id: &str,
        plaintext: &[u8],
    ) -> io::Result<()> {
        validate_identity(profile_scope, server, client_id)?;
        validate_session_size(plaintext.len())?;
        self.ensure_private_root()?;
        let identity = identity_digest(profile_scope, server, client_id);
        let entropy = identity;
        let encrypted = protect(plaintext, &entropy)?;
        if encrypted.len() > MAX_CIPHERTEXT_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Encrypted session exceeds the storage limit",
            ));
        }
        let mut envelope = Vec::with_capacity(ENVELOPE_MAGIC.len() + encrypted.len());
        envelope.extend_from_slice(ENVELOPE_MAGIC);
        envelope.extend_from_slice(&encrypted);
        let destination = self.session_path(&identity);
        secure_existing_file(&destination)?;
        let temporary = self.write_temp(&destination, &envelope)?;
        if destination.exists() {
            reject_reparse_file(&destination)?;
        }
        let from = wide_path(&temporary)?;
        let to = wide_path(&destination)?;
        let moved = unsafe {
            MoveFileExW(
                from.as_ptr(),
                to.as_ptr(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
            )
        };
        if moved == 0 {
            let error = io::Error::last_os_error();
            let _ = remove_exact_file(&temporary);
            return Err(error);
        }
        Ok(())
    }

    /// Load and decrypt one exact identity. The returned plaintext is
    /// zeroized when dropped. Missing files return `Ok(None)`.
    pub fn load(
        &self,
        profile_scope: Option<&str>,
        server: &str,
        client_id: &str,
    ) -> io::Result<Option<Zeroizing<Vec<u8>>>> {
        validate_identity(profile_scope, server, client_id)?;
        if !self.ensure_existing_private_root()? {
            return Ok(None);
        }
        let identity = identity_digest(profile_scope, server, client_id);
        let path = self.session_path(&identity);
        let Some(file) = open_regular_file(&path, GENERIC_READ)? else {
            return Ok(None);
        };
        secure_file_handle(file.as_raw_handle() as HANDLE)?;
        let metadata = file.metadata()?;
        if metadata.len() > (ENVELOPE_MAGIC.len() + MAX_CIPHERTEXT_BYTES) as u64 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Stored session exceeds the secure storage limit",
            ));
        }
        let mut bytes = Zeroizing::new(Vec::with_capacity(metadata.len() as usize));
        file.take((ENVELOPE_MAGIC.len() + MAX_CIPHERTEXT_BYTES + 1) as u64)
            .read_to_end(&mut bytes)?;
        if bytes.len() > ENVELOPE_MAGIC.len() + MAX_CIPHERTEXT_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Stored session exceeds the secure storage limit",
            ));
        }
        if bytes.len() < ENVELOPE_MAGIC.len() || !bytes.starts_with(ENVELOPE_MAGIC) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Stored session format is invalid",
            ));
        }
        let ciphertext = &bytes[ENVELOPE_MAGIC.len()..];
        let plaintext = unprotect(ciphertext, &identity)?;
        if plaintext.is_empty() || plaintext.len() > MAX_SESSION_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Stored session exceeds the secure storage limit",
            ));
        }
        Ok(Some(plaintext))
    }

    /// Remove one exact identity's session. It does not create the store when
    /// no store exists and never follows a reparse point.
    pub fn remove(
        &self,
        profile_scope: Option<&str>,
        server: &str,
        client_id: &str,
    ) -> io::Result<()> {
        validate_identity(profile_scope, server, client_id)?;
        if !self.ensure_existing_private_root()? {
            return Ok(());
        }
        remove_exact_file(&self.session_path(&identity_digest(profile_scope, server, client_id)))
    }

    /// Persist bounded non-secret root configuration beneath the same
    /// current-user-only private directory as protected sessions. The file is
    /// scoped to one exact profile/server/client identity and atomically
    /// replaced; callers remain responsible for validating its contents.
    pub fn save_root_config(
        &self,
        profile_scope: &str,
        server: &str,
        client_id: &str,
        bytes: &[u8],
    ) -> io::Result<()> {
        validate_identity(Some(profile_scope), server, client_id)?;
        if bytes.is_empty() || bytes.len() > MAX_ROOT_CONFIG_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Root configuration exceeds the storage limit",
            ));
        }
        self.ensure_private_root()?;
        let destination =
            self.root_config_path(&identity_digest(Some(profile_scope), server, client_id));
        secure_existing_file(&destination)?;
        let temporary = self.write_temp(&destination, bytes)?;
        if destination.exists() {
            reject_reparse_file(&destination)?;
        }
        let from = wide_path(&temporary)?;
        let to = wide_path(&destination)?;
        let moved = unsafe {
            MoveFileExW(
                from.as_ptr(),
                to.as_ptr(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
            )
        };
        if moved == 0 {
            let error = io::Error::last_os_error();
            let _ = remove_exact_file(&temporary);
            return Err(error);
        }
        Ok(())
    }

    /// Load bounded non-secret root configuration for one exact identity.
    /// Missing configuration returns `Ok(None)` and no directory scan occurs.
    pub fn load_root_config(
        &self,
        profile_scope: &str,
        server: &str,
        client_id: &str,
    ) -> io::Result<Option<Vec<u8>>> {
        validate_identity(Some(profile_scope), server, client_id)?;
        if !self.ensure_existing_private_root()? {
            return Ok(None);
        }
        let path = self.root_config_path(&identity_digest(Some(profile_scope), server, client_id));
        let Some(file) = open_regular_file(&path, GENERIC_READ)? else {
            return Ok(None);
        };
        secure_file_handle(file.as_raw_handle() as HANDLE)?;
        let metadata = file.metadata()?;
        if metadata.len() > MAX_ROOT_CONFIG_BYTES as u64 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Stored root configuration exceeds the storage limit",
            ));
        }
        let mut bytes = Vec::with_capacity(metadata.len() as usize);
        file.take((MAX_ROOT_CONFIG_BYTES + 1) as u64)
            .read_to_end(&mut bytes)?;
        if bytes.len() > MAX_ROOT_CONFIG_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Stored root configuration exceeds the storage limit",
            ));
        }
        Ok(Some(bytes))
    }

    /// Remove root configuration for one exact identity. Logout calls this
    /// only after revoking session-restore authority.
    pub fn remove_root_config(
        &self,
        profile_scope: &str,
        server: &str,
        client_id: &str,
    ) -> io::Result<()> {
        validate_identity(Some(profile_scope), server, client_id)?;
        if !self.ensure_existing_private_root()? {
            return Ok(());
        }
        remove_exact_file(&self.root_config_path(&identity_digest(
            Some(profile_scope),
            server,
            client_id,
        )))
    }

    /// Atomically select one exact saved identity for startup restoration.
    /// Only bounded identity metadata is stored in the pointer; session tokens
    /// remain in the separate DPAPI-protected session blob.
    pub fn set_active_identity(
        &self,
        profile_scope: &str,
        server: &str,
        client_id: &str,
    ) -> io::Result<()> {
        validate_identity(Some(profile_scope), server, client_id)?;
        self.ensure_private_root()?;
        let entropy = active_identity_digest(profile_scope, server, client_id);
        let plaintext = Zeroizing::new(
            serde_json::to_vec(&serde_json::json!({
                "version": 1,
                "profile_scope": profile_scope,
                "server": server,
                "client_id": client_id,
            }))
            .map_err(|_| io::Error::other("Could not encode the active session pointer"))?,
        );
        if plaintext.is_empty() || plaintext.len() > MAX_ACTIVE_POINTER_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Active session pointer exceeds the storage limit",
            ));
        }
        let encrypted = protect(&plaintext, &entropy)?;
        if encrypted.len() > MAX_CIPHERTEXT_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Active session pointer exceeds the storage limit",
            ));
        }
        let mut envelope =
            Vec::with_capacity(ACTIVE_POINTER_MAGIC.len() + entropy.len() + encrypted.len());
        envelope.extend_from_slice(ACTIVE_POINTER_MAGIC);
        envelope.extend_from_slice(&entropy);
        envelope.extend_from_slice(&encrypted);
        let destination = self.active_pointer_path();
        secure_existing_file(&destination)?;
        let temporary = self.write_temp(&destination, &envelope)?;
        if destination.exists() {
            reject_reparse_file(&destination)?;
        }
        let from = wide_path(&temporary)?;
        let to = wide_path(&destination)?;
        let moved = unsafe {
            MoveFileExW(
                from.as_ptr(),
                to.as_ptr(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
            )
        };
        if moved == 0 {
            let error = io::Error::last_os_error();
            let _ = remove_exact_file(&temporary);
            return Err(error);
        }
        Ok(())
    }

    /// Read the one active pointer without scanning the session directory.
    /// A caller must load the exact session blob and validate its identity.
    pub fn active_identity(&self) -> io::Result<Option<(String, String, String)>> {
        if !self.ensure_existing_private_root()? {
            return Ok(None);
        }
        let path = self.active_pointer_path();
        let Some(file) = open_regular_file(&path, GENERIC_READ)? else {
            return Ok(None);
        };
        secure_file_handle(file.as_raw_handle() as HANDLE)?;
        let max_file_len = ACTIVE_POINTER_MAGIC.len() + 32 + MAX_CIPHERTEXT_BYTES;
        let metadata = file.metadata()?;
        if metadata.len() > max_file_len as u64 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Active session pointer exceeds the storage limit",
            ));
        }
        let mut envelope = Zeroizing::new(Vec::with_capacity(metadata.len() as usize));
        file.take(max_file_len as u64 + 1)
            .read_to_end(&mut envelope)?;
        if envelope.len() > max_file_len
            || envelope.len() < ACTIVE_POINTER_MAGIC.len() + 32
            || !envelope.starts_with(ACTIVE_POINTER_MAGIC)
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Active session pointer format is invalid",
            ));
        }
        let digest_start = ACTIVE_POINTER_MAGIC.len();
        let ciphertext_start = digest_start + 32;
        let digest: [u8; 32] = envelope[digest_start..ciphertext_start]
            .try_into()
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "Invalid pointer digest"))?;
        let plaintext = unprotect(&envelope[ciphertext_start..], &digest)?;
        if plaintext.len() > MAX_ACTIVE_POINTER_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Active session pointer exceeds the storage limit",
            ));
        }
        let value: serde_json::Value = serde_json::from_slice(&plaintext).map_err(|_| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                "Active session pointer is invalid",
            )
        })?;
        let Some(object) = value.as_object() else {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Active session pointer is invalid",
            ));
        };
        if object.len() != 4 || value["version"].as_u64() != Some(1) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Active session pointer version is unsupported",
            ));
        }
        let profile_scope = value["profile_scope"].as_str().ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                "Active session pointer is invalid",
            )
        })?;
        let server = value["server"].as_str().ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                "Active session pointer is invalid",
            )
        })?;
        let client_id = value["client_id"].as_str().ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                "Active session pointer is invalid",
            )
        })?;
        validate_identity(Some(profile_scope), server, client_id)?;
        if active_identity_digest(profile_scope, server, client_id) != digest {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Active session pointer identity does not match",
            ));
        }
        Ok(Some((
            profile_scope.to_owned(),
            server.to_owned(),
            client_id.to_owned(),
        )))
    }

    /// Revoke startup restoration authority. Idempotent when no pointer exists.
    pub fn clear_active_identity(&self) -> io::Result<()> {
        if !self.ensure_existing_private_root()? {
            return Ok(());
        }
        remove_exact_file(&self.active_pointer_path())
    }

    fn ensure_private_root(&self) -> io::Result<()> {
        if let Some(directory) = &self.base_directory {
            directory.verify_path()?;
        }
        if let Some(directory) = &self.profile_directory {
            return directory.verify_path();
        }
        if self.base_directory.is_some() {
            return Ok(());
        }
        let sid = super::win32::current_user_sid_for_storage()?;
        let sddl = wide(&format!("D:P(A;;FA;;;{sid})"));
        let descriptor = security_descriptor(&sddl)?;
        for directory in [&self.root.parent().unwrap().to_path_buf(), &self.root] {
            let path = wide_path(directory)?;
            let created = unsafe { CreateDirectoryW(path.as_ptr(), &descriptor.attributes()) };
            if created == 0 {
                let error = io::Error::last_os_error();
                if error.raw_os_error() != Some(ERROR_ALREADY_EXISTS as i32) {
                    return Err(error);
                }
            }
            let handle = open_directory(directory)?;
            secure_handle_dacl(handle.as_raw_handle() as HANDLE, descriptor.dacl)?;
        }
        Ok(())
    }

    fn ensure_existing_private_root(&self) -> io::Result<bool> {
        if let Some(directory) = &self.base_directory {
            directory.verify_path()?;
        }
        if let Some(directory) = &self.profile_directory {
            directory.verify_path()?;
            return Ok(true);
        }
        if self.base_directory.is_some() {
            return Ok(true);
        }
        let sid = super::win32::current_user_sid_for_storage()?;
        let sddl = wide(&format!("D:P(A;;FA;;;{sid})"));
        let descriptor = security_descriptor(&sddl)?;
        for directory in [&self.root.parent().unwrap().to_path_buf(), &self.root] {
            let handle = match open_directory(directory) {
                Ok(handle) => handle,
                Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
                Err(error) => return Err(error),
            };
            secure_handle_dacl(handle.as_raw_handle() as HANDLE, descriptor.dacl)?;
        }
        Ok(true)
    }

    fn session_path(&self, identity: &[u8; 32]) -> PathBuf {
        self.root.join(format!("{}.session", hex(identity)))
    }

    fn root_config_path(&self, identity: &[u8; 32]) -> PathBuf {
        self.root.join(format!("{}.root-config", hex(identity)))
    }

    fn active_pointer_path(&self) -> PathBuf {
        self.root.join("active-session.pointer")
    }

    fn write_temp(&self, destination: &Path, data: &[u8]) -> io::Result<PathBuf> {
        let sid = super::win32::current_user_sid_for_storage()?;
        let sddl = wide(&format!("D:P(A;;FA;;;{sid})"));
        let descriptor = security_descriptor(&sddl)?;
        for _ in 0..16 {
            let sequence = TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed);
            let name = format!(".session-{}-{sequence}.tmp", std::process::id());
            let path = destination.with_file_name(name);
            let path_wide = wide_path(&path)?;
            let raw = unsafe {
                CreateFileW(
                    path_wide.as_ptr(),
                    GENERIC_WRITE,
                    0,
                    &descriptor.attributes(),
                    CREATE_NEW,
                    FILE_FLAG_WRITE_THROUGH | FILE_FLAG_OPEN_REPARSE_POINT,
                    std::ptr::null_mut(),
                )
            };
            if raw == INVALID_HANDLE_VALUE {
                let error = io::Error::last_os_error();
                if error.kind() == io::ErrorKind::AlreadyExists {
                    continue;
                }
                return Err(error);
            }
            let mut file = unsafe { File::from_raw_handle(raw as RawHandle) };
            if let Err(error) = file.write_all(data).and_then(|()| file.sync_all()) {
                drop(file);
                let _ = remove_exact_file(&path);
                return Err(error);
            }
            return Ok(path);
        }
        Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            "Could not allocate a private temporary session file",
        ))
    }
}

fn desktop_session_root_path() -> io::Result<PathBuf> {
    let local = env::var_os("LOCALAPPDATA")
        .filter(|value| !value.is_empty())
        .ok_or_else(|| io::Error::other("Current user's local application data is unavailable"))?;
    let local = PathBuf::from(local);
    if !local.is_absolute() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Current user's local application data must be absolute",
        ));
    }
    // Normalize only the existing trusted base. Keep a local disk path in
    // the public representation: private cache APIs deliberately reject
    // device/verbatim prefixes. Native calls encode extended paths below,
    // without changing this policy or canonicalizing untrusted children.
    let local = std::fs::canonicalize(local)?;
    let local = match local.components().next() {
        Some(std::path::Component::Prefix(prefix))
            if matches!(prefix.kind(), std::path::Prefix::VerbatimDisk(_)) =>
        {
            let units = local.as_os_str().encode_wide().collect::<Vec<_>>();
            PathBuf::from(std::ffi::OsString::from_wide(&units[4..]))
        }
        _ => local,
    };
    if !local.is_dir() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Current user's local application data must be a directory",
        ));
    }
    Ok(local.join("Raiun").join("sessions"))
}

fn move_through(from: &Path, to: &Path, replace: bool) -> io::Result<()> {
    let from = wide_path(from)?;
    let to = wide_path(to)?;
    let flags = MOVEFILE_WRITE_THROUGH
        | if replace {
            MOVEFILE_REPLACE_EXISTING
        } else {
            0
        };
    // SAFETY: the path buffers are NUL-terminated and retained for the call.
    // Callers hold the verified private parent and serialize sibling renames.
    if unsafe { MoveFileExW(from.as_ptr(), to.as_ptr(), flags) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

struct SecurityDescriptor {
    raw: *mut c_void,
    dacl: *mut windows_sys::Win32::Security::ACL,
}

impl SecurityDescriptor {
    fn attributes(&self) -> SECURITY_ATTRIBUTES {
        SECURITY_ATTRIBUTES {
            nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: self.raw,
            bInheritHandle: 0,
        }
    }
}

impl Drop for SecurityDescriptor {
    fn drop(&mut self) {
        unsafe { LocalFree(self.raw) };
    }
}

fn security_descriptor(sddl: &[u16]) -> io::Result<SecurityDescriptor> {
    let mut raw = std::ptr::null_mut();
    let ok = unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl.as_ptr(),
            SDDL_REVISION_1,
            &mut raw,
            std::ptr::null_mut(),
        )
    };
    if ok == 0 || raw.is_null() {
        return Err(io::Error::last_os_error());
    }
    let mut present = 0;
    let mut defaulted = 0;
    let mut dacl = std::ptr::null_mut();
    let ok = unsafe { GetSecurityDescriptorDacl(raw, &mut present, &mut dacl, &mut defaulted) };
    if ok == 0 || present == 0 || dacl.is_null() {
        unsafe { LocalFree(raw) };
        return Err(io::Error::other(
            "Could not create the private session-store access list",
        ));
    }
    Ok(SecurityDescriptor { raw, dacl })
}

fn secure_handle_dacl(
    handle: HANDLE,
    dacl: *mut windows_sys::Win32::Security::ACL,
) -> io::Result<()> {
    let result = unsafe {
        SetSecurityInfo(
            handle,
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            dacl,
            std::ptr::null_mut(),
        )
    };
    if result != 0 {
        return Err(io::Error::from_raw_os_error(result as i32));
    }
    Ok(())
}

/// True only when the handle's DACL is protected, explicit and holds the same
/// single entry, byte for byte, as `expected`. Every query failure is false.
fn handle_has_exact_dacl(
    handle: HANDLE,
    expected: *const windows_sys::Win32::Security::ACL,
) -> bool {
    let mut dacl = std::ptr::null_mut();
    let mut raw = std::ptr::null_mut();
    // SAFETY: the caller owns the live handle; both outputs outlive the call.
    let status = unsafe {
        GetSecurityInfo(
            handle,
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            &mut dacl,
            std::ptr::null_mut(),
            &mut raw,
        )
    };
    if status != 0 || raw.is_null() {
        return false;
    }
    let actual = SecurityDescriptor { raw, dacl };
    let (mut control, mut revision) = (0, 0);
    // SAFETY: `actual` owns the returned descriptor until the end of scope.
    if actual.dacl.is_null()
        || unsafe { GetSecurityDescriptorControl(actual.raw, &mut control, &mut revision) } == 0
        || control & SE_DACL_PROTECTED == 0
        || control & SE_DACL_DEFAULTED != 0
    {
        return false;
    }
    match (single_ace(actual.dacl), single_ace(expected)) {
        (Some(actual), Some(expected)) => actual == expected,
        _ => false,
    }
}

/// The complete bytes of an ACL's only entry.
fn single_ace<'a>(acl: *const windows_sys::Win32::Security::ACL) -> Option<&'a [u8]> {
    // SAFETY: callers pass a non-null ACL from a live system-built descriptor
    // and drop the slice before it. GetAce returns an entry inside that ACL,
    // whose header states its complete length.
    unsafe {
        if (*acl).AceCount != 1 {
            return None;
        }
        let mut ace = std::ptr::null_mut();
        if GetAce(acl, 0, &mut ace) == 0 || ace.is_null() {
            return None;
        }
        let length = usize::from((*ace.cast::<ACE_HEADER>()).AceSize);
        Some(std::slice::from_raw_parts(ace.cast::<u8>(), length))
    }
}

fn secure_file_handle(handle: HANDLE) -> io::Result<()> {
    let sid = super::win32::current_user_sid_for_storage()?;
    let descriptor = security_descriptor(&wide(&format!("D:P(A;;FA;;;{sid})")))?;
    secure_handle_dacl(handle, descriptor.dacl)
}

fn secure_existing_file(path: &Path) -> io::Result<()> {
    if let Some(file) = open_regular_file(path, GENERIC_READ)? {
        secure_file_handle(file.as_raw_handle() as HANDLE)?;
    }
    Ok(())
}

fn open_directory(path: &Path) -> io::Result<OwnedHandle> {
    let path_wide = wide_path(path)?;
    let raw = unsafe {
        CreateFileW(
            path_wide.as_ptr(),
            GENERIC_READ | GENERIC_WRITE | WRITE_DAC_ACCESS,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            std::ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
            std::ptr::null_mut(),
        )
    };
    if raw == INVALID_HANDLE_VALUE {
        return Err(io::Error::last_os_error());
    }
    let handle = unsafe { OwnedHandle::from_raw_handle(raw as RawHandle) };
    let info = file_info(handle.as_raw_handle() as HANDLE)?;
    if info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0
        || info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY == 0
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "Session-store directory is not a private regular directory",
        ));
    }
    Ok(handle)
}

fn open_regular_file(path: &Path, access: u32) -> io::Result<Option<File>> {
    let path_wide = wide_path(path)?;
    let raw = unsafe {
        CreateFileW(
            path_wide.as_ptr(),
            access | WRITE_DAC_ACCESS,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            std::ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_OPEN_REPARSE_POINT,
            std::ptr::null_mut(),
        )
    };
    if raw == INVALID_HANDLE_VALUE {
        let error = io::Error::last_os_error();
        if error.kind() == io::ErrorKind::NotFound {
            return Ok(None);
        }
        return Err(error);
    }
    let handle = unsafe { OwnedHandle::from_raw_handle(raw as RawHandle) };
    let info = file_info(handle.as_raw_handle() as HANDLE)?;
    if info.dwFileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY) != 0 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "Session entry is not a regular file",
        ));
    }
    let raw = std::os::windows::io::IntoRawHandle::into_raw_handle(handle);
    Ok(Some(unsafe { File::from_raw_handle(raw) }))
}

fn file_info(handle: HANDLE) -> io::Result<BY_HANDLE_FILE_INFORMATION> {
    let mut info = unsafe { std::mem::zeroed() };
    let ok = unsafe { GetFileInformationByHandle(handle, &mut info) };
    if ok == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(info)
}

fn reject_reparse_file(path: &Path) -> io::Result<()> {
    if let Some(file) = open_regular_file(path, GENERIC_READ)? {
        drop(file);
        Ok(())
    } else {
        Ok(())
    }
}

fn remove_exact_file(path: &Path) -> io::Result<()> {
    let Some(file) = open_regular_file(path, GENERIC_READ)? else {
        return Ok(());
    };
    secure_file_handle(file.as_raw_handle() as HANDLE)?;
    drop(file);
    let path_wide = wide_path(path)?;
    let deleted = unsafe { DeleteFileW(path_wide.as_ptr()) };
    if deleted == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

const VAULT_DOCUMENT_MAX_PLAIN: usize = 1024 * 1024;
const VAULT_DOCUMENT_MAX_CIPHER: usize = VAULT_DOCUMENT_MAX_PLAIN + 64 * 1024;
const VAULT_CREDENTIALS_ENVELOPE: &[u8] = b"RAIUN-VAULT-CREDENTIALS-DPAPI\0\x01";
#[derive(Clone, Copy)]
enum VaultDocumentKind {
    Credentials,
    Custody,
    ExistingEditCapture,
    CompletedHistorySegment,
}
impl VaultDocumentKind {
    fn directory(self) -> &'static str {
        match self {
            Self::Credentials => "vault-credentials",
            Self::Custody => "vault-custody",
            Self::ExistingEditCapture => "vault-existing-edit-captures",
            Self::CompletedHistorySegment => "vault-completed-history-segments",
        }
    }
    fn file_name(self) -> &'static str {
        match self {
            Self::Credentials => "credentials.bin",
            Self::Custody => "custody.bin",
            Self::ExistingEditCapture => "existing-edit-capture.bin",
            Self::CompletedHistorySegment => "completed-history-segment.bin",
        }
    }
    fn lock_name(self) -> &'static str {
        match self {
            Self::Credentials => "credentials.lock",
            Self::Custody => "custody.lock",
            Self::ExistingEditCapture => "existing-edit-capture.lock",
            Self::CompletedHistorySegment => "completed-history-segment.lock",
        }
    }
    fn envelope(self) -> &'static [u8] {
        match self {
            Self::Credentials => VAULT_CREDENTIALS_ENVELOPE,
            Self::Custody => b"RAIUN-VAULT-CUSTODY-DPAPI\0\x01",
            Self::ExistingEditCapture => b"RAIUN-VAULT-EXISTING-EDIT-CAPTURE-DPAPI\0\x01",
            Self::CompletedHistorySegment => b"RAIUN-VAULT-COMPLETED-HISTORY-SEGMENT-DPAPI\0\x01",
        }
    }
    fn digest(self, scope: &[u8]) -> io::Result<[u8; 32]> {
        match self {
            Self::Credentials => vault_credentials_digest(
                std::str::from_utf8(scope)
                    .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "Invalid profile"))?,
            ),
            Self::Custody => {
                if scope.is_empty() || scope.len() > 32 * 1024 {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidInput,
                        "Invalid custody scope",
                    ));
                }
                let mut hash = Sha256::new();
                hash.update(b"raiun-vault-custody-dpapi-v1\0");
                hash.update(scope);
                Ok(hash.finalize().into())
            }
            Self::ExistingEditCapture => {
                if scope.is_empty() || scope.len() > 32 * 1024 {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidInput,
                        "Invalid existing-edit capture scope",
                    ));
                }
                let mut hash = Sha256::new();
                hash.update(b"raiun-vault-existing-edit-capture-dpapi-v1\0");
                hash.update(scope);
                Ok(hash.finalize().into())
            }
            Self::CompletedHistorySegment => {
                if scope.is_empty() || scope.len() > 64 * 1024 {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidInput,
                        "Invalid completed-history segment binding",
                    ));
                }
                let mut hash = Sha256::new();
                hash.update(b"raiun-vault-completed-history-segment-dpapi-v1\0");
                hash.update(scope);
                Ok(hash.finalize().into())
            }
        }
    }
}

fn vault_credentials_digest(profile: &str) -> io::Result<[u8; 32]> {
    if profile != "default"
        && !(profile.len() == 40
            && profile.starts_with("profile-")
            && profile[8..]
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)))
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Invalid vault credential profile",
        ));
    }
    let mut hash = Sha256::new();
    hash.update(b"raiun-vault-credentials-dpapi-v1\0");
    hash.update(profile.as_bytes());
    Ok(hash.finalize().into())
}
fn read_vault_document(
    directory: &Arc<crate::PrivateDirectory>,
    kind: VaultDocumentKind,
    digest: &[u8; 32],
) -> io::Result<Option<Zeroizing<Vec<u8>>>> {
    let mut reader =
        match directory.open_owned_immutable_file(std::ffi::OsStr::new(kind.file_name())) {
            Ok(v) => v,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(e),
        };
    let max = kind.envelope().len() + VAULT_DOCUMENT_MAX_CIPHER;
    if reader.metadata()?.len() > max as u64 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "Protected protected vault documents exceed limit",
        ));
    }
    // This buffer contains ciphertext only; plaintext is returned zeroized by DPAPI helper.
    let mut envelope = Vec::new();
    reader
        .by_ref()
        .take((max + 1) as u64)
        .read_to_end(&mut envelope)?;
    reader.verify()?;
    directory.verify_path()?;
    if envelope.len() > max {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "Protected protected vault documents exceed limit",
        ));
    }
    let ciphertext = envelope.strip_prefix(kind.envelope()).ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidData,
            "Invalid protected vault document envelope",
        )
    })?;
    let plaintext = unprotect_bounded(
        ciphertext,
        digest,
        VAULT_DOCUMENT_MAX_CIPHER,
        VAULT_DOCUMENT_MAX_PLAIN,
    )?;
    Ok(Some(plaintext))
}

#[derive(Clone, Copy)]
enum PreferenceKind {
    Bandwidth,
    Proxy,
}
impl PreferenceKind {
    fn directory(self) -> &'static str {
        match self {
            Self::Bandwidth => "bandwidth",
            Self::Proxy => "network-proxy",
        }
    }
    fn domain(self) -> &'static [u8] {
        match self {
            Self::Bandwidth => b"raiun-bandwidth-preferences-v1\0",
            Self::Proxy => b"raiun-network-proxy-preferences-v1\0",
        }
    }
    fn envelope(self) -> &'static [u8] {
        match self {
            Self::Bandwidth => b"RAIUN-BANDWIDTH\0\x01",
            Self::Proxy => b"RAIUN-PROXY\0\x01",
        }
    }
}
fn preferences_digest(kind: PreferenceKind, scope: &[u8]) -> io::Result<[u8; 32]> {
    if scope.is_empty() || scope.len() > 16 * 1024 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Invalid bandwidth scope",
        ));
    }
    let mut hash = Sha256::new();
    hash.update(kind.domain());
    hash.update(scope);
    Ok(hash.finalize().into())
}
fn read_preferences(
    directory: &Arc<crate::PrivateDirectory>,
    kind: PreferenceKind,
    digest: &[u8; 32],
) -> io::Result<Option<Vec<u8>>> {
    let mut reader =
        match directory.open_owned_immutable_file(std::ffi::OsStr::new("preferences.bin")) {
            Ok(reader) => reader,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(error),
        };
    if reader.metadata()?.len() > 65_600 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "Protected bandwidth preferences exceed limit",
        ));
    }
    let mut envelope = Vec::new();
    reader.by_ref().take(65_601).read_to_end(&mut envelope)?;
    reader.verify()?;
    directory.verify_path()?;
    let ciphertext = envelope.strip_prefix(kind.envelope()).ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidData,
            "Invalid bandwidth preferences envelope",
        )
    })?;
    if ciphertext.is_empty() || ciphertext.len() > 64 * 1024 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "Invalid bandwidth preferences envelope",
        ));
    }
    let plaintext = unprotect(ciphertext, digest)?;
    if plaintext.is_empty() || plaintext.len() > 16 * 1024 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "Invalid bandwidth preferences size",
        ));
    }
    Ok(Some(plaintext.to_vec()))
}

/// Diagnostic only: DPAPI call counts, input bytes and time, split by the
/// Cloud Files owner thread and every other thread. Records no data or keys.
static DPAPI_COSTS: [[std::sync::atomic::AtomicU64; 4]; 4] =
    [const { [const { std::sync::atomic::AtomicU64::new(0) }; 4] }; 4];

fn record_dpapi(unprotect: bool, bytes: usize, started: std::time::Instant) {
    use std::sync::atomic::Ordering::Relaxed;
    let owner = std::thread::current().name() == Some("raiun-windows-cloud-files");
    let slot = &DPAPI_COSTS[usize::from(unprotect) * 2 + usize::from(!owner)];
    let us = u64::try_from(started.elapsed().as_micros()).unwrap_or(u64::MAX);
    slot[0].fetch_add(1, Relaxed);
    slot[1].fetch_add(u64::try_from(bytes).unwrap_or(u64::MAX), Relaxed);
    slot[2].fetch_add(us, Relaxed);
    slot[3].fetch_max(us, Relaxed);
}

/// Unprotects answered from the record memo (count and plaintext bytes).
static RECORD_MEMO_HITS: [std::sync::atomic::AtomicU64; 2] =
    [const { std::sync::atomic::AtomicU64::new(0) }; 2];

/// Only small metadata records are memoized; body chunks are never kept.
const RECORD_MEMO_MAX_CIPHERTEXT: usize = 32 * 1024;
const RECORD_MEMO_MAX_BYTES: usize = 8 * 1024 * 1024;
const RECORD_MEMO_MAX_ENTRIES: usize = 4096;

/// Process-local memo of small local edit records this process protected or
/// unprotected. DPAPI is deterministic for a given (ciphertext, entropy), so
/// the key is a digest of exactly those inputs: a hit returns exactly what
/// `CryptUnprotectData` would return for the same bytes, and any changed,
/// moved or foreign ciphertext misses and goes to DPAPI. It changes no
/// stored format, binding or failure rule. Plaintext is zeroized on eviction.
struct RecordMemo {
    entries: std::collections::HashMap<[u8; 32], Zeroizing<Vec<u8>>>,
    order: std::collections::VecDeque<[u8; 32]>,
    bytes: usize,
}

static RECORD_MEMO: std::sync::Mutex<Option<RecordMemo>> = std::sync::Mutex::new(None);

fn record_memo_key(entropy: &[u8; 32], ciphertext: &[u8]) -> Option<[u8; 32]> {
    if ciphertext.is_empty() || ciphertext.len() > RECORD_MEMO_MAX_CIPHERTEXT {
        return None;
    }
    let mut digest = Sha256::new();
    digest.update(b"raiun-local-edit-record-memo-v1");
    digest.update(entropy);
    digest.update((ciphertext.len() as u64).to_le_bytes());
    digest.update(ciphertext);
    Some(digest.finalize().into())
}

fn record_memo_get(key: &[u8; 32]) -> Option<Zeroizing<Vec<u8>>> {
    use std::sync::atomic::Ordering::Relaxed;
    let memo = RECORD_MEMO.lock().ok()?;
    let plaintext = memo.as_ref()?.entries.get(key)?;
    RECORD_MEMO_HITS[0].fetch_add(1, Relaxed);
    RECORD_MEMO_HITS[1].fetch_add(plaintext.len() as u64, Relaxed);
    Some(Zeroizing::new(plaintext.to_vec()))
}

fn record_memo_put(key: [u8; 32], plaintext: &[u8]) {
    if plaintext.is_empty() || plaintext.len() > RECORD_MEMO_MAX_CIPHERTEXT {
        return;
    }
    let Ok(mut memo) = RECORD_MEMO.lock() else {
        return;
    };
    let memo = memo.get_or_insert_with(|| RecordMemo {
        entries: std::collections::HashMap::new(),
        order: std::collections::VecDeque::new(),
        bytes: 0,
    });
    if memo.entries.contains_key(&key) {
        return;
    }
    memo.entries.insert(key, Zeroizing::new(plaintext.to_vec()));
    memo.order.push_back(key);
    memo.bytes += plaintext.len();
    while memo.bytes > RECORD_MEMO_MAX_BYTES || memo.entries.len() > RECORD_MEMO_MAX_ENTRIES {
        let Some(oldest) = memo.order.pop_front() else {
            break;
        };
        if let Some(evicted) = memo.entries.remove(&oldest) {
            memo.bytes -= evicted.len();
        }
    }
}

/// `(label, calls, input_bytes, total_us, max_us)` for DPAPI protect and
/// unprotect on the owner thread and on other threads, then unprotects
/// answered by the record memo. Diagnostic only.
pub fn dpapi_costs() -> [(&'static str, u64, u64, u64, u64); 5] {
    use std::sync::atomic::Ordering::Relaxed;
    let labels = [
        "dpapi_protect_owner",
        "dpapi_protect_other",
        "dpapi_unprotect_owner",
        "dpapi_unprotect_other",
    ];
    std::array::from_fn(|index| {
        if index == 4 {
            return (
                "dpapi_unprotect_memo_hit",
                RECORD_MEMO_HITS[0].load(Relaxed),
                RECORD_MEMO_HITS[1].load(Relaxed),
                0,
                0,
            );
        }
        let slot = &DPAPI_COSTS[index];
        (
            labels[index],
            slot[0].load(Relaxed),
            slot[1].load(Relaxed),
            slot[2].load(Relaxed),
            slot[3].load(Relaxed),
        )
    })
}

fn protect(plaintext: &[u8], entropy: &[u8; 32]) -> io::Result<Vec<u8>> {
    protect_bounded(plaintext, entropy, MAX_CIPHERTEXT_BYTES)
}

fn protect_bounded(
    plaintext: &[u8],
    entropy: &[u8; 32],
    max_ciphertext_bytes: usize,
) -> io::Result<Vec<u8>> {
    if plaintext.is_empty() || plaintext.len() > u32::MAX as usize {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Protected data exceeds the secure storage limit",
        ));
    }
    let input = CRYPT_INTEGER_BLOB {
        cbData: plaintext.len() as u32,
        pbData: plaintext.as_ptr() as *mut u8,
    };
    let optional_entropy = CRYPT_INTEGER_BLOB {
        cbData: entropy.len() as u32,
        pbData: entropy.as_ptr() as *mut u8,
    };
    let mut output = unsafe { std::mem::zeroed::<CRYPT_INTEGER_BLOB>() };
    let started = std::time::Instant::now();
    let ok = unsafe {
        CryptProtectData(
            &input,
            std::ptr::null(),
            &optional_entropy,
            std::ptr::null_mut(),
            std::ptr::null(),
            CRYPTPROTECT_UI_FORBIDDEN,
            &mut output,
        )
    };
    record_dpapi(false, plaintext.len(), started);
    if ok == 0
        || output.pbData.is_null()
        || output.cbData == 0
        || output.cbData as usize > max_ciphertext_bytes
    {
        if !output.pbData.is_null() {
            unsafe {
                if ok != 0 && output.cbData > 0 {
                    zeroize::Zeroize::zeroize(std::slice::from_raw_parts_mut(
                        output.pbData,
                        output.cbData as usize,
                    ));
                }
                LocalFree(output.pbData.cast());
            }
        }
        return Err(io::Error::last_os_error());
    }
    let result =
        unsafe { std::slice::from_raw_parts(output.pbData, output.cbData as usize) }.to_vec();
    unsafe {
        LocalFree(output.pbData.cast());
    }
    Ok(result)
}

fn unprotect(ciphertext: &[u8], entropy: &[u8; 32]) -> io::Result<Zeroizing<Vec<u8>>> {
    validate_ciphertext_size(ciphertext.len())?;
    unprotect_bounded(ciphertext, entropy, MAX_CIPHERTEXT_BYTES, MAX_SESSION_BYTES)
}

fn unprotect_bounded(
    ciphertext: &[u8],
    entropy: &[u8; 32],
    max_ciphertext_bytes: usize,
    max_plaintext_bytes: usize,
) -> io::Result<Zeroizing<Vec<u8>>> {
    if ciphertext.is_empty()
        || ciphertext.len() > max_ciphertext_bytes
        || ciphertext.len() > u32::MAX as usize
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "Protected data exceeds the secure storage limit",
        ));
    }
    let input = CRYPT_INTEGER_BLOB {
        cbData: ciphertext.len() as u32,
        pbData: ciphertext.as_ptr() as *mut u8,
    };
    let optional_entropy = CRYPT_INTEGER_BLOB {
        cbData: entropy.len() as u32,
        pbData: entropy.as_ptr() as *mut u8,
    };
    let mut output = unsafe { std::mem::zeroed::<CRYPT_INTEGER_BLOB>() };
    let started = std::time::Instant::now();
    let ok = unsafe {
        CryptUnprotectData(
            &input,
            std::ptr::null_mut(),
            &optional_entropy,
            std::ptr::null_mut(),
            std::ptr::null(),
            CRYPTPROTECT_UI_FORBIDDEN,
            &mut output,
        )
    };
    record_dpapi(true, ciphertext.len(), started);
    if ok == 0
        || output.pbData.is_null()
        || output.cbData == 0
        || output.cbData as usize > max_plaintext_bytes
    {
        if !output.pbData.is_null() {
            unsafe {
                if ok != 0 && output.cbData > 0 {
                    zeroize::Zeroize::zeroize(std::slice::from_raw_parts_mut(
                        output.pbData,
                        output.cbData as usize,
                    ));
                }
                LocalFree(output.pbData.cast());
            }
        }
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "Stored session could not be decrypted for this user",
        ));
    }
    let plaintext = Zeroizing::new(
        unsafe { std::slice::from_raw_parts(output.pbData, output.cbData as usize) }.to_vec(),
    );
    unsafe {
        zeroize::Zeroize::zeroize(std::slice::from_raw_parts_mut(
            output.pbData,
            output.cbData as usize,
        ));
        LocalFree(output.pbData.cast());
    }
    Ok(plaintext)
}

fn validate_session_size(size: usize) -> io::Result<()> {
    if size == 0 || size > MAX_SESSION_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Session exceeds the secure storage limit",
        ));
    }
    Ok(())
}

fn validate_ciphertext_size(size: usize) -> io::Result<()> {
    if size == 0 || size > MAX_CIPHERTEXT_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "Stored session exceeds the secure storage limit",
        ));
    }
    Ok(())
}

fn validate_identity(profile_scope: Option<&str>, server: &str, client_id: &str) -> io::Result<()> {
    let parts = [profile_scope.unwrap_or(""), server, client_id];
    if profile_scope == Some("")
        || server.is_empty()
        || client_id.is_empty()
        || parts
            .iter()
            .any(|part| part.len() > 4096 || part.chars().any(char::is_control))
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Session identity is invalid",
        ));
    }
    Ok(())
}

fn identity_digest(profile_scope: Option<&str>, server: &str, client_id: &str) -> [u8; 32] {
    let mut digest = Sha256::new();
    digest.update(b"raiun-session-store-v1");
    for part in [profile_scope.unwrap_or(""), server, client_id] {
        digest.update((part.len() as u64).to_be_bytes());
        digest.update(part.as_bytes());
    }
    digest.finalize().into()
}

fn active_identity_digest(profile_scope: &str, server: &str, client_id: &str) -> [u8; 32] {
    let mut digest = Sha256::new();
    digest.update(b"raiun-active-session-pointer-v1");
    for part in [profile_scope, server, client_id] {
        digest.update((part.len() as u64).to_be_bytes());
        digest.update(part.as_bytes());
    }
    digest.finalize().into()
}

fn hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut output = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        output.push(HEX[(byte >> 4) as usize] as char);
        output.push(HEX[(byte & 0x0f) as usize] as char);
    }
    output
}

fn wide(value: &str) -> Vec<u16> {
    value.encode_utf16().chain(Some(0)).collect()
}

fn wide_path(path: &Path) -> io::Result<Vec<u16>> {
    super::private_directory::wide_extended_path(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recovery_protection_preserves_explicit_private_root_policy() {
        let root = std::env::temp_dir().join(format!(
            "raiun-admitted-recovery-policy-{}-{}",
            std::process::id(),
            TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir(&root).unwrap();
        let parent = crate::PinnedDirectory::open(&root).unwrap();
        let private = crate::PrivateDirectory::create_or_open_under(
            &parent,
            std::ffi::OsStr::new("sessions"),
        )
        .unwrap();
        let base = DpapiSessionStore::from_existing_private_directory(Arc::new(private)).unwrap();
        assert!(base.for_profile("default").is_err());
        assert!(
            base.for_profile("profile-11111111111111111111111111111111")
                .is_err()
        );
        assert!(base.profile_registry_directory().is_err());
        for _ in 0..2 {
            base.protect_local_edit_directory(&base.root).unwrap();
            base.ensure_private_root().unwrap();
            crate::PrivateDirectory::open_under(&parent, base.root.file_name().unwrap())
                .expect("recovery must preserve admitted inheritable private ACLs");
        }
        // Alter only this synthetic root; an admitted store must refuse the
        // changed policy rather than silently applying legacy root repair.
        let sid = super::super::win32::current_user_sid_for_storage().unwrap();
        let descriptor = security_descriptor(&wide(&format!("D:P(A;;FA;;;{sid})"))).unwrap();
        let handle = open_directory(&base.root).unwrap();
        secure_handle_dacl(handle.as_raw_handle() as HANDLE, descriptor.dacl).unwrap();
        drop(handle);
        assert!(base.protect_local_edit_directory(&base.root).is_err());
        assert!(base.ensure_private_root().is_err());
        let base_path = base.root.clone();
        drop(base);
        drop(parent);
        std::fs::remove_dir(base_path).unwrap();
        std::fs::remove_dir(root).unwrap();
    }

    #[test]
    fn local_edit_protection_skips_only_an_exact_dacl_and_repairs_any_other() {
        let root = std::env::temp_dir().join(format!(
            "raiun-exact-local-edit-dacl-{}-{}",
            std::process::id(),
            TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed)
        ));
        let store = DpapiSessionStore {
            root: root.clone(),
            base_directory: None,
            profile_directory: None,
        };
        let child = root.join("journal");
        std::fs::create_dir_all(&child).unwrap();
        let sid = super::super::win32::current_user_sid_for_storage().unwrap();
        let required = security_descriptor(&wide(&format!("D:P(A;;FA;;;{sid})"))).unwrap();
        let exact = || {
            let handle = open_directory(&child).unwrap();
            handle_has_exact_dacl(handle.as_raw_handle() as HANDLE, required.dacl)
        };
        // A new directory only has inherited entries.
        assert!(!exact());
        store.protect_local_edit_directory(&child).unwrap();
        assert!(exact());
        store.protect_local_edit_directory(&child).unwrap();
        assert!(exact());
        for other in [
            format!("D:P(A;;FA;;;{sid})(A;;FR;;;WD)"),
            format!("D:P(A;OICI;FA;;;{sid})"),
            format!("D:P(A;;FRFWWDRC;;;{sid})"),
            "D:P(A;;FA;;;WD)".into(),
        ] {
            let descriptor = security_descriptor(&wide(&other)).unwrap();
            let handle = open_directory(&child).unwrap();
            secure_handle_dacl(handle.as_raw_handle() as HANDLE, descriptor.dacl).unwrap();
            drop(handle);
            assert!(!exact(), "{other}");
            store.protect_local_edit_directory(&child).unwrap();
            assert!(exact(), "{other}");
        }
        // The same entry without protection can still inherit, so it is not exact.
        let handle = open_directory(&child).unwrap();
        let status = unsafe {
            SetSecurityInfo(
                handle.as_raw_handle() as HANDLE,
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION
                    | windows_sys::Win32::Security::UNPROTECTED_DACL_SECURITY_INFORMATION,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                required.dacl,
                std::ptr::null_mut(),
            )
        };
        assert_eq!(status, 0);
        drop(handle);
        assert!(!exact());
        store.protect_local_edit_directory(&child).unwrap();
        assert!(exact());
        std::fs::remove_dir(&child).unwrap();
        std::fs::remove_dir(&root).unwrap();
    }

    #[test]
    fn recovery_protection_preserves_admitted_base_and_profile_directory_policy() {
        let root = std::env::temp_dir().join(format!(
            "raiun-recovery-root-policy-{}-{}",
            std::process::id(),
            TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir(&root).unwrap();
        let parent = crate::PinnedDirectory::open(&root).unwrap();
        let private = crate::PrivateDirectory::create_or_open_under(
            &parent,
            std::ffi::OsStr::new("sessions"),
        )
        .unwrap();
        let base = DpapiSessionStore {
            root: private.path().to_path_buf(),
            base_directory: Some(BaseDirectory::Private(Arc::new(private))),
            profile_directory: None,
        };
        let profile = base
            .for_profile("profile-11111111111111111111111111111111")
            .unwrap();
        for store in [&base, &profile] {
            for _ in 0..2 {
                store.protect_local_edit_directory(&store.root).unwrap();
                store.ensure_private_root().unwrap();
                // Exercise the exact strict admission used on a later open,
                // not only an already-held handle's directory identity.
                let parent = crate::PinnedDirectory::open(store.root.parent().unwrap()).unwrap();
                crate::PrivateDirectory::open_under(&parent, store.root.file_name().unwrap())
                    .expect("recovery must preserve inheritable private ACL");
            }
            let child = store.root.join("synthetic-journal");
            std::fs::create_dir(&child).unwrap();
            store.protect_local_edit_directory(&child).unwrap();
            store.ensure_private_root().unwrap();
            std::fs::remove_dir(&child).unwrap();
        }
        // Deliberately alter only this synthetic root to the former journal
        // policy. Protection must reject it, not silently repair admission.
        let sid = super::super::win32::current_user_sid_for_storage().unwrap();
        let descriptor = security_descriptor(&wide(&format!("D:P(A;;FA;;;{sid})"))).unwrap();
        let handle = open_directory(&base.root).unwrap();
        secure_handle_dacl(handle.as_raw_handle() as HANDLE, descriptor.dacl).unwrap();
        drop(handle);
        assert!(base.protect_local_edit_directory(&base.root).is_err());
        assert!(base.ensure_private_root().is_err());
        // Success-only cleanup of exact synthetic children after releasing pins.
        let profile_path = profile.root.clone();
        let base_path = base.root.clone();
        drop(profile);
        drop(base);
        drop(parent);
        std::fs::remove_dir(profile_path).unwrap();
        std::fs::remove_dir(base_path).unwrap();
        std::fs::remove_dir(root).unwrap();
    }

    #[test]
    #[ignore = "requires isolated ordinary RaiunLabUser and native DPAPI/private-storage ACL support; synthetic temp-root only"]
    fn protected_vault_credential_document_cas_reopen_and_profile_isolation() {
        assert_eq!(std::env::var("USERNAME").as_deref(), Ok("RaiunLabUser"));
        let root = std::env::temp_dir().join(format!(
            "raiun-synthetic-credential-document-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir(&root).unwrap();
        eprintln!("synthetic_credential_document_root={}", root.display());
        // Only this owned temporary fixture: no current_user, LOCALAPPDATA,
        // session access, vault unlock, native root, network, or startup action.
        let base = DpapiSessionStore {
            root: root.join("sessions"),
            base_directory: None,
            profile_directory: None,
        };
        let profile = "default";
        let foreign_profile = "profile-11111111111111111111111111111111";
        assert!(base.load_vault_credentials(profile).unwrap().is_none());
        assert!(!base.root.exists(), "missing read must not create storage");
        // These opaque placeholder documents are explicitly nonsecret and are
        // NOT valid passwords, sessions, or account/vault authority records.
        let first = Zeroizing::new(b"nonsecret synthetic document\0revision-one".to_vec());
        let second = Zeroizing::new(b"nonsecret synthetic document\0revision-two".to_vec());
        base.compare_exchange_vault_credentials(profile, None, &first)
            .unwrap();
        base.compare_exchange_vault_credentials(profile, Some(&first), &second)
            .unwrap();
        let path = base
            .root
            .join("vault-credentials")
            .join(hex(&vault_credentials_digest(profile).unwrap()))
            .join("credentials.bin");
        let protected_before = std::fs::read(&path).unwrap();
        assert!(protected_before.starts_with(VAULT_CREDENTIALS_ENVELOPE));
        assert!(
            base.compare_exchange_vault_credentials(profile, Some(&first), &first)
                .is_err()
        );
        let oversize = Zeroizing::new(vec![0; VAULT_DOCUMENT_MAX_PLAIN + 1]);
        assert!(
            base.compare_exchange_vault_credentials(profile, Some(&second), &oversize)
                .is_err()
        );
        assert!(
            base.compare_exchange_vault_credentials(profile, Some(&second), b"")
                .is_err()
        );
        assert!(std::fs::read(&path).unwrap() == protected_before);
        assert!(
            base.load_vault_credentials(foreign_profile)
                .unwrap()
                .is_none()
        );
        assert!(
            !base
                .root
                .join("vault-credentials")
                .join(hex(&vault_credentials_digest(foreign_profile).unwrap()))
                .exists()
        );
        let store_root = base.root.clone();
        drop(base);
        let reopened = DpapiSessionStore {
            root: store_root,
            base_directory: None,
            profile_directory: None,
        };
        let loaded: Zeroizing<Vec<u8>> = reopened.load_vault_credentials(profile).unwrap().unwrap();
        assert!(loaded.as_slice() == second.as_slice());
        assert!(
            reopened
                .load_vault_credentials(foreign_profile)
                .unwrap()
                .is_none()
        );
        assert!(std::fs::read(&path).unwrap() == protected_before);
        drop(loaded);
        drop(reopened);
        // Any panic retains the printed fixture; only complete success removes
        // this exact owned root after all store/file/directory pins are dropped.
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    #[ignore = "requires isolated ordinary RaiunLabUser and native DPAPI/private-storage ACL support; synthetic temp-root only"]
    fn protected_vault_custody_cas_reopen_and_credential_separation() {
        assert_eq!(std::env::var("USERNAME").as_deref(), Ok("RaiunLabUser"));
        let root = std::env::temp_dir().join(format!(
            "raiun-synthetic-custody-document-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir(&root).unwrap();
        eprintln!("synthetic_custody_document_root={}", root.display());
        // Exact owned fixture only, no current_user, session, real vault,
        // LOCALAPPDATA change, startup, network or registered root access.
        let base = DpapiSessionStore {
            root: root.join("sessions"),
            base_directory: None,
            profile_directory: None,
        };
        let scope = b"nonsecret synthetic exact-account-vault-root-scope";
        let foreign = b"nonsecret synthetic different-account-vault-root-scope";
        assert!(base.load_vault_custody(scope).unwrap().is_none());
        assert!(!base.root.exists());
        assert!(base.load_vault_custody(b"").is_err());
        let first = Zeroizing::new(b"nonsecret synthetic pending-custody revision one".to_vec());
        let second = Zeroizing::new(b"nonsecret synthetic pending-custody revision two".to_vec());
        base.compare_exchange_vault_custody(scope, None, &first)
            .unwrap();
        base.compare_exchange_vault_custody(scope, Some(&first), &second)
            .unwrap();
        let path = base
            .root
            .join("vault-custody")
            .join(hex(&VaultDocumentKind::Custody.digest(scope).unwrap()))
            .join("custody.bin");
        let protected = std::fs::read(&path).unwrap();
        assert!(protected.starts_with(VaultDocumentKind::Custody.envelope()));
        assert!(
            base.compare_exchange_vault_custody(scope, Some(&first), &first)
                .is_err()
        );
        assert!(
            base.compare_exchange_vault_custody(scope, Some(&second), b"")
                .is_err()
        );
        assert!(
            base.compare_exchange_vault_custody(
                scope,
                Some(&second),
                &vec![0; VAULT_DOCUMENT_MAX_PLAIN + 1]
            )
            .is_err()
        );
        assert!(base.load_vault_custody(foreign).unwrap().is_none());
        assert_eq!(std::fs::read(&path).unwrap(), protected);
        let credential = b"nonsecret synthetic credential-shaped document";
        base.compare_exchange_vault_credentials("default", None, credential)
            .unwrap();
        base.compare_exchange_vault_credentials(
            "default",
            Some(credential),
            b"nonsecret synthetic forgotten credentials",
        )
        .unwrap();
        assert_eq!(
            std::fs::read(&path).unwrap(),
            protected,
            "credential edits must not alter custody"
        );
        let store_root = base.root.clone();
        drop(base);
        let reopened = DpapiSessionStore {
            root: store_root,
            base_directory: None,
            profile_directory: None,
        };
        assert_eq!(
            reopened
                .load_vault_custody(scope)
                .unwrap()
                .unwrap()
                .as_slice(),
            second.as_slice()
        );
        // A copied valid ciphertext cannot cross exact scope or credential domain.
        reopened
            .compare_exchange_vault_custody(foreign, None, &first)
            .unwrap();
        let foreign_path = reopened
            .root
            .join("vault-custody")
            .join(hex(&VaultDocumentKind::Custody.digest(foreign).unwrap()))
            .join("custody.bin");
        std::fs::write(&foreign_path, &protected).unwrap();
        assert!(reopened.load_vault_custody(foreign).is_err());
        let credential_path = reopened
            .root
            .join("vault-credentials")
            .join(hex(&vault_credentials_digest("default").unwrap()))
            .join("credentials.bin");
        let mut transplanted = VAULT_CREDENTIALS_ENVELOPE.to_vec();
        transplanted.extend_from_slice(
            protected
                .strip_prefix(VaultDocumentKind::Custody.envelope())
                .unwrap(),
        );
        std::fs::write(&credential_path, &transplanted).unwrap();
        assert!(reopened.load_vault_credentials("default").is_err());
        let mut corrupt = protected.clone();
        *corrupt.last_mut().unwrap() ^= 1;
        std::fs::write(&path, &corrupt).unwrap();
        assert!(reopened.load_vault_custody(scope).is_err());
        assert_eq!(
            std::fs::read(&path).unwrap(),
            corrupt,
            "refusal must retain corrupt evidence"
        );
        drop(reopened);
        // Panic retains fixture; success removes only this exact owned directory.
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    #[ignore = "requires isolated ordinary RaiunLabUser and native DPAPI/private-storage ACL support; synthetic temp-root only"]
    fn protected_vault_existing_edit_capture_put_new_reopen_and_binding() {
        assert_eq!(std::env::var("USERNAME").as_deref(), Ok("RaiunLabUser"));
        let root = std::env::temp_dir().join(format!(
            "raiun-synthetic-existing-edit-capture-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir(&root).unwrap();
        eprintln!("synthetic_existing_edit_capture_root={}", root.display());
        // Only this self-created fixture: no current_user, profile/session load,
        // registered root, real vault or environment mutation.
        let base = DpapiSessionStore {
            root: root.join("sessions"),
            base_directory: None,
            profile_directory: None,
        };
        let scope = b"synthetic-account-vault-root-capture\0\xff";
        let foreign = b"synthetic-account-vault-root-capture\0\xfe";
        let first = Zeroizing::new(b"synthetic exact capture bytes\0\xff".to_vec());
        assert!(
            base.load_vault_existing_edit_capture(scope)
                .unwrap()
                .is_none()
        );
        assert!(!base.root.exists());
        for invalid_scope in [b"".as_slice(), &vec![0; 32 * 1024 + 1]] {
            assert!(
                base.load_vault_existing_edit_capture(invalid_scope)
                    .is_err()
            );
            assert!(
                base.put_new_vault_existing_edit_capture(invalid_scope, &first)
                    .is_err()
            );
        }
        assert!(
            base.put_new_vault_existing_edit_capture(scope, b"")
                .is_err()
        );
        assert!(
            base.put_new_vault_existing_edit_capture(scope, &vec![0; VAULT_DOCUMENT_MAX_PLAIN + 1])
                .is_err()
        );
        assert!(!base.root.exists(), "invalid input must not create storage");
        base.put_new_vault_existing_edit_capture(scope, &first)
            .unwrap();
        let path = base
            .root
            .join(VaultDocumentKind::ExistingEditCapture.directory())
            .join(hex(&VaultDocumentKind::ExistingEditCapture
                .digest(scope)
                .unwrap()))
            .join(VaultDocumentKind::ExistingEditCapture.file_name());
        let protected = std::fs::read(&path).unwrap();
        assert!(protected.starts_with(VaultDocumentKind::ExistingEditCapture.envelope()));
        assert!(
            base.put_new_vault_existing_edit_capture(scope, &first)
                .is_err()
        );
        assert!(
            base.put_new_vault_existing_edit_capture(scope, b"different capture")
                .is_err()
        );
        assert_eq!(std::fs::read(&path).unwrap(), protected);
        let store_root = base.root.clone();
        drop(base);
        let reopened = DpapiSessionStore {
            root: store_root,
            base_directory: None,
            profile_directory: None,
        };
        assert_eq!(
            reopened
                .load_vault_existing_edit_capture(scope)
                .unwrap()
                .unwrap()
                .as_slice(),
            first.as_slice()
        );
        assert!(
            reopened
                .load_vault_existing_edit_capture(foreign)
                .unwrap()
                .is_none()
        );
        reopened
            .put_new_vault_existing_edit_capture(foreign, &first)
            .unwrap();
        let foreign_path = reopened
            .root
            .join(VaultDocumentKind::ExistingEditCapture.directory())
            .join(hex(&VaultDocumentKind::ExistingEditCapture
                .digest(foreign)
                .unwrap()))
            .join(VaultDocumentKind::ExistingEditCapture.file_name());
        std::fs::write(&foreign_path, &protected).unwrap();
        assert!(reopened.load_vault_existing_edit_capture(foreign).is_err());
        assert!(
            reopened
                .put_new_vault_existing_edit_capture(foreign, &first)
                .is_err()
        );
        assert_eq!(std::fs::read(&foreign_path).unwrap(), protected);
        // Rewrap valid ciphertext for the destination envelope: the DPAPI
        // entropy must still prevent crossing custody and credential domains.
        reopened
            .put_new_vault_existing_edit_capture(b"default", &first)
            .unwrap();
        let domain_path = reopened
            .root
            .join(VaultDocumentKind::ExistingEditCapture.directory())
            .join(hex(&VaultDocumentKind::ExistingEditCapture
                .digest(b"default")
                .unwrap()))
            .join(VaultDocumentKind::ExistingEditCapture.file_name());
        let domain_protected = std::fs::read(&domain_path).unwrap();
        let cipher = domain_protected
            .strip_prefix(VaultDocumentKind::ExistingEditCapture.envelope())
            .unwrap();
        for kind in [VaultDocumentKind::Custody, VaultDocumentKind::Credentials] {
            let digest = kind.digest(b"default").unwrap();
            assert_ne!(
                digest,
                VaultDocumentKind::ExistingEditCapture
                    .digest(b"default")
                    .unwrap()
            );
            let directory = reopened
                .vault_document_directory(kind, &digest, true)
                .unwrap()
                .unwrap();
            let destination = directory.path().join(kind.file_name());
            let mut transplanted = kind.envelope().to_vec();
            transplanted.extend_from_slice(cipher);
            std::fs::write(&destination, &transplanted).unwrap();
            assert!(reopened.load_vault_document(kind, b"default").is_err());
            assert_eq!(std::fs::read(&destination).unwrap(), transplanted);
        }
        let mut corrupt = protected.clone();
        *corrupt.last_mut().unwrap() ^= 1;
        std::fs::write(&path, &corrupt).unwrap();
        assert!(reopened.load_vault_existing_edit_capture(scope).is_err());
        assert!(
            reopened
                .put_new_vault_existing_edit_capture(scope, &first)
                .is_err()
        );
        assert_eq!(
            std::fs::read(&path).unwrap(),
            corrupt,
            "refusal must retain corrupt evidence"
        );
        drop(reopened);
        // Panic retains evidence; success removes only the self-created root.
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    #[ignore = "requires isolated ordinary RaiunLabUser and native DPAPI/private-storage ACL support; synthetic temp-root only"]
    fn protected_transport_preferences_cas_reopen_and_preserve_domains() {
        assert_eq!(std::env::var("USERNAME").as_deref(), Ok("RaiunLabUser"));
        let root = std::env::temp_dir().join(format!(
            "raiun-transport-preferences-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir(&root).unwrap();
        eprintln!("synthetic_transport_preferences_root={}", root.display());
        // Own fixture construction: never resolve current_user/LOCALAPPDATA,
        // create an account, decrypt a session, or touch a real profile.
        let base = DpapiSessionStore {
            root: root.join("sessions"),
            base_directory: None,
            profile_directory: None,
        };
        let scope_a = br#"{"profile":"default","server":"https://synthetic.invalid/","client":"synthetic-client","issuer":null,"subject":"synthetic-a"}"#;
        let scope_b = br#"{"profile":"default","server":"https://synthetic.invalid/","client":"synthetic-client","issuer":null,"subject":"synthetic-b"}"#;
        assert!(base.load_bandwidth_settings(scope_a).unwrap().is_none());
        assert!(base.load_proxy_settings("default").unwrap().is_none());
        assert!(!base.root.join("bandwidth").exists());
        assert!(!base.root.join("network-proxy").exists());
        base.ensure_private_root().unwrap();
        let sentinel = base.root.join("unrelated-synthetic.bin");
        let temporary = base
            .write_temp(&sentinel, b"unrelated synthetic bytes")
            .unwrap();
        std::fs::rename(temporary, &sentinel).unwrap();
        let before = std::fs::read(&sentinel).unwrap();
        // The storage adapter intentionally treats validated preference records
        // as opaque bytes; their schema/scope rules are exercised by Agent tests.
        let first = br#"{"version":1,"revision":2,"synthetic":"first"}"#;
        let second = br#"{"version":1,"revision":3,"synthetic":"second"}"#;
        base.compare_exchange_bandwidth_settings(scope_a, None, first)
            .unwrap();
        base.compare_exchange_proxy_settings("default", None, first)
            .unwrap();
        base.compare_exchange_bandwidth_settings(scope_a, Some(first), second)
            .unwrap();
        base.compare_exchange_proxy_settings("default", Some(first), second)
            .unwrap();
        assert!(
            base.compare_exchange_bandwidth_settings(scope_a, None, first)
                .is_err()
        );
        assert!(
            base.compare_exchange_proxy_settings("default", Some(first), first)
                .is_err()
        );
        assert!(
            base.compare_exchange_bandwidth_settings(scope_a, Some(second), b"")
                .is_err()
        );
        assert!(
            base.compare_exchange_proxy_settings(
                "default",
                Some(second),
                &vec![b'x'; 16 * 1024 + 1]
            )
            .is_err()
        );
        assert!(base.load_bandwidth_settings(scope_b).unwrap().is_none());
        base.compare_exchange_bandwidth_settings(scope_b, None, first)
            .unwrap();
        let bandwidth_path = base
            .root
            .join("bandwidth")
            .join(hex(
                &preferences_digest(PreferenceKind::Bandwidth, scope_a).unwrap()
            ))
            .join("preferences.bin");
        let proxy_path = base
            .root
            .join("network-proxy")
            .join(hex(
                &preferences_digest(PreferenceKind::Proxy, b"default").unwrap()
            ))
            .join("preferences.bin");
        assert_ne!(bandwidth_path, proxy_path);
        let bandwidth_sealed = std::fs::read(&bandwidth_path).unwrap();
        let proxy_sealed = std::fs::read(&proxy_path).unwrap();
        assert!(bandwidth_sealed.starts_with(b"RAIUN-BANDWIDTH\0\x01"));
        assert!(proxy_sealed.starts_with(b"RAIUN-PROXY\0\x01"));
        assert_ne!(bandwidth_sealed, proxy_sealed);
        let store_root = base.root.clone();
        drop(base);
        let reopened = DpapiSessionStore {
            root: store_root,
            base_directory: None,
            profile_directory: None,
        };
        assert_eq!(
            reopened
                .load_bandwidth_settings(scope_a)
                .unwrap()
                .as_deref(),
            Some(second.as_slice())
        );
        assert_eq!(
            reopened.load_proxy_settings("default").unwrap().as_deref(),
            Some(second.as_slice())
        );
        assert_eq!(
            reopened
                .load_bandwidth_settings(scope_b)
                .unwrap()
                .as_deref(),
            Some(first.as_slice())
        );
        assert_eq!(std::fs::read(&bandwidth_path).unwrap(), bandwidth_sealed);
        assert_eq!(std::fs::read(&proxy_path).unwrap(), proxy_sealed);
        assert_eq!(std::fs::read(&sentinel).unwrap(), before);
        drop(reopened);
        // Preserve the owned fixture on any panic. Cleanup occurs only after
        // every assertion passes and all store/directory/file pins are dropped.
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    #[ignore = "requires isolated ordinary Windows user and native private-storage ACL support"]
    fn registry_broker_lock_excludes_a_second_owner_until_release() {
        let root = std::env::temp_dir().join(format!(
            "raiun-broker-lock-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir(&root).unwrap();
        eprintln!("synthetic_broker_lock_fixture={}", root.display());
        let store = DpapiSessionStore {
            root: root.join("sessions"),
            base_directory: None,
            profile_directory: None,
        };
        let first = store.lock_profile_registry().unwrap();
        let identity = first.identity();
        assert!(store.lock_profile_registry().is_err());
        first.verify().unwrap();
        let path = store.root.join("profiles").join("broker.lock");
        assert!(std::fs::rename(&path, path.with_extension("replacement")).is_err());
        first.verify().unwrap();
        drop(first);
        let second = store.lock_profile_registry().unwrap();
        assert_eq!(
            second.identity(),
            identity,
            "reacquisition must retain the persistent lock entry"
        );
        assert!(store.lock_profile_registry().is_err());
        drop(second);
        drop(store);
        // Success-only cleanup after every lock and directory pin is released.
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    #[ignore = "requires isolated ordinary Windows user and native private-storage ACL support"]
    fn root_inventory_survives_logout_pointer_removal() {
        let root = std::env::temp_dir().join(format!(
            "raiun-root-inventory-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir(&root).unwrap();
        eprintln!("synthetic_root_inventory_fixture={}", root.display());
        let store = DpapiSessionStore {
            root: root.join("sessions"),
            base_directory: None,
            profile_directory: None,
        };
        store.ensure_private_root().unwrap();
        let server = "https://synthetic.invalid";
        let client = "synthetic-client";
        let metadata = serde_json::to_vec(&serde_json::json!({"version":2,"profile_scope":"default","server":server,"client_id":client,"path":"C:\\Synthetic"})).unwrap();
        store
            .save_root_config("default", server, client, &metadata)
            .unwrap();
        // If inventory tried to read credentials instead of metadata, these
        // deliberately invalid opaque session bytes could not be decrypted.
        let session_path = store.session_path(&identity_digest(Some("default"), server, client));
        let sentinel = b"synthetic non-session sentinel";
        let temporary = store.write_temp(&session_path, sentinel).unwrap();
        std::fs::rename(temporary, &session_path).unwrap();
        store
            .set_active_identity("default", server, client)
            .unwrap();
        store.clear_active_identity().unwrap();
        assert!(store.active_identity().unwrap().is_none());
        assert_eq!(
            store.load_root_config_inventory("default").unwrap(),
            vec![metadata.clone()]
        );
        assert!(
            store
                .load_root_config_inventory("profile-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
                .is_err()
        );
        assert_eq!(std::fs::read(&session_path).unwrap(), sentinel);
        assert_eq!(
            store.load_root_config("default", server, client).unwrap(),
            Some(metadata)
        );
        let canonical = store.root_config_path(&identity_digest(Some("default"), server, client));
        let intermediate = canonical.with_extension("case-probe");
        let alternate = canonical.with_extension("ROOT-CONFIG");
        std::fs::rename(&canonical, &intermediate).unwrap();
        std::fs::rename(&intermediate, &alternate).unwrap();
        assert!(store.load_root_config_inventory("default").is_err());
        drop(store);
        // Success-only cleanup of the exact newly-created fixture.
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    #[ignore = "requires isolated ordinary Windows user and native private-storage ACL support"]
    fn profile_registry_replaces_reopens_and_preserves_other_storage() {
        let root = std::env::temp_dir().join(format!(
            "raiun-profile-registry-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir(&root).unwrap();
        eprintln!("synthetic_profile_registry_root={}", root.display());
        // Direct fixture construction, never current_user() or real LOCALAPPDATA.
        let base = DpapiSessionStore {
            root: root.join("sessions"),
            base_directory: None,
            profile_directory: None,
        };
        base.ensure_private_root().unwrap();
        let server = "https://synthetic.invalid";
        let client = "synthetic-client";
        let identity = identity_digest(Some("default"), server, client);
        let session_path = base.session_path(&identity);
        assert!(!session_path.exists());
        // Opaque sibling bytes only: exercise preservation without invoking DPAPI
        // or pretending these bytes constitute a decryptable session envelope.
        let temporary = base
            .write_temp(&session_path, b"synthetic opaque session sentinel")
            .unwrap();
        std::fs::rename(temporary, &session_path).unwrap();
        base.set_active_identity("default", server, client).unwrap();
        base.save_root_config("default", server, client, b"synthetic root metadata")
            .unwrap();
        let siblings = [
            session_path,
            base.active_pointer_path(),
            base.root_config_path(&identity),
        ];
        let before = siblings
            .iter()
            .map(|path| std::fs::read(path).unwrap())
            .collect::<Vec<_>>();
        assert!(base.load_profile_registry().unwrap().is_none());
        let first =
            br#"{"version":1,"selected":"default","profiles":{"default":{"label":"Default"}}}"#;
        let second = br#"{"version":1,"selected":"profile-11111111111111111111111111111111","profiles":{"default":{"label":"Default"},"profile-11111111111111111111111111111111":{"label":"Work"}}}"#;
        base.save_profile_registry(first).unwrap();
        assert_eq!(
            base.load_profile_registry().unwrap().as_deref(),
            Some(first.as_slice())
        );
        base.save_profile_registry(second).unwrap();
        assert_eq!(
            base.load_profile_registry().unwrap().as_deref(),
            Some(second.as_slice())
        );
        assert!(base.save_profile_registry(b"").is_err());
        assert!(base.save_profile_registry(&vec![b'x'; 1_048_577]).is_err());
        assert_eq!(
            base.load_profile_registry().unwrap().as_deref(),
            Some(second.as_slice())
        );
        let derived = base
            .for_profile("profile-11111111111111111111111111111111")
            .unwrap();
        assert!(derived.load_profile_registry().is_err());
        assert!(derived.save_profile_registry(first).is_err());
        assert_eq!(
            base.load_profile_registry().unwrap().as_deref(),
            Some(second.as_slice())
        );
        drop(derived);
        let store_root = base.root.clone();
        drop(base);
        let reopened = DpapiSessionStore {
            root: store_root,
            base_directory: None,
            profile_directory: None,
        };
        assert_eq!(
            reopened.load_profile_registry().unwrap().as_deref(),
            Some(second.as_slice())
        );
        assert_eq!(
            reopened.active_identity().unwrap(),
            Some(("default".into(), server.into(), client.into()))
        );
        assert_eq!(
            reopened
                .load_root_config("default", server, client)
                .unwrap()
                .as_deref(),
            Some(b"synthetic root metadata".as_slice())
        );
        let after = siblings
            .iter()
            .map(|path| std::fs::read(path).unwrap())
            .collect::<Vec<_>>();
        assert!(
            before == after,
            "registry operations must preserve exact sibling bytes"
        );
        drop(reopened);
        // Only this CREATE_NEW fixture root is removed, after every assertion and
        // after dropping all private pins. Panic leaves the whole fixture intact.
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn profile_stores_preserve_default_and_separate_restore_pointers_and_bytes() {
        let root = std::env::temp_dir().join(format!(
            "raiun-profile-store-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir(&root).unwrap();
        eprintln!("synthetic_profile_store_root={}", root.display());
        let base = DpapiSessionStore {
            root: root.join("sessions"),
            base_directory: None,
            profile_directory: None,
        };
        base.ensure_private_root().unwrap();
        let a = "profile-00000000000000000000000000000000";
        let b = "profile-11111111111111111111111111111111";
        assert_eq!(base.for_profile("default").unwrap().root, base.root);
        for invalid in [
            "",
            "../other",
            "profile-other",
            "profile-0000000000000000000000000000000A",
        ] {
            assert!(base.for_profile(invalid).is_err());
        }
        let first = base.for_profile(a).unwrap();
        let second = base.for_profile(b).unwrap();
        assert!(first.for_profile("default").is_err());
        assert!(first.for_profile(b).is_err());
        first
            .save(
                Some(a),
                "https://synthetic.invalid",
                "client",
                b"first synthetic",
            )
            .unwrap();
        first
            .set_active_identity(a, "https://synthetic.invalid", "client")
            .unwrap();
        first
            .save_root_config(a, "https://synthetic.invalid", "client", b"{}")
            .unwrap();
        assert!(base.active_identity().unwrap().is_none());
        assert!(second.active_identity().unwrap().is_none());
        assert!(
            second
                .load(Some(a), "https://synthetic.invalid", "client")
                .unwrap()
                .is_none()
        );
        assert!(
            second
                .load_root_config(a, "https://synthetic.invalid", "client")
                .unwrap()
                .is_none()
        );
        second
            .save(
                Some(b),
                "https://synthetic.invalid",
                "client",
                b"second synthetic",
            )
            .unwrap();
        second
            .set_active_identity(b, "https://synthetic.invalid", "client")
            .unwrap();
        first.clear_active_identity().unwrap();
        assert_eq!(second.active_identity().unwrap().unwrap().0, b);
        assert!(first.active_identity().unwrap().is_none());
        assert_eq!(
            &*base
                .for_profile(a)
                .unwrap()
                .load(Some(a), "https://synthetic.invalid", "client")
                .unwrap()
                .unwrap(),
            b"first synthetic"
        );
        assert_eq!(
            &*second
                .load(Some(b), "https://synthetic.invalid", "client")
                .unwrap()
                .unwrap(),
            b"second synthetic"
        );
        drop((first, second, base));
        // Only the exact fresh synthetic scope is removed after full success.
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn identity_digest_does_not_disclose_server_or_client_labels() {
        let digest = hex(&identity_digest(
            Some("profile-7"),
            "https://cloud.example.test",
            "client-id",
        ));
        assert_eq!(digest.len(), 64);
        assert!(!digest.contains("cloud"));
        assert!(!digest.contains("client"));
    }

    #[test]
    fn session_identity_is_bounded_and_rejects_controls() {
        assert!(validate_identity(Some("profile"), "https://cloud.test", "client").is_ok());
        assert!(validate_identity(Some(""), "https://cloud.test", "client").is_err());
        assert!(validate_identity(None, "", "client").is_err());
        assert!(validate_identity(None, "https://cloud.test", &"x".repeat(4097)).is_err());
        assert!(validate_identity(None, &"x".repeat(4096), "client").is_ok());
    }

    #[test]
    fn session_bytes_are_bounded_to_agent_contract() {
        assert!(validate_session_size(65_536).is_ok());
        assert!(validate_session_size(MAX_SESSION_BYTES + 1).is_err());
        assert!(validate_ciphertext_size(MAX_CIPHERTEXT_BYTES).is_ok());
        assert!(validate_ciphertext_size(MAX_CIPHERTEXT_BYTES + 1).is_err());
    }

    #[cfg(windows)]
    #[test]
    fn dpapi_round_trips_a_full_sized_session_for_this_user() {
        let session = Zeroizing::new(vec![b's'; MAX_SESSION_BYTES]);
        let entropy = identity_digest(Some("test-profile"), "synthetic-server", "synthetic-client");
        let cipher = protect(&session, &entropy).expect("protect synthetic session");
        let restored = unprotect(&cipher, &entropy).expect("unprotect as same user");
        assert_eq!(&*restored, &*session);
        assert!(
            unprotect(
                &cipher,
                &identity_digest(Some("test-profile"), "other-server", "other-client")
            )
            .is_err()
        );
    }

    #[cfg(windows)]
    #[test]
    fn current_user_store_protects_nested_state_beyond_dos_path_limit() {
        let store = DpapiSessionStore::current_user().expect("private current-user store");
        let public_units = store.root.as_os_str().encode_wide().collect::<Vec<_>>();
        assert!(
            !public_units.starts_with(&[92, 92, 63, 92]),
            "public local disk root retains cache path policy"
        );
        let native_units = wide_path(&store.root).expect("encode private native path");
        assert!(
            native_units.starts_with(&[92, 92, 63, 92]),
            "native calls use extended-length syntax"
        );
        let sequence = TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed);
        let mut path = store
            .root
            .join(format!("long-state-test-{}-{sequence}", std::process::id()));
        std::fs::create_dir(&path).expect("create unique synthetic state directory");
        store
            .protect_local_edit_directory(&path)
            .expect("protect test root");
        let mut depth = 0;
        while path.as_os_str().encode_wide().count() <= 320 {
            depth += 1;
            assert!(depth < 8, "bounded test depth");
            path = path.join("a".repeat(64));
            std::fs::create_dir(&path).expect("create long synthetic child");
            store
                .protect_local_edit_directory(&path)
                .expect("protect long state with exact current-user ACL");
            assert!(open_directory(&path).is_ok());
        }
        let associated = b"synthetic-long-path-record";
        let encrypted = store
            .protect_local_edit_record(associated, b"retained synthetic bytes")
            .unwrap();
        let file = path.join("record");
        std::fs::write(&file, &encrypted).unwrap();
        secure_existing_file(&file).expect("protect long-path record");
        let stored = std::fs::read(&file).unwrap();
        assert_eq!(
            &*store
                .unprotect_local_edit_record(associated, &stored)
                .unwrap(),
            b"retained synthetic bytes"
        );
        assert!(
            store
                .unprotect_local_edit_record(b"different-binding", &stored)
                .is_err()
        );
        // Keep this isolated synthetic state for native failure inspection.
    }

    #[cfg(windows)]
    #[test]
    fn dpapi_round_trips_bounded_edit_record_with_exact_associated_data() {
        let store = DpapiSessionStore::current_user().expect("current-user DPAPI store");
        let associated_data = b"synthetic profile + origin + root + file + revision";
        let plaintext = Zeroizing::new(vec![0x5a; 1024 * 1024]);
        let encrypted = store
            .protect_local_edit_record(associated_data, &plaintext)
            .expect("protect one-megabyte local edit");
        let restored = store
            .unprotect_local_edit_record(associated_data, &encrypted)
            .expect("unprotect with exact binding");
        assert_eq!(&*restored, &*plaintext);
        assert!(
            store
                .unprotect_local_edit_record(b"different file identity", &encrypted)
                .is_err()
        );
    }

    #[cfg(windows)]
    #[test]
    fn memoized_small_records_still_refuse_changed_bytes_or_binding() {
        use std::sync::atomic::Ordering::Relaxed;
        let store = DpapiSessionStore::current_user().expect("current-user DPAPI store");
        let associated = format!("synthetic memo binding {}", std::process::id());
        let plaintext = b"synthetic small recovery metadata";
        let encrypted = store
            .protect_local_edit_record(associated.as_bytes(), plaintext)
            .unwrap();
        assert!(encrypted.len() <= RECORD_MEMO_MAX_CIPHERTEXT);
        let hits = RECORD_MEMO_HITS[0].load(Relaxed);
        for _ in 0..2 {
            assert_eq!(
                &*store
                    .unprotect_local_edit_record(associated.as_bytes(), &encrypted)
                    .unwrap(),
                plaintext
            );
        }
        assert!(RECORD_MEMO_HITS[0].load(Relaxed) >= hits + 2);
        assert!(
            store
                .unprotect_local_edit_record(b"different binding", &encrypted)
                .is_err()
        );
        let mut changed = encrypted.clone();
        let last = changed.len() - 1;
        changed[last] ^= 1;
        assert!(
            store
                .unprotect_local_edit_record(associated.as_bytes(), &changed)
                .is_err()
        );
        // Large records (body chunks) are never memoized.
        let large = vec![0x33; RECORD_MEMO_MAX_CIPHERTEXT + 1];
        let sealed = store
            .protect_local_edit_record(associated.as_bytes(), &large)
            .unwrap();
        assert!(record_memo_key(&[0; 32], &sealed).is_none());
    }

    #[cfg(windows)]
    #[test]
    fn private_store_round_trips_replaces_and_removes_session() {
        let store = DpapiSessionStore::current_user().expect("private current-user store");
        let profile = format!("synthetic-test-{}", std::process::id());
        let first = Zeroizing::new(vec![b'a'; MAX_SESSION_BYTES]);
        store
            .save(Some(&profile), "https://synthetic.test", "client", &first)
            .expect("save full-size session");
        assert!(
            store
                .load(
                    Some("different-profile"),
                    "https://synthetic.test",
                    "client"
                )
                .expect("profile-isolated lookup")
                .is_none()
        );
        assert_eq!(
            &*store
                .load(Some(&profile), "https://synthetic.test", "client")
                .expect("load")
                .expect("entry"),
            &*first
        );
        let replacement = Zeroizing::new(b"replacement session".to_vec());
        store
            .save(
                Some(&profile),
                "https://synthetic.test",
                "client",
                &replacement,
            )
            .expect("atomic replace");
        assert_eq!(
            &*store
                .load(Some(&profile), "https://synthetic.test", "client")
                .expect("reload")
                .expect("entry"),
            &*replacement
        );
        store
            .remove(Some(&profile), "https://synthetic.test", "client")
            .expect("remove exact entry");
        assert!(
            store
                .load(Some(&profile), "https://synthetic.test", "client")
                .expect("missing load")
                .is_none()
        );
    }

    #[cfg(windows)]
    #[test]
    fn private_store_round_trips_root_config_for_exact_session_identity() {
        let local = env::var_os("LOCALAPPDATA").expect("current-user local app data");
        let _base_store = DpapiSessionStore::current_user()
            .expect("initialize current-user private app directory");
        let isolated_root = PathBuf::from(local)
            .join("Raiun")
            .join(format!("root-config-test-{}", std::process::id()));
        let store = DpapiSessionStore {
            root: isolated_root.join("sessions"),
            base_directory: None,
            profile_directory: None,
        };
        let config = br#"{"version":1,"root":"C:\\synthetic"}"#;
        store
            .save_root_config(
                "synthetic-profile",
                "https://synthetic.test",
                "client",
                config,
            )
            .expect("save bounded private configuration");
        assert_eq!(
            store
                .load_root_config("synthetic-profile", "https://synthetic.test", "client")
                .expect("load exact private configuration")
                .as_deref(),
            Some(config.as_slice())
        );
        assert!(
            store
                .load_root_config("other-profile", "https://synthetic.test", "client")
                .expect("profile isolation")
                .is_none()
        );
        assert!(
            store
                .load_root_config("synthetic-profile", "https://other.test", "client")
                .expect("server isolation")
                .is_none()
        );
        store
            .remove_root_config("synthetic-profile", "https://synthetic.test", "client")
            .expect("remove exact root configuration");
        assert!(
            store
                .load_root_config("synthetic-profile", "https://synthetic.test", "client")
                .expect("missing configuration")
                .is_none()
        );
        std::fs::remove_dir_all(isolated_root).expect("remove isolated private test store");
    }

    #[cfg(windows)]
    #[test]
    fn active_pointer_round_trips_exact_profile_server_and_client_then_revokes() {
        let local = env::var_os("LOCALAPPDATA").expect("current-user local app data");
        let isolated_root = PathBuf::from(local)
            .join("Raiun")
            .join(format!("pointer-test-{}", std::process::id()));
        let store = DpapiSessionStore {
            root: isolated_root.join("sessions"),
            base_directory: None,
            profile_directory: None,
        };
        let profile = format!("synthetic-pointer-{}", std::process::id());
        store
            .set_active_identity(&profile, "https://synthetic.test", "synthetic-client")
            .expect("write the protected active pointer");
        let active = store
            .active_identity()
            .expect("read the protected pointer")
            .expect("active identity");
        assert_eq!(active.0, profile);
        assert_eq!(active.1, "https://synthetic.test");
        assert_eq!(active.2, "synthetic-client");
        store
            .clear_active_identity()
            .expect("revoke startup restoration");
        assert!(
            store
                .active_identity()
                .expect("read cleared pointer")
                .is_none()
        );
        store
            .remove(Some(&profile), "https://synthetic.test", "synthetic-client")
            .expect("remove exact synthetic session if present");
        std::fs::remove_dir_all(isolated_root).expect("remove isolated pointer test store");
    }
}
