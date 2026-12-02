# 3105 v1.1.1 — Original Login Restored (Source Only)

This archive is the editable EXTERNAL-v41 / 3105 Xcode source project.
It contains **NO signed or unsigned IPA**.

## What changed from the phone-tested QA source

- Restored the original login flow, `InterAccessGateView { InterPixHomeView() }`, in `ThreeOneOSFive/App.swift`.
- Removed QA-only direct `ContentView()` entrypoint, the QA banner, and the temporary `LicenseSession` injection. Original `InterAccessGateView` creates its own `LicenseSession` and injects it into its authorized content, so the QA injection is no longer required.
- Restored `OnlinePatchSync.synchronizeIfConfigured()` in the main app entrypoint.
- Restored the original `ThreeOneOSFive/Info.plist` with `LicenseAPIBaseURL` and `LicenseAPIToken` settings.
- Preserved the FF and FF MAX support, file-access implementation, worse_query integration, project configuration, and all other source files exactly as they were in the phone-tested QA archive.

## Login API configuration (required before distribution)

The original `Info.plist` currently contains:

- `LicenseAPIBaseURL`: the URL supplied in the friend's original source; confirm it is still correct.
- `LicenseAPIToken`: `TROQUE-O-TOKEN` — **this is NOT a real token**. Replace it with the customer's valid *client-scoped* token through a secure build configuration before testing login.

Do not put an administrator/master token into a distributable iPhone app. A shipped binary can be inspected; backend authorization must enforce access and expiry. The customer's license backend itself has not been modified in this package.

## Build & compatibility

Open `ThreeOneOSFive.xcodeproj` using Xcode and select the original `3105` scheme. This package has not been compiled as a newly restored-login IPA. The prior user-confirmed result was for the *QA* IPA that bypassed login, not for a login-enabled production IPA. Login, patch catalog, and FF/FFM access should all be retested after signing with the appropriate authorization.

The original project uses bundle ID `com.apple.mobile.MobileHouseArrest` and includes a worse_query App Group entitlement; signing and provisioning must be checked for the actual tester's setup. The public identifier does not grant privileged access by itself.

## Proprietary source / licensing

The originating project attributes some 3105 integration to XENZO V8.2. No XENZO private license service code or credentials were added in this packaging process. Check that code redistribution is authorized and keep upstream `LICENSE-worse_query.txt` and other existing notices intact.
