import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import CameraCore

private let base = URL(string: "http://192.168.122.1:64321/")!
private let jpeg = Data([255,216,1,2,255,217])

private func envelope(_ inner: String, returned: Int, total: Int) -> Data {
    let escaped = inner.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    return Data("""
    <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>
    <BrowseResponse><Result>\(escaped)</Result><NumberReturned>\(returned)</NumberReturned><TotalMatches>\(total)</TotalMatches></BrowseResponse>
    </s:Body></s:Envelope>
    """.utf8)
}

private let item = """
<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/">
<item id="photo1"><dc:title>DSC00001.JPG</dc:title><dc:date>2026-12-25T10:00:00</dc:date>
<res protocolInfo="http-get:*:image/jpeg:*" size="4" resolution="160x120">/thumb</res>
<res protocolInfo="http-get:*:image/jpeg:*" size="6" resolution="5472x3648">/original</res>
<res protocolInfo="http-get:*:image/jpeg:*" size="10000">http://example.org/bad.jpg</res>
</item></DIDL-Lite>
"""

private struct SimulatedCamera: CameraTransport {
    func load(_ request: URLRequest, maximumBytes: Int) async throws -> Data {
        guard let url = request.url, url.host == base.host else { throw CameraError.message("Wrong host") }
        if request.httpMethod == "POST", url.path == "/upnp/control/ContentDirectory" {
            let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
            if body.contains("<ObjectID>PhotoRoot</ObjectID>") {
                return envelope("<DIDL-Lite><container id=\"day\"><title>Christmas</title></container></DIDL-Lite>", returned: 1,total: 1)
            }
            if body.contains("<ObjectID>day</ObjectID>") {
                return envelope(item, returned: 1,total: 1)
            }
        }
        if request.httpMethod == "GET", url.path == "/original" { return jpeg }
        throw CameraError.message("Unexpected request")
    }
}

private actor RetryCamera: CameraTransport {
    private var paths: [String] = []
    let invalidJPEG: Bool
    init(invalidJPEG: Bool = false) { self.invalidJPEG = invalidJPEG }
    func observedPaths() -> [String] { paths }
    func load(_ request: URLRequest, maximumBytes: Int) async throws -> Data {
        guard let url = request.url else { throw CameraError.message("Missing URL") }
        paths.append(url.path)
        if request.httpMethod == "GET", url.path == "/original" {
            if invalidJPEG { return Data([0,1,2]) }
            throw URLError(.timedOut)
        }
        if request.httpMethod == "POST" {
            return envelope(item.replacingOccurrences(of: "/original", with: "/fresh"), returned: 1, total: 1)
        }
        if request.httpMethod == "GET", url.path == "/fresh" { return jpeg }
        throw CameraError.message("Unexpected request")
    }
}

final class SOAPTests: XCTestCase {
    func testBrowseEscapesObjectID() {
        let xml = String(decoding: SOAPCodec.browseBody(id: "A&B<", index: 100), as: UTF8.self)
        XCTAssertTrue(xml.contains("<ObjectID>A&amp;B&lt;</ObjectID>"))
        XCTAssertTrue(xml.contains("<StartingIndex>100</StartingIndex>"))
    }
    func testParsingAndResourceSelection() throws {
        let page = try SOAPCodec.parseBrowse(envelope(item, returned: 1, total: 1), baseURL: base)
        let photo = try XCTUnwrap(page.photos.first)
        XCTAssertEqual(photo.name,"DSC00001.JPG")
        XCTAssertEqual(photo.original.url.path,"/original")
        XCTAssertEqual(photo.original.resolution,"5472x3648")
        XCTAssertEqual(photo.thumbnail?.url.path,"/thumb")
    }
    func testWalkAndDownload() async throws {
        let camera = SonyCamera(baseURL: base, transport: SimulatedCamera())
        let photos = try await camera.photos()
        XCTAssertEqual(photos.count, 1)
        let downloaded = try await camera.jpeg(XCTUnwrap(photos.first).original)
        XCTAssertEqual(downloaded, jpeg)
    }
    func testPreviewWithoutSizeOrResolution() throws {
        let didl = """
        <DIDL-Lite><item id="photo"><title>SONY.JPG</title>
        <res protocolInfo="http-get:*:image/jpeg:DLNA.ORG_PN=JPEG_TN">/small</res>
        <res protocolInfo="http-get:*:image/jpeg:*" size="2000000">/original</res>
        </item></DIDL-Lite>
        """
        let page = try SOAPCodec.parseBrowse(envelope(didl, returned: 1, total: 1), baseURL: base)
        let photo = try XCTUnwrap(page.photos.first)
        XCTAssertEqual(photo.original.url.path, "/original")
        XCTAssertEqual(photo.thumbnail?.url.path, "/small")
    }

