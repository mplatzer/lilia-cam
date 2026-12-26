"""Loopback-only Sony UPnP fixture for the Swift URLSession integration tests.

The synthetic payloads test transport integrity, not image/video decoding.
No real camera, private images, credentials, or external network needed.
"""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import sys
import xml.etree.ElementTree as ET

JPEG = bytes([255, 216, 1, 2, 255, 217])
PREVIEW = bytes([255, 216, 255, 217])
MP4 = bytes([0, 0, 0, 20]) + b"ftypisom" + bytes(range(256)) * 4096
SERVICE = "urn:schemas-upnp-org:service:ContentDirectory:2"


class CameraHandler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def send_bytes(self, data, kind="application/octet-stream"):
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/custom/device.xml":
            address = f"http://127.0.0.1:{self.server.server_port}"
            self.send_bytes(f"""<root xmlns="urn:schemas-upnp-org:device-1-0"
                    xmlns:av="urn:schemas-sony-com:av">
                <URLBase>{address}/media/</URLBase>
                <device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>
                <manufacturer>Sony Corporation</manufacturer><friendlyName>DSC-HX60</friendlyName>
                <av:photoRoot>Pictures</av:photoRoot><serviceList><service>
                <serviceType>{SERVICE}</serviceType><controlURL>browse</controlURL>
                </service></serviceList></device></root>""".encode(), "text/xml")
        elif self.path == "/media/original.jpg":
            self.send_bytes(JPEG, "image/jpeg")
        elif self.path == "/media/thumb.jpg":
            self.send_bytes(PREVIEW, "image/jpeg")
        elif self.path == "/media/original.mp4":
            self.send_bytes(MP4, "video/mp4")
        elif self.path == "/media/short.mp4":
            self.send_bytes(MP4[:12], "video/mp4")
        elif self.path == "/media/redirect.jpg":
            self.send_response(302)
            self.send_header("Location", "/media/original.jpg")
            self.send_header("Content-Length", "0")
            self.end_headers()
        else:
            self.send_error(404)

    def do_POST(self):
        if self.path != "/media/browse" or self.headers.get("SOAPACTION") != f'"{SERVICE}#Browse"':
            self.send_error(400)
            return
        body = self.rfile.read(int(self.headers["Content-Length"]))
        try:
            root = ET.fromstring(body)
            object_id = next(node.text for node in root.iter() if node.tag.endswith("ObjectID"))
        except (ET.ParseError, StopIteration):
            self.send_error(400)
            return
        if object_id != "Pictures":
            self.send_error(404)
            return
        didl = f"""<DIDL-Lite>
            <item id="photo"><title>DSC00001.JPG</title><date>2026-12-25T10:00:00</date>
              <res size="{len(PREVIEW)}" protocolInfo="http-get:*:image/jpeg:*" resolution="160x120">thumb.jpg</res>
              <res size="{len(JPEG)}" protocolInfo="http-get:*:image/jpeg:*" resolution="5472x3648">original.jpg</res>
            </item>
            <item id="movie"><title>C0001.MP4</title><date>2026-12-25T10:01:00</date>
              <res size="{len(MP4)}" protocolInfo="http-get:*:video/mp4:*" resolution="1920x1080">original.mp4</res>
            </item>
            </DIDL-Lite>"""
        envelope = ET.Element("Envelope")
        response = ET.SubElement(ET.SubElement(envelope, "Body"), "BrowseResponse")
        ET.SubElement(response, "Result").text = didl
        ET.SubElement(response, "NumberReturned").text = "2"
        ET.SubElement(response, "TotalMatches").text = "2"
        self.send_bytes(ET.tostring(envelope, encoding="utf-8"), "text/xml")


if __name__ == "__main__":
    with ThreadingHTTPServer(("127.0.0.1", 0), CameraHandler) as server:
        print(server.server_port, flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            sys.exit(0)
