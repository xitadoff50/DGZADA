# 3105 — worse_query integration

This is the supplied friend app with the file-access backend adapted from
the XENZO EXTERNAL V8.2 main source at commit
`a0792707dd0a648bbb7d84ddeb9949d78168cdfc`.

## What changed

- The original backend remains available on its previous supported versions.
- iOS 26.6.2–26.7.2 and 27.0–27.2.1 use `worse_query` with the live signature's
  authorized App Groups.
- iOS 27.3 **Beta 1, build 24C5037i only**, can attempt a grant for the selected
  Free Fire or Free Fire MAX container. Other 27.3 builds remain unsupported.
- The backend prepares using a disposable directory owned by this app.
  “worse_query ready” means the backend is prepared, not that a game's files
  have already been verified.
- Before a patch apply or restore, the selected game's grant stays alive for
  the full transaction. A new temporary file in Documents must pass write,
  read, backup, replacement and restore before existing game assets are used.
- Container resolution tries MCM activation, MCM path lookup, installation
  metadata and matching container metadata/xattrs. It never guesses a UUID.
- The file browser uses the same backend and retains its game-container grant
  for subsequent copy/paste actions.

The original `Info.plist`, license client, license login view, main UI,
bundled patches, and API/catalog worker are retained. Their configuration
still belongs to this friend app. No XENZO API credentials, license system,
admin service, branding or release identifiers were imported.

## Signing and configuration

`ThreeOneOSFive/WorseQuery.entitlements` contains an **example** dedicated
App Group: `group.app.external3105.worsequery`. The app owner must replace it
with an App Group registered to their own developer account, and use a
provisioning profile authorizing that group. The helper reads the groups
in the actual signed IPA; editing an entitlement template alone is not enough.
An unsigned IPA has no authorized App Group until signed appropriately.

The imported implementation refuses to redirect or empty a populated App
Group cache. Use a dedicated group for this backend. Missing entitlements,
denied queries and failed game-file probes stop the operation with an error.

Continue using the friend's existing `LICENSE_API_BASE_URL` and
`LICENSE_API_TOKEN` configuration in Codemagic's existing environment group.
The supplied Info.plist contains a token placeholder; the original workflow
already expects the actual token from that environment group. No token was
replaced by this integration.

## Build and verify

1. Configure the app owner's App Group and existing license environment.
2. Run the included Codemagic workflow, or build the existing `3105` Xcode
   scheme for a generic iOS device with Xcode. Both Xcode configurations now
   include the new Objective-C/Swift files and signing template.
3. The Codemagic workflow runs `python3 tests/run_file_access_tests.py` along
   with its original license/download tests. This compiles and executes the
   version/path policy tests using Swift on the build machine.
4. Sign the app with the authorized profile, install on the test phone, log in
   with this app's own key, and test the selected game. A version entry or
   successful compilation does not establish on-device file permission.

Performed while preparing this ZIP: Swift syntax parsing of every changed
Swift file and the policy tests; parsing the Xcode project; checking that all
63 registered source files exist; parsing plist/YAML configuration; checking
protected API/key/UI files byte-for-byte against the supplied ZIP.

Full Xcode compilation/linking, execution of the Swift policy tests, and
iPhone runtime tests were not available in this Linux editing environment.
The included tests run on the macOS build machine. No IPA is included.

## Source and license

`worse_query` is by Taj C / forcequitOS, under GPL-3.0-or-later. Its copyright
headers and complete license text are included in `LICENSE-worse_query.txt`.
The implementation includes the cache-preservation checks present in the
referenced XENZO source. This note does not replace existing source notices.

- https://github.com/forcequitOS/worse_query
- https://github.com/jailbreakdotparty/Erosion

The upstream version lists are a basis for attempting a capability probe,
not evidence that this app has passed a device test on every listed version.
