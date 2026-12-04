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
#define RAIUN_VAULT_MAX_PLAINTEXT_BYTES UINT32_C(131072)
#define RAIUN_VAULT_MAX_CIPHERTEXT_BYTES UINT32_C(131136)

/* All calls are synchronous and serialized by ONE owning actor, including close.
 * Valid nonnull pointers must designate live, aligned, nonoverlapping ranges of the
 * admitted lengths. No borrowed C strings or Rust-owned output buffers cross this ABI.
 * Invalid/foreign/freed nonnull pointers and concurrent use/close are undefined behavior.
 * No function establishes account/scene/root admission. See README.md before integration.
 */

/* output points to an initially NULL slot; success transfers unique ownership.
 * Mutable admitted password bytes (1..4096) are wiped on every normal return,
 * including invalid token/output arguments. Unadmitted password ranges are never touched.
 * token is immutable UTF-8 base64 of an authenticated vault UUID proof (1..256 bytes).
 */
int32_t raiun_vault_unlock(uint8_t *password, uint32_t password_len,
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

/* Complete nonempty rclone ciphertext, bounded to 131136 bytes. expected_plaintext_len
 * must come from independently admitted object metadata, within 1..131072 bytes.
 * The verified session authenticates all content blocks before copying any plaintext.
 * An admitted output (nonnull, capacity 1..131072) is wiped even on error. Success
 * leaves bytes after *written zero. *written is zero on every error.
 * There is no size query. The caller owns the output and must wipe it after use.
 */
int32_t raiun_vault_decode_content(const RaiunVaultSession *session,
                                  const uint8_t *encrypted, uint32_t encrypted_len,
                                  uint32_t expected_plaintext_len, uint8_t *output,
                                  uint32_t output_capacity, uint32_t *written);

/* Consumes exactly one live owned handle and sets its slot to NULL before dropping keys.
 * An already NULL slot is accepted. All other aliases must be discarded before calling.
 * Do not close until all operations settle. Reusing a copied old handle is invalid.
 */
int32_t raiun_vault_close(RaiunVaultSession **owned);

#ifdef __cplusplus
}
#endif
#endif
