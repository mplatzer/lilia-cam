import SwiftUI
import Photos
import UIKit
import ImageIO

@main
struct CameraImportApp: App {
    var body: some Scene {
        WindowGroup { ImportView() }
    }
}

@MainActor
final class ImportModel: ObservableObject {
    @Published private(set) var photos: [CameraPhoto] = []
    @Published var selection = Set<String>()
    @Published private(set) var imported = Set<String>()
    @Published private(set) var cameraID: UUID?
    @Published private(set) var cameraName: String?
    @Published private(set) var resolvedEndpoint: String?
    @Published private(set) var videoProgress: VideoTransferProgress?
    private var activeTransfer: UUID?
    @Published private(set) var busy = false
    @Published private(set) var connected = false
    @Published private(set) var importing = false
    @Published private(set) var progress = 0
    @Published private(set) var total = 0
    @Published private(set) var status = ""
    @Published var error: String?
    @Published var onlyNew = false
    @Published var mediaFilter: MediaFilter = .all
    enum MediaFilter: String, CaseIterable, Hashable {
        case all = "Alle", photos = "Fotos", videos = "Videos"
    }
    var photoCount: Int { photos.filter { !$0.isVideo }.count }
    var videoCount: Int { photos.filter { $0.isVideo }.count }
    @Published private(set) var galleryRevision = 0
    private var stopRequested = false
    private var camera: SonyCamera?
    private var manualAddress: String?
    private let ledger = CameraLedger(defaults: .standard)
    private let previewCache = NSCache<NSString, UIImage>()
    private var previewInFlight: Task<UIImage?, Never>?

    init() {
        ledger.migrateLegacyIfNeeded()
        previewCache.totalCostLimit = 32 * 1024 * 1024
    }

    var newPhotos: [CameraPhoto] { photos.filter { !isImported($0) } }
    var displayedPhotos: [CameraPhoto] {
        let visible = onlyNew ? newPhotos : photos
        switch mediaFilter {
        case .all: return visible
        case .photos: return visible.filter { !$0.isVideo }
        case .videos: return visible.filter { $0.isVideo }
        }
    }
    func isImported(_ photo: CameraPhoto) -> Bool { imported.contains(photo.importKey) }
    func isSelected(_ photo: CameraPhoto) -> Bool { selection.contains(photo.importKey) }

    func connect(cameraID id: UUID?, modelName: String?, waitForCamera: Bool = false, resetAnonymous: Bool = false, explicitAddress: String? = nil,
                 onConnectionLost: (() -> Void)? = nil) {
        guard !busy else { return }
        busy = true; error = nil; status = waitForCamera ? tr("Warte auf Kamera-WLAN …") : tr("Galerie wird geladen …")
        Task {
            defer { busy = false }
            do {
                // Let the current preview complete before touching the camera.
                if let previewInFlight { _ = await previewInFlight.value }
                if cameraID != id || (id == nil && resetAnonymous) {
                    camera = nil
                    resolvedEndpoint = nil
                    photos = []
                    selection.removeAll()
                    imported = id.map { ledger.load($0) } ?? []
                    previewCache.removeAllObjects()
                    galleryRevision += 1
                }
                cameraID = id
                if id == nil && resetAnonymous { manualAddress = explicitAddress }
                if id != nil { manualAddress = nil }
                cameraName = modelName
                let selectedKeys = Set(photos.filter { selection.contains($0.importKey) }.map(\.importKey))
                if camera == nil || waitForCamera {
                    status = tr("Suche Sony im Kamera-WLAN …")
                    // Re-resolve after every new WLAN association, not between
                    // imports on an otherwise healthy connection.
                    camera = try await SonyCameraDiscovery().resolve(
                        explicitAddress: manualAddress,
                        legacyFallback: id == nil || modelName.map(SonyCompatibility.isVerified) == true,
                        attempts: waitForCamera ? (id == nil ? 2 : 4) : 1)
                }
                guard let camera else { throw CameraError.message(tr("Kein kompatibler Sony-Kameradienst gefunden.")) }
                cameraName = modelName ?? camera.modelName
                resolvedEndpoint = (camera.controlURL.host ?? "") + ":" + String(camera.controlURL.port ?? 80) + camera.controlURL.path
                status = tr("Galerie wird geladen …")
                photos = try await camera.media(readinessAttempts: waitForCamera ? 12 : 1)
                selection = Set(photos.filter { selectedKeys.contains($0.importKey) && !isImported($0) }.map(\.importKey))
                previewCache.removeAllObjects()
                galleryRevision += 1
                connected = true
                status = photos.isEmpty ? tr("Keine Fotos oder MP4-Videos gefunden.") : ""
            } catch {
                status = ""
                connected = false
                camera = nil
                if SonyCamera.transient(error), let onConnectionLost {
                    Task { @MainActor in onConnectionLost() }
                    return
                }
                self.error = tr("Verbindung fehlgeschlagen: %@\nBitte erneut verbinden und den Übertragungsmodus der Sony prüfen.", error.localizedDescription)
            }
        }
    }

