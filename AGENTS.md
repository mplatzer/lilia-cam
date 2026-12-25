# LiliaCam
- English for source code, tests, and technical comments. User-facing copy is localized in German and English; keep both translations in sync.
- Preserve the verified Sony ZV-1A read-only UPnP ContentDirectory and BLE CC05/CC06/CC07 handoff. No guessed proprietary BLE writes, delete operations, or camera setting mutations.
- Never store or log Wi-Fi passphrases, raw captures, personal photos, signing credentials or Apple Team IDs. Keep this public repository clean.
- Import the original JPEG/MP4 bytes with metadata, avoid redundant imports scoped to each camera, and ask permission before writing to Apple Photos. Do not transcode or download whole videos into memory.
- Keep the existing app bundle identifier and paid-team Hotspot Configuration entitlement for upgrades.
- No cloud, analytics, ads, accounts, or external dependencies.
- ZV-1A is the only physically confirmed model. Version 0.5.0 successfully woke a paired camera in standby, joined WLAN, browsed JPEG and MP4, and saved an original 243.3 MB H.264 MP4 (1080p, 50 fps) with working audio. Official IEM was used for initial Bluetooth pairing.
- Version 0.6.0 adds model discovery, per-camera ledger, reconnect, download progress, and explicit session end. On 0.6.0 the owner confirmed video transfer progress, multiple imports and an import after inactivity. An intermittent second-import stall recovered after the gallery refreshed; avoid treating it as fixed without regression testing. Other models are experimental until their complete workflow is verified on hardware. Check actual availability of photo and video modes; never infer compatibility from advertising alone.
- Run Python mock integration tests and Swift package tests on every change. Build the Swift app on macOS and validate on a real iPhone before declaring a release ready.
