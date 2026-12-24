#ifndef RAIUN_VAULT_BRIDGE_H
#define RAIUN_VAULT_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct RaiunVaultSession RaiunVaultSession;

#define RAIUN_VAULT_OK INT32_C(0)
#define RAIUN_VAULT_INVALID_ARGUMENT INT32_C(1)
#define RAIUN_VAULT_VERIFICATION_FAILED INT32_C(2)
#define RAIUN_VAULT_INVALID_NAME INT32_C(3)
#define RAIUN_VAULT_BUFFER_TOO_SMALL INT32_C(4)
#define RAIUN_VAULT_INTERNAL_ERROR INT32_C(5)
#define RAIUN_VAULT_INVALID_CONTENT INT32_C(6)
#define RAIUN_VAULT_MAX_PASSWORD_BYTES UINT32_C(4096)
#define RAIUN_VAULT_MAX_TOKEN_BYTES UINT32_C(256)
#define RAIUN_VAULT_MAX_ENCRYPTED_NAME_BYTES UINT32_C(3277)
#define RAIUN_VAULT_MAX_NAME_BYTES UINT32_C(255)
#define RAIUN_VAULT_MAX_PLAINTEXT_BYTES UINT32_C(262144)
#define RAIUN_VAULT_MAX_CIPHERTEXT_BYTES UINT32_C(262240)
#define RAIUN_VAULT_MAX_BIOMETRIC_SCOPE_BYTES UINT32_C(4096)
#define RAIUN_VAULT_BIOMETRIC_WRAPPING_KEY_BYTES UINT32_C(32)
#define RAIUN_VAULT_MAX_BIOMETRIC_ENVELOPE_BYTES UINT32_C(4487)

/* All calls are synchronous and serialized by ONE owning actor, including close.
 * Valid nonnull pointers must designate live, aligned, nonoverlapping ranges of the
 * admitted lengths. No borrowed C strings or Rust-owned output buffers cross this ABI.
 * Invalid/foreign/freed nonnull pointers and concurrent use/close are undefined behavior.
 * No function establishes account/scene/root admission. See README.md before integration.
 */

/* Creates the encrypted integrity proof for a new empty vault. This returns only the
 * Base64 proof, with no key or unlocked session. Admitted password bytes are wiped
 * on every normal return. Output capacity is 1..256 bytes.
 */
int32_t raiun_vault_make_integrity_proof(uint8_t *password, uint32_t password_len,
                                        uint8_t *output, uint32_t capacity, uint32_t *written);

/* output points to an initially NULL slot; success transfers unique ownership.
 * Mutable admitted password bytes (1..4096) are wiped on every normal return,
 * including invalid token/output arguments. Unadmitted password ranges are never touched.
 * token is immutable UTF-8 base64 of an authenticated vault UUID proof (1..256 bytes).
 */
int32_t raiun_vault_unlock(uint8_t *password, uint32_t password_len,
                          const uint8_t *token, uint32_t token_len,
                          RaiunVaultSession **output);

/* Seal the verified 80-byte vault key without returning it from Rust. scope is a canonical,
 * versioned, length-prefixed account/server/Space/root identity frame chosen by the owner.
 * token must be the exact currently verified root integrity token. The wrapping key is a
 * caller-owned random 32-byte secret (for example, read from a biometric-protected Keychain
 * item) and is wiped on every normal return. Output is bounded ciphertext, not a raw key.
 * output_capacity must be 1..RAIUN_VAULT_MAX_BIOMETRIC_ENVELOPE_BYTES. A too-small output
 * buffer returns BUFFER_TOO_SMALL with the required length in *written; the wrapping key is
 * still wiped. This API performs no access-control or account/scene authorization checks.
 */
int32_t raiun_vault_seal_biometric_key(const RaiunVaultSession *session,
                                      uint8_t *wrapping_key, uint32_t wrapping_key_len,
                                      const uint8_t *scope, uint32_t scope_len,
                                      const uint8_t *token, uint32_t token_len,
                                      uint8_t *output, uint32_t output_capacity,
                                      uint32_t *written);

/* Reopen only if the authenticated frame matches the exact expected scope and current token;
 * Rust also verifies that token under the restored key before publishing an opaque session.
 * The admitted wrapping-key range is always wiped on every normal return. output must be an
 * initialized NULL slot. This API performs no app admission; its owner must revalidate account,
 * scene and lifecycle state before and after calls.
 */
int32_t raiun_vault_open_biometric_key(const uint8_t *envelope, uint32_t envelope_len,
                                       uint8_t *wrapping_key, uint32_t wrapping_key_len,
                                       const uint8_t *expected_scope, uint32_t scope_len,
                                       const uint8_t *token, uint32_t token_len,
                                       RaiunVaultSession **output);

/* One encrypted filename component, not a path. output capacity is 0..255 bytes.
 * UTF-8 output is NOT NUL-terminated. Caller owns and must protect/wipe it.
 * *written is zero on errors, except BUFFER_TOO_SMALL reports the required size.
 * output bytes stay unchanged on failure. NULL output with capacity zero queries size.
 */
