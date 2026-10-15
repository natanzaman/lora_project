# Brief P1-B: SystemKeychainSecretStore in MeshKit (fable-40 Phase 1, #9)

Implementer: Opus, high (secrets). Build folder `.build-impl-2`. Never commit or stage. Never touch the real Keychain from a test run in the gate.

## Goal
Move the demo's Keychain `SecretStore` (`App/Platform/KeychainSecretStore.swift`, 69 lines) into MeshKit as a reusable public type so festy can drop its own copy. The demo then uses the MeshKit type and its App copy is deleted.

## Design (fixed)
- New file `Sources/MeshKit/AppSupport/SystemKeychainSecretStore.swift`, public `struct SystemKeychainSecretStore: SecretStore` (name chosen so festy's own `KeychainSecretStore` keeps compiling). Import `Security` (iOS and macOS both; guard nothing unless the package already needs it).
- Public init `init(service: String)`. Public nested/top-level error carrying `status: OSStatus`, `Error, Equatable, CustomStringConvertible`, description `"Keychain error \(status)"`: never the account's value (secrets rule in `docs/hardware.md`).
- Queries IDENTICAL to the demo's so invites already stored on a phone stay readable: `kSecClassGenericPassword`, `kSecAttrService`, `kSecAttrAccount`; get = `kSecReturnData` + `kSecMatchLimitOne`; set = `SecItemUpdate`, on `errSecItemNotFound` `SecItemAdd` with `kSecAttrAccessible = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (only on add); remove = `SecItemDelete`, treating `errSecItemNotFound` as success (idempotent); `removeEverything()` deletes by class+service only (the demo's `-SimReset`; keep it `throws`, same statuses).
- A `KeychainAPI` seam (internal-or-public protocol with copyMatching / update / add / delete taking the query dictionaries) with a default system implementation calling `SecItem*`; the store takes it via an internal init so tests inject a fake. Keep public API small: `init(service:)` only is required public.
- Public types `Sendable`. Short `///` comments saying why.
- Demo switch: `App/Model/AppServices.swift` (lines 21, 27, 59: `KeychainSecretStore(service:)` -> `SystemKeychainSecretStore(service:)`) and `App/Debug/SimulatedSecretStore.swift` (lines 11, 15, 41: the type and the `errSecMissingEntitlement` match on `failure.status`). DELETE `App/Platform/KeychainSecretStore.swift` with `git rm`-free deletion (just delete the file; the orchestrator stages). `project.yml` globs `App/`; if it lists the file explicitly, report instead of editing.

## Files you may edit/create
NEW `Sources/MeshKit/AppSupport/SystemKeychainSecretStore.swift`; NEW `Tests/MeshKitTests/AppSupport/SystemKeychainSecretStoreTests.swift`; `App/Model/AppServices.swift`; `App/Debug/SimulatedSecretStore.swift`; delete `App/Platform/KeychainSecretStore.swift`. Nothing else (the App files are Phase-4-adjacent: change only the lines named).

## Tests first
Through the fake `KeychainAPI`: exact query dictionary per call (class, service, account; no accessible attr on get/update/remove; accessible attr only on add); get returns data, returns nil on not-found, throws the error with the `status` on other failures; set updates when present, adds when not found, throws on other statuses from update or add; remove is idempotent on not-found and throws on others; `removeEverything()` query has no account; error description never contains account/data. One opt-in LIVE test against the real Keychain under a unique throwaway service that cleans up, guarded `try XCTSkipUnless(ProcessInfo.processInfo.environment["MESHKIT_KEYCHAIN_TESTS"] == "1")` (off in the gate; do not run it).

## Commands
`swift build --scratch-path .build-impl-2`, `swift test --scratch-path .build-impl-2 --filter SystemKeychain`; finish with full `swift test --scratch-path .build-impl-2 -Xswiftc -warnings-as-errors 2>&1 | tail -30`. To check the demo compiles run `xcodegen generate` then `xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-xcode CODE_SIGNING_ALLOWED=NO build 2>&1 | tail -20` (the gate's iOS build; `.build-xcode` is the only allowed folder, and report if another agent is using it). Do not run `tools/check.sh`.

## Report
Files, tests, results, open questions (UNVERIFIED: readability of already-stored invites on a device).
