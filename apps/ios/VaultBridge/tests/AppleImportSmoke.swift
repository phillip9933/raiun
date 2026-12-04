@_cdecl("raiun_vault_apple_import_smoke")
public func checkVaultBridgeImports() -> Int32 {
  var session: OpaquePointer?
  var written: UInt32 = 0
  let refused = raiun_vault_unlock(nil, 0, nil, 0, &session)
  _ = raiun_vault_decode_name(session, nil, 0, nil, 0, &written)
  let closed = raiun_vault_close(&session)
  return refused + closed
}
