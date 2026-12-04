// vibekeyd — Ulanzi VibeKey (AU05) 轻量守护进程，替代 Ulanzi Studio。
//
// 协议（从 Ulanzi_Studio.dylib 分析得出）：
//   接收器厂商 HID 接口: VID 0xFFF1 / PID 0x00DD / UsagePage 0xFFFC, 报告 ID 0x55, 64 字节。
//   负载 = TEA(32 轮, ECB, 静态密钥) 加密的 64 字节明文，只传前 63 字节。
//   主机需每秒发送心跳 06 01 23 00 01，接收器才会转发按键。
//   按键事件明文: 8B 10 <code> <1=down/0=up> <index>
//     code: 0x6E 旋钮按下, 0x6F 语音, 0x70 确认, 0x71 取消, 0x72 右转, 0x73 左转（旋钮只有 down）
//
// 仅打开厂商接口（不需要『输入监控』）。发送按键需要『辅助功能』权限。

import AppKit
import ApplicationServices
import Foundation
import IOKit.hid

// MARK: - TEA

let teaKey: [UInt32] = [0xCAA5_BACA, 0xBC2A_8A6D, 0xCA5A_9EBA, 0x9BB8_8BCA]

func teaEncryptBlock(_ v: inout (UInt32, UInt32)) {
    var (v0, v1) = v
    var sum: UInt32 = 0
    for _ in 0..<32 {
        sum &+= 0x9E37_79B9
        v0 &+= ((v1 << 4) &+ teaKey[0]) ^ (v1 &+ sum) ^ ((v1 >> 5) &+ teaKey[1])
        v1 &+= ((v0 << 4) &+ teaKey[2]) ^ (v0 &+ sum) ^ ((v0 >> 5) &+ teaKey[3])
    }
    v = (v0, v1)
}

func teaDecryptBlock(_ v: inout (UInt32, UInt32)) {
    var (v0, v1) = v
    var sum: UInt32 = 0xC6EF_3720
    for _ in 0..<32 {
        v1 &-= ((v0 << 4) &+ teaKey[2]) ^ (v0 &+ sum) ^ ((v0 >> 5) &+ teaKey[3])
        v0 &-= ((v1 << 4) &+ teaKey[0]) ^ (v1 &+ sum) ^ ((v1 >> 5) &+ teaKey[1])
        sum &+= 0x61C8_8647
    }
    v = (v0, v1)
}

func teaApply(_ bytes: [UInt8], encrypt: Bool) -> [UInt8] {
    var out = bytes
    var i = 0
    while i + 8 <= out.count {
        var v = (
            UInt32(out[i]) | UInt32(out[i + 1]) << 8 | UInt32(out[i + 2]) << 16 | UInt32(out[i + 3]) << 24,
            UInt32(out[i + 4]) | UInt32(out[i + 5]) << 8 | UInt32(out[i + 6]) << 16 | UInt32(out[i + 7]) << 24
        )
        if encrypt { teaEncryptBlock(&v) } else { teaDecryptBlock(&v) }
        for j in 0..<4 {
            out[i + j] = UInt8((v.0 >> (8 * UInt32(j))) & 0xFF)
            out[i + 4 + j] = UInt8((v.1 >> (8 * UInt32(j))) & 0xFF)
        }
        i += 8
    }
    return out
}

let reportID: UInt8 = 0x55
let heartbeatReport: [UInt8] = {
    var plain = [UInt8](repeating: 0, count: 64)
    plain[0] = 0x06; plain[1] = 0x01; plain[2] = 0x23; plain[3] = 0x00; plain[4] = 0x01
    return [reportID] + Array(teaApply(plain, encrypt: true).prefix(63))
}()

// MARK: - Logging

let verbose = CommandLine.arguments.contains("-v")
func log(_ s: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    FileHandle.standardError.write("\(ts) \(s)\n".data(using: .utf8)!)
}

// MARK: - Config

enum Control: String, CaseIterable {
    case voice, confirm, cancel, knobPress = "knob_press", knobRight = "knob_right", knobLeft = "knob_left"
    static func from(code: UInt8) -> Control? {
        switch code {
        case 0x6E: return .knobPress
        case 0x6F: return .voice
        case 0x70: return .confirm
        case 0x71: return .cancel
        case 0x72: return .knobRight
        case 0x73: return .knobLeft
        default: return nil
        }
    }
}

