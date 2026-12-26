#if os(macOS) || os(Linux)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import CameraCore

private final class CameraFixtureServer {
    private let process: Process
    private let output: Pipe
    let descriptorURL: URL

    init() throws {
        let process = Process()
        let output = Pipe()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", root.appendingPathComponent("tools/http_camera_fixture.py").path]
        process.standardOutput = output
        try process.run()
        // The loopback server prints its ephemeral port only after binding.
        // On startup failure the subprocess exits and closes the pipe.
        let data = output.fileHandleForReading.availableData
        guard let port = String(data: data, encoding: .utf8)
                    .flatMap({ UInt16($0.trimmingCharacters(in: .whitespacesAndNewlines)) }),
              port > 0 else {
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            throw CameraError.message("Could not start HTTP fixture")
        }
        self.process = process
        self.output = output
        descriptorURL = URL(string: "http://127.0.0.1:\(port)/custom/device.xml")!
    }

    deinit {
        if process.isRunning { process.terminate(); process.waitUntilExit() }
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [VideoTransferProgress] = []
    func add(_ value: VideoTransferProgress) {
        lock.lock(); defer { lock.unlock() }
        values.append(value)
    }
    func recorded() -> [VideoTransferProgress] {
        lock.lock(); defer { lock.unlock() }
        return values
    }
}

final class HTTPIntegrationTests: XCTestCase {
    func testRealHTTPTransportWithDiscoveredEndpointAndRepeatedOriginalImports() async throws {
        let server = try CameraFixtureServer()
        let transport = CameraHTTPTransport()
        let bytes = try await transport.load(URLRequest(url: server.descriptorURL), maximumBytes: 256 * 1024)
        let description = try SonyDeviceDescription.parse(bytes, descriptionURL: server.descriptorURL)
        let camera = description.camera(transport: transport)
        XCTAssertEqual(camera.controlURL.path, "/media/browse")
        XCTAssertEqual(camera.serviceType, "urn:schemas-upnp-org:service:ContentDirectory:2")
        XCTAssertEqual(camera.photoRoot, "Pictures")
        let gallery = try await camera.media()
        XCTAssertEqual(gallery.count, 2)
        let photo = try XCTUnwrap(gallery.first(where: { !$0.isVideo }))
        let video = try XCTUnwrap(gallery.first(where: { $0.isVideo }))
        XCTAssertEqual(photo.original.resolution, "5472x3648")
        let thumbnail = try XCTUnwrap(photo.thumbnail)
        let previewData = try await camera.previewData(thumbnail)
        XCTAssertEqual(previewData, Data([255,216,255,217]))
        let original = try await camera.jpeg(photo.original)
        XCTAssertEqual(original, Data([255,216,1,2,255,217]))

        var expectedVideo = Data([0,0,0,20])
        expectedVideo.append(Data("ftypisom".utf8))
        let block = Data((0...255).map { UInt8($0) })
        for _ in 0..<4096 { expectedVideo.append(block) }
        let progress = ProgressRecorder()
        let downloaded = try await camera.video(video.original, onProgress: { progress.add($0) })
        defer { try? FileManager.default.removeItem(at: downloaded) }
        XCTAssertEqual(try Data(contentsOf: downloaded), expectedVideo)
        XCTAssertEqual(video.original.size, expectedVideo.count)
        XCTAssertTrue(progress.recorded().contains { $0.received == Int64(expectedVideo.count) })

        // Re-use the same discovered camera, and browse/download again.
        let refreshed = try await camera.media()
        XCTAssertEqual(refreshed.map(\.importKey), gallery.map(\.importKey))
        let second = try await camera.jpeg(photo.original)
        XCTAssertEqual(second, original)

        let short = CameraResource(url: URL(string: "short.mp4", relativeTo: description.baseURL)!.absoluteURL,
                                   size: expectedVideo.count, resolution: "1920x1080")
        do {
            let unexpected = try await camera.video(short)
            try? FileManager.default.removeItem(at: unexpected)
            XCTFail("Truncated MP4 should be rejected")
        } catch { }
        let redirect = CameraResource(url: URL(string: "redirect.jpg", relativeTo: description.baseURL)!.absoluteURL,
                                      size: original.count, resolution: "5472x3648")
        do {
            _ = try await camera.jpeg(redirect)
            XCTFail("HTTP redirects must not be followed, even on the same host")
        } catch { }
    }
}
#endif
