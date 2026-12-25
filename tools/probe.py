#!/usr/bin/env python3
"""Read-only camera compatibility probe. Standard-library only."""
import argparse
import pathlib
import socket
import struct
import uuid

U32 = struct.Struct("<I")
HEADER = struct.Struct("<II")
MAX = 64 * 1024 * 1024

def recv_exact(sock, n):
    result = bytearray()
    while len(result) < n:
        chunk = sock.recv(min(n - len(result), 65536))
        if not chunk:
            raise ConnectionError("Camera closed connection")
        result.extend(chunk)
    return bytes(result)

def send(sock, kind, body=b""):
    sock.sendall(HEADER.pack(8 + len(body), kind) + body)

def receive(sock):
    n, kind = HEADER.unpack(recv_exact(sock, 8))
    if not 8 <= n <= MAX:
        raise ValueError(f"Invalid packet length {n}")
    return kind, recv_exact(sock, n - 8)

def expect(sock, expected):
    kind, body = receive(sock)
    if kind != expected:
        raise ValueError(f"Expected packet {expected}, got {kind}: {body[:32].hex()}")
    return body

def uints(data):
    n, = U32.unpack_from(data)
    if n > 100000 or len(data) != 4 + 4*n:
        raise ValueError("Invalid PTP array")
    return struct.unpack_from(f"<{n}I", data, 4)

class Camera:
    def __init__(self, host, port=15740, guid=None):
        self.host, self.port = host, port
        self.guid = guid or uuid.uuid4()
        self.command = self.event = None
        self.tx = 0
        self.open = False

    def __enter__(self):
        try:
            self.command = socket.create_connection((self.host,self.port), timeout=12)
            send(self.command, 1, self.guid.bytes + "Camera Import\0".encode("utf-16le") + U32.pack(0x10000))
            ack = expect(self.command,2)
            self.event = socket.create_connection((self.host,self.port),timeout=12)
            send(self.event,3,ack[:4])
            expect(self.event,4)
            self.op(0x1002,1)
            self.open=True
            return self
        except BaseException:
            self.__exit__(None,None,None)
            raise

    def __exit__(self, *exc):
        if self.open:
            try: self.op(0x1003)
            except Exception: pass
        for sock in (self.event,self.command):
            if sock: sock.close()

    def op(self, code, *params):
        if code != 0x1002:
            self.tx += 1
        tx = self.tx
        send(self.command,6,struct.pack("<IHI",1,code,tx)+struct.pack(f"<{len(params)}I",*params))
        data=bytearray()
        announced=None
        ended=False
        while True:
            kind,body=receive(self.command)
            if kind==13: # Ping
                send(self.command,14)
            elif kind==9:
                if len(body)!=12 or struct.unpack_from("<I",body)[0]!=tx or announced is not None:
                    raise ValueError("Invalid start-data packet")
                announced=struct.unpack_from("<Q",body,4)[0]
                if announced>MAX: raise ValueError("Object exceeds proof-of-concept limit")
            elif kind in (10,12):
                if len(body)<4 or U32.unpack_from(body)[0]!=tx or announced is None or ended:
                    raise ValueError("Invalid data packet")
                data.extend(body[4:])
                if len(data)>MAX or len(data)>announced: raise ValueError("Excessive data")
                ended=kind==12
            elif kind==7:
                result, reply_tx=struct.unpack_from("<HI",body)
                if reply_tx!=tx: raise ValueError("Unexpected transaction")
                if result!=0x2001: raise RuntimeError(f"PTP operation 0x{code:04x}: response 0x{result:04x}")
                if announced is not None and (not ended or len(data)!=announced):
                    raise ValueError("Incomplete transfer")
                return bytes(data)
            else: raise ValueError(f"Unexpected packet {kind}")

    def objects(self):
        for storage in uints(self.op(0x1004)):
            for handle in uints(self.op(0x1007,storage,0,0)):
                info=self.op(0x1008,handle)
                if len(info)<53: continue
                count=info[52]
                if 53+2*count>len(info): continue
                name=info[53:53+2*count].decode("utf-16le").rstrip("\0")
                yield handle,name

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host",default="192.168.122.1")
    parser.add_argument("--port",default=15740,type=int)
    parser.add_argument("--output",type=pathlib.Path,default=pathlib.Path("test-import.jpg"))
    args=parser.parse_args()
    print(f"Connecting to {args.host}:{args.port}…",flush=True)
    try:
        with Camera(args.host,args.port) as c:
            print("PTP/IP session opened.",flush=True)
            for handle,name in c.objects():
                print(f"{handle:08x} {name}",flush=True)
                if name.lower().endswith((".jpg",".jpeg")):
                    photo=c.op(0x1009,handle)
                    if photo[:2]!=b"\xff\xd8" or photo[-2:]!=b"\xff\xd9":
                        raise ValueError("Invalid JPEG")
                    with args.output.open("xb") as f: f.write(photo)
                    print(f"SUCCESS: {args.output} ({len(photo):,} bytes)")
                    return
            raise RuntimeError("No JPEG found; try taking a JPEG test photo")
    except (OSError,ValueError,RuntimeError) as e:
        parser.exit(1,f"FAILED: {e}\n")

if __name__=="__main__": main()
