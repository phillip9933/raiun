# Vault biometric source checks

This standalone fixture exercises exact vault identity, typed consent metadata,
revocable enrollment and in-memory error boundaries with synthetic stores.
It checks the separate Keychain source against the Apple iOS Simulator SDK.
The Keychain source is not part of the test package. No test reads, writes or
deletes Keychain items or presents a biometric prompt. The production app
and its entitlements are outside this fixture.

A native build or these tests do not establish biometric authorization, device
protection or App Lock and scene behavior. Those checks require the app
integration and physical device acceptance.
