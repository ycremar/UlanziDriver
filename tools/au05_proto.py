#!/usr/bin/env python3
"""AU05 协议原型：每秒发心跳，解密并打印收到的报文。
纯 ctypes + IOKit，只用厂商接口 (UsagePage 0xFFFC)，不需要『输入监控』权限。
用法: python3 au05_proto.py [秒数]
"""
import ctypes, ctypes.util, struct, sys, time

VID, PID, PAGE, RID = 0xFFF1, 0x00DD, 0xFFFC, 0x55
KEY = (0xCAA5BACA, 0xBC2A8A6D, 0xCA5A9EBA, 0x9BB88BCA)  # Ulanzi_Studio.dylib: _gaui_custom_encrypt_keys
M = 0xFFFFFFFF

def tea_enc(b):
    v0, v1 = struct.unpack('<2I', b); s = 0; k = KEY
    for _ in range(32):
        s = (s + 0x9E3779B9) & M
        v0 = (v0 + ((((v1 << 4) + k[0]) & M) ^ ((v1 + s) & M) ^ (((v1 >> 5) + k[1]) & M))) & M
        v1 = (v1 + ((((v0 << 4) + k[2]) & M) ^ ((v0 + s) & M) ^ (((v0 >> 5) + k[3]) & M))) & M
    return struct.pack('<2I', v0, v1)

def tea_dec(b):
    v0, v1 = struct.unpack('<2I', b); s = 0xC6EF3720; k = KEY
    for _ in range(32):
        v1 = (v1 - ((((v0 << 4) + k[2]) & M) ^ ((v0 + s) & M) ^ (((v0 >> 5) + k[3]) & M))) & M
        v0 = (v0 - ((((v1 << 4) + k[0]) & M) ^ ((v1 + s) & M) ^ (((v1 >> 5) + k[1]) & M))) & M
        s = (s + 0x61C88647) & M
    return struct.pack('<2I', v0, v1)

def encrypt(buf):
    return b''.join(tea_enc(buf[i:i+8]) for i in range(0, len(buf) - len(buf) % 8, 8)) + buf[len(buf) - len(buf) % 8:]

def decrypt(buf):
    n = len(buf) - len(buf) % 8
    return b''.join(tea_dec(buf[i:i+8]) for i in range(0, n, 8)) + buf[n:]

HEARTBEAT = bytes([0x06, 0x01, 0x23, 0x00, 0x01]).ljust(64, b'\0')

def build_report(plain64):
    return bytes([RID]) + encrypt(plain64)[:63]

# ---------------- IOKit plumbing ----------------
iokit = ctypes.cdll.LoadLibrary(ctypes.util.find_library("IOKit"))
cf = ctypes.cdll.LoadLibrary(ctypes.util.find_library("CoreFoundation"))
vp = ctypes.c_void_p
cf.CFStringCreateWithCString.restype = vp
cf.CFStringCreateWithCString.argtypes = [vp, ctypes.c_char_p, ctypes.c_uint32]
cf.CFNumberCreate.restype = vp
cf.CFNumberCreate.argtypes = [vp, ctypes.c_int, vp]
cf.CFDictionaryCreateMutable.restype = vp
cf.CFDictionaryCreateMutable.argtypes = [vp, ctypes.c_long, vp, vp]
cf.CFDictionarySetValue.argtypes = [vp, vp, vp]
cf.CFRunLoopGetCurrent.restype = vp
cf.CFRunLoopRunInMode.argtypes = [vp, ctypes.c_double, ctypes.c_bool]
cf.CFSetGetCount.restype = ctypes.c_long
cf.CFSetGetCount.argtypes = [vp]
cf.CFSetGetValues.argtypes = [vp, vp]
MODE = vp.in_dll(cf, "kCFRunLoopDefaultMode")
KCB = ctypes.addressof(ctypes.c_char.in_dll(cf, "kCFTypeDictionaryKeyCallBacks"))
VCB = ctypes.addressof(ctypes.c_char.in_dll(cf, "kCFTypeDictionaryValueCallBacks"))
iokit.IOHIDManagerCreate.restype = vp
iokit.IOHIDManagerCreate.argtypes = [vp, ctypes.c_uint32]
iokit.IOHIDManagerSetDeviceMatching.argtypes = [vp, vp]
iokit.IOHIDManagerOpen.argtypes = [vp, ctypes.c_uint32]
iokit.IOHIDManagerOpen.restype = ctypes.c_int32
iokit.IOHIDManagerCopyDevices.restype = vp
iokit.IOHIDManagerCopyDevices.argtypes = [vp]
iokit.IOHIDDeviceScheduleWithRunLoop.argtypes = [vp, vp, vp]
iokit.IOHIDDeviceSetReport.argtypes = [vp, ctypes.c_int, ctypes.c_long, ctypes.c_char_p, ctypes.c_long]
iokit.IOHIDDeviceSetReport.restype = ctypes.c_int32
RCB = ctypes.CFUNCTYPE(None, vp, ctypes.c_int32, vp, ctypes.c_uint32, ctypes.c_uint32,
                       ctypes.POINTER(ctypes.c_uint8), ctypes.c_long)
