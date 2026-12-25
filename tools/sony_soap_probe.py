#!/usr/bin/env python3
"""Read one JPEG from a Sony camera via its local UPnP ContentDirectory service."""
from argparse import ArgumentParser
from collections import deque
from http.client import HTTPConnection
from pathlib import Path
from urllib.parse import urlsplit, urljoin
from xml.etree import ElementTree as ET
from xml.sax.saxutils import escape

SERVICE = "urn:schemas-upnp-org:service:ContentDirectory:1"
ENDPOINT = "/upnp/control/ContentDirectory"
MAX_XML = 8 * 1024 * 1024
MAX_JPEG = 64 * 1024 * 1024

def local(tag):
    return tag.rsplit("}", 1)[-1]

def field(node, name):
    return next((e.text or "" for e in node.iter() if local(e.tag) == name), "")

def number(value):
    try:
        return int(value)
    except (ValueError, TypeError):
        return 0

def pixels(value):
    try:
        w, h = value.lower().split("x")
        return int(w) * int(h)
    except (ValueError, AttributeError):
        return 0

class Camera:
    def __init__(self, host="192.168.122.1", port=64321):
        self.host = host
        self.port = port

    def request(self, method, path, body=None, headers=None, limit=MAX_XML, port=None):
        conn = HTTPConnection(self.host, port or self.port, timeout=15)
        try:
            conn.request(method, path, body=body, headers=headers or {})
            response = conn.getresponse()
            data = response.read(limit + 1)
            if len(data) > limit:
                raise RuntimeError("Response exceeds probe size limit")
            if response.status != 200:
                raise RuntimeError(f"HTTP {response.status}: {data[:350].decode(errors='replace')}")
            return data
        finally:
            conn.close()

    def browse(self, object_id, index=0):
        payload = f"""<?xml version="1.0" encoding="UTF-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
<s:Body><u:Browse xmlns:u="{SERVICE}"><ObjectID>{escape(object_id)}</ObjectID>
<BrowseFlag>BrowseDirectChildren</BrowseFlag><Filter>*</Filter><StartingIndex>{index}</StartingIndex>
<RequestedCount>100</RequestedCount><SortCriteria></SortCriteria></u:Browse></s:Body></s:Envelope>"""
        outer = ET.fromstring(self.request("POST", ENDPOINT, payload.encode(), {
            "SOAPACTION": f'"{SERVICE}#Browse"',
            "Content-Type": 'text/xml; charset="utf-8"'
        }))
        result = field(outer, "Result")
        if not result:
            raise RuntimeError("No DIDL Result in SOAP response")
        inner = ET.fromstring(result)
        returned = number(field(outer, "NumberReturned"))
        total = number(field(outer, "TotalMatches"))
        return list(inner), returned, total

    def entries(self, root):
        pending = deque([root])
        seen = set()
        while pending:
            object_id = pending.popleft()
            if object_id in seen:
                continue
            seen.add(object_id)
            if len(seen) > 1000:
                raise RuntimeError("Directory limit reached")
            index = 0
            print(f"Browsing {object_id}...", flush=True)
            while True:
                entries, returned, total = self.browse(object_id, index)
                print(f"  {returned} entries (total {total})", flush=True)
                for entry in entries:
                    if local(entry.tag) == "container" and entry.get("id"):
                        pending.append(entry.get("id"))
                    elif local(entry.tag) == "item":
                        yield entry
                if index + returned >= total:
                    break
                if returned <= 0 or index + returned > 100000:
                    raise RuntimeError("Invalid/too large pagination")
                index += returned

    def jpeg_candidate(self, item):
        name = field(item, "title")
        if not name.lower().endswith((".jpg", ".jpeg")):
            return None
        candidates = []
        for res in item:
            if local(res.tag) != "res" or not res.text:
                continue
            protocol = res.get("protocolInfo", "").lower()
            url = urlsplit(urljoin(f"http://{self.host}:{self.port}/", res.text.strip()))
            # Do not follow links to other devices or to the internet.
            if url.scheme != "http" or url.hostname != self.host or url.username or url.password:
                continue
            if protocol and "image/jpeg" not in protocol:
                continue
            size = number(res.get("size"))
            resolution = res.get("resolution", "")
            candidates.append((size, pixels(resolution), resolution, url))
        if not candidates:
            return None
        # Original normally advertises the largest byte size; log the chosen
        # advertised dimensions so the actual camera can confirm the choice.
        size, _, resolution, url = max(candidates, key=lambda a: (a[0], a[1]))
        return name, size, resolution, url

    def download(self, candidate):
        name, size, resolution, url = candidate
        if size > MAX_JPEG:
            raise RuntimeError("JPEG exceeds size limit")
        path = url.path or "/"
        if url.query:
            path += "?" + url.query
        print(f"Downloading {name} ({resolution or 'unknown dimensions'}, {size or 'unknown'} bytes advertised)", flush=True)
        data = self.request("GET", path, limit=MAX_JPEG, port=url.port or 80)
        if not data.startswith(b"\xff\xd8") or not data.endswith(b"\xff\xd9"):
            raise RuntimeError("Response does not contain a complete JPEG")
        if size and size != len(data):
            raise RuntimeError(f"Downloaded {len(data)} bytes, expected {size}")
        return data

def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="192.168.122.1")
    parser.add_argument("--port", type=int, default=64321)
    parser.add_argument("--root", default="PhotoRoot")
    parser.add_argument("--output", type=Path, default=Path("sony-test.jpg"))
    args = parser.parse_args()
    camera = Camera(args.host, args.port)
    try:
        for item in camera.entries(args.root):
            candidate = camera.jpeg_candidate(item)
            if candidate is None:
                continue
            data = camera.download(candidate)
            with args.output.open("xb") as f:
                f.write(data)
            print(f"SUCCESS: {args.output} ({len(data):,} bytes)", flush=True)
            return
        raise RuntimeError("No eligible JPEG found; make a JPEG test photo or test --root 0")
    except (OSError, RuntimeError, ET.ParseError, ValueError) as e:
        parser.exit(1, f"FAILED: {e}\n")

if __name__ == "__main__":
    main()
