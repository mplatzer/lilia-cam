import Foundation
#if canImport(Network) && canImport(Darwin)
import Network
import Darwin
#endif
#if canImport(FoundationXML)
import FoundationXML
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum CameraError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

struct CameraResource: Hashable, Sendable {
    let url: URL
    let size: Int
    let resolution: String
    var protocolInfo: String = ""
    var pixels: Int {
        let dimensions = resolution.lowercased().split(separator: "x").compactMap { Int($0) }
        guard dimensions.count == 2, dimensions.allSatisfy({ (1...100_000).contains($0) }) else { return 0 }
        return dimensions[0] * dimensions[1]
    }
}

struct CameraPhoto: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let date: String
    let original: CameraResource
    let previews: [CameraResource]
    var thumbnail: CameraResource? { previews.first }
    var isVideo: Bool { name.lowercased().hasSuffix(".mp4") }
    var sizeLabel: String {
        original.size > 0 ? ByteCountFormatter.string(fromByteCount: Int64(original.size), countStyle: .file) : ""
    }

    // The local import ledger is scoped to the one camera and tracks successful
    // saves by the identity and metadata advertised by the camera.
    var importKey: String {
        [id, name, date, String(original.size), original.resolution].joined(separator: "|")
    }
}

struct BrowsePage {
    var folders: [(id: String, title: String)] = []
    var photos: [CameraPhoto] = []
    let returned: Int
    let total: Int
}

private final class XMLNode {
    let name: String
    let attributes: [String: String]
    var text = ""
    var children: [XMLNode] = []
    init(_ name: String, _ attributes: [String: String] = [:]) {
        self.name = name.split(separator: ":").last.map(String.init) ?? name
        self.attributes = attributes
    }
    func first(_ name: String) -> XMLNode? {
        if self.name == name { return self }
        for child in children { if let match = child.first(name) { return match } }
        return nil
    }
    func value(_ name: String) -> String? {
        first(name)?.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private final class XMLTree: NSObject, XMLParserDelegate {
    private var stack: [XMLNode] = []
    private var root: XMLNode?
    func parse(_ data: Data) throws -> XMLNode {
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        guard parser.parse(), let root, stack.isEmpty else {
            throw CameraError.message(tr("Ungültige XML-Antwort der Kamera."))
        }
        return root
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String : String]) {
        guard stack.count < 64 else { parser.abortParsing(); return }
        let node = XMLNode(elementName, attributeDict)
        if let parent = stack.last { parent.children.append(node) } else { root = node }
        stack.append(node)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.text.append(string)
    }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let string = String(data: CDATABlock, encoding: .utf8) { stack.last?.text.append(string) }
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = stack.popLast()
    }
}