iokit.IOHIDDeviceRegisterInputReportCallback.argtypes = [vp, vp, ctypes.c_long, RCB, vp]
kIOHIDReportTypeOutput = 1

def cfstr(s): return cf.CFStringCreateWithCString(None, s.encode(), 0x08000100)
def cfnum(n):
    v = ctypes.c_int32(n); return cf.CFNumberCreate(None, 3, ctypes.byref(v))

KEYNAMES = {0x6E: "旋钮按下(F19)", 0x6F: "语音(F20)", 0x70: "确认(F21)", 0x71: "取消(F22)",
            0x72: "旋钮右转(F23)", 0x73: "旋钮左转(F24)"}
t0 = time.time()

@RCB
def on_report(ctx, res, sender, rtype, rid, buf, n):
    raw = bytes(buf[:n])
    body = raw[1:] if raw and raw[0] == RID else raw
    p = decrypt(body)
    tag = ""
    if p[0] == 0x8B and p[1] == 0x10:
        tag = f"KEY {KEYNAMES.get(p[2], hex(p[2]))} {'DOWN' if p[3] else 'UP'} idx={p[4]}"
    elif p[:3] == b'\x06\x01\x23':
        tag = "heartbeat-ack"
    elif p[0] == 0x0B:
        tag = "status"
    print(f"{time.time()-t0:7.2f}s  {p[:16].hex(' ')}  {tag}", flush=True)

mgr = iokit.IOHIDManagerCreate(None, 0)
d = cf.CFDictionaryCreateMutable(None, 0, KCB, VCB)
for k_, v_ in (("VendorID", VID), ("ProductID", PID), ("PrimaryUsagePage", PAGE)):
    cf.CFDictionarySetValue(d, cfstr(k_), cfnum(v_))
iokit.IOHIDManagerSetDeviceMatching(mgr, d)
rc = iokit.IOHIDManagerOpen(mgr, 0)
devs = iokit.IOHIDManagerCopyDevices(mgr)
cnt = cf.CFSetGetCount(devs) if devs else 0
print(f"open rc=0x{rc & 0xFFFFFFFF:X}, devices={cnt}", flush=True)
if not cnt:
    sys.exit(1)
arr = (vp * cnt)(); cf.CFSetGetValues(devs, arr)
dev = arr[0]
inbuf = (ctypes.c_uint8 * 64)()
iokit.IOHIDDeviceRegisterInputReportCallback(dev, inbuf, 64, on_report, None)
iokit.IOHIDDeviceScheduleWithRunLoop(dev, cf.CFRunLoopGetCurrent(), MODE)

rep = build_report(HEARTBEAT)
end = time.time() + (float(sys.argv[1]) if len(sys.argv) > 1 else 60)
nxt = 0
while time.time() < end:
    if time.time() >= nxt:
        r = iokit.IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, RID, rep, len(rep))
        if r:
            print(f"SetReport rc=0x{r & 0xFFFFFFFF:X}", flush=True)
        nxt = time.time() + 1.0
    cf.CFRunLoopRunInMode(MODE, 0.05, False)
print("done", flush=True)
