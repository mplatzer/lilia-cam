import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import CameraCore

private let descriptorURL = URL(string: "http://10.44.3.7:64321/DmsDesc.xml")!

private func descriptionXML(manufacturer: String = "Sony Corporation",
                            model: String = "DSC-HX60",
                            base: String = "",
                            control: String = "/alternate:control/browse",
                            service: String = "urn:schemas-upnp-org:service:ContentDirectory:2") -> Data {
    Data("""
    <root xmlns="urn:schemas-upnp-org:device-1-0" xmlns:av="urn:schemas-sony-com:av">
    \(base.isEmpty ? "" : "<URLBase>\(base)</URLBase>")
    <device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>
    <manufacturer>\(manufacturer)</manufacturer><friendlyName>\(model)</friendlyName>
    <av:photoRoot>Pictures</av:photoRoot><serviceList>
    <service><serviceType>\(service)</serviceType><controlURL>\(control)</controlURL></service>
    </serviceList></device></root>
    """.utf8)
}

private actor DiscoveryFixture: CameraTransport {
    var requests: [URLRequest] = []
    let description: Data?
    let customOnly: Bool
    init(description: Data?, customOnly: Bool = false) { self.description = description; self.customOnly = customOnly }
    func observed() -> [URLRequest] { requests }

    func load(_ request: URLRequest, maximumBytes: Int) async throws -> Data {
        requests.append(request)
        if request.httpMethod == "GET", (customOnly ? ["/custom.xml"] : ["/DmsDesc.xml", "/custom.xml"]).contains(request.url?.path ?? ""), let description {
            return description
        }
        if request.httpMethod == "POST", request.url?.path == "/media/browse" {
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            guard request.value(forHTTPHeaderField: "SOAPACTION") == "\"urn:schemas-upnp-org:service:ContentDirectory:2#Browse\"",
                  body.contains("<ObjectID>Pictures</ObjectID>"),
                  body.contains("urn:schemas-upnp-org:service:ContentDirectory:2") else {
                throw CameraError.message("Wrong SOAP service or photo root")
            }
            return Data("""
            <Envelope><Body><BrowseResponse><Result>
            &lt;DIDL-Lite&gt;&lt;item id="1"&gt;&lt;title&gt;DSC1.JPG&lt;/title&gt;
            &lt;res size="6"&gt;original.jpg&lt;/res&gt;&lt;/item&gt;&lt;/DIDL-Lite&gt;
            </Result><NumberReturned>1</NumberReturned><TotalMatches>1</TotalMatches>
            </BrowseResponse></Body></Envelope>
            """.utf8)
        }
        throw CameraError.message("Not found")
    }
}

final class DiscoveryTests: XCTestCase {
    func testDynamicLocalAddressAndAdvertisedService() async throws {
        let xml = descriptionXML(base: "http://10.44.3.7:8080/media/", control: "browse")
        let fixture = DiscoveryFixture(description: xml)
        let found = try await SonyCameraDiscovery(transport: fixture, locateDescription: { _ in nil }).probe(address: "10.44.3.7")
        let camera = try XCTUnwrap(found)
        XCTAssertEqual(camera.modelName, "DSC-HX60")
        XCTAssertEqual(camera.controlURL.absoluteString, "http://10.44.3.7:8080/media/browse")
        XCTAssertEqual(camera.serviceType, "urn:schemas-upnp-org:service:ContentDirectory:2")
        let photos = try await camera.photos()
        XCTAssertEqual(photos.first?.original.url.absoluteString, "http://10.44.3.7:8080/media/original.jpg")
        let requests = await fixture.observed()
        XCTAssertEqual(requests.map { $0.httpMethod }, ["GET", "POST"])
        XCTAssertTrue(requests.allSatisfy { $0.url?.host == "10.44.3.7" })
    }

