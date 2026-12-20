// vibekeyd — Ulanzi VibeKey (AU05) 轻量守护进程，替代 Ulanzi Studio。
//
// 协议（从 Ulanzi_Studio.dylib 分析得出）：
//   接收器厂商 HID 接口: VID 0xFFF1 / PID 0x00DD / UsagePage 0xFFFC, 报告 ID 0x55, 64 字节。
//   负载 = TEA(32 轮, ECB, 静态密钥) 加密的 64 字节明文，只传前 63 字节。
//   主机需每秒发送心跳 06 01 23 00 01，接收器才会转发按键。
//   按键事件明文: 8B 10 <code> <1=down/0=up> <index>
//     code: 0x6E 旋钮按下, 0x6F 语音, 0x70 确认, 0x71 取消, 0x72 右转, 0x73 左转（旋钮只有 down）
//
// 映射：一个动作可以是多个按键，用空格分隔（如 "cmd+a delete"）。
//   对按键类控件可额外配置 "<控件>_long"（如 cancel_long），按住超过 long_press_ms 触发；
//   配了 _long 的键，短按在松开时才发送。
//
// 语音键可选本地识别（voice.swift，"voice_mode": "whisper"），需要『麦克风』权限。
//
// 仅打开厂商接口（不需要『输入监控』）。发送按键需要『辅助功能』权限。

import AppKit
import ApplicationServices
import Foundation
import IOKit.hid

// 需要 NSApplication 才能显示预览框；accessory = 不出现在 Dock
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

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

/// 一个动作 = 依次敲击的若干按键；空数组表示不发送
typealias Action = [KeyStroke]
/// 键是控件名或 "<控件名>_long"
typealias Mapping = [String: Action]

