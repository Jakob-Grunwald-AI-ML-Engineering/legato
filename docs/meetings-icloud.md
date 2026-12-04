# Meeting handoff

Meeting handoff sends meetings recorded on the iPhone to a Mac signed in to the same Apple Account. There are no codes to copy: the shared account is the setup.

- **Mac:** **Receive meetings from my iPhone** in Settings → Meetings is on by default in builds with a CloudKit container. Turning it off stops the listener, removes this Mac from the account and stops imports.
- **iPhone:** **Send meetings to my Mac** in the meeting settings is off until turned on. One switch turns on both live streaming and iCloud delivery. Only meetings recorded after that are sent.

While the Mac's switch is on, it keeps a random key in its device-only Keychain and publishes it, encrypted, as a `MacEndpoint` record in the account's private handoff zone. The record also lists the Mac's IPv4 addresses and listening port. The iPhone reads those records, remembers them in its Keychain for offline launches, and reaches each Mac through Bonjour, those addresses, or peer-to-peer Wi‑Fi. iOS does not let apps dial devices on the iPhone's own Personal Hotspot, so there the iPhone listens on port 52890 and a Mac with a hotspot address (`172.20.10.x`) calls it. Bonjour only advertises a hash of the key, and the transcript travels over TLS with the key either way. Each nearby Mac with its switch on shows the meeting live. Turning the Mac's switch off and on again replaces its key. iOS and macOS ask for Local Network access once, when the switch turns on.

Finished meetings also go to the private CloudKit database as transcripts, summaries when present and meeting metadata, with no audio tracks or provider logs. The Mac imports them when Legato is running and online. A meeting already received live keeps its ID, so the finished copy completes that entry. The iPhone keeps pending uploads locally and retries while Legato can run. Open Legato again if it was suspended before an upload could finish. Turning the iPhone's switch off pauses transfers. Local meetings and material already uploaded remain available.

The settings show one status line: on the iPhone, which Mac it streams to, or that finished meetings go through iCloud; on the Mac, whether a meeting is arriving. If the iCloud account changes, turn the switch off and on to use the new account.

## Builds without CloudKit

The default build has no CloudKit container, so the switch is disabled with "Meeting handoff is unavailable in this build." Live streaming is unavailable too, because the key travels through CloudKit. In Debug builds, `-LegatoHandoffFixtureKey <base64 of 32 bytes>` and optionally `-LegatoHandoffFixtureName <name>` give both apps one shared key instead, without iCloud or the Keychain. Pass the same key to the Mac app and the iOS app, then turn on the iPhone's switch.

## Provision a signed build

To enable handoff in a development or distribution build, associate the two app identifiers with one CloudKit container and create matching provisioning profiles. The keyboard, widgets and CLI keep their existing capabilities. For local acceptance, use development profiles on both devices and a dedicated test Apple Account. [Apple configuration guide](https://developer.apple.com/documentation/xcode/configuring-icloud-services)

In the iOS and macOS app project directories, copy `Config/App.entitlements` to `Config/LocalCloudKit.entitlements` and add these entries using your shared container identifier.

```xml
<key>com.apple.developer.icloud-services</key>
<array><string>CloudKit</string></array>
<key>com.apple.developer.icloud-container-identifiers</key>
<array><string>iCloud.example.legato</string></array>
```

In each app project, create `Config/LocalCloudKit.xcconfig`.

```xcconfig
LEGATO_APP_ENTITLEMENTS = Config/LocalCloudKit.entitlements
LEGATO_MEETING_CLOUD_CONTAINER = iCloud.example.legato
```

Regenerate both Xcode projects and use the registered app bundle identifiers for signing. Confirm the built apps contain the same container identifier in their signed entitlements and `LegatoMeetingCloudContainer` Info.plist value. Use the same CloudKit environment on both platforms. In development, the Mac's first turn-on creates the `MacEndpoint` record type (`name`, encrypted `secret`) and the first iPhone upload creates `FinalizedMeeting` (`snapshot` asset), both in the account's private handoff zone. Deploy the schema through CloudKit Console before using production-signed builds. For Developer ID distribution, use a Developer ID provisioning profile that includes the container. [Apple CloudKit deployment guide](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema) · [Apple Developer ID signing](https://developer.apple.com/developer-id/)