    func testPreviewAcceptsApproximateAdvertisedSize() async throws {
        let camera = SonyCamera(baseURL: base, transport: SimulatedCamera())
        let candidate = CameraResource(url: URL(string: "http://192.168.122.1:64321/original")!,
                                       size: 200, resolution: "160x120")
        let data = try await camera.previewData(candidate)
        XCTAssertEqual(data, jpeg)
        do {
            _ = try await camera.jpeg(candidate)
            XCTFail("Original import must still reject mismatched sizes")
        } catch { }
    }

    func testConnectionRetryRefreshesResourceURL() async throws {
        let photo = try XCTUnwrap(SOAPCodec.parseBrowse(envelope(item, returned: 1, total: 1), baseURL: base).photos.first)
        let transport = RetryCamera()
        let camera = SonyCamera(baseURL: base, transport: transport)
        let result = try await camera.jpegRefreshingOnConnectionError(photo)
        XCTAssertEqual(result, jpeg)
        let paths = await transport.observedPaths()
        XCTAssertEqual(paths, ["/original", "/upnp/control/ContentDirectory", "/fresh"])
    }

    func testInvalidOriginalIsNotRetried() async throws {
        let photo = try XCTUnwrap(SOAPCodec.parseBrowse(envelope(item, returned: 1, total: 1), baseURL: base).photos.first)
        let transport = RetryCamera(invalidJPEG: true)
        let camera = SonyCamera(baseURL: base, transport: transport)
        do {
            _ = try await camera.jpegRefreshingOnConnectionError(photo)
            XCTFail("Invalid JPEG must not be accepted")
        } catch { }
        let paths = await transport.observedPaths()
        XCTAssertEqual(paths, ["/original"])
    }

    func testBadSOAPRejected() {
        XCTAssertThrowsError(try SOAPCodec.parseBrowse(Data("<bad/>".utf8), baseURL: base))
    }
    func testUntrustedURLRejected() async {
        let camera = SonyCamera(baseURL: base, transport: SimulatedCamera())
        do {
            _ = try await camera.jpeg(CameraResource(url: URL(string:"http://example.org/a.jpg")!,size:0,resolution:""))
            XCTFail("Foreign host should not be downloaded")
        } catch { }
    }
}

private let videoItem = """
<DIDL-Lite><item id="movie1"><title>C0001.MP4</title><date>2026-12-25T11:00:00</date>
<res protocolInfo="http-get:*:video/mp4:*" size="120" resolution="3840x2160">/original.mp4</res>
<res protocolInfo="http-get:*:video/mp4:*" size="24" resolution="1280x720">/proxy.mp4</res>
<res protocolInfo="http-get:*:image/jpeg:*" size="500" resolution="320x180">/poster</res>
<res protocolInfo="http-get:*:video/mp4:*" size="9999">http://example.org/bad.mp4</res>
</item></DIDL-Lite>
"""

