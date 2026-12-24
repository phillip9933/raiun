#include "raiun_vault_bridge.h"
#include <assert.h>
#include <stddef.h>

int main(void) {
    RaiunVaultSession *session = NULL;
    uint8_t password[] = {'p', 'o', 't', 'a', 't', 'o'};
    const uint8_t bad_proof[] = "not-base64";
    assert(raiun_vault_unlock(password, (uint32_t)sizeof(password), bad_proof,
                             (uint32_t)sizeof(bad_proof) - 1, &session)
           == RAIUN_VAULT_VERIFICATION_FAILED);
    for (uint32_t i = 0; i < sizeof(password); ++i) {
        assert(password[i] == 0);
    }
    assert(session == NULL);
    uint32_t written = 99;
    assert(raiun_vault_decode_name(NULL, NULL, 0, NULL, 0, &written)
           == RAIUN_VAULT_INVALID_ARGUMENT);
    assert(written == 0);
    uint8_t output[] = {0xa5, 0xa5};
    written = 99;
    assert(raiun_vault_decode_content(NULL, NULL, 0, 1, output,
                                     (uint32_t)sizeof(output), &written)
           == RAIUN_VAULT_INVALID_ARGUMENT);
    assert(written == 0);
    assert(output[0] == 0 && output[1] == 0);
    output[0] = 0xa5;
    written = 99;
    assert(raiun_vault_decode_media(NULL, NULL, 0, 1, output, sizeof(output), &written)
           == RAIUN_VAULT_INVALID_ARGUMENT);
    assert(written == 0 && output[0] == 0);
    uint64_t file_written = 99;
    assert(raiun_vault_decrypt_file(NULL, -1, 1, -1, NULL, &file_written)
           == RAIUN_VAULT_INVALID_ARGUMENT);
    assert(file_written == 0);
    assert(raiun_vault_close(&session) == RAIUN_VAULT_OK);
    assert(raiun_vault_close(&session) == RAIUN_VAULT_OK);
    return 0;
}
