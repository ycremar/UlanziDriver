#!/usr/bin/env python3
"""打印 AU05 厂商接口 (UsagePage 0xFFFC, Report 0x55) 的完整原始报文（十六进制）。
该接口不需要『输入监控』权限。用法: python3 au05_raw.py [秒数]
"""
import ctypes, ctypes.util, sys, time

VID, PID, PAGE = 0xFFF1, 0x00DD, 0xFFFC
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
mode = vp.in_dll(cf, "kCFRunLoopDefaultMode")
kKeyCB = ctypes.addressof(ctypes.c_char.in_dll(cf, "kCFTypeDictionaryKeyCallBacks"))
kValCB = ctypes.addressof(ctypes.c_char.in_dll(cf, "kCFTypeDictionaryValueCallBacks"))
iokit.IOHIDManagerCreate.restype = vp
iokit.IOHIDManagerCreate.argtypes = [vp, ctypes.c_uint32]
iokit.IOHIDManagerSetDeviceMatching.argtypes = [vp, vp]
iokit.IOHIDManagerOpen.argtypes = [vp, ctypes.c_uint32]
iokit.IOHIDManagerOpen.restype = ctypes.c_int32
iokit.IOHIDManagerCopyDevices.restype = vp
iokit.IOHIDManagerCopyDevices.argtypes = [vp]
iokit.IOHIDDeviceScheduleWithRunLoop.argtypes = [vp, vp, vp]
RCB = ctypes.CFUNCTYPE(None, vp, ctypes.c_int32, vp, ctypes.c_uint32, ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint8), ctypes.c_long)
iokit.IOHIDDeviceRegisterInputReportCallback.argtypes = [vp, vp, ctypes.c_long, RCB, vp]

def cfstr(s): return cf.CFStringCreateWithCString(None, s.encode(), 0x08000100)
def cfnum(n):
    v = ctypes.c_int32(n); return cf.CFNumberCreate(None, 3, ctypes.byref(v))

t0 = time.time()
@RCB
def on_report(ctx, res, sender, rtype, rid, buf, n):
    data = bytes(buf[:n])
    # 去掉末尾的 0 便于阅读
    trimmed = data.rstrip(b"\x00")
    print(f"{time.time()-t0:7.2f}s rid=0x{rid:02X} len={n}: {trimmed.hex(' ')}", flush=True)

mgr = iokit.IOHIDManagerCreate(None, 0)
d = cf.CFDictionaryCreateMutable(None, 0, kKeyCB, kValCB)
for k, v in (("VendorID", VID), ("ProductID", PID), ("PrimaryUsagePage", PAGE)):
    cf.CFDictionarySetValue(d, cfstr(k), cfnum(v))
iokit.IOHIDManagerSetDeviceMatching(mgr, d)
rc = iokit.IOHIDManagerOpen(mgr, 0)
devs = iokit.IOHIDManagerCopyDevices(mgr)
cnt = cf.CFSetGetCount(devs) if devs else 0
print(f"open rc=0x{rc & 0xFFFFFFFF:X}, devices={cnt}", flush=True)
arr = (vp * max(cnt, 1))()
if cnt: cf.CFSetGetValues(devs, arr)
bufs = []
for i in range(cnt):
    b = (ctypes.c_uint8 * 64)(); bufs.append(b)
    iokit.IOHIDDeviceRegisterInputReportCallback(arr[i], b, 64, on_report, None)
    iokit.IOHIDDeviceScheduleWithRunLoop(arr[i], cf.CFRunLoopGetCurrent(), mode)
end = time.time() + (float(sys.argv[1]) if len(sys.argv) > 1 else 60)
while time.time() < end:
    cf.CFRunLoopRunInMode(mode, 0.25, False)
print("done", flush=True)
