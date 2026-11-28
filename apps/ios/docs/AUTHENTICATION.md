# iOS authentication plan

## Current source

The app currently uses an HTTPS server URL, username and app password. WebFinger/OIDC discovery tests passed in native CI. The login screen does not yet use discovery. AppAuth 3.0.0 is pinned for a new browser coordinator. Its source requires S256 PKCE, validates the raw callback before code exchange, and returns a secure auth-state archive for Keychain storage. The coordinator and callback policy still require CI compilation and tests. Saved OAuth accounts, token refresh and login UI integration remain unimplemented. Authentication integration described here is a roadmap, not a supported login flow. No client has been registered and no live credentials or production signing are configured.

## Planned discovery and account-origin policy

For OpenCloud deployments, begin with WebFinger discovery for the user-entered canonical server URL. Read the OIDC issuer and the iOS client ID/scopes from the advertised OpenCloud links. Treat the discovered issuer as the identity provider, which may have a different origin from the OpenCloud server. Fetch OIDC discovery metadata from that issuer, require its declared issuer to match exactly, require HTTPS endpoints, and bind the resulting authorization flow to this discovered issuer. Never silently substitute an issuer or client from another server/account.

OpenCloud documents `WEBFINGER_IOS_OIDC_CLIENT_ID` and `WEBFINGER_IOS_OIDC_CLIENT_SCOPES`; its documented defaults include client ID `OpenCloudIOS` and scopes `openid profile email offline_access`. This is deployment configuration, not a universal Raiun client registration. Older deployments may require an administrator-provided static client ID. Use dynamic registration only when the deployment advertises an endpoint and permits it. Do not guess a client ID or silently fall back to Android's ID.

Raiun's chosen redirect URI is **`app.raiun.ios:/oauth`**. This is Raiun's own app identity and must be registered separately with the identity provider. Do not claim the official OpenCloud iOS redirect `oc://ios.opencloud.eu` or use it as a callback: that belongs to the official client. OpenCloud's WebFinger iOS client slot is deployment-level configuration; an administrator must decide whether the registered client accepts Raiun's additional redirect or whether to publish a separate client ID for Raiun. The latter may affect all iOS clients on that deployment, so deployment impact must be reviewed before rollout.

## Native flow plan

Use OpenID Foundation's AppAuth-iOS with `ASWebAuthenticationSession` for an external user agent. Request authorization code with S256 PKCE. Validate the returned state and issuer before code exchange; bind exchange/token requests to the discovered issuer endpoints. Keep tokens in Keychain with account and issuer binding. Define refresh, revocation/logout, expiry, account-switch and removal behavior before enabling saved OIDC accounts. Do not use an embedded web view or a hand-written authorization flow.

Register the exact callback string above in the app URL types and in each supported identity-provider client. Test return routing, cancellation, malformed callback, state mismatch, issuer mismatch, PKCE failure, expiry and account separation with synthetic fixtures before live server acceptance. Add associated-domain HTTPS redirects only as a separate future option with the required server association and supported iOS version; it is not the current Raiun callback.

## Implementation and acceptance gaps

1. Retain WebFinger discovery tests for missing, malformed, conflicting and cross-origin metadata. Run the new exact-byte issuer regressions.
2. Validate AppAuth orchestration in the iOS host. Implement account-bound Keychain storage and refresh before enabling saved browser sign-in. Refresh must preserve issuer, client, endpoint and server binding, save rotated tokens, and refuse late results after account removal. Never let a token for one issuer or server authorize another.
3. Register `app.raiun.ios:/oauth` in a controlled OpenCloud identity provider. Record which deployment-level client configuration is used and verify the official OpenCloud client remains unaffected.
4. Exercise browser return, Keychain lifecycle, cancellation, account switching, logout and TLS behavior on a test device and controlled deployment. Simulator fixtures alone do not prove IdP registration or live login.

## Sources

- [OpenCloud external identity provider configuration](https://docs.opencloud.eu/de/docs/admin/configuration/authentication-and-user-management/external-idp/) — WebFinger and platform client configuration.
- [OpenCloud 4.0 external identity provider configuration](https://docs.opencloud.eu/docs/4.0/admin/configuration/authentication-and-user-management/external-idp/) — documented iOS client and official callback configuration.
- [OpenCloud OIDC client configuration discovery ADR](https://github.com/opencloud-eu/opencloud/blob/main/docs/adr/0003-oidc-client-config-discovery.md) — WebFinger discovery design.
- [AppAuth-iOS](https://github.com/openid/AppAuth-iOS) and its [Apache-2.0 license](https://github.com/openid/AppAuth-iOS/blob/master/LICENSE) — candidate native library and license text. This citation records the license for review; it is not a legal conclusion.
- [RFC 8252, section 7.1](https://www.rfc-editor.org/rfc/rfc8252.html#section-7.1) — claimed HTTPS redirect considerations for native apps.
