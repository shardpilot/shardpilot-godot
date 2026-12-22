# iOS privacy manifest

[PrivacyInfo.xcprivacy](PrivacyInfo.xcprivacy) describes the addon's
contribution. Installing the addon does not update the iOS export preset.

1. In the iOS preset, open **Privacy**. Under **Collected Data**, enable
   the applicable types below, mark each linked to the user and select all
   listed purposes. Keep any additional purposes the host requires.

   | Data type | Purposes |
   | --- | --- |
   | Device ID | Analytics, App Functionality, Product Personalization |
   | User ID | Analytics, App Functionality |
   | Product Interaction | Analytics |
   | Advertising Data | Analytics |
   | Crash Data | Analytics, App Functionality |
   | Other Diagnostic Data | Analytics, App Functionality |
   | Other Data Types | App Functionality |

2. Keep the system boot time reason for measuring time on device (`35F9.1`).
   The addon uses elapsed time for deadlines. Preserve the engine's other
   reasons. The addon declares no tracking or tracking domains. Keep any
   tracking declarations required by the app or other dependencies.
3. Export the Xcode project. Compare the generated `PrivacyInfo.xcprivacy`
   with the addon contribution and the host's requirements. After archiving,
   run `plutil -lint` on the manifest at the root of the iOS app bundle and
   generate the privacy report in Xcode Organizer.

The rows cover installation and account identifiers, configuration requests,
sessions and events, explicit ad impression reporting, crash details and
technical context, and consent decisions. Review custom payloads and store
integrations separately. A checkout reference alone does not report a purchase.