struct KeyStroke { let keyCode: CGKeyCode; let flags: CGEventFlags }

let keyNames: [String: CGKeyCode] = [
    "return": 36, "enter": 36, "keypad_enter": 76, "tab": 48, "space": 49, "delete": 51, "escape": 53, "esc": 53,
    "left": 123, "right": 124, "down": 125, "up": 126, "pageup": 116, "pagedown": 121, "home": 115, "end": 119,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109,
    "f11": 103, "f12": 111, "f13": 105, "f14": 107, "f15": 113, "f16": 106, "f17": 64, "f18": 79, "f19": 80, "f20": 90,
    "a": 0, "b": 11, "c": 8, "d": 2, "e": 14, "f": 3, "g": 5, "h": 4, "i": 34, "j": 38, "k": 40, "l": 37, "m": 46,
    "n": 45, "o": 31, "p": 35, "q": 12, "r": 15, "s": 1, "t": 17, "u": 32, "v": 9, "w": 13, "x": 7, "y": 16, "z": 6,
    "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25,
    "[": 33, "]": 30, "-": 27, "=": 24, "/": 44, ".": 47, ",": 43, ";": 41, "'": 39, "`": 50, "\\": 42,
]

func parseStroke(_ spec: String) -> KeyStroke? {
    let s = spec.lowercased().trimmingCharacters(in: .whitespaces)
    if s.isEmpty || s == "none" { return nil }
    var parts = s.split(separator: "+").map(String.init)
    guard let keyName = parts.popLast(), let code = keyNames[keyName] else {
        log("配置里无法识别的按键: \(spec)"); return nil
    }
    var flags: CGEventFlags = []
    for m in parts {
        switch m {
        case "cmd", "command": flags.insert(.maskCommand)
        case "shift": flags.insert(.maskShift)
        case "ctrl", "control": flags.insert(.maskControl)
        case "alt", "opt", "option": flags.insert(.maskAlternate)
        case "fn": flags.insert(.maskSecondaryFn)
        default: log("配置里无法识别的修饰键: \(m)")
        }
    }
    return KeyStroke(keyCode: code, flags: flags)
}

typealias Mapping = [Control: KeyStroke?]

let defaultConfigJSON = """
{
  "_说明": "按前台应用的 bundle id 选择映射；找不到就用 default。按键写法：return / escape / up / down / shift+tab / cmd+v / f20 / none",
  "default": {
    "voice": "ctrl+alt+cmd+d",
    "confirm": "return",
    "cancel": "escape",
    "knob_press": "shift+tab",
    "knob_right": "down",
    "knob_left": "up"
  },
  "apps": {
    "com.anthropic.claudefordesktop": {},
    "com.apple.Terminal": {},
    "com.googlecode.iterm2": {},
    "com.mitchellh.ghostty": {},
    "dev.warp.Warp-Stable": {}
  }
}
"""

final class Config {
    let path: URL
    private var mtime: Date?
    private(set) var defaults: Mapping = [:]
    private(set) var apps: [String: Mapping] = [:]

    init(path: URL) { self.path = path; reloadIfNeeded(force: true) }

    func reloadIfNeeded(force: Bool = false) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: path.path) {
            try? fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? defaultConfigJSON.write(to: path, atomically: true, encoding: .utf8)
            log("已生成默认配置: \(path.path)")
        }
        let m = (try? fm.attributesOfItem(atPath: path.path)[.modificationDate]) as? Date
        if !force && m == mtime { return }
        mtime = m
        guard let data = try? Data(contentsOf: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            log("配置文件解析失败，沿用之前的设置: \(path.path)"); return
        }
        func parseMap(_ any: Any?) -> Mapping {
            var out: Mapping = [:]
            guard let d = any as? [String: String] else { return out }
            for (k, v) in d { if let c = Control(rawValue: k) { out[c] = parseStroke(v) } }
            return out
        }
        defaults = parseMap(obj["default"])
        var a: [String: Mapping] = [:]
        if let appsObj = obj["apps"] as? [String: Any] { for (bid, m) in appsObj { a[bid] = parseMap(m) } }
        apps = a
        log("配置已加载（\(apps.count) 个应用专属映射）")
    }

    func stroke(for control: Control, bundleID: String?) -> KeyStroke? {
        if let bid = bundleID, let m = apps[bid], let entry = m[control] { return entry }
        return defaults[control] ?? nil
    }
}

// MARK: - Key output

