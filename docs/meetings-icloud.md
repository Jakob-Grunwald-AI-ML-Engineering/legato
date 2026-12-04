# iCloud meeting handoff

On both devices, sign in with the same Apple Account and turn on **Sync finished meetings with iCloud** in Legato's meeting settings. New iPhone meetings send their final transcripts, summaries when present and meeting metadata to the private CloudKit database. The Mac imports the result when Legato is running and online. A meeting already received over the local connection keeps its original ID, so the finished copy completes that entry.

The iPhone keeps pending uploads locally and retries while Legato can run. Open Legato again if it was suspended before an upload could finish. The Mac checks for updates while the app runs. Turning sync off pauses transfers. Local meetings and material already uploaded remain available. The uploaded snapshot contains the transcript and summary files, with no audio tracks or provider logs.

## Provision a signed build

The default build uses the existing app entitlements and keeps iCloud meeting sync unavailable. To enable it in a development or distribution build, associate the two app identifiers with one CloudKit container and create matching provisioning profiles. The keyboard, widgets and CLI keep their existing capabilities. For local acceptance, use development profiles on both devices and a dedicated test Apple Account. [Apple configuration guide](https://developer.apple.com/documentation/xcode/configuring-icloud-services)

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

Regenerate both Xcode projects and use the registered app bundle identifiers for signing. Confirm the built apps contain the same container identifier in their signed entitlements and `LegatoMeetingCloudContainer` Info.plist value. Use the same CloudKit environment on both platforms. A successful development upload creates the `FinalizedMeeting` record type with a `snapshot` asset in the account's private handoff zone. Deploy the schema through CloudKit Console before using production-signed builds. For Developer ID distribution, use a Developer ID provisioning profile that includes the container. [Apple CloudKit deployment guide](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema) · [Apple Developer ID signing](https://developer.apple.com/developer-id/)
