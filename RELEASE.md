# LiliaCam release checklist

## 0.7.0 — build 13

- [x] Dynamic Wi-Fi candidate addresses and Sony ContentDirectory device-description parsing, same-host URLs; optional manual IP and direct Wi-Fi entry.
- [ ] Run Swift package tests and unsigned simulator build on macOS, then archive and validate signed build.
- [ ] Regression-test ZV-1A standby wake, original JPEG/MP4, gallery refresh and repeated imports.
- [ ] DSC-HX60 external test: enable Send to Smartphone / Select on Smartphone, join DIRECT on the iPhone, use manual Wi-Fi entry, import JPEG and any exposed MP4, refresh and repeat. If unsupported, collect only model/firmware, iOS version, connection steps and error text. Do not mark the HX60 as verified until actual hardware succeeds.
- [ ] Test explicit IP and reconnect after a changed Wi-Fi address; verify failure is safe on non-camera networks.
- [ ] Upload build 13 using App Store Connect distribution (not Internal Only) and add it to the Sony Camera Beta group after any required review.

## 0.6.0 — build 11

- [x] New purple compact-camera icon, opaque 1024 × 1024 source.
- [x] ZV-1A: automatic connection, original JPEG and MP4 import, repeated import, video progress, import after idle (owner-reported physical tests).
- [x] German and English interface, local privacy manifest.
- [ ] Investigate occasional long transfer/reconnect delay; distinguish Wi-Fi association from a stale resource request. Keep retries bounded and preserve unfinished selection.
- [ ] Verify first-time pairing directly on a second iPhone, without Imaging Edge Mobile. Test the manual local Wi-Fi/QR fallback if necessary. Do not require another app for core functionality (App Review guideline 4.2.3).
- [ ] Test permission denial/retry, interrupted transfer, low storage, large MP4, refresh and imported markers across launches, and ending a camera session. Verify actual original-file metadata and sound.
- [ ] Swift package tests and unsigned simulator build pass; archive/validate the signed iOS build in Xcode. A real iPhone installation is not a substitute for these checks.
- [ ] Test iPad if retaining iPad support; otherwise explicitly target iPhone before initial submission.
- [ ] Keep other Sony models experimental. Only add a model to the verified list when a tester confirms pairing, gallery, original JPEG/MP4 (where available), and session behavior.

## Install on a second iPhone

From the existing repository clone, pull the latest main branch, then open CameraImport.xcodeproj. Connect the second iPhone to the Mac, approve Trust, enable Developer Mode if prompted, select the device in Xcode, use the same paid developer team and bundle identifier, and Run. Do not replace the camera with another device's local identifiers or import history. The app and its import ledger are local to each phone.

## TestFlight

- [ ] Create the app record in App Store Connect and select the registered bundle identifier (org.cameraimport.prototype; keep this for in-place upgrades unless intentionally changing app identity).
- [ ] Choose a generic iOS device destination, Product > Archive, validate the archive, then Distribute App > TestFlight & App Store.
- [ ] Complete the required build and export-compliance information accurately.
- [ ] Invite external testers through TestFlight; the first build requires Beta App Review. Use a beta group for camera owners, not access to the developer account.
- [ ] Collect only sanitized model, firmware, iOS version, steps, and error codes; no private media, passwords, or raw Bluetooth logs.

## Public App Store release

- [ ] Publish a public privacy policy and support page; link privacy from within the app and App Store Connect. Describe local identifier/import ledger, temporary media files, permission controls, and deletion/retention. Verify the App Privacy disclosures match the actual code. No network analytics or third-party SDKs.
- [ ] Supply unique app name, English/German metadata, age-rating questionnaire, category, screenshots using non-private example photos, and support URL.
- [ ] Set price and availability; complete EU Digital Services Act trader-status declaration and required account/compliance information truthfully.
- [ ] Provide clear reviewer instructions: exact hardware model, camera configuration, permissions, first pairing, standby wake, gallery and original imports. Be prepared to provide a demonstration video or hardware.
- [ ] Check that the release accurately labels supported cameras and avoids implying Sony affiliation. Decide separately whether to license the public source repository.
- [ ] Submit the validated build for App Review after successful beta testing.

Apple reference links:
- https://developer.apple.com/app-store/review/guidelines/
- https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview/
- https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases/
- https://developer.apple.com/help/app-store-connect/reference/app-information/required-localizable-and-editable-properties/
- https://developer.apple.com/help/app-store-connect/manage-compliance-information/manage-european-union-digital-services-act-trader-requirements/