    func endSession(onEnded: @escaping () -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            if let previewInFlight { _ = await previewInFlight.value }
            photos.removeAll()
            selection.removeAll()
            imported.removeAll()
            previewCache.removeAllObjects()
            galleryRevision += 1
            connected = false
            cameraID = nil
            cameraName = nil
            resolvedEndpoint = nil
            camera = nil
            manualAddress = nil
            status = ""
            error = nil
            busy = false
            onEnded()
        }
    }

    func toggle(_ photo: CameraPhoto) {
        guard !busy, !isImported(photo) else { return }
        if selection.contains(photo.importKey) { selection.remove(photo.importKey) } else { selection.insert(photo.importKey) }
    }
    func selectNew() {
        guard !busy else { return }
        selection.formUnion(displayedPhotos.filter { !isImported($0) }.map(\.importKey))
    }
    func clearSelection() { if !busy { selection.removeAll() } }
    func stopAfterCurrent() {
        if importing { stopRequested = true; status = tr("Wird nach der aktuellen Datei beendet …") }
    }

    func thumbnail(_ photo: CameraPhoto) async -> UIImage? {
        let key = photo.importKey as NSString
        if let cached = previewCache.object(forKey: key) { return cached }
        // Preview requests are serialized on the main actor. A view can be
        // cancelled when it scrolls offscreen; do not interrupt the camera's
        // current HTTP transfer just because the tile disappeared.
        while previewInFlight != nil {
            guard !busy, !Task.isCancelled else { return nil }
            do { try await Task.sleep(nanoseconds: 80_000_000) } catch { return nil }
        }
        guard !busy, !Task.isCancelled else { return nil }
        if let cached = previewCache.object(forKey: key) { return cached }
        let task = Task { @MainActor in
            defer { self.previewInFlight = nil }
            return await self.fetchThumbnail(photo, key: key)
        }
        previewInFlight = task
        return await task.value
    }

    private func fetchThumbnail(_ photo: CameraPhoto, key: NSString) async -> UIImage? {
        guard !busy, !Task.isCancelled, let camera else { return nil }
        // Fast path: the camera-supplied thumbnails, even without size tags.
        for resource in photo.previews.prefix(3) {
            guard !busy, !Task.isCancelled else { return nil }
            if let data = try? await camera.previewData(resource),
               !Task.isCancelled, let image = Self.downsample(data) {
                cache(image, key: key)
                return image
            }
        }

        // Compatibility fallback: downsample the original locally. The HTTP
        // transport limits concurrent downloads and each original to 64 MiB.
        guard !photo.isVideo, !busy, !Task.isCancelled,
              let data = try? await camera.previewData(photo.original, maximumBytes: 64 * 1024 * 1024),
              !Task.isCancelled, let image = Self.downsample(data) else { return nil }
        cache(image, key: key)
        return image
    }

    private static func downsample(_ data: Data) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 400,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return UIImage(cgImage: thumb)
    }

    private func cache(_ image: UIImage, key: NSString) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        previewCache.setObject(image, forKey: key, cost: max(1,cost))
    }

    func importSelection(onConnectionLost: (() -> Void)? = nil) {
        let queued = photos.filter { selection.contains($0.importKey) && !isImported($0) }
        guard !busy, !queued.isEmpty, let camera else { return }
        busy = true; importing = true; stopRequested = false
        progress = 0; total = queued.count; error = nil
        status = tr("Berechtigung für Apple Fotos prüfen …")
        Task {
            let previousIdleTimerSetting = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
            defer {
                UIApplication.shared.isIdleTimerDisabled = previousIdleTimerSetting
                busy = false; importing = false; activeTransfer = nil; videoProgress = nil
            }
            // No new previews are permitted while busy. Drain any request
            // already in flight rather than abruptly cancel a camera transfer.
            if let previewInFlight {
                status = tr("Laufende Vorschau wird abgeschlossen …")
                _ = await previewInFlight.value
            }
            status = tr("Berechtigung für Apple Fotos prüfen …")
            let permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard permission == .authorized || permission == .limited else {
                status = ""; error = tr("Bitte erlaube LiliaCam in den iPhone-Einstellungen das Hinzufügen von Fotos und Videos.")
                return
            }
            var downloading = false
            do {
                for photo in queued {
                    if stopRequested { break }
                    status = tr("Importiere %@ …", photo.name)
                    downloading = true
                    if photo.isVideo {
                        // Stream the original MP4 to a file; never transcode.
                        let token = UUID()
                        activeTransfer = token
                        videoProgress = nil
                        let file = try await camera.video(photo.original) { progress in
                            Task { @MainActor in
                                guard self.activeTransfer == token && self.importing else { return }
                                self.videoProgress = progress
                            }
                        }
                        downloading = false
                        activeTransfer = nil
                        videoProgress = nil
                        defer { try? FileManager.default.removeItem(at: file) }
                        status = tr("Speichere %@ in Apple Fotos …", photo.name)
                        try await PHPhotoLibrary.shared().performChanges {
                            let asset = PHAssetCreationRequest.forAsset()
                            let options = PHAssetResourceCreationOptions()
                            options.originalFilename = photo.name
                            asset.addResource(with: .video, fileURL: file, options: options)
                        }
                    } else {
                        let data = try await camera.jpegRefreshingOnConnectionError(photo) {
                            await MainActor.run { self.status = tr("Verbindung unterbrochen. Versuche erneut …") }
                        }
                        downloading = false
                        // Store the original data resource, not a resampled UIImage.
                        try await PHPhotoLibrary.shared().performChanges {
                            let asset = PHAssetCreationRequest.forAsset()
                            let options = PHAssetResourceCreationOptions()
                            options.originalFilename = photo.name
                            asset.addResource(with: .photo, data: data, options: options)
                        }
                    }
                    imported.insert(photo.importKey)
                    if let cameraID { ledger.save(imported, for: cameraID) }
                    selection.remove(photo.importKey)
                    progress += 1
                }
                status = tr("%ld von %ld Dateien in Apple Fotos gespeichert.", progress, total)
            } catch {
                status = tr("%ld von %ld Dateien gespeichert.", progress, total)
                if downloading && SonyCamera.transient(error), let onConnectionLost {
                    Task { @MainActor in onConnectionLost() }
                    return
                }
                self.error = tr("Import unterbrochen: %@.\nDie übrigen Dateien bleiben ausgewählt. Prüfe, ob die Sony noch ‚An Smartphone senden‘ anzeigt und das iPhone mit DIRECT-… verbunden ist. Danach erneut importieren.", error.localizedDescription)
            }
        }
    }
}