let dryRun = CommandLine.arguments.contains("--dry-run")

func post(_ s: KeyStroke, down: Bool) {
    if dryRun {
        log("  → 将发送 keyCode=\(s.keyCode) flags=0x\(String(s.flags.rawValue, radix: 16)) \(down ? "down" : "up")")
        return
    }
    guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: s.keyCode, keyDown: down) else { return }
    ev.flags = s.flags
    ev.post(tap: .cghidEventTap)
}

// MARK: - HID

let configURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".config/vibekey/config.json")
let config = Config(path: configURL)
var devices: [IOHIDDevice] = []
var inputBuffers: [UnsafeMutablePointer<UInt8>] = []
/// 按下时用的映射，松开时用同一个（避免按住期间切换应用导致按键卡住）
var heldStrokes: [Control: KeyStroke] = [:]

func handle(plain p: [UInt8]) {
    guard p.count >= 5, p[0] == 0x8B, p[1] == 0x10, let control = Control.from(code: p[2]) else {
        if verbose { log("其它报文: " + p.prefix(12).map { String(format: "%02x", $0) }.joined(separator: " ")) }
        return
    }
    let isDown = p[3] != 0
    let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    if verbose { log("\(control.rawValue) \(isDown ? "down" : "up") @ \(bundleID ?? "?")") }

    switch control {
    case .knobLeft, .knobRight:
        config.reloadIfNeeded()
        if let s = config.stroke(for: control, bundleID: bundleID) { post(s, down: true); post(s, down: false) }
    default:
        if isDown {
            config.reloadIfNeeded()
            if let old = heldStrokes[control] { post(old, down: false) }
            if let s = config.stroke(for: control, bundleID: bundleID) { heldStrokes[control] = s; post(s, down: true) }
        } else if let s = heldStrokes.removeValue(forKey: control) {
            post(s, down: false)
        }
    }
}

let inputCallback: IOHIDReportCallback = { _, _, _, _, rid, report, length in
    var bytes = Array(UnsafeBufferPointer(start: report, count: length))
    if bytes.first == reportID { bytes.removeFirst() }
    handle(plain: teaApply(bytes, encrypt: false))
}

func sendHeartbeat(_ dev: IOHIDDevice) {
    let r = heartbeatReport.withUnsafeBufferPointer {
        IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, CFIndex(reportID), $0.baseAddress!, $0.count)
    }
    if r != kIOReturnSuccess && verbose { log(String(format: "心跳发送失败 0x%08x", r)) }
}

let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(manager, [
    kIOHIDVendorIDKey: 0xFFF1, kIOHIDProductIDKey: 0x00DD, kIOHIDPrimaryUsagePageKey: 0xFFFC,
] as CFDictionary)

IOHIDManagerRegisterDeviceMatchingCallback(manager, { _, _, _, dev in
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    inputBuffers.append(buf)
    IOHIDDeviceRegisterInputReportCallback(dev, buf, 64, inputCallback, nil)
    devices.append(dev)
    sendHeartbeat(dev)
    log("VibeKey 接收器已连接")
}, nil)
IOHIDManagerRegisterDeviceRemovalCallback(manager, { _, _, _, dev in
    devices.removeAll { $0 == dev }
    for (_, s) in heldStrokes { post(s, down: false) }
    heldStrokes.removeAll()
    log("VibeKey 接收器已断开")
}, nil)
IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
let openResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
if openResult != kIOReturnSuccess { log(String(format: "IOHIDManagerOpen 失败 0x%08x", openResult)) }

// MARK: - Startup

if CommandLine.arguments.contains("--selftest") {
    let zero = teaApply([UInt8](repeating: 0, count: 8), encrypt: true)
    let ok = zero == [0x38, 0x90, 0xC4, 0x99, 0xA3, 0x60, 0xAA, 0xAD]
    print("TEA 自检: \(ok ? "通过" : "失败")")
    exit(ok ? 0 : 1)
}

if dryRun {
    log("vibekeyd 启动（--dry-run：只打印，不发送按键）")
} else {
    let trusted = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    log("vibekeyd 启动；辅助功能权限: \(trusted ? "已授予" : "未授予（按键不会生效，请在 系统设置→隐私与安全性→辅助功能 中允许）")")
}
log("配置文件: \(configURL.path)")

Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in devices.forEach(sendHeartbeat) }
signal(SIGTERM) { _ in exit(0) }
RunLoop.main.run()
