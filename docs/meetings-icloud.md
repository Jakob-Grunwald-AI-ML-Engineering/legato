# Meeting handoff

Meeting handoff sends meetings recorded on the iPhone to a Mac signed in to the same Apple Account. There are no codes to copy: the shared account is the setup.

- **Mac:** **Receive meetings from my iPhone** in Settings → Meetings is on by default in builds with a CloudKit container. Turning it off stops the listener, removes this Mac from the account and stops imports.
- **iPhone:** **Send meetings to my Mac** in the meeting settings is off until turned on. One switch turns on both live streaming and iCloud delivery. Only meetings recorded after that are sent.

While the Mac's switch is on, it keeps a random key in its device-only Keychain and publishes it, encrypted, as a `MacEndpoint` record in the account's private handoff zone. The record also lists the Mac's IPv4 addresses and listening port. The iPhone reads those records, remembers them in its Keychain for offline launches, and reaches each Mac through Bonjour, those addresses, or peer-to-peer Wi‑Fi. iOS does not let apps dial devices on the iPhone's own Personal Hotspot, so there the iPhone listens on port 52890 and a Mac with a hotspot address (`172.20.10.x`) calls it. Bonjour only advertises a hash of the key, and the transcript travels over TLS with the key either way. Each nearby Mac with its switch on shows the meeting live. Turning the Mac's switch off and on again replaces its key. iOS and macOS ask for Local Network access once, when the switch turns on.

Finished meetings also go to the private CloudKit database as transcripts, summaries when present and meeting metadata, with no audio tracks or provider logs. The Mac imports them when Legato is running and online. A meeting already received live keeps its ID, so the finished copy completes that entry. The iPhone keeps pending uploads locally and retries while Legato can run. Open Legato again if it was suspended before an upload could finish. Turning the iPhone's switch off pauses transfers. Local meetings and material already uploaded remain available.

The settings show one status line: on the iPhone, which Mac it streams to, or that finished meetings go through iCloud; on the Mac, whether a meeting is arriving. If the iCloud account changes, turn the switch off and on to use the new account.

## Builds and signing

Both apps use the private CloudKit container `iCloud.de.gruenwald.legato` (team XWSGN23W75), set in `Apps/Shared/Config/MeetingCloudDefaults.xcconfig` and each app's `Config/App.entitlements`. A signed build with automatic provisioning (`-allowProvisioningUpdates`) gets a profile that includes it. Unsigned CI builds skip entitlements, so iCloud is unavailable there and the switch is disabled with "Meeting handoff is unavailable in this build." Live streaming is then unavailable too, because the key travels through CloudKit.

In Debug builds, `-LegatoHandoffFixtureKey <base64 of 32 bytes>` and optionally `-LegatoHandoffFixtureName <name>` give both apps one shared key instead, without iCloud or the Keychain. Pass the same key to the Mac app and the iOS app, then turn on the iPhone's switch.

To point a build at another container, create a gitignored `Config/LocalCloudKit.xcconfig` in the app project that sets `LEGATO_MEETING_CLOUD_CONTAINER` and `LEGATO_APP_ENTITLEMENTS` (pointing at a copy of `App.entitlements` that names that container).

**CloudKit environments.** Development-signed builds use the container's development environment. TestFlight, App Store and Developer ID builds use production. The iPhone and the Mac only see each other in the same environment. Before shipping a production-signed build, deploy the schema in CloudKit Console: `MacEndpoint` (`name`, `routes`, encrypted `secret`) and `FinalizedMeeting` (`snapshot` asset), both in each account's private handoff zone. Developer ID distribution also needs a Developer ID provisioning profile that includes the container. [Apple CloudKit deployment guide](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema) · [Apple Developer ID signing](https://developer.apple.com/developer-id/)
