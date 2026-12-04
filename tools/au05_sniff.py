#!/usr/bin/env python3
"""只读监听 Ulanzi AU05 (VID 0xFFF1 / PID 0x00DD) 的 HID 输入值。
纯 ctypes + IOKit，无需安装任何第三方包；不独占设备（不影响系统正常接收）。
用法: python3 au05_sniff.py [秒数]
"""
import ctypes, ctypes.util, sys, time

VID, PID = 0xFFF1, 0x00DD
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
kCFRunLoopDefaultMode = vp.in_dll(cf, "kCFRunLoopDefaultMode")
kKeyCB = ctypes.addressof(ctypes.c_char.in_dll(cf, "kCFTypeDictionaryKeyCallBacks"))
kValCB = ctypes.addressof(ctypes.c_char.in_dll(cf, "kCFTypeDictionaryValueCallBacks"))

iokit.IOHIDManagerCreate.restype = vp
iokit.IOHIDManagerCreate.argtypes = [vp, ctypes.c_uint32]
iokit.IOHIDManagerSetDeviceMatching.argtypes = [vp, vp]
iokit.IOHIDManagerOpen.argtypes = [vp, ctypes.c_uint32]
iokit.IOHIDManagerOpen.restype = ctypes.c_int32
iokit.IOHIDManagerScheduleWithRunLoop.argtypes = [vp, vp, vp]
iokit.IOHIDValueGetElement.restype = vp
iokit.IOHIDValueGetElement.argtypes = [vp]
iokit.IOHIDValueGetIntegerValue.restype = ctypes.c_long
iokit.IOHIDValueGetIntegerValue.argtypes = [vp]
iokit.IOHIDElementGetUsagePage.restype = ctypes.c_uint32
iokit.IOHIDElementGetUsagePage.argtypes = [vp]
iokit.IOHIDElementGetUsage.restype = ctypes.c_uint32
iokit.IOHIDElementGetUsage.argtypes = [vp]
iokit.IOHIDElementGetReportID.restype = ctypes.c_uint32
iokit.IOHIDElementGetReportID.argtypes = [vp]
VALCB = ctypes.CFUNCTYPE(None, vp, ctypes.c_int32, vp, vp)
iokit.IOHIDManagerRegisterInputValueCallback.argtypes = [vp, VALCB, vp]

def cfstr(s): return cf.CFStringCreateWithCString(None, s.encode(), 0x08000100)
def cfnum(n):
    v = ctypes.c_int32(n); return cf.CFNumberCreate(None, 3, ctypes.byref(v))

PAGES = {1: "GenericDesktop", 7: "Keyboard", 9: "Button", 12: "Consumer", 0xFFFC: "Vendor"}
t0 = time.time()

@VALCB
def on_value(ctx, result, sender, value):
    el = iokit.IOHIDValueGetElement(value)
    page, usage = iokit.IOHIDElementGetUsagePage(el), iokit.IOHIDElementGetUsage(el)
    v = iokit.IOHIDValueGetIntegerValue(value)
    rid = iokit.IOHIDElementGetReportID(el)
    # 过滤键盘数组里的“无按键”噪声
    if page == 7 and (usage in (0xFFFFFFFF,) or usage > 0xE7 or (usage < 4 and v == 0)):
        return
    if page in (7, 9, 12) and v == 0 and usage not in range(0xE0, 0xE8):
        tag = "UP"
    else:
        tag = ""
    print(f"{time.time()-t0:7.2f}s  rid={rid}  page=0x{page:X}({PAGES.get(page,'?')})  usage=0x{usage:X}  value={v} {tag}", flush=True)

mgr = iokit.IOHIDManagerCreate(None, 0)
d = cf.CFDictionaryCreateMutable(None, 0, kKeyCB, kValCB)
cf.CFDictionarySetValue(d, cfstr("VendorID"), cfnum(VID))
cf.CFDictionarySetValue(d, cfstr("ProductID"), cfnum(PID))
iokit.IOHIDManagerSetDeviceMatching(mgr, d)
iokit.IOHIDManagerRegisterInputValueCallback(mgr, on_value, None)
iokit.IOHIDManagerScheduleWithRunLoop(mgr, cf.CFRunLoopGetCurrent(), kCFRunLoopDefaultMode)
rc = iokit.IOHIDManagerOpen(mgr, 0)
print(f"IOHIDManagerOpen rc=0x{rc & 0xFFFFFFFF:X} (0 = OK; 0xE00002E2 = 缺少『输入监控』权限)", flush=True)
dur = float(sys.argv[1]) if len(sys.argv) > 1 else 60
end = time.time() + dur
while time.time() < end:
    cf.CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.25, False)
print("done", flush=True)
