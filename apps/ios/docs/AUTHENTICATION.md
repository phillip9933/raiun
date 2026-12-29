# iOS authentication plan

## Current source

The app offers browser sign-in and an app-password alternative. At `c3eb012`, all 91 core tests passed per GitHub runner, including discovery/callback checks. All twelve hosted OAuth session tests passed on iOS 18.5 phone/tablet and iOS 26.5 phone, and native Debug/test plus unsigned Release Simulator compilation passed. The overall jobs failed other gates; see [parity status](PARITY.md). No live sign-in acceptance is claimed.

AppAuth 3.0.0 supplies S256 PKCE, browser authorization and refresh. A saved session includes an exact account/server/issuer/client/endpoint binding in its device-only Keychain archive. Account metadata contains no token.

Requests for the same account share one active refresh. Before AppAuth can rotate credentials, the app replaces the saved archive with an invalid marker. The app saves the new archive before it returns a token. A canceled request receives no token. The refresh can still save the new archive if the account and App Lock admission are valid.

App Lock, account removal and reauthorization invalidate the active refresh. A late callback cannot write credentials or return a token after invalidation. AppAuth does not expose cancellation of an in-flight token request. If an interruption or a failed save leaves the marker in Keychain, sign in again. The app never restores credentials from before that refresh.

The native session tests cover exact binding, cached tokens, rotation storage, failure and cancellation. All twelve passed at the source above; physical Keychain and live provider acceptance remain pending. No client has been registered, no live credentials have been used, and no production signing is configured.

## Discovery and account-origin policy

For OpenCloud deployments, begin with WebFinger discovery for the user-entered canonical server URL. Read the OIDC issuer and the iOS client ID/scopes from the advertised OpenCloud links. Treat the discovered issuer as the identity provider, which may have a different origin from the OpenCloud server. Fetch OIDC discovery metadata from that issuer, require its declared issuer to match exactly, require HTTPS endpoints, and bind the resulting authorization flow to this discovered issuer. Never silently substitute an issuer or client from another server/account.

OpenCloud documents `WEBFINGER_IOS_OIDC_CLIENT_ID` and `WEBFINGER_IOS_OIDC_CLIENT_SCOPES`; its documented defaults include client ID `OpenCloudIOS` and scopes `openid profile email offline_access`. This is deployment configuration, not a universal Raiun client registration. Older deployments may require an administrator-provided static client ID. Use dynamic registration only when the deployment advertises an endpoint and permits it. Do not guess a client ID or silently fall back to Android's ID.

For a new public registration, Raiun requests the authorization code grant. It adds the refresh token grant only if the provider explicitly advertises it. An omitted grant list uses code-only registration and leaves out the offline access scope. A change in grant support prevents reuse of a cached registration. The advertised and administrator-supplied client paths keep their configured scopes.

Raiun's chosen redirect URI is **`app.raiun.ios:/oauth`**. This is Raiun's own app identity and must be registered separately with the identity provider. Do not claim the official OpenCloud iOS redirect `oc://ios.opencloud.eu` or use it as a callback: that belongs to the official client. OpenCloud's WebFinger iOS client slot is deployment-level configuration; an administrator must decide whether the registered client accepts Raiun's additional redirect or whether to publish a separate client ID for Raiun. The latter may affect all iOS clients on that deployment, so deployment impact must be reviewed before rollout.

## Native flow

Raiun uses the regular browser session by default so the identity provider can
reuse an existing browser sign-in. Select **Use a private sign-in window** to
request a session with separate cookies, for example when signing in to another
account on the same server. This choice applies to the open sign-in form. When
you sign in again to a saved account, Raiun checks the authenticated account ID
before it replaces the saved session.

Use OpenID Foundation's AppAuth-iOS with `ASWebAuthenticationSession` for an external user agent. Request authorization code with S256 PKCE. Validate the returned state and issuer before code exchange; bind exchange/token requests to the discovered issuer endpoints. Keep tokens in Keychain with account and issuer binding. Define refresh, revocation/logout, expiry, account-switch and removal behavior before enabling saved OIDC accounts. Do not use an embedded web view or a hand-written authorization flow.

Register the exact callback string above in the app URL types and in each supported identity-provider client. Test return routing, cancellation, malformed callback, state mismatch, issuer mismatch, PKCE failure, expiry and account separation with synthetic fixtures before live server acceptance. Add associated-domain HTTPS redirects only as a separate future option with the required server association and supported iOS version; it is not the current Raiun callback.

## Implementation and acceptance gaps

1. Retain WebFinger discovery tests for missing, malformed, conflicting and cross-origin metadata. Run the new exact-byte issuer regressions.
2. Validate the new AppAuth orchestration, account-bound Keychain storage and refresh integration in the iOS host. Refresh must preserve issuer, client, endpoint and server binding, save rotated tokens, and refuse late results after account removal. Never let a token for one issuer or server authorize another.
3. Register `app.raiun.ios:/oauth` in a controlled OpenCloud identity provider. Record which deployment-level client configuration is used and verify the official OpenCloud client remains unaffected.
4. Exercise browser return, Keychain lifecycle, cancellation, account switching, logout and TLS behavior on a test device and controlled deployment. Simulator fixtures alone do not prove IdP registration or live login.

## Sources

- [OpenCloud external identity provider configuration](https://docs.opencloud.eu/de/docs/admin/configuration/authentication-and-user-management/external-idp/) — WebFinger and platform client configuration.
- [OpenCloud 4.0 external identity provider configuration](https://docs.opencloud.eu/docs/4.0/admin/configuration/authentication-and-user-management/external-idp/) — documented iOS client and official callback configuration.
- [OpenCloud OIDC client configuration discovery ADR](https://github.com/opencloud-eu/opencloud/blob/main/docs/adr/0003-oidc-client-config-discovery.md) — WebFinger discovery design.
- [AppAuth-iOS](https://github.com/openid/AppAuth-iOS) and its [Apache-2.0 license](https://github.com/openid/AppAuth-iOS/blob/master/LICENSE) — candidate native library and license text. This citation records the license for review; it is not a legal conclusion.
- [RFC 8252, section 7.1](https://www.rfc-editor.org/rfc/rfc8252.html#section-7.1) — claimed HTTPS redirect considerations for native apps.