@MainActor
struct ImportView: View {
    @StateObject private var model = ImportModel()
    @StateObject private var bluetooth = SonyBluetooth()
    @State private var bluetoothPresented = false
    @State private var didAutoConnect = false
    @State private var lastConnectionWasManual = false
    @State private var requestedManualAddress: String?
    private var working: Bool { model.busy || bluetooth.automaticRunning }

    private func openAutomatically() {
        guard !working else { return }
        model.error = nil
        lastConnectionWasManual = false
        bluetooth.startAutomatic { success in
            if success { model.connect(cameraID: bluetooth.selectedID, modelName: bluetooth.selectedModel, waitForCamera: true) }
            else {
                model.error = bluetooth.status + tr("\nUnter Einstellungen kannst du die Kamera manuell auswählen.")
            }
        }
    }
    private func openManual(address: String? = nil, reset: Bool = true) {
        guard !working else { return }
        lastConnectionWasManual = true
        requestedManualAddress = address
        model.connect(cameraID: nil, modelName: nil, waitForCamera: true,
                      resetAnonymous: reset, explicitAddress: address)
    }

    private func refresh() {
        let id = model.cameraID
        model.connect(cameraID: id, modelName: model.cameraName,
                      onConnectionLost: id != nil && id == bluetooth.preferredID ? { openAutomatically() } : nil)
    }

    private func endSession() {
        model.endSession { bluetooth.endSession() }
    }

    private let columns = [GridItem(.adaptive(minimum: 104), spacing: 6)]