private actor MediaFixture: CameraTransport {
    private var rootRequests = 0
    private let failFirst: Bool
    private let badFile: Bool
    init(failFirst: Bool = false, badFile: Bool = false) {
        self.failFirst = failFirst; self.badFile = badFile
    }
    func load(_ request: URLRequest, maximumBytes: Int) async throws -> Data {
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        if body.contains("<ObjectID>PhotoRoot</ObjectID>") {
            rootRequests += 1
            if failFirst && rootRequests == 1 { throw URLError(.notConnectedToInternet) }
            return envelope(item, returned: 1, total: 1)
        }
        if body.contains("<ObjectID>0</ObjectID>") {
            return envelope("<DIDL-Lite><container id=\"Movies\"><title>Videos</title></container></DIDL-Lite>", returned: 1, total: 1)
        }
        if body.contains("<ObjectID>Movies</ObjectID>") {
            return envelope(videoItem, returned: 1, total: 1)
        }
        throw CameraError.message("Unexpected fixture request")
    }
    func downloadVideo(_ request: URLRequest, maximumBytes: Int) async throws -> URL {
        guard request.url?.path == "/original.mp4" else { throw CameraError.message("Wrong video resource") }
        var data = Data([0, 0, 0, 20])
        data.append(Data("ftypisom".utf8))
        data.append(Data(repeating: 0, count: badFile ? 107 : 108))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try data.write(to: file)
        return file
    }
}

extension SOAPTests {
    func testVideoUsesOriginalAndOnlyJPEGThumbnail() throws {
        let parsed = try SOAPCodec.parseBrowse(envelope(videoItem, returned: 1, total: 1), baseURL: base)
        let video = try XCTUnwrap(parsed.photos.first)
        XCTAssertTrue(video.isVideo)
        XCTAssertEqual(video.original.url.path, "/original.mp4")
        XCTAssertEqual(video.original.resolution, "3840x2160")
        XCTAssertEqual(video.previews.map { $0.url.path }, ["/poster"])
    }

    func testItemWithOnlyVideoThumbnailIsNotImportedAsVideo() throws {
        let didl = """
        <DIDL-Lite><item id="movie"><title>C0002.MP4</title>
        <res protocolInfo="http-get:*:image/jpeg:*" size="100">/thumbnail.jpg</res>
        </item></DIDL-Lite>
        """
        let parsed = try SOAPCodec.parseBrowse(envelope(didl, returned: 1, total: 1), baseURL: base)
        XCTAssertTrue(parsed.photos.isEmpty)
    }

    func testVideoDiscoveryAfterDelayedWiFiAndFileTransfer() async throws {
        let camera = SonyCamera(baseURL: base, transport: MediaFixture(failFirst: true))
        let entries = try await camera.media(readinessAttempts: 2)
        XCTAssertEqual(entries.count, 2)
        let video = try XCTUnwrap(entries.first(where: { $0.isVideo }))
        let file = try await camera.video(video.original)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(try Data(contentsOf: file).count, 120)
    }

    func testRejectTruncatedMP4() async throws {
        let camera = SonyCamera(baseURL: base, transport: MediaFixture(badFile: true))
        let parsed = try SOAPCodec.parseBrowse(envelope(videoItem, returned: 1, total: 1), baseURL: base)
        let video = try XCTUnwrap(parsed.photos.first)
        do {
            _ = try await camera.video(video.original)
            XCTFail("Truncated MP4 must not be imported")
        } catch { }
    }
}

private struct StandardRootFixture: CameraTransport {
    func load(_ request: URLRequest, maximumBytes: Int) async throws -> Data {
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        if body.contains("<ObjectID>0</ObjectID>") {
            return envelope(videoItem, returned: 1, total: 1)
        }
        throw CameraError.message("Unsupported catalogue")
    }
}

extension SOAPTests {
    func testStandardRootFallback() async throws {
        let camera = SonyCamera(baseURL: base, transport: StandardRootFixture())
        let entries = try await camera.media()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.name, "C0001.MP4")
    }
}
