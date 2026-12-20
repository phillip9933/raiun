//! Pure binding validation for an explicitly confirmed saved-edit retry.
//! Parsing grants no upload, record, native-completion or deletion authority.
use serde_json::Value;

pub(crate) const FINISH_VERIFIED_CREATE: &str = "windows_recovery_finish_verified_create";
pub(crate) const LIST_VERIFIED_CREATES: &str = "windows_recovery_list_verified_creates";

pub(crate) fn validate_verified_create(
    request: &Value,
    profile: &str,
    generation: u64,
    scope_token: &str,
    action: &str,
) -> Result<(), &'static str> {
    if !matches!(action, FINISH_VERIFIED_CREATE | LIST_VERIFIED_CREATES) {
        return Err("Select a verified upload from the current account and Windows drive");
    }
    validate_action(request, profile, generation, scope_token, action)
}

pub(crate) fn validate(
    request: &Value,
    profile: &str,
    generation: u64,
    scope_token: &str,
) -> Result<(), &'static str> {
    validate_action(
        request,
        profile,
        generation,
        scope_token,
        "windows_recovery_retry",
    )
}

pub(crate) fn validate_check(
    request: &Value,
    profile: &str,
    generation: u64,
    scope_token: &str,
) -> Result<(), &'static str> {
    validate_action(
        request,
        profile,
        generation,
        scope_token,
        "windows_recovery_check_cloud",
    )
}

fn validate_action(
    request: &Value,
    profile: &str,
    generation: u64,
    scope_token: &str,
    action: &str,
) -> Result<(), &'static str> {
    const ERROR: &str = "Reopen saved edits for the current account and Windows drive";
    let object = request.as_object().ok_or(ERROR)?;
    const KEYS: [&str; 4] = [
        "action",
        "profile_id",
        "expected_generation",
        "expected_recovery_scope_token",
    ];
    let finish = action == FINISH_VERIFIED_CREATE;
    let listing = action == LIST_VERIFIED_CREATES;
    let explicit_desktop =
        (finish || listing) && request["required_mode"].as_str() == Some("desktop");
    let selector_keys = if finish { 3 } else { 2 };
    if object.len() != KEYS.len() + selector_keys + usize::from(explicit_desktop)
        || !KEYS.iter().all(|key| object.contains_key(*key))
        || ((finish || listing)
            && request["space_id"].as_str().is_none_or(|id| {
                id.is_empty() || id.len() > 4096 || id.chars().any(char::is_control)
            }))
        || request["action"].as_str() != Some(action)
        || request["profile_id"].as_str() != Some(profile)
        || generation == 0
        || request["expected_generation"].as_u64() != Some(generation)
        || !valid_scope(scope_token)
        || request["expected_recovery_scope_token"].as_str() != Some(scope_token)
        || (listing
            && request["case_folder"].as_str().is_none_or(|folder| {
                folder.is_empty()
                    || folder.encode_utf16().count() > 255
                    || folder.contains(['/', '\\'])
                    || folder.chars().any(char::is_control)
            }))
        || (!listing
            && (request["generation"]
                .as_u64()
                .is_none_or(|value| value == 0)
                || request["record_id"].as_str().is_none_or(|value| {
                    value.is_empty()
                        || value.len() > 128
                        || !value.bytes().all(|byte| byte.is_ascii_hexdigit())
                })))
    {
        return Err(ERROR);
    }
    Ok(())
}

fn valid_scope(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn request() -> Value {
        json!({"action":"windows_recovery_retry","profile_id":"default",
            "expected_generation":7,"expected_recovery_scope_token":"a".repeat(64),
            "record_id":"aabbccdd","generation":2})
    }

    #[test]
    fn selected_record_generation_is_distinct_from_current_account_generation() {
        validate(&request(), "default", 7, &"a".repeat(64)).unwrap();
        assert!(validate(&request(), "other-profile", 7, &"a".repeat(64)).is_err());
        assert!(validate(&request(), "default", 8, &"a".repeat(64)).is_err());
        assert!(validate(&request(), "default", 7, &"b".repeat(64)).is_err());
    }

    #[test]
    fn missing_extra_or_malformed_binding_never_becomes_retry_authority() {
        let original = request();
        for key in original.as_object().unwrap().keys() {
            let mut request = original.clone();
            request.as_object_mut().unwrap().remove(key);
            assert!(validate(&request, "default", 7, &"a".repeat(64)).is_err());
        }
        for (key, bad) in [
            ("action", json!("windows_recovery_list")),
            ("expected_generation", json!("7")),
            ("expected_generation", json!(0)),
            ("expected_recovery_scope_token", json!("A".repeat(64))),
            ("expected_recovery_scope_token", json!("a".repeat(63))),
            ("record_id", json!("../file")),
            ("record_id", json!("")),
            ("record_id", json!("a".repeat(129))),
            ("generation", json!(0)),
            ("generation", json!(-1)),
        ] {
            let mut request = original.clone();
            request[key] = bad;
            assert!(validate(&request, "default", 7, &"a".repeat(64)).is_err());
        }
        let mut extra = original;
        extra["path"] = json!("never accepted from the caller");
        assert!(validate(&extra, "default", 7, &"a".repeat(64)).is_err());
    }

    #[test]
    fn finish_verified_create_requires_its_own_action_and_space_selector() {
        let scope = "a".repeat(64);
        let validate_finish = |request: &Value, profile, generation, scope_token| {
            validate_verified_create(
                request,
                profile,
                generation,
                scope_token,
                FINISH_VERIFIED_CREATE,
            )
        };
        let mut request = request();
        request["action"] = json!(FINISH_VERIFIED_CREATE);
        assert!(validate_finish(&request, "default", 7, &scope).is_err());
        request["space_id"] = json!("space!example");
        assert!(validate_finish(&request, "default", 7, &scope).is_ok());
        request["required_mode"] = json!("desktop");
        assert!(validate_finish(&request, "default", 7, &scope).is_ok());
        request["required_mode"] = json!("mount_only");
        assert!(validate_finish(&request, "default", 7, &scope).is_err());
        request.as_object_mut().unwrap().remove("required_mode");
        assert!(validate(&request, "default", 7, &scope).is_err());
        assert!(validate_check(&request, "default", 7, &scope).is_err());
        request["path"] = json!("untrusted");
        assert!(validate_finish(&request, "default", 7, &scope).is_err());
        request.as_object_mut().unwrap().remove("path");
        request["space_id"] = json!("line\nbreak");
        assert!(validate_finish(&request, "default", 7, &scope).is_err());
    }

    #[test]
    fn verified_create_listing_only_accepts_one_folder_selector() {
        let scope = "a".repeat(64);
        let mut request = json!({
            "action": LIST_VERIFIED_CREATES, "profile_id": "default", "expected_generation": 7,
            "expected_recovery_scope_token": scope, "space_id": "example!space",
            "case_folder": "Saved Uploads",
        });
        let validate = |request: &Value| {
            validate_verified_create(request, "default", 7, &scope, LIST_VERIFIED_CREATES)
        };
        assert!(validate(&request).is_ok());
        request["case_folder"] = json!("unrelated/other");
        assert!(validate(&request).is_err());
        request["case_folder"] = json!("Saved Uploads");
        request["record_id"] = json!("aabbccdd");
        assert!(validate(&request).is_err());
    }
}