    var body: some View {
        NavigationStack {
            Group {
                if model.connected && !bluetooth.automaticRunning { gallery } else { welcome }
            }
            .navigationTitle(model.connected && !bluetooth.automaticRunning ? tr("Kamera") : "LiliaCam")
            .navigationBarTitleDisplayMode(model.connected && !bluetooth.automaticRunning ? .inline : .large)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { bluetoothPresented = true } label: {
                        Label(tr("Einstellungen"), systemImage: "gearshape")
                    }.disabled(working)
                }
                if model.connected {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { refresh() } label: { Image(systemName: "arrow.clockwise") }
                            .accessibilityLabel(tr("Galerie aktualisieren"))
                            .disabled(working)
                    }
                }
            }
            .sheet(isPresented: $bluetoothPresented) {
                SonyBluetoothView(bluetooth: bluetooth, onOpenGallery: { id, name, address in
                    if id == nil { openManual(address: address) }
                    else {
                        lastConnectionWasManual = false
                        model.connect(cameraID: id, modelName: name, waitForCamera: true, resetAnonymous: true)
                    }
                }, onEndSession: { endSession() }, sessionOpen: model.connected || model.cameraID != nil || bluetooth.selectedID != nil,
                   resolvedEndpoint: model.resolvedEndpoint)
            }
            .task {
                if !didAutoConnect {
                    didAutoConnect = true
                    if bluetooth.preferredID != nil { openAutomatically() }
                }
            }
            .alert("LiliaCam", isPresented: Binding(
                get: { model.error != nil },
                set: { if !$0 { model.error = nil } }
            )) {
                Button("OK", role: .cancel) { model.error = nil }
                if !model.importing {
                    Button(tr("Erneut verbinden")) {
                        model.error = nil
                        if lastConnectionWasManual { openManual(address: requestedManualAddress, reset: false) }
                        else { openAutomatically() }
                    }
                }
            } message: { Text(model.error ?? "") }
        }
    }

    private var welcome: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Image(systemName: "camera.fill")
                    .font(.system(size: 52, weight: .light))
                    .foregroundStyle(.tint)
                    .padding(.top, 24)
                    .accessibilityHidden(true)
                Text(tr("Deine Fotos & Videos.\nDirekt aufs iPhone."))
                    .font(.system(size: 34, weight: .bold))
                Button { openAutomatically() } label: {
                    HStack {
                        if working { ProgressView().tint(.white) }
                        else { Image(systemName: "photo.on.rectangle") }
                        Text(working ? tr("Verbinden …") : tr("Fotos & Videos anzeigen"))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .disabled(working)
                if working {
                    Text(bluetooth.automaticRunning ? bluetooth.status : model.status)
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text(tr("LiliaCam weckt deine gekoppelte Sony auf und verbindet das WLAN."))
                        .font(.callout).foregroundStyle(.secondary)
                    Divider()
                    Text(tr("Sony ohne Bluetooth?")).font(.headline)
                    Text(tr("Auf der Kamera „An Smartphone senden“ → „Auf Smartphone ausw.“ öffnen. Das iPhone in den WLAN-Einstellungen mit dem DIRECT-Netz der Kamera verbinden."))
                        .font(.callout).foregroundStyle(.secondary)
                    Button { openManual() } label: {
                        Label(tr("Fotos & Videos über WLAN öffnen"), systemImage: "wifi")
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(.bordered)
                        .disabled(working)
                }
            }
            .padding(24)
        }
    }

    private var gallery: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.cameraName.map { "Sony " + $0 } ?? "Sony").font(.title2.bold())
                    if let name = model.cameraName, !SonyCompatibility.isVerified(name) {
                        Text(tr("Experimentell")).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(tr("%ld Fotos · %ld Videos · %ld neu", model.photoCount, model.videoCount, model.newPhotos.count))
                        .foregroundStyle(.secondary).font(.subheadline)
                }
                Spacer()
                Button(model.selection.isEmpty ? tr("Alle neuen") : tr("Abwählen")) {
                    if model.selection.isEmpty { model.selectNew() } else { model.clearSelection() }
                }.disabled(working)
            }.padding()
            Picker(tr("Dateityp"), selection: $model.mediaFilter) {
                ForEach(ImportModel.MediaFilter.allCases, id: \.self) { Text(tr($0.rawValue)).tag($0) }
            }.pickerStyle(.segmented).padding(.horizontal).padding(.bottom, 8)
            Picker(tr("Dateien filtern"), selection: $model.onlyNew) {
                Text(tr("Alle")).tag(false)
                Text(tr("Neu")).tag(true)
            }.pickerStyle(.segmented).padding(.horizontal).padding(.bottom, 12)

            if model.busy && !model.importing {
                ProgressView(model.status.isEmpty ? tr("Galerie wird geladen …") : model.status).padding()
            }
            if model.displayedPhotos.isEmpty {
                ContentUnavailableView(
                    model.onlyNew ? tr("Keine neuen Dateien") : (model.mediaFilter == .videos ? tr("Keine Videos gefunden") : tr("Keine Dateien")),
                    systemImage: model.mediaFilter == .videos ? "video" : "photo.stack",
                    description: model.mediaFilter == .videos ? Text(tr("Prüfe, ob die Sony Videos enthält und „Nur Original“ als Sendeziel eingestellt ist.")) : nil)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 6) {
                        ForEach(model.displayedPhotos, id: \.importKey) { photo in
                            PhotoTile(photo: photo, model: model).id("\(photo.importKey)-\(model.galleryRevision)")
                        }
                    }.padding(.horizontal, 12).padding(.bottom, 12)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                if model.importing {
                    ProgressView(value: Double(model.progress) + (model.videoProgress?.fraction ?? 0),
                                 total: Double(max(1, model.total)))
                    if let transfer = model.videoProgress {
                        HStack {
                            Text(ByteCountFormatter.string(fromByteCount: transfer.received, countStyle: .file)
                                 + (transfer.expected > 0 ? " / " + ByteCountFormatter.string(fromByteCount: transfer.expected, countStyle: .file) : ""))
                            Spacer()
                            if let fraction = transfer.fraction { Text(fraction, format: .percent.precision(.fractionLength(0))) }
                            if let seconds = transfer.remainingSeconds, seconds.isFinite, seconds < 86400 {
                                Text("~" + ((seconds >= 60 ? "\(Int(seconds / 60)) min" : "\(Int(seconds)) s")))
                            }
                        }.font(.caption.monospacedDigit())
                    }
                    HStack {
                        Text("\(model.progress)/\(model.total)").monospacedDigit()
                        Spacer()
                        Button(tr("Anhalten")) { model.stopAfterCurrent() }
                    }.font(.caption)
                }
                if !model.status.isEmpty {
                    Text(model.status).font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button {
                    model.importSelection(onConnectionLost: model.cameraID != nil && model.cameraID == bluetooth.preferredID ? {
                        // Only restore the connection; the user starts the remaining
                        // imports explicitly, avoiding repeated large downloads.
                        openAutomatically()
                    } : nil)
                } label: {
                    Label(model.selection.isEmpty ? tr("Dateien auswählen") : tr("%ld importieren", model.selection.count), systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                }.buttonStyle(.borderedProminent)
                    .disabled(working || !model.connected || model.selection.isEmpty)
            }
            .padding()
            .background(.regularMaterial)
        }
    }
}