func parseAction(_ spec: String) -> Action {
    spec.split(separator: " ").compactMap { parseStroke(String($0)) }
}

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
  "long_press_ms": 600,
  "apps": {
    "com.anthropic.claudefordesktop": { "cancel_long": "cmd+a delete" },
    "com.apple.Terminal": { "cancel_long": "ctrl+e ctrl+u" },
    "com.googlecode.iterm2": { "cancel_long": "ctrl+e ctrl+u" },
    "com.mitchellh.ghostty": { "cancel_long": "ctrl+e ctrl+u" },
    "dev.warp.Warp-Stable": { "cancel_long": "ctrl+e ctrl+u" }
  }
}
"""

final class Config {
    let path: URL
    private var mtime: Date?
    private(set) var defaults: Mapping = [:]
    private(set) var apps: [String: Mapping] = [:]
    private(set) var longPress: TimeInterval = 0.6
    private(set) var voiceMode = "keys"
    private(set) var whisper = WhisperSettings()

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
            for (k, v) in d {
                let base = k.hasSuffix("_long") ? String(k.dropLast(5)) : k
                if Control(rawValue: base) != nil { out[k] = parseAction(v) } else { log("配置里无法识别的控件: \(k)") }
            }
            return out
        }
        defaults = parseMap(obj["default"])
        if let ms = obj["long_press_ms"] as? Double, ms >= 100 { longPress = ms / 1000 }
        voiceMode = (obj["voice_mode"] as? String) ?? "keys"
        whisper = (obj["whisper"] as? [String: Any]).map(WhisperSettings.init) ?? WhisperSettings()
        var a: [String: Mapping] = [:]
        if let appsObj = obj["apps"] as? [String: Any] { for (bid, m) in appsObj { a[bid] = parseMap(m) } }
        apps = a
        log("配置已加载（\(apps.count) 个应用专属映射，语音模式 \(voiceMode)）")
    }

    func action(for key: String, bundleID: String?) -> Action? {
        if let bid = bundleID, let m = apps[bid], let entry = m[key] { return entry }
        return defaults[key]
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

func tap(_ a: Action) {
    for (i, s) in a.enumerated() {
        if i > 0 { usleep(8000) }
        post(s, down: true); post(s, down: false)
    }
}

// MARK: - HID

// 调试时可用环境变量 VIBEKEY_CONFIG 指定另一个配置文件
let configURL = ProcessInfo.processInfo.environment["VIBEKEY_CONFIG"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/vibekey/config.json")
let config = Config(path: configURL)
var devices: [IOHIDDevice] = []
var inputBuffers: [UnsafeMutablePointer<UInt8>] = []
/// 按下时用的映射，松开时用同一个（避免按住期间切换应用导致按键卡住）
var heldStrokes: [Control: KeyStroke] = [:]
/// 配了 _long 的键：按下后等待判断长短按
struct Pending { let short: Action; let long: Action; let timer: Timer; var fired = false }
var pending: [Control: Pending] = [:]
let voice = VoiceController()
/// 录音期间被「借用」的键，吞掉它们的松开事件
var swallowUp: Set<Control> = []

func handle(plain p: [UInt8]) {
    guard p.count >= 5, p[0] == 0x8B, p[1] == 0x10, let control = Control.from(code: p[2]) else {
        if verbose { log("其它报文: " + p.prefix(12).map { String(format: "%02x", $0) }.joined(separator: " ")) }
        return
    }
    let isDown = p[3] != 0
    let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    if verbose { log("\(control.rawValue) \(isDown ? "down" : "up") @ \(bundleID ?? "?")") }

    if isDown { config.reloadIfNeeded() }
    if swallowUp.contains(control) && !isDown { swallowUp.remove(control); return }

    if config.voiceMode == "whisper" {
        let w = config.whisper
        if control == .voice {
            if isDown { voice.voiceDown(w) } else { voice.voiceUp(w) }
            return
        }
        if voice.isRecording && isDown {
            switch control {
            case .cancel:   // 录音中按取消：放弃这段
                voice.stop(send: false); swallowUp.insert(control); return
            case .confirm:  // 录音中按确认：识别、粘贴，然后回车
                let enter = config.action(for: "confirm", bundleID: bundleID) ?? []
                voice.stop(send: true) { tap(enter) }; swallowUp.insert(control); return
            default: break
            }
        }
    }

    switch control {
    case .knobLeft, .knobRight:
        config.reloadIfNeeded()
        if let a = config.action(for: control.rawValue, bundleID: bundleID) { tap(a) }
    default:
        if isDown {
            config.reloadIfNeeded()
            if let old = heldStrokes.removeValue(forKey: control) { post(old, down: false) }
            pending.removeValue(forKey: control)?.timer.invalidate()
            let short = config.action(for: control.rawValue, bundleID: bundleID) ?? []
            if let long = config.action(for: control.rawValue + "_long", bundleID: bundleID), !long.isEmpty {
                let t = Timer.scheduledTimer(withTimeInterval: config.longPress, repeats: false) { _ in
                    guard var p = pending[control], !p.fired else { return }
                    p.fired = true; pending[control] = p
                    if verbose { log("\(control.rawValue) 长按") }
                    tap(p.long)
                }
                pending[control] = Pending(short: short, long: long, timer: t)
            } else if short.count == 1 {
                heldStrokes[control] = short[0]; post(short[0], down: true)
            } else {
                tap(short)
            }
        } else if let p = pending.removeValue(forKey: control) {
            p.timer.invalidate()
            if !p.fired { tap(p.short) }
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

if let i = CommandLine.arguments.firstIndex(of: "--transcribe"), i + 1 < CommandLine.arguments.count {
    // 调试：直接识别一个音频文件
    let url = URL(fileURLWithPath: CommandLine.arguments[i + 1])
    let t0 = Date()
    let text = runWhisper(wav: url, config.whisper).map { applyReplacements(cleanTranscript($0), config.whisper) } ?? "(失败)"
    print(String(format: "[%.2f 秒] ", Date().timeIntervalSince(t0)) + text)
    exit(0)
}

if let i = CommandLine.arguments.firstIndex(of: "--simulate"), i + 1 < CommandLine.arguments.count {
    // 调试：把音频文件当麦克风输入，测试边说边出（配合 --dry-run 只打印）
    voice.simulate(file: URL(fileURLWithPath: CommandLine.arguments[i + 1]), config.whisper)
    app.run()
}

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
app.run()
