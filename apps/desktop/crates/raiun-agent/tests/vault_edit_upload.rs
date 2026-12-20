// Portable model only: memory stores do not prove network or DPAPI authentication.
#[allow(dead_code)]
#[path = "../src/vault_custody.rs"]
mod vault_custody;
#[allow(dead_code)]
#[path = "../src/vault_edit_capture.rs"]
mod vault_edit_capture;
#[allow(dead_code)]
#[path = "../src/vault_edit_upload.rs"]
mod vault_edit_upload;

#[allow(dead_code)]
#[path = "../src/root_manifest.rs"]
mod root_manifest;

#[allow(dead_code)]
#[path = "../src/vault_edit_disposition.rs"]
mod vault_edit_disposition;

#[cfg(windows)]
#[allow(dead_code)]
#[path = "../src/windows_vault_streamed_edit.rs"]
mod windows_vault_streamed_edit;
