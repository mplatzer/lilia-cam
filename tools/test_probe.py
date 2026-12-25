import socket
import struct
import threading
import unittest
from probe import Camera, receive, send

PHOTO = b"\xff\xd8mock photo bytes\xff\xd9"

def uints(*values):
    return struct.pack(f"<{len(values)+1}I",len(values),*values)

def object_info(filename):
    encoded=(filename+"\0").encode("utf-16le")
    return bytes(52)+bytes([len(encoded)//2])+encoded

class MockCamera:
    def __init__(self,truncate=False):
        self.socket=socket.socket()
        self.socket.bind(("127.0.0.1",0))
        self.socket.listen(2)
        self.socket.settimeout(4)
        self.port=self.socket.getsockname()[1]
        self.truncate=truncate
        self.error=None
        self.operations=[]
        self.thread=threading.Thread(target=self.run,daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self,*exc):
        self.thread.join(5)
        self.socket.close()
        if self.thread.is_alive(): raise RuntimeError("Mock server did not stop")
        if self.error: raise self.error

    def run(self):
        try:
            cmd,_=self.socket.accept()
            with cmd:
                cmd.settimeout(4)
                kind,body=receive(cmd)
                assert kind==1 and body[-4:]==struct.pack("<I",0x10000)
                send(cmd,2,struct.pack("<I",42))
                evt,_=self.socket.accept()
                with evt:
                    assert receive(evt)==(3,struct.pack("<I",42))
                    send(evt,4)
                    tx_expected=0
                    while True:
                        kind,body=receive(cmd)
                        assert kind==6
                        phase,opcode,tx=struct.unpack_from("<IHI",body)
                        assert phase==1 and tx==tx_expected
                        tx_expected+=1
                        self.operations.append(opcode)
                        params=body[10:]
                        data=None
                        if opcode==0x1002:
                            assert params==struct.pack("<I",1)
                        elif opcode==0x1004:
                            data=uints(0x10001)
                        elif opcode==0x1007:
                            assert params==struct.pack("<III",0x10001,0,0)
                            data=uints(111,112)
                        elif opcode==0x1008:
                            handle,=struct.unpack("<I",params)
                            data=object_info("folder" if handle==111 else "DSC00001.JPG")
                        elif opcode==0x1009:
                            assert params==struct.pack("<I",112)
                            data=PHOTO
                        elif opcode!=0x1003:
                            raise AssertionError(f"Unexpected opcode {opcode:x}")
                        if data is not None:
                            advertised=len(data)+(1 if self.truncate and opcode==0x1009 else 0)
                            send(cmd,9,struct.pack("<IQ",tx,advertised))
                            send(cmd,10,struct.pack("<I",tx)+data[:2])
                            send(cmd,12,struct.pack("<I",tx)+data[2:])
                        send(cmd,7,struct.pack("<HI",0x2001,tx))
                        if opcode==0x1003: break
        except BaseException as e: self.error=e

class ProbeTests(unittest.TestCase):
    def test_complete_read_only_import(self):
        with MockCamera() as mock:
            with Camera("127.0.0.1",mock.port) as c:
                self.assertEqual(list(c.objects()),[(111,"folder"),(112,"DSC00001.JPG")])
                self.assertEqual(c.op(0x1009,112),PHOTO)
        self.assertEqual(mock.operations,[0x1002,0x1004,0x1007,0x1008,0x1008,0x1009,0x1003])

    def test_truncated_object_is_rejected(self):
        with MockCamera(truncate=True) as mock:
            with Camera("127.0.0.1",mock.port) as c:
                with self.assertRaisesRegex(ValueError,"Incomplete transfer"):
                    c.op(0x1009,112)

if __name__=="__main__": unittest.main()
