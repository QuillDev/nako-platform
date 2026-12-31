# Android secrets

Compile the Java files in `src` with the app. Give each secret its own key alias and store the sealed bytes yourself.

- `SecretKeeper` encrypts with a key held in Android Keystore. `bound` is extra data, such as an address or expiry, that must match when opening.
- `FingerprintKey` opens a secret only after a fingerprint. Adding a new fingerprint ends it, and `open` answers `gone`. It needs Android 11 and the `USE_BIOMETRIC` permission. Check `available` first.