int32_t raiun_vault_decode_name(const RaiunVaultSession *session,
                               const uint8_t *encrypted, uint32_t encrypted_len,
                               uint8_t *output, uint32_t output_capacity,
                               uint32_t *written);

/* Complete nonempty rclone ciphertext, bounded to 262240 bytes. expected_plaintext_len
 * must come from independently admitted object metadata, within 1..262144 bytes.
 * The verified session authenticates all content blocks before copying any plaintext.
 * An admitted output (nonnull, capacity 1..262144) is wiped even on error. Success
 * leaves bytes after *written zero. *written is zero on every error.
 * There is no size query. The caller owns the output and must wipe it after use.
 */
int32_t raiun_vault_decode_content(const RaiunVaultSession *session,
                                  const uint8_t *encrypted, uint32_t encrypted_len,
                                  uint32_t expected_plaintext_len, uint8_t *output,
                                  uint32_t output_capacity, uint32_t *written);

/* Online media has a separate limit of 33554432 bytes of plaintext and
 * 33562656 bytes of ciphertext. All other decode_content requirements apply.
 * The caller must provide writable storage for the entire declared capacity.
 */
int32_t raiun_vault_decode_media(const RaiunVaultSession *session,
                                  const uint8_t *encrypted, uint32_t encrypted_len,
                                  uint32_t expected_plaintext_len, uint8_t *output,
                                  uint32_t output_capacity, uint32_t *written);

/* Encrypt one portable UTF-8 component. Input and output must be disjoint,
 * live ranges. Output is UTF-8, without a terminator. On failure it is unchanged;
 * written is zero except that BUFFER_TOO_SMALL reports the required size.
 */
int32_t raiun_vault_encode_name(const RaiunVaultSession *session,
                               const uint8_t *name, uint32_t name_len,
                               uint8_t *output, uint32_t output_capacity,
                               uint32_t *written);

/* Encrypt bounded temporary plaintext to a NEW absolute path in a caller-owned
 * private staging directory. The transactional writer never replaces a file.
 * A nonnull plaintext range of 1..262144 bytes is wiped on every normal return,
 * including errors. Unadmitted ranges are untouched. Path is bounded UTF-8,
 * without a terminator or NUL. The caller owns directory admission, lifecycle,
 * and removal of the ciphertext when no longer needed. written is ciphertext
 * length on success and zero on failure. All ranges must be disjoint.
 */
int32_t raiun_vault_encrypt_content(const RaiunVaultSession *session,
                                   uint8_t *plaintext, uint32_t plaintext_len,
                                   const uint8_t *path, uint32_t path_len,
                                   uint64_t *written);

/* Like encrypt_content, for a scanner buffer containing up to 32 MiB.
 * No plaintext source file is created. Admitted bytes are wiped on return.
 */
int32_t raiun_vault_encrypt_scan(const RaiunVaultSession *session,
                                uint8_t *plaintext, uint32_t plaintext_len,
                                const uint8_t *path, uint32_t path_len,
                                uint64_t *written);

/* Borrow a live regular-file descriptor at offset zero. The caller retains
 * ownership and must keep it open and stable until return. Reads use explicit
 * offsets and do not change the descriptor position. The file must have exactly
 * expected_len bytes, and the ciphertext length must fit in int64_t.
 * The destination contract matches encrypt_content. No plaintext file is
 * created. The optional callback returns nonzero to stop between reads.
 * It must not call this session or unwind. written is ciphertext length on
 * success and zero on failure. All pointers must be live and disjoint.
 */
int32_t raiun_vault_encrypt_file(const RaiunVaultSession *session,
                                int32_t descriptor, uint64_t expected_len,
                                const uint8_t *path, uint32_t path_len,
                                int32_t (*is_cancelled)(void),
                                uint64_t *written);

/* Authenticate the complete regular ciphertext at offset zero into a different
 * empty, unlinked, regular 0600 output at offset zero. Both must belong to the
 * current user. The input must be owner-only with at most one link. The output
 * must be writable and cannot use O_APPEND. expected_len is the trusted plaintext
 * length, at least 1 byte with a ciphertext length that fits in int64_t.
 * The same optional cancellation callback can stop between reads. The caller
 * keeps exclusive ownership of both live descriptors. It must not read or
 * share output until success and app-level admission. This does not change
 * either file position or close a caller descriptor. A failed decode
 * truncates admitted output. Discard and close the output on any failure.
 * written is zero on failure.
 */
int32_t raiun_vault_decrypt_file(const RaiunVaultSession *session,
                                 int32_t ciphertext, uint64_t expected_len,
                                 int32_t private_output,
                                 int32_t (*is_cancelled)(void), uint64_t *written);

/* Consumes exactly one live owned handle and sets its slot to NULL before dropping keys.
 * An already NULL slot is accepted. All other aliases must be discarded before calling.
 * Do not close until all operations settle. Reusing a copied old handle is invalid.
 */
int32_t raiun_vault_close(RaiunVaultSession **owned);

#ifdef __cplusplus
}
#endif
#endif