    func testDirectSSDPFindsAlternateDescriptionPort() async throws {
        let response = Data("HTTP/1.1 200 OK\r\nLoCaTiOn: http://10.44.3.7:8181/custom.xml\r\n\r\n".utf8)
        let fixture = DiscoveryFixture(description: descriptionXML(control: "/browse"), customOnly: true)
        let discovery = SonyCameraDiscovery(transport: fixture, locateDescription: { address in
            SonySSDP.descriptionURL(response, from: address)
        })
        let found = try await discovery.probe(address: "10.44.3.7")
        XCTAssertEqual(found?.controlURL.absoluteString, "http://10.44.3.7:8181/browse")
        XCTAssertNil(SonySSDP.descriptionURL(response, from: "10.44.3.8"))
        XCTAssertNil(SonySSDP.descriptionURL(Data("HTTP/1.1 200 OK\r\nLOCATION: http://example.org/a\r\n".utf8), from: "10.44.3.7"))
        let requests = await fixture.observed()
        XCTAssertEqual(requests.map { $0.url?.path }, ["/DmsDesc.xml", "/custom.xml"])
    }

    func testAbsoluteAndRelativeControlURLs() throws {
        let absolute = try SonyDeviceDescription.parse(
            descriptionXML(control: "http://10.44.3.7:8200/new"), descriptionURL: descriptorURL)
        XCTAssertEqual(absolute.controlURL.absoluteString, "http://10.44.3.7:8200/new")
        let relative = try SonyDeviceDescription.parse(
            descriptionXML(control: "new"), descriptionURL: descriptorURL)
        XCTAssertEqual(relative.controlURL.absoluteString, "http://10.44.3.7:64321/new")
    }

    func testRejectsForeignURLsAndNonCameraDescriptions() {
        for data in [
            descriptionXML(manufacturer: "Other"),
            descriptionXML(model: "TV"),
            descriptionXML(base: "http://example.org/"),
            descriptionXML(control: "http://192.168.0.2/control"),
            descriptionXML(control: "http://user:pw@10.44.3.7/control"),
            descriptionXML(control: "//example.org/control"),
            descriptionXML(service: "urn:schemas-upnp-org:service:ConnectionManager:1")
        ] {
            XCTAssertThrowsError(try SonyDeviceDescription.parse(data, descriptionURL: descriptorURL))
        }
    }

    func testLegacyFallbackRemainsRestricted() async throws {
        let fixture = DiscoveryFixture(description: nil)
        let legacy = try await SonyCameraDiscovery(transport: fixture, locateDescription: { _ in nil }).probe(address: "192.168.122.1", legacyFallback: true)
        XCTAssertEqual(legacy?.controlURL.absoluteString, "http://192.168.122.1:64321/upnp/control/ContentDirectory")
        let unsupported = try await SonyCameraDiscovery(transport: fixture, locateDescription: { _ in nil }).probe(address: "10.0.0.1", legacyFallback: true)
        XCTAssertNil(unsupported)
        let external = try await SonyCameraDiscovery(transport: fixture, locateDescription: { _ in nil }).probe(address: "8.8.8.8")
        XCTAssertNil(external)
        let requests = await fixture.observed()
        XCTAssertFalse(requests.contains { $0.url?.host == "8.8.8.8" })
    }

    func testSubnetCandidateSelection() throws {
        let subnet = CameraWiFiSubnet(address: try XCTUnwrap(CameraWiFiSubnet.number("10.44.3.19")),
                                      mask: try XCTUnwrap(CameraWiFiSubnet.number("255.255.255.0")))
        XCTAssertEqual(subnet.candidates(gateways: ["10.44.3.7", "8.8.8.8", "10.44.3.19", "10.44.3.255", "10.44.3.7"]),
                       ["10.44.3.7", "10.44.3.1"])
        XCTAssertEqual(subnet.candidates(gateways: [], explicitAddress: "10.44.3.42"), ["10.44.3.42"])
        XCTAssertTrue(subnet.candidates(gateways: [], explicitAddress: "10.0.0.1").isEmpty)
        let oldSony = CameraWiFiSubnet(address: 0x0a000005, mask: 0xffffff00)
        XCTAssertEqual(oldSony.candidates(gateways: []), ["10.0.0.1"])
        let zv = CameraWiFiSubnet(address: 0xc0a87a02, mask: 0xffffff00)
        XCTAssertEqual(zv.candidates(gateways: []), ["192.168.122.1"])
    }
}
