# LiliaCam 0.7.0

A native, local iPhone photo and MP4 video importer for Sony cameras. No server, ads, analytics, accounts, transcoding, or third-party dependencies.

## What works

**Sony ZV-1A:** verified on real hardware with version 0.5.0. The paired camera woke from standby, the iPhone joined its Wi-Fi, and the gallery displayed photos and videos. An original 243.3 MB MP4 (H.264, 1920×1080, 50 fps, 35 seconds) was saved to Apple Photos and played with audio. JPEG imports were also verified. On 0.6.0 the owner also reported successful automatic connection, MP4 progress, repeated imports, and an import after idle time. One second import stalled for over 30 seconds; the gallery refreshed and the next import succeeded. The exact cause and recovery latency still need investigation.

## New in 0.7.0 (build 13)

- Direct manual Wi-Fi entry on the home screen for older Sony cameras without Bluetooth, including the experimental DSC-HX60. Open **Send to Smartphone → Select on Smartphone** on the camera, join its DIRECT Wi-Fi in iOS Settings, then tap **Show photos & videos over Wi-Fi** in LiliaCam.
- Determine candidate camera IPv4 addresses from the active Wi-Fi gateway and subnet instead of assuming 192.168.122.1. Try a small, bounded set of local addresses, including the older 10.0.0.1 where applicable. Settings also accepts an optional camera IPv4 address on the joined Wi-Fi subnet.
- Read Sony's UPnP device description (first try DmsDesc.xml on port 64321, then a direct unicast SSDP query and familiar description locations on ports 64321 and 80). Resolve the advertised ContentDirectory control URL and service version; use an advertised photo root when available. Restrict HTTP requests to the local candidate host, refuse foreign-host URLs and redirects. Preserve the existing ZV-1A endpoint as a fallback on 192.168.122.1.
- Reuse the discovered endpoint for gallery, previews, original downloads and refreshes; resolve again after a new connection. No multicast entitlement or full LAN/port scan. Servers that respond only to multicast and use unknown description locations/ports may still require further development.
- Bluetooth pairing and automatic wake are unchanged; older WLAN-only models cannot be woken automatically. JPEG and MP4 support depends on what the camera exposes; HX60 has **not** been hardware-tested, and AVCHD is not supported.

## Previously added in 0.6.0

- Original purple compact-camera icon (build 11). German and English interface and permission messages (low-level diagnostic output may remain German).
- Automatically connect to the remembered Sony on app launch; explicit initial selection when there are multiple cameras.
- Keep the gallery open for multiple imports; refresh it without restarting the app. A connection error can trigger one automatic reconnection to the remembered camera. Failed imports retain the unimported selection; press Import again explicitly.
- Per-camera import ledger, with migration from version 0.5.0 for the remembered camera. An anonymous manual Wi-Fi session only tracks imports within that session.
- Show actual streamed MP4 bytes, percentage and estimated remaining time; no transcoding. Stop finishes the current file first.
- End the camera session in Settings, removing the app-owned Wi-Fi configuration so iOS can select its usual network. iOS controls actual network association and may also disconnect a temporary join when the app is backgrounded.
- Discover additional legacy Sony models and try the standard read-only UPnP root if PhotoRoot fails.

## Camera compatibility

| Model | Status |
| --- | --- |
| ZV-1A | Verified on 0.5.0 and tested on 0.6.0; intermittent slow reconnect remains |
| ZV-1, ZV-E10 | Experimental candidates |
| RX100 VI, VII, VIIA; RX0 II; RX10 IV | Experimental candidates |
| α6100, α6400, α6600, α7 III, α7R IV/IVA, α7C, α9, α9 II | Experimental candidates |
| Cyber-shot DSC-HX60 (2014) | Experimental, manual Wi-Fi; not hardware-tested |
| Other cameras with matching legacy BLE / UPnP protocol | Unknown; manual selection |
| Newer Creators' App models | Not verified; different protocols may be required |

Discovery is not a guarantee of photo, video, wake, or pairing support. No other physical camera has been tested. Open an issue with model, firmware, iOS version, reproducible steps and sanitized diagnostic error codes. Do not attach private photos, network credentials or Bluetooth captures.

## Build and test

1. Open `CameraImport.xcodeproj` on macOS with Xcode.
2. Select your paid Apple Developer team under Signing & Capabilities. Keep the existing bundle identifier when updating, and verify Hotspot Configuration is present. Select a connected iPhone (iOS 17+) and press Cmd+R.
3. On the Sony, enable Bluetooth and connection while powered off. For first pairing open Bluetooth → Pairing, select the camera in LiliaCam and approve prompts. If direct pairing fails, use Sony's official Imaging Edge Mobile for first pairing, then close it and retry. This fallback is not yet eliminated.
4. Set the camera's send target to **Original Only** if available. LiliaCam requests the largest exposed JPEG/MP4 resource and verifies the advertised size; it cannot force the camera to expose originals. No support guarantee for RAW, AVCHD or unavailable video modes.
5. Turn the successfully paired camera off, open LiliaCam, confirm the gallery automatically appears, import two files, then another MP4 without leaving the app. Check original size, resolution, sound and duration in Apple Photos. Refresh, reconnect, verify already imported markers, and end the session.
6. For DSC-HX60 and other Wi-Fi-only models, follow the manual connection instructions above. Verify the gallery, original JPEG, MP4 if exposed, repeat imports, and denied/changed Wi-Fi. Test every additional model before marking it verified.

Video transfers are foreground-only, limited to 16 GiB per file, require sufficient free device storage and use temporary files. Apple Photos must accept the video's native format. Do not delete the original on the camera before verifying the imported asset.

## Automated checks

```sh
swift test
xcodebuild -project CameraImport.xcodeproj -target CameraImport -sdk iphonesimulator -configuration Debug CODE_SIGNING_ALLOWED=NO build
(cd tools && python3 -m unittest -v)
```

GitHub Actions is configured to run the package tests, unsigned simulator build and Python mocks on macOS. The Linux development environment can run the Python mocks but not Xcode. A green build does not verify physical camera compatibility.

## Privacy and release

Only local camera communications and explicit Photos saves. The import ledger and remembered local camera identifier are stored in on-device UserDefaults; no transfer outside the device. Diagnostic messages are local and exclude passphrases and media. Beta testers should verify actual devices before public App Store release; this source repository is not an App Store release or a TestFlight build. See [RELEASE.md](RELEASE.md) for the release checklist.

Independent app, not affiliated with Sony or Apple. No license has been selected yet.

## References

- Sony power-off connection: https://helpguide.sony.net/dc/2410/v1/en/contents/0703_send_at_power_off.html
- Apple Wi-Fi configuration: https://developer.apple.com/documentation/networkextension/nehotspotconfigurationmanager
- Read-only UPnP protocol precedent: https://github.com/schorschii/ImagingEdge4Linux

- Legacy Sony description example: https://github.com/max-mapper/sony-a7/blob/master/captures/01.txt
- Apple Wi-Fi gateway discovery: https://developer.apple.com/documentation/network/nwpath/gateways