@MainActor
private struct PhotoTile: View {
    let photo: CameraPhoto
    @ObservedObject var model: ImportModel
    @State private var image: UIImage?
    @State private var loading = false

    var body: some View {
        Button {
            model.toggle(photo)
        } label: {
            ZStack(alignment: .topTrailing) {
                GeometryReader { geo in
                    ZStack {
                        Rectangle().fill(Color(uiColor: .secondarySystemGroupedBackground))
                        if let image {
                            Image(uiImage: image).resizable().scaledToFill()
                        } else if loading {
                            ProgressView()
                        } else {
                            Image(systemName: photo.isVideo ? "video.fill" : "photo").font(.title).foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                }
                if model.isImported(photo) {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.white, .green)
                        .padding(7)
                } else {
                    Image(systemName: model.isSelected(photo) ? "checkmark.circle.fill" : "circle")
                        .font(.title3.bold())
                        .foregroundStyle(model.isSelected(photo) ? Color.accentColor : .white)
                        .padding(7)
                        .shadow(radius: 3)
                }
                VStack {
                    if photo.isVideo {
                        HStack {
                            Label("Video", systemImage: "play.fill")
                                .font(.caption2.bold())
                                .padding(5).background(.black.opacity(0.7), in: Capsule())
                                .foregroundStyle(.white)
                            Spacer()
                        }.padding(5)
                    }
                    Spacer()
                    Text(photo.isVideo && !photo.sizeLabel.isEmpty ? photo.sizeLabel + " · " + photo.name : photo.name).font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .padding(5)
                        .frame(maxWidth: .infinity)
                        .background(.ultraThinMaterial)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay {
                if model.isSelected(photo) {
                    RoundedRectangle(cornerRadius: 9).strokeBorder(Color.accentColor, lineWidth: 3)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(model.busy || model.isImported(photo))
        .accessibilityLabel((photo.isVideo ? "Video, " : tr("Foto, ")) + photo.name + (model.isImported(photo) ? tr(", bereits importiert") : ""))
        .accessibilityAddTraits(model.isSelected(photo) ? .isSelected : [])
        .task(id: "\(photo.importKey)-\(model.galleryRevision)-\(model.busy)") {
            guard !model.busy, image == nil else { return }
            loading = true
            let result = await model.thumbnail(photo)
            if !Task.isCancelled { image = result; loading = false }
        }
    }
}
