# macOS signing regression guard

`bash scripts/build-macos.sh` now fails **before version checks/compilation** unless an explicit certificate SHA1 resolves to an available certificate/private-key identity. Preflight enumerates `security find-identity -p codesigning` without the trust-only `-v` filter, so local certificates do not require changing global trust merely to pass discovery. It never falls back to `codesign --sign -`. Universal arm64/x86_64 packaging is unchanged.

Create the following **public metadata only** file once (do not put passwords, tokens, or private keys here):

`~/Library/Application Support/MinuteFlow/Signing/signing.json`

```json
{
  "identity": "<40-hex-SHA1-of-the-prepared-stable-signing-certificate>",
  "keychain": "/absolute/path/to/MinuteFlow-signing.keychain-db"
}
```

Use the stable certificate prepared by the release owner. The original private key was lost; its public certificate alone cannot sign a build. A newly prepared dedicated identity requires normal one-time macOS permission authorization, then must remain stable for future releases. Changing the signing certificate can invalidate existing macOS TCC grants even while their UI toggles remain enabled. `keychain` is optional if the identity is already available in the current search list. The build does not create/unlock keychains, change trust, or change the global/default search list. Prepare the dedicated keychain outside this script; actual signing can fail if its private key is unavailable or access is denied. The script performs no authentication probes/unlocks, never reads `.keychain-password`, and cannot promise an OS prompt will never occur when the real `codesign` accesses a protected private key.

Optional overrides (public values only):

- `MINUTEFLOW_SIGNING_CONFIG`: explicit JSON file path; a missing explicit file is an error.
- `MINUTEFLOW_SIGNING_IDENTITY`: exact 40-hex certificate SHA1, never a certificate name or `-`.
- `MINUTEFLOW_SIGNING_KEYCHAIN`: absolute existing keychain path; empty omits `--keychain`.

No config is sourced/evaluated; only the two documented JSON keys are accepted. Environment values override their corresponding JSON fields. No credentials are accepted, logged, or passed in command arguments.

The same helper signs the staged app with the selected identity/keychain, then requires `codesign --verify --deep --strict -R 'identifier "com.minuteflow.app" and certificate leaf = H"<SHA1>"'` to succeed **before ZIP packaging**. A valid signature from another certificate, or an ad-hoc signature, does not meet that requirement. Failed signing/verification aborts without fallback (an older ZIP already on disk is not removed).

Offline regression checks (fake `security`, `codesign`, compiler/version commands; no real keychain access, build, installation, or network):

```sh
python3 scripts/test-macos-signing.py -v
bash -n scripts/build-macos.sh
```

TDD RED/GREEN evidence is under `.build/signing-fix-evidence/`. Tests cover early missing/unavailable identity failure, rejection of `-`/malformed identities, automatic persistent config use, explicit keychain forwarding, expected certificate verification, and no fallback on signing/verification failure. Real signing and installed-app TCC/recording verification remain separate release checks.
