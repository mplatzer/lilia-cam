import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from xml.sax.saxutils import escape
from sony_soap_probe import Camera

JPEG = b"\xff\xd8mock-original\xff\xd9"

class SimulatedSony(BaseHTTPRequestHandler):
    def log_message(self, *_): pass
    def reply(self, body):
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_POST(self):
        message = self.rfile.read(int(self.headers["Content-Length"])).decode()
        if self.path != "/upnp/control/ContentDirectory":
            self.send_error(404)
            return
        if "<ObjectID>PhotoRoot</ObjectID>" in message:
            inner = '<DIDL-Lite><container id="day"><title>Christmas</title></container></DIDL-Lite>'
        elif "<ObjectID>day</ObjectID>" in message:
            inner = f'<DIDL-Lite><item id="photo1"><title>DSC00001.JPG</title><res protocolInfo="http-get:*:image/jpeg:*" size="4" resolution="160x120">/thumb</res><res protocolInfo="http-get:*:image/jpeg:*" size="{len(JPEG)}" resolution="5472x3648">/original</res><res protocolInfo="http-get:*:image/jpeg:*" size="999999">http://example.org/a.jpg</res></item></DIDL-Lite>'
        else:
            self.send_error(400)
            return
        self.reply(f"<Envelope><Body><Result>{escape(inner)}</Result><NumberReturned>1</NumberReturned><TotalMatches>1</TotalMatches></Body></Envelope>".encode())
    def do_GET(self):
        if self.path == "/original":
            self.reply(JPEG)
        else:
            self.send_error(404)

class SOAPTests(unittest.TestCase):
    def test_nested_browse_and_largest_jpeg(self):
        with ThreadingHTTPServer(("127.0.0.1", 0), SimulatedSony) as server:
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                camera = Camera("127.0.0.1", server.server_port)
                items = list(camera.entries("PhotoRoot"))
                self.assertEqual(len(items), 1)
                candidate = camera.jpeg_candidate(items[0])
                self.assertEqual(candidate[2], "5472x3648")
                self.assertEqual(candidate[3].path, "/original")
                self.assertEqual(camera.download(candidate), JPEG)
            finally:
                server.shutdown()
                thread.join()

if __name__ == "__main__":
    unittest.main()