enum SOAPCodec {
    static let service = "urn:schemas-upnp-org:service:ContentDirectory:1"
    static func browseBody(id: String, index: Int, service: String = SOAPCodec.service) -> Data {
        let escaped = id.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
        <s:Body><u:Browse xmlns:u="\(service)"><ObjectID>\(escaped)</ObjectID>
        <BrowseFlag>BrowseDirectChildren</BrowseFlag><Filter>*</Filter><StartingIndex>\(index)</StartingIndex>
        <RequestedCount>100</RequestedCount><SortCriteria></SortCriteria></u:Browse></s:Body></s:Envelope>
        """.utf8)
    }

    private static func previewRank(_ resource: CameraResource) -> Int {
        let hint = resource.protocolInfo.lowercased()
        if hint.contains("jpeg_tn") || hint.contains("jpeg_sm") { return 0 }
        if resource.pixels > 0 && resource.pixels <= 1_000_000 { return 1 }
        if resource.size > 0 && resource.size <= 350_000 { return 2 }
        // Still try an alternate resource when size and dimensions are missing.
        return 3
    }

    static func parseBrowse(_ data: Data, baseURL: URL) throws -> BrowsePage {
        let envelope = try XMLTree().parse(data)
        guard let result = envelope.value("Result"),
              let returnedText = envelope.value("NumberReturned"), let returned = Int(returnedText),
              let totalText = envelope.value("TotalMatches"), let total = Int(totalText),
              returned >= 0, total >= 0, returned <= total else {
            throw CameraError.message(tr("SOAP-Antwort enthält keine gültige Fotoliste."))
        }
        let root = try XMLTree().parse(Data(result.utf8))
        guard root.name == "DIDL-Lite" else { throw CameraError.message(tr("Unbekanntes Fotoformat der Kamera.")) }
        var page = BrowsePage(returned: returned, total: total)
        for node in root.children {
            if node.name == "container", let id = node.attributes["id"], !id.isEmpty {
                page.folders.append((id: id, title: node.value("title") ?? id))
                continue
            }
            guard node.name == "item",
                  let name = node.value("title"),
                  ["jpg", "jpeg", "mp4"].contains((name as NSString).pathExtension.lowercased()) else { continue }
            let isVideo = name.lowercased().hasSuffix(".mp4")
            let resources = node.children.compactMap { resource -> CameraResource? in
                guard resource.name == "res",
                      let url = URL(string: resource.text.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: baseURL)?.absoluteURL,
                      url.scheme == "http", url.host == baseURL.host,
                      url.user == nil, url.password == nil, url.fragment == nil else { return nil }
                let protocolInfo = resource.attributes["protocolInfo"]?.lowercased() ?? ""
                guard protocolInfo.isEmpty || protocolInfo.contains("image/jpeg") ||
                      (isVideo && (protocolInfo.contains("video/mp4") || protocolInfo.contains("application/mp4") ||
                                   protocolInfo.contains("application/octet-stream") || protocolInfo.contains("video/"))) else { return nil }
                return CameraResource(url: url, size: max(0, Int(resource.attributes["size"] ?? "") ?? 0),
                                      resolution: resource.attributes["resolution"] ?? "", protocolInfo: protocolInfo)
            }
            let originals = resources.filter {
                if !isVideo { return $0.protocolInfo.isEmpty || $0.protocolInfo.contains("image/jpeg") }
                if $0.protocolInfo.contains("image/") { return false }
                if $0.protocolInfo.contains("video/mp4") || $0.protocolInfo.contains("application/mp4") { return true }
                return $0.url.pathExtension.lowercased() == "mp4" ||
                    ($0.protocolInfo.contains("video/") && !$0.protocolInfo.contains("video/mpeg"))
            }
            let sorted = originals.sorted {
                if $0.size != $1.size { return $0.size > $1.size }
                return $0.pixels > $1.pixels
            }
            guard let original = sorted.first else { continue }
            let id = node.attributes["id"].flatMap { $0.isEmpty ? nil : $0 } ?? original.url.absoluteString
            // Some Sony thumbnail resources provide only a DLNA profile or URL,
            // not size/resolution. Try all distinct plausible preview resources.
            let previews = resources.filter {
                $0.url != original.url && $0.size <= 4 * 1024 * 1024 &&
                    (!isVideo || $0.protocolInfo.contains("image/jpeg") ||
                     ["jpg", "jpeg"].contains($0.url.pathExtension.lowercased()))
            }.sorted {
                let left = previewRank($0), right = previewRank($1)
                if left != right { return left < right }
                let a = $0.size > 0 ? $0.size : Int.max
                let b = $1.size > 0 ? $1.size : Int.max
                if a != b { return a < b }
                return $0.url.absoluteString < $1.url.absoluteString
            }
            page.photos.append(CameraPhoto(id: id, name: name, date: node.value("date") ?? "",
                                           original: original, previews: previews))
        }
        return page
    }
}

protocol CameraTransport: Sendable {
    func load(_ request: URLRequest, maximumBytes: Int) async throws -> Data
    // Returns a temporary file owned by the caller.
    func downloadVideo(_ request: URLRequest, maximumBytes: Int) async throws -> URL
    func downloadVideo(_ request: URLRequest, maximumBytes: Int,
                       onProgress: @escaping @Sendable (VideoTransferProgress) -> Void) async throws -> URL
}

extension CameraTransport {
    func downloadVideo(_ request: URLRequest, maximumBytes: Int,
                       onProgress: @escaping @Sendable (VideoTransferProgress) -> Void) async throws -> URL {
        try await downloadVideo(request, maximumBytes: maximumBytes)
    }

    func downloadVideo(_ request: URLRequest, maximumBytes: Int) async throws -> URL {
        throw CameraError.message(tr("Video-Download wird von diesem Transport nicht unterstützt."))
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class CameraHTTPTransport: CameraTransport, @unchecked Sendable {
    private let session: URLSession
    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 1
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 180
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        #if !os(Linux)
        config.allowsCellularAccess = false
        #endif
        session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }

    func load(_ request: URLRequest, maximumBytes: Int) async throws -> Data {
        // Download to a temporary file before loading into memory. For SOAP
        // POST requests URLSession's data task is used instead.
        if request.httpMethod == "POST" {
            let (data, response) = try await session.data(for: request)
            try validate(response)
            guard data.count <= maximumBytes else { throw CameraError.message(tr("XML-Antwort ist zu groß.")) }
            return data
        }
        let (file, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        try validate(response)
        let info = try FileManager.default.attributesOfItem(atPath: file.path)
        let size = (info[.size] as? NSNumber)?.int64Value ?? -1
        guard size >= 0, size <= Int64(maximumBytes) else { throw CameraError.message(tr("Datei ist zu groß oder nicht lesbar.")) }
        return try Data(contentsOf: file)
    }
    func downloadVideo(_ request: URLRequest, maximumBytes: Int) async throws -> URL {
        try await downloadVideo(request, maximumBytes: maximumBytes, onProgress: { _ in })
    }

    func downloadVideo(_ request: URLRequest, maximumBytes: Int,
                       onProgress: @escaping @Sendable (VideoTransferProgress) -> Void) async throws -> URL {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 1
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        #if !os(Linux)
        config.allowsCellularAccess = false
        #endif
        return try await withCheckedThrowingContinuation { continuation in
            let delegate = VideoDownloadDelegate(maximumBytes: maximumBytes, onProgress: onProgress,
                                                 continuation: continuation)
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let videoSession = URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
            videoSession.downloadTask(with: request).resume()
        }
    }

    private func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw CameraError.message(tr("Keine HTTP-Antwort.")) }
        guard http.statusCode == 200 else { throw CameraError.message(tr("Kamera meldet HTTP %ld.", http.statusCode)) }
    }
}

// Delegate callbacks are serialized by a dedicated operation queue. The
// temporary URL supplied by URLSession is valid only inside didFinish.
private final class VideoDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let maximumBytes: Int64
    private let onProgress: @Sendable (VideoTransferProgress) -> Void
    private var continuation: CheckedContinuation<URL, Error>?
    private let started = ProcessInfo.processInfo.systemUptime
    private var lastUpdate: TimeInterval = 0
    private var result: Result<URL, Error>?

    init(maximumBytes: Int, onProgress: @escaping @Sendable (VideoTransferProgress) -> Void,
         continuation: CheckedContinuation<URL, Error>) {
        self.maximumBytes = Int64(maximumBytes)
        self.onProgress = onProgress
        self.continuation = continuation
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard case nil = result else { return }
        guard totalBytesWritten <= maximumBytes, totalBytesExpectedToWrite <= maximumBytes else {
            result = .failure(CameraError.message(tr("Videodatei zu groß.")))
            downloadTask.cancel()
            return
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        if elapsed - lastUpdate >= 0.25 || totalBytesWritten == totalBytesExpectedToWrite {
            lastUpdate = elapsed
            onProgress(VideoTransferProgress(received: totalBytesWritten, expected: totalBytesExpectedToWrite, elapsed: elapsed))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard case nil = result else { return }
        do {
            guard let http = downloadTask.response as? HTTPURLResponse, http.statusCode == 200 else {
                throw CameraError.message(tr("Keine erfolgreiche HTTP-Antwort."))
            }
            let size = try FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber
            guard let size, size.int64Value > 0, size.int64Value <= maximumBytes else {
                throw CameraError.message(tr("Videodatei zu groß oder nicht lesbar."))
            }
            if http.expectedContentLength >= 0 && http.expectedContentLength != size.int64Value {
                throw CameraError.message(tr("Unvollständiger Video-Download."))
            }
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
            try FileManager.default.moveItem(at: location, to: file)
            result = .success(file)
        } catch { result = .failure(error) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        if case .failure(let failure)? = result {
            continuation.resume(throwing: failure)
        } else if let error {
            if case .success(let file)? = result { try? FileManager.default.removeItem(at: file) }
            continuation.resume(throwing: error)
        } else if let result {
            continuation.resume(with: result)
        } else {
            continuation.resume(throwing: CameraError.message(tr("Video-Download fehlgeschlagen.")))
        }
        session.finishTasksAndInvalidate()
    }
}

struct SonyCamera: Sendable {
    let baseURL: URL
    let controlURL: URL
    let serviceType: String
    let photoRoot: String
    let modelName: String?
    private let transport: any CameraTransport

    init(baseURL: URL = URL(string: "http://192.168.122.1:64321/")!,
         controlURL: URL? = nil, serviceType: String = SOAPCodec.service,
         photoRoot: String = "PhotoRoot", modelName: String? = nil,
         transport: any CameraTransport = CameraHTTPTransport()) {
        self.baseURL = baseURL
        self.controlURL = controlURL ?? URL(string: "/upnp/control/ContentDirectory", relativeTo: baseURL)!.absoluteURL
        self.serviceType = serviceType
        self.photoRoot = photoRoot
        self.modelName = modelName
        self.transport = transport
    }

    private func browse(id: String, index: Int, timeout: TimeInterval = 15) async throws -> BrowsePage {
        var request = URLRequest(url: controlURL, timeoutInterval: timeout)
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.httpMethod = "POST"
        request.setValue("\"\(serviceType)#Browse\"", forHTTPHeaderField: "SOAPACTION")
        request.setValue("text/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = SOAPCodec.browseBody(id: id, index: index, service: serviceType)
        let data = try await transport.load(request, maximumBytes: 8 * 1024 * 1024)
        return try SOAPCodec.parseBrowse(data, baseURL: baseURL)
    }

    static func transient(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .cannotConnectToHost,
                .notConnectedToInternet, .cannotFindHost, .dataNotAllowed].contains(error.code)
    }

    // Only the first catalogue request needs to wait for WLAN readiness.
    private func firstBrowse(root: String, attempts: Int) async throws -> BrowsePage {
        for attempt in 1...max(1, attempts) {
            do {
                return try await browse(id: root, index: 0, timeout: attempts > 1 ? 4 : 15)
            } catch {
                guard attempt < attempts, Self.transient(error) else { throw error }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        throw CameraError.message(tr("Kamera-WLAN noch nicht erreichbar."))
    }

    func photos(root: String? = nil, readinessAttempts: Int = 1) async throws -> [CameraPhoto] {
        let root = root ?? photoRoot
        let first = try await firstBrowse(root: root, attempts: readinessAttempts)
        return try await walk(root: root, first: first)
    }

    // PhotoRoot is the verified Sony catalogue. Some servers expose separate
    // video containers. Discover them via the standard read-only root Browse.
    // Unknown or unsupported root IDs must not break the proven photo path.
    func media(readinessAttempts: Int = 1) async throws -> [CameraPhoto] {
        var found: [CameraPhoto]
        do {
            found = try await photos(readinessAttempts: readinessAttempts)
        } catch let error as CameraError {
            // Some models do not expose PhotoRoot. Fall back only after a
            // protocol error, never after loss of the network.
            do { found = try await photos(root: "0", readinessAttempts: readinessAttempts) }
            catch { throw error }
        }
        if found.contains(where: { $0.isVideo }) { return found }
        var roots: [String] = []
        if let page = try? await browse(id: "0", index: 0, timeout: 4) {
            roots = page.folders.filter {
                let label = ($0.id + " " + $0.title).lowercased()
                return label.contains("movie") || label.contains("video") || label.contains("film")
            }.map { $0.id }
            found.append(contentsOf: page.photos.filter { $0.isVideo })
        }
        // Read-only compatibility probes, not verified on the ZV-1A.
        if roots.isEmpty { roots = ["MovieRoot", "VideoRoot"] }
        for root in Array(Set(roots)).sorted().prefix(4) where root != photoRoot {
            try Task.checkCancellation()
            if let first = try? await browse(id: root, index: 0, timeout: 4),
               let entries = try? await walk(root: root, first: first) {
                found.append(contentsOf: entries.filter { $0.isVideo })
                if !entries.filter({ $0.isVideo }).isEmpty && roots == ["MovieRoot", "VideoRoot"] { break }
            }
        }
        var seen = Set<String>()
        return found.filter { seen.insert($0.importKey).inserted }.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            if $0.name != $1.name { return $0.name > $1.name }
            return $0.id < $1.id
        }
    }

    private func walk(root: String, first: BrowsePage) async throws -> [CameraPhoto] {
        var pending = [root]
        var visited = Set<String>()
        var found = [String: CameraPhoto]()
        while let id = pending.popLast() {
            try Task.checkCancellation()
            guard visited.insert(id).inserted else { continue }
            guard visited.count <= 1000 else { throw CameraError.message(tr("Zu viele Fotoordner.")) }
            var index = 0
            repeat {
                try Task.checkCancellation()
                let page: BrowsePage
                if id == root && index == 0 { page = first }
                else { page = try await browse(id: id, index: index) }
                pending.append(contentsOf: page.folders.map { $0.id })
                for photo in page.photos { found[photo.importKey] = photo }
                guard found.count <= 20_000, index + page.returned <= 100_000 else {
                    throw CameraError.message(tr("Zu viele Fotos für diese Testversion."))
                }
                index += page.returned
                if index >= page.total { break }
                guard page.returned > 0 else { throw CameraError.message(tr("Unvollständige Fotoliste.")) }
            } while true
        }
        return found.values.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            if $0.name != $1.name { return $0.name > $1.name }
            return $0.id < $1.id
        }
    }

    // Preview responses may advertise approximate sizes or include padding
    // after the JPEG end marker; use ImageIO to validate/decode rather than
    // enforcing the stricter byte-size checks used for original imports.
    func previewData(_ resource: CameraResource, maximumBytes: Int = 4 * 1024 * 1024) async throws -> Data {
        guard resource.url.scheme == "http", resource.url.host == baseURL.host,
              resource.url.user == nil, resource.url.password == nil,
              resource.size <= maximumBytes else { throw CameraError.message(tr("Ungültige Vorschau-Adresse.")) }
        var request = URLRequest(url: resource.url, timeoutInterval: 12)
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.httpMethod = "GET"
        let data = try await transport.load(request, maximumBytes: maximumBytes)
        guard data.prefix(2) == Data([255,216]) else { throw CameraError.message(tr("Keine JPEG-Vorschau.")) }
        return data
    }

    // If the local camera connection drops, reconnecting can invalidate the
    // resource URL. Refresh the catalogue and match the original identity
    // before retrying once. Never retry a Photos-library save.
    func jpegRefreshingOnConnectionError(_ photo: CameraPhoto,
                                         onRetry: @Sendable () async -> Void = {}) async throws -> Data {
        do { return try await jpeg(photo.original) }
        catch let error as URLError {
            guard [.timedOut, .networkConnectionLost, .cannotConnectToHost,
                   .notConnectedToInternet, .cannotFindHost].contains(error.code) else { throw error }
            try Task.checkCancellation()
            await onRetry()
            try await Task.sleep(nanoseconds: 700_000_000)
            let refreshed: [CameraPhoto]
            do { refreshed = try await photos() }
            catch is CameraError { refreshed = try await photos(root: "0") }
            guard let match = refreshed.first(where: { $0.importKey == photo.importKey }) else {
                throw CameraError.message(tr("Das ausgewählte Foto wurde auf der Kamera nicht wiedergefunden."))
            }
            return try await jpeg(match.original)
        }
    }

    // Video files never enter memory in full. The caller must delete the
    // returned file after Photos has completed its save transaction.
    func video(_ resource: CameraResource, maximumBytes: Int = 16 * 1024 * 1024 * 1024,
               onProgress: @escaping @Sendable (VideoTransferProgress) -> Void = { _ in }) async throws -> URL {
        guard resource.url.scheme == "http", resource.url.host == baseURL.host,
              resource.url.user == nil, resource.url.password == nil, resource.url.fragment == nil,
              resource.size <= maximumBytes else { throw CameraError.message(tr("Ungültige Video-Adresse oder Dateigröße.")) }
        if resource.size > 0,
           let free = try? FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           Int64(free) < Int64(resource.size) + 32 * 1024 * 1024 {
            throw CameraError.message(tr("Nicht genug freier Speicher für das Video."))
        }
        var request = URLRequest(url: resource.url, timeoutInterval: 60)
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.httpMethod = "GET"
        let file = try await transport.downloadVideo(request, maximumBytes: maximumBytes) { progress in
            onProgress(VideoTransferProgress(received: progress.received,
                expected: resource.size > 0 ? Int64(resource.size) : progress.expected,
                elapsed: progress.elapsed))
        }
        do {
            let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber
            guard let size, size.int64Value > 0, size.int64Value <= Int64(maximumBytes),
                  resource.size == 0 || size.int64Value == Int64(resource.size) else {
                throw CameraError.message(tr("Die empfangene Videogröße stimmt nicht."))
            }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let header = try handle.read(upToCount: 12) ?? Data()
            guard header.count >= 12, header[4..<8] == Data("ftyp".utf8) else {
                throw CameraError.message(tr("Keine gültige MP4-Datei."))
            }
            return file
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    func jpeg(_ resource: CameraResource, maximumBytes: Int = 64 * 1024 * 1024) async throws -> Data {
        guard resource.url.scheme == "http", resource.url.host == baseURL.host,
              resource.url.user == nil, resource.url.password == nil,
              resource.size <= maximumBytes else { throw CameraError.message(tr("Ungültige Foto-Adresse oder Dateigröße.")) }
        var request = URLRequest(url: resource.url, timeoutInterval: 60)
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.httpMethod = "GET"
        let data = try await transport.load(request, maximumBytes: maximumBytes)
        guard data.prefix(2) == Data([255,216]), data.suffix(2) == Data([255,217]) else {
            throw CameraError.message(tr("Unvollständiges JPEG."))
        }
        guard resource.size == 0 || data.count == resource.size else {
            throw CameraError.message(tr("Die empfangene Dateigröße stimmt nicht."))
        }
        return data
    }
}

// The description is fetched from the camera itself. Never follow a URL
// advertised by a different device, or treat a generic DLNA server as a camera.
struct SonyDeviceDescription: Sendable {
    let baseURL: URL
    let controlURL: URL
    let serviceType: String
    let photoRoot: String
    let modelName: String?

    private static func localURL(_ raw: String, relativeTo base: URL, host: String) -> URL? {
        guard let url = URL(string: raw, relativeTo: base)?.absoluteURL,
              url.scheme == "http", url.host == host,
              url.user == nil, url.password == nil, url.fragment == nil,
              url.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        return url
    }

    static func parse(_ data: Data, descriptionURL: URL) throws -> SonyDeviceDescription {
        let root = try XMLTree().parse(data)
        let invalid = CameraError.message(tr("Kein kompatibler Sony-Kameradienst gefunden."))
        guard root.name == "root", let host = descriptionURL.host,
              let device = root.children.first(where: { $0.name == "device" }),
              let manufacturer = device.value("manufacturer"),
              ["sony", "sony corporation"].contains(manufacturer.lowercased()),
              device.value("deviceType")?.hasPrefix("urn:schemas-upnp-org:device:MediaServer:") == true,
              let list = device.children.first(where: { $0.name == "serviceList" }) else { throw invalid }
        let names = [device.value("friendlyName"), device.value("modelName")].compactMap { $0 }
        let model = names.map(SonyCompatibility.canonical).first {
            $0.hasPrefix("DSC-") || $0.hasPrefix("ILCE-") || $0.hasPrefix("NEX-") || $0.hasPrefix("ZV-")
        }
        guard model != nil || names.contains(where: { $0.lowercased() == "sonyimagingdevice" }) else { throw invalid }
        let base: URL
        if let declared = root.children.first(where: { $0.name == "URLBase" })?.text.trimmingCharacters(in: .whitespacesAndNewlines),
           !declared.isEmpty {
            guard let validated = localURL(declared, relativeTo: descriptionURL, host: host) else { throw invalid }
            base = validated
        } else {
            // UPnP relative URLs resolve against the description URL.
            base = descriptionURL
        }
        let prefix = "urn:schemas-upnp-org:service:ContentDirectory:"
        for service in list.children where service.name == "service" {
            guard let type = service.value("serviceType"), type.hasPrefix(prefix),
                  let version = Int(type.dropFirst(prefix.count)), (1...9).contains(version),
                  type == prefix + String(version),
                  let raw = service.value("controlURL"), !raw.isEmpty,
                  let control = localURL(raw, relativeTo: base, host: host) else { continue }
            let photoRoot = device.value("photoRoot").flatMap { $0.isEmpty ? nil : $0 } ?? "PhotoRoot"
            return SonyDeviceDescription(baseURL: base, controlURL: control, serviceType: type,
                                         photoRoot: photoRoot, modelName: model)
        }
        throw invalid
    }

    func camera(transport: any CameraTransport) -> SonyCamera {
        SonyCamera(baseURL: baseURL, controlURL: controlURL, serviceType: serviceType,
                   photoRoot: photoRoot, modelName: modelName, transport: transport)
    }
}

// Bounded, IPv4-only discovery on the joined Wi-Fi. No multicast entitlement,
// arbitrary subnet scan or public HTTP addresses are needed.
struct CameraWiFiSubnet: Sendable {
    let address: UInt32
    let mask: UInt32

    static func number(_ string: String) -> UInt32? {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var result: UInt32 = 0
        for part in parts {
            guard let octet = UInt8(part), String(octet) == String(part) else { return nil }
            result = (result << 8) | UInt32(octet)
        }
        return result
    }

    static func string(_ number: UInt32) -> String {
        [24, 16, 8, 0].map { String((number >> $0) & 255) }.joined(separator: ".")
    }

    static func isLocal(_ n: UInt32) -> Bool {
        (n & 0xff000000) == 0x0a000000 ||
        (n & 0xfff00000) == 0xac100000 ||
        (n & 0xffff0000) == 0xc0a80000 ||
        (n & 0xffff0000) == 0xa9fe0000
    }

    func containsPeer(_ n: UInt32) -> Bool {
        let network = address & mask
        let broadcast = network | ~mask
        return Self.isLocal(n) && n != address && n > network && n < broadcast && (n & mask) == network
    }

    func candidates(gateways: [String], explicitAddress: String? = nil) -> [String] {
        let strings = explicitAddress.map { [$0] } ??
            (gateways + [Self.string((address & mask) | 1), "192.168.122.1", "10.0.0.1"])
        var seen = Set<UInt32>()
        return strings.compactMap { str in
            guard let n = Self.number(str), containsPeer(n), seen.insert(n).inserted else { return nil }
            return Self.string(n)
        }
    }

    #if canImport(Network) && canImport(Darwin)
    static func current() -> [CameraWiFiSubnet] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let head = list else { return [] }
        defer { freeifaddrs(head) }
        var result: [CameraWiFiSubnet] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let entry = cursor {
            let item = entry.pointee
            cursor = item.ifa_next
            guard String(cString: item.ifa_name) == "en0",
                  let addr = item.ifa_addr, let netmask = item.ifa_netmask,
                  addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            guard isLocal(ip), mask != 0, mask != UInt32.max else { continue }
            result.append(CameraWiFiSubnet(address: ip, mask: mask))
        }
        return result
    }
    #else
    static func current() -> [CameraWiFiSubnet] { [] }
    #endif
}

enum SonySSDP {
    static func descriptionURL(_ bytes: Data, from address: String) -> URL? {
        guard bytes.count <= 16 * 1024, let text = String(data: bytes, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let status = lines.first, status.uppercased().hasPrefix("HTTP/1.1 200 ") else { return nil }
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "location" else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: value), url.scheme == "http", url.host == address,
                  url.user == nil, url.password == nil, url.fragment == nil,
                  url.port.map({ (1...65535).contains($0) }) ?? true else { continue }
            return url
        }
        return nil
    }
}

#if canImport(Network) && canImport(Darwin)
// Some UPnP devices answer a direct M-SEARCH on UDP 1900. This optional
// unicast probe can locate a descriptor on an otherwise unknown HTTP port.
private final class DirectSSDPQuery: @unchecked Sendable {
    private let queue = DispatchQueue(label: "LiliaCam.DirectSSDP")
    private let connection: NWConnection
    private let address: String
    private var completion: CheckedContinuation<URL?, Never>?

    init(address: String) {
        self.address = address
        let parameters = NWParameters.udp
        parameters.requiredInterfaceType = .wifi
        connection = NWConnection(host: NWEndpoint.Host(address), port: 1900, using: parameters)
    }

    func read() async -> URL? {
        await withCheckedContinuation { continuation in
            queue.async {
                self.completion = continuation
                self.connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        let message = "M-SEARCH * HTTP/1.1\r\nHOST: \(self.address):1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: urn:schemas-upnp-org:service:ContentDirectory:1\r\n\r\n"
                        self.connection.send(content: Data(message.utf8), completion: .contentProcessed { error in
                            if error != nil { self.finish(nil) }
                            else { self.receive() }
                        })
                    case .failed, .cancelled: self.finish(nil)
                    default: break
                    }
                }
                self.connection.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + 2) { self.finish(nil) }
            }
        }
    }

    private func receive() {
        guard completion != nil else { return }
        connection.receiveMessage { data, _, _, error in
            if let data, let url = SonySSDP.descriptionURL(data, from: self.address) {
                self.finish(url)
            } else if error == nil && data != nil {
                self.receive()
            } else {
                self.finish(nil)
            }
        }
    }

    private func finish(_ url: URL?) {
        guard let completion else { return }
        self.completion = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        completion.resume(returning: url)
    }
}

private final class WiFiGatewayLookup: @unchecked Sendable {
    private let queue = DispatchQueue(label: "LiliaCam.WiFiGateway")
    private let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
    // All reads and writes take place on the same queue.
    private var completion: CheckedContinuation<[String], Never>?

    func read() async -> [String] {
        await withCheckedContinuation { continuation in
            queue.async {
                self.completion = continuation
                self.monitor.pathUpdateHandler = { path in
                    let gateways = path.gateways.compactMap { endpoint -> String? in
                        guard case .hostPort(let host, _) = endpoint,
                              case .ipv4(let address) = host else { return nil }
                        return address.debugDescription
                    }
                    self.finish(gateways)
                }
                self.monitor.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + 1) { self.finish([]) }
            }
        }
    }
    private func finish(_ gateways: [String]) {
        guard let completion else { return }
        self.completion = nil
        monitor.pathUpdateHandler = nil
        monitor.cancel()
        completion.resume(returning: gateways)
    }
}
#endif

struct CameraNetworkSnapshot: Sendable {
    let subnets: [CameraWiFiSubnet]
    let gateways: [String]

    static func current() async -> CameraNetworkSnapshot {
        #if canImport(Network) && canImport(Darwin)
        let gateways = await WiFiGatewayLookup().read()
        #else
        let gateways: [String] = []
        #endif
        return CameraNetworkSnapshot(subnets: CameraWiFiSubnet.current(), gateways: gateways)
    }

    func candidates(explicitAddress: String?) -> [String] {
        var seen = Set<String>()
        return subnets.flatMap {
            $0.candidates(gateways: gateways, explicitAddress: explicitAddress)
        }.filter { seen.insert($0).inserted }
    }
}

struct SonyCameraDiscovery: Sendable {
    let transport: any CameraTransport
    let locateDescription: @Sendable (String) async -> URL?
    let networkSnapshot: @Sendable () async -> CameraNetworkSnapshot

    init(transport: any CameraTransport = CameraHTTPTransport(),
         locateDescription: @escaping @Sendable (String) async -> URL? = { address in await SonyCameraDiscovery.directDescription(address) },
         networkSnapshot: @escaping @Sendable () async -> CameraNetworkSnapshot = { await CameraNetworkSnapshot.current() }) {
        self.transport = transport
        self.locateDescription = locateDescription
        self.networkSnapshot = networkSnapshot
    }

    static func directDescription(_ address: String) async -> URL? {
        #if canImport(Network) && canImport(Darwin)
        return await DirectSSDPQuery(address: address).read()
        #else
        return nil
        #endif
    }

    // Sony's documented-by-capture pull-mode description is tried first.
    // Generic description locations are compatibility probes, not guarantees.
    func probe(address: String, legacyFallback: Bool = false) async throws -> SonyCamera? {
        guard let number = CameraWiFiSubnet.number(address), CameraWiFiSubnet.isLocal(number) else { return nil }
        let primary = URL(string: "http://\(address):64321/DmsDesc.xml")!
        if let camera = try await describe(primary) { return camera }
        try Task.checkCancellation()
        if let url = await locateDescription(address), url != primary,
           url.scheme == "http", url.host == address, url.user == nil,
           url.password == nil, url.fragment == nil,
           url.port.map({ (1...65535).contains($0) }) ?? true,
           let camera = try await describe(url) { return camera }
        for (port, path) in [(64321, "/description.xml"), (80, "/DmsDesc.xml"), (80, "/description.xml")] {
            let url = URL(string: "http://\(address):\(port)\(path)")!
            if let camera = try await describe(url) { return camera }
        }
        // Compatibility with the previously verified ZV-1A path; never
        // guess a proprietary control URL on an arbitrary address.
        if legacyFallback && address == "192.168.122.1" {
            return SonyCamera(transport: transport)
        }
        return nil
    }

    private func describe(_ url: URL) async throws -> SonyCamera? {
        try Task.checkCancellation()
        var request = URLRequest(url: url, timeoutInterval: 2)
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.httpMethod = "GET"
        guard let data = try? await transport.load(request, maximumBytes: 256 * 1024),
              let device = try? SonyDeviceDescription.parse(data, descriptionURL: url) else { return nil }
        return device.camera(transport: transport)
    }

    func resolve(explicitAddress: String? = nil, legacyFallback: Bool = false,
                 attempts: Int = 1) async throws -> SonyCamera {
        if let explicitAddress {
            guard let number = CameraWiFiSubnet.number(explicitAddress), CameraWiFiSubnet.isLocal(number) else {
                throw CameraError.message(tr("Ungültige lokale Kamera-IP."))
            }
        }
        for attempt in 0..<max(1, attempts) {
            try Task.checkCancellation()
            let snapshot = await networkSnapshot()
            let candidates = snapshot.candidates(explicitAddress: explicitAddress)
            // Try candidate hosts concurrently, never a full subnet scan.
            let result = try await withThrowingTaskGroup(of: SonyCamera?.self) { group in
                for address in candidates.prefix(4) {
                    group.addTask { try await probe(address: address, legacyFallback: legacyFallback) }
                }
                while let result = try await group.next() {
                    if let camera = result {
                        group.cancelAll()
                        return camera
                    }
                }
                return nil as SonyCamera?
            }
            if let result { return result }
            if attempt + 1 < attempts { try await Task.sleep(nanoseconds: 1_000_000_000) }
        }
        throw CameraError.message(tr("Keine kompatible Sony im Kamera-WLAN gefunden. Prüfe den Übertragungsmodus und die WLAN-Verbindung."))
    }
}
