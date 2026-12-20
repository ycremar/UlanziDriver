// 本地语音识别：录音（AU05 麦克风）→ whisper.cpp → 粘贴到前台输入框。
// 配置里 "voice_mode": "whisper" 时启用；"keys" 时语音键只发快捷键（例如接系统听写）。

import AVFoundation
import AppKit
import CoreAudio
import Foundation
import Speech

struct WhisperSettings {
    var cli = ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"]
        .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/opt/homebrew/bin/whisper-cli"
    var model = NSString(string: "~/Library/Application Support/vibekeyd/models/ggml-large-v3-turbo-q5_0.bin")
        .expandingTildeInPath
    var language = "zh"
    var prompt = "以下是普通话的句子，常夹杂英文术语，例如 Claude、Claude Code、Anthropic、ChatGPT、OpenAI、Gemini、GitHub、benchmark、model、latency、token、prompt、agent、API、LLM、fine-tune、embedding、commit、pull request。请使用简体中文。"
    var mic = "AU05"
    var maxSeconds = 120.0
    /// 按住语音键超过这么久再松手，视为「按住说话」（松手结束）；更短的按键都算「点按切换」
    var holdToTalk = 1.5
    /// 说话时的实时草稿显示在哪：inline = 直接打在输入框里，hud = 屏幕上方的预览框，off = 不显示
    /// 不管哪种，说完后都会对整段录音重新识别一遍，用准确版替换草稿
    var live = "inline"
    /// 草稿用什么识别：apple = 系统语音识别（和系统听写同一个引擎，一个字一个字地出）；whisper = 每秒跑一遍 whisper
    var draftEngine = "apple"
    var appleLocale = "zh-CN"
    var previewInterval = 1.0
    /// 草稿按停顿分句（停顿超过 pauseMs 的句子定稿为草稿，不再反复识别）
    var pauseMs = 600.0
    var maxSegmentSeconds = 15.0
    /// 识别后的文字替换（不区分大小写、整词匹配，长的先换），用来纠正模型常拼错的词
    var replace: [(String, String)] = [("Cloud Code", "Claude Code"), ("Claud", "Claude")]

    init() {}
    init(_ d: [String: Any]) {
        if let v = d["cli"] as? String { cli = NSString(string: v).expandingTildeInPath }
        if let v = d["model"] as? String { model = NSString(string: v).expandingTildeInPath }
        if let v = d["language"] as? String { language = v }
        if let v = d["prompt"] as? String { prompt = v }
        if let v = d["mic"] as? String { mic = v }
        if let v = d["max_seconds"] as? Double, v >= 5 { maxSeconds = v }
        if let v = d["hold_to_talk_seconds"] as? Double { holdToTalk = v }
        if let v = d["live"] as? String { live = v }
        if let v = d["draft_engine"] as? String { draftEngine = v }
        if let v = d["apple_locale"] as? String { appleLocale = v }
        if let v = d["pause_ms"] as? Double, v >= 200 { pauseMs = v }
        if let v = d["max_segment_seconds"] as? Double, v >= 3 { maxSegmentSeconds = v }
        if let v = d["preview_interval"] as? Double, v >= 0.3 { previewInterval = v }
        if let v = d["replace"] as? [String: String] {
            replace = v.filter { !$0.key.isEmpty }.sorted { $0.key.count > $1.key.count }.map { ($0.key, $0.value) }
        }
    }
}

// MARK: - 麦克风

func findInputDevice(named needle: String) -> AudioDeviceID? {
    let system = AudioObjectID(kAudioObjectSystemObject)
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return nil }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return nil }
    for id in ids {
        var sAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var sSize: UInt32 = 0
        AudioObjectGetPropertyDataSize(id, &sAddr, 0, nil, &sSize)
        if sSize == 0 { continue }
        var nAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var nSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        if AudioObjectGetPropertyData(id, &nAddr, 0, nil, &nSize, &name) == noErr,
           let n = name?.takeRetainedValue() as String?, n.localizedCaseInsensitiveContains(needle) {
            return id
        }
    }
    return nil
}

final class Recorder {
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var samples: [Float] = []
    private let lock = NSLock()
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private var simulated = false
    /// 每块 16 kHz 音频也交给它一份（系统语音识别用）；在音频线程调用
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    var isRecording: Bool { engine != nil || simulated }

    /// 调试：不用麦克风，把音频按实时速度喂进来
    func beginSimulated() { lock.lock(); samples.removeAll(); lock.unlock(); simulated = true }
    func feed(_ s: [Float]) {
        lock.lock(); samples.append(contentsOf: s); lock.unlock()
        if let cb = onBuffer, let b = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(s.count)) {
            b.frameLength = AVAudioFrameCount(s.count)
            s.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: s.count) }
            cb(b)
        }
    }

    func start(mic: String) -> Bool {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if !mic.isEmpty {
            if let dev = findInputDevice(named: mic), let au = input.audioUnit {
                var d = dev
                let st = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &d, UInt32(MemoryLayout<AudioDeviceID>.size))
                if st != noErr { log("切换到麦克风 \(mic) 失败（\(st)），改用系统默认输入") }
            } else {
                log("找不到麦克风「\(mic)」，改用系统默认输入")
            }
        }
        let fmt = input.inputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0, let conv = AVAudioConverter(from: fmt, to: target) else {
            log("无法打开麦克风（格式 \(fmt)）"); return false
        }
        conv.downmix = true
        converter = conv
        lock.lock(); samples.removeAll(); lock.unlock()
        input.installTap(onBus: 0, bufferSize: 4096, format: fmt) { [weak self] buf, _ in self?.append(buf) }
        do { try engine.start() } catch {
            log("录音启动失败: \(error)"); input.removeTap(onBus: 0); return false
        }
        self.engine = engine
        return true
    }

    private func append(_ buf: AVAudioPCMBuffer) {
        guard let conv = converter else { return }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * target.sampleRate / buf.format.sampleRate + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buf
        }
        guard let ch = out.floatChannelData else { return }
        lock.lock()
        samples.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength)))
        lock.unlock()
        onBuffer?(out)
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return samples.count }

    func slice(_ from: Int, _ to: Int) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let a = max(0, min(from, samples.count)), b = max(a, min(to, samples.count))
        return Array(samples[a..<b])
    }

    func stop() -> [Float] {
        if simulated {
            simulated = false
            lock.lock(); defer { lock.unlock() }
            let s = samples; samples = []
            return s
        }
        guard let e = engine else { return [] }
        e.inputNode.removeTap(onBus: 0)
        e.stop()
        engine = nil
        lock.lock(); defer { lock.unlock() }
        let s = samples; samples = []
        return s
    }
}

func wavData(_ s: [Float], rate: Int = 16000) -> Data {
    var d = Data()
    func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    let bytes = UInt32(s.count * 2)
    d.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes); d.append(contentsOf: Array("WAVEfmt ".utf8))
    u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
    d.append(contentsOf: Array("data".utf8)); u32(bytes)
    for x in s { u16(UInt16(bitPattern: Int16(max(-1, min(1, x)) * 32767))) }
    return d
}

// MARK: - 识别

func runWhisper(wav: URL, _ w: WhisperSettings) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: w.cli)
    var args = ["-m", w.model, "-f", wav.path, "-nt", "-np", "-l", w.language]
    if !w.prompt.isEmpty { args += ["--prompt", w.prompt] }
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { log("无法运行 whisper-cli（\(w.cli)）: \(error)"); return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { log("whisper-cli 出错，退出码 \(p.terminationStatus)"); return nil }
    return String(data: data, encoding: .utf8)
}

func isCJK(_ c: Character) -> Bool {
    c.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
}

/// 静音时 whisper 常见的「幻觉」句子
let hallucinations = ["字幕由", "字幕提供", "请不吝点赞", "订阅", "Amara.org", "明镜与点点", "[BLANK_AUDIO]", "(音乐)", "(笑)"]

/// 不区分大小写、按整词替换（前后不能紧挨英文字母，紧挨中文没关系）
/// 重复替换直到不再变化（最多 3 轮），这样一条替换的结果还能被另一条修正
func applyReplacements(_ s: String, _ w: WhisperSettings) -> String {
    var cur = s
    for _ in 0..<3 {
        let next = replaceOnce(cur, w)
        if next == cur { break }
        cur = next
    }
    return cur
}

func replaceOnce(_ s: String, _ w: WhisperSettings) -> String {
    w.replace.reduce(s) { text, r in
        let pattern = "(?<![A-Za-z])" + NSRegularExpression.escapedPattern(for: r.0) + "(?![A-Za-z])"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        return re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                           withTemplate: NSRegularExpression.escapedTemplate(for: r.1))
    }
}

func cleanTranscript(_ raw: String) -> String {
    let lines = raw.split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { l in !l.isEmpty && !hallucinations.contains { l.contains($0) } }
    // whisper 常给短句、英文加上引号，口述里基本用不到，统一去掉
    let text = lines.joined(separator: " ").filter { !"\"“”".contains($0) }
    // 紧挨中文的半角标点换成全角
    let map: [Character: Character] = [",": "，", "?": "？", "!": "！", ":": "：", ";": "；", ".": "。"]
    let chars = Array(text)
    var out = ""
    for (i, c) in chars.enumerated() {
        if let full = map[c] {
            let prev = i > 0 ? chars[i - 1] : " "
            let next = i + 1 < chars.count ? chars[i + 1] : " "
            let nextIsDigit = next.isNumber && next.isASCII
            if (isCJK(prev) || isCJK(next)) && !nextIsDigit { out.append(full); continue }
        }
        out.append(c)
    }
    return out.trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: - 粘贴

/// 连续多次粘贴时只在第一次保存剪贴板、最后一次之后恢复
final class ClipboardKeeper {
    static let shared = ClipboardKeeper()
    private var saved: [NSPasteboardItem]?
    private var restore: DispatchWorkItem?

    func paste(_ text: String) {
        let pb = NSPasteboard.general
        if saved == nil {
            saved = (pb.pasteboardItems ?? []).map { item in
                let copy = NSPasteboardItem()
                for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
                return copy
            }
        }
        restore?.cancel()
        pb.clearContents()
        pb.setString(text, forType: .string)
        // 让剪贴板管理器忽略这条临时内容
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        tap([KeyStroke(keyCode: 9, flags: .maskCommand)])  // ⌘V
        let work = DispatchWorkItem { [weak self] in
            guard let self, let s = self.saved else { return }
            pb.clearContents()
            if !s.isEmpty { pb.writeObjects(s) }
            self.saved = nil
        }
        restore = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }
}

// MARK: - 控制

func sound(_ name: String) { NSSound(named: NSSound.Name(name))?.play() }

func rms(_ s: ArraySlice<Float>) -> Float {
    s.isEmpty ? 0 : sqrt(s.reduce(0) { $0 + $1 * $1 } / Float(s.count))
}

/// 一段 16 kHz 音频 → 文字（放大音量、写临时 wav、跑 whisper、清理、替换）
func transcribeSamples(_ seg: [Float], _ settings: WhisperSettings, context: String) -> String {
    let peak = seg.reduce(Float(0)) { max($0, abs($1)) }
    let gain = peak > 0 ? min(0.9 / peak, 20) : 1  // 音量偏小时放大，最多 20 倍
    let audio = gain > 1.05 ? seg.map { $0 * gain } : seg
    var ws = settings
    if !context.isEmpty { ws.prompt += " " + String(context.suffix(80)) }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("vibekeyd-\(UUID().uuidString).wav")
    try? wavData(audio).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return runWhisper(wav: url, ws).map { applyReplacements(cleanTranscript($0), settings) } ?? ""
}

// MARK: - 预览框

final class PreviewHUD {
    private var panel: NSPanel?
    private let label = NSTextField(wrappingLabelWithString: "")
    private let maxWidth: CGFloat = 640

    private func ensure() -> NSPanel {
        if let p = panel { return p }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 44),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let bg = NSVisualEffectView()
        bg.material = .hudWindow
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 12
        bg.layer?.masksToBounds = true
        label.font = .systemFont(ofSize: 16)
        label.textColor = .labelColor
        label.maximumNumberOfLines = 3
        label.translatesAutoresizingMaskIntoConstraints = true
        bg.addSubview(label)
        p.contentView = bg
        panel = p
        return p
    }

    func set(_ text: String) {
        let p = ensure()
        // 太长时只显示末尾
        label.stringValue = text.count > 120 ? "…" + String(text.suffix(120)) : text
        let fit = label.sizeThatFits(NSSize(width: maxWidth - 32, height: .greatestFiniteMagnitude))
        let w = min(maxWidth, max(220, ceil(fit.width) + 32)), h = ceil(fit.height) + 22
        label.frame = NSRect(x: 16, y: 11, width: w - 32, height: ceil(fit.height))
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let vf = screen?.visibleFrame {
            p.setFrame(NSRect(x: vf.midX - w / 2, y: vf.maxY - h - 14, width: w, height: h), display: true)
        }
        p.orderFrontRegardless()
    }

    func hide() { panel?.orderOut(nil) }
}

// MARK: - 控制

/// 两段文字拼接：两边都是英文/数字时补一个空格
func joinText(_ a: String, _ b: String) -> String {
    if let l = a.last, let f = b.first,
       l.isASCII && (l.isLetter || l.isNumber), f.isASCII && (f.isLetter || f.isNumber) {
        return a + " " + b
    }
    return a + b
}

/// 在前台输入框里维护一段「草稿」：只改动和上次不同的尾部（退格 + 粘贴）
final class InlineDraft {
    private let clipboard = ClipboardKeeper.shared
    private(set) var shown = ""
    private var lastOp = Date.distantPast

    /// 距离上次操作太近时返回 false（剪贴板还没被目标应用读走）
    var ready: Bool { Date().timeIntervalSince(lastOp) >= 0.15 }

    func show(_ target: String) {
        let old = Array(shown), new = Array(target)
        var p = 0
        while p < old.count && p < new.count && old[p] == new[p] { p += 1 }
        let del = old.count - p
        let add = String(new[p...])
        if del == 0 && add.isEmpty { return }
        if dryRun {
            log("  输入框: 删 \(del) 个字，加「\(add)」")
        } else {
            for i in 0..<del {
                if i > 0 && i % 20 == 0 { usleep(2000) }
                post(KeyStroke(keyCode: 51, flags: []), down: true)
                post(KeyStroke(keyCode: 51, flags: []), down: false)
            }
            if !add.isEmpty {
                if del > 0 { usleep(15000) }
                clipboard.paste(add)
            }
        }
        shown = target
        lastOp = Date()
    }

    func reset() { shown = "" }
}

// MARK: - 系统语音识别（草稿）

/// 用 SFSpeechRecognizer 流式识别，给出一个字一个字的草稿；最后仍由 whisper 出准确版
final class AppleDraft {
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var session = 0
    private var committed = ""
    private var partial = ""
    private var hints: [String] = []
    var onText: ((String) -> Void)?
    var text: String { joinText(committed, partial) }

    /// 权限：第一次会弹窗，这一次先用 whisper 草稿
    static func authorized() -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return true
        case .notDetermined:
            log("请求语音识别权限……（这次草稿先用 whisper）")
            SFSpeechRecognizer.requestAuthorization { s in log("语音识别权限: \(s == .authorized ? "已允许" : "未允许")") }
            return false
        default:
            log("没有语音识别权限（系统设置 → 隐私与安全性 → 语音识别），草稿改用 whisper")
            return false
        }
    }

    func start(locale: String, hints: [String]) -> Bool {
        guard let r = SFSpeechRecognizer(locale: Locale(identifier: locale)), r.isAvailable else {
            log("系统语音识别不可用（\(locale)），草稿改用 whisper"); return false
        }
        recognizer = r
        self.hints = hints
        committed = ""; partial = ""
        session += 1
        log("草稿引擎: 系统语音识别（\(r.supportsOnDeviceRecognition ? "本机" : "联网")）")
        begin()
        return true
    }

    private func begin() {
        guard let r = recognizer else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        if r.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        req.contextualStrings = hints
        request = req
        let id = session
        task = r.recognitionTask(with: req) { [weak self] result, error in
            let s = result?.bestTranscription.formattedString
            let final = result?.isFinal ?? (error != nil)
            DispatchQueue.main.async { self?.update(s, final: final, id: id) }
        }
    }

    private func update(_ s: String?, final: Bool, id: Int) {
        guard id == session else { return }
        if let s {
            // 有时识别器在停顿后会从头开始新的一段：旧的那段先存下来
            let common = zip(partial, s).prefix { $0 == $1 }.count
            if !partial.isEmpty && s.count < partial.count / 2 && common < 2 {
                committed = joinText(committed, partial)
            }
            partial = s
        }
        if final {
            committed = joinText(committed, partial); partial = ""
            if request != nil { begin() }  // 还在录音：接着识别
        }
        onText?(text)
    }

    func append(_ b: AVAudioPCMBuffer) { request?.append(b) }

    func stop() {
        session += 1
        request?.endAudio(); request = nil
        task?.cancel(); task = nil
        recognizer = nil
    }
}

// MARK: - 控制

final class VoiceController {
    let recorder = Recorder()
    private let hud = PreviewHUD()
    private let draft = InlineDraft()
    private let apple = AppleDraft()
    private var appleActive = false
    /// 串行队列：所有识别排队执行，不同时抢 GPU
    private let work = DispatchQueue(label: "vibekeyd.whisper")
    private var w = WhisperSettings()
    private var downAt = Date()
    private var maxTimer: Timer?
    private var vadTimer: Timer?
    private var previewTimer: Timer?
    // 断句状态（主线程）
    private let window = 1600  // 100 ms
    private var segStart = 0
    private var scanPos = 0
    private var speechInSeg = false
    private var silentWindows = 0
    private var noiseFloor: Float = 0.0004
    private var segGen = 0            // 每切一段 +1，过期的预览结果丢弃
    private var previewRunning = false
    private var pendingSegs = 0       // 已切出、还在识别的句子
    // 草稿（主线程）
    private var stable = ""           // 已切出的句子的草稿
    private var liveText = ""         // 当前这句的草稿
    private var finalText: String?    // 整段的准确版
    private var onFinal: (() -> Void)?
    private var renderScheduled = false
    var isRecording: Bool { recorder.isRecording }
    private var inline: Bool { w.live == "inline" }

    func micReady() -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined:
            log("请求麦克风权限……（允许后再按一次语音键）")
            AVCaptureDevice.requestAccess(for: .audio) { ok in log("麦克风权限: \(ok ? "已允许" : "被拒绝")") }
            return false
        default:
            log("没有麦克风权限：系统设置 → 隐私与安全性 → 麦克风 → 打开 vibekeyd")
            return false
        }
    }

    private func resetState(_ settings: WhisperSettings) {
        w = settings
        downAt = Date()
        segStart = 0; scanPos = 0; speechInSeg = false; silentWindows = 0; noiseFloor = 0.0004
        segGen += 1; pendingSegs = 0
        stable = ""; liveText = ""; finalText = nil; onFinal = nil
        draft.reset()
    }

    private func startTimers(simulated: Bool) {
        if w.live != "off" && w.draftEngine == "apple" && AppleDraft.authorized() {
            let hints = ["Claude", "Claude Code", "Anthropic", "ChatGPT", "OpenAI", "Gemini", "GitHub", "benchmark",
                         "model", "latency", "token", "prompt", "agent", "API", "LLM", "commit", "pull request"]
                + w.replace.map { $0.1 }
            if apple.start(locale: w.appleLocale, hints: Array(Set(hints))) {
                appleActive = true
                apple.onText = { [weak self] t in
                    guard let self, self.appleActive, self.finalText == nil else { return }
                    self.liveText = applyReplacements(t, self.w)
                    if verbose { log("草稿: \(self.liveText)") }
                    self.requestRender()
                }
                recorder.onBuffer = { [weak self] b in self?.apple.append(b) }
                if w.live == "hud" { hud.set("🎙 正在听…") }
                return  // 不需要断句和 whisper 预览
            }
        }
        if !simulated {
            vadTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.scan() }
        }
        if w.live == "hud" { hud.set("🎙 正在听…") }
        if w.live != "off" {
            previewTimer = Timer.scheduledTimer(withTimeInterval: w.previewInterval, repeats: true) { [weak self] _ in
                self?.previewTick()
            }
        }
    }

    /// 语音键按下：空闲则开始录音，录音中则结束
    func voiceDown(_ settings: WhisperSettings) {
        if isRecording { stop(send: true); return }
        if finalText == nil && !draft.shown.isEmpty && onFinal == nil && pendingSegs > 0 {
            log("上一段还在识别，稍等"); return
        }
        guard FileManager.default.isExecutableFile(atPath: settings.cli) else {
            log("找不到 whisper-cli: \(settings.cli)（brew install whisper-cpp）"); sound("Basso"); return
        }
        guard FileManager.default.fileExists(atPath: settings.model) else {
            log("找不到模型: \(settings.model)"); sound("Basso"); return
        }
        guard micReady() else { sound("Basso"); return }
        guard recorder.start(mic: settings.mic) else { sound("Basso"); return }
        resetState(settings)
        sound("Tink")
        log("开始录音（草稿: \(w.live)）")
        maxTimer = Timer.scheduledTimer(withTimeInterval: w.maxSeconds, repeats: false) { [weak self] _ in
            log("录音达到上限，自动结束"); self?.stop(send: true)
        }
        startTimers(simulated: false)
    }

    /// 调试：把 16 kHz 单声道 wav 当作麦克风输入，走完整流程
    func simulate(file: URL, _ settings: WhisperSettings) {
        guard let d = try? Data(contentsOf: file), d.count > 44 else { log("读不了 \(file.path)"); exit(1) }
        let pcm: [Float] = d.dropFirst(44).withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).map { Float(Int16(littleEndian: $0)) / 32768 }
        }
        recorder.beginSimulated()
        resetState(settings)
        startTimers(simulated: true)
        log(String(format: "模拟输入 %.1f 秒", Double(pcm.count) / 16000))
        var pos = 0
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { t in
            let end = min(pos + 1600, pcm.count)
            self.recorder.feed(Array(pcm[pos..<end]))
            pos = end
            self.scan()
            if pos >= pcm.count {
                t.invalidate()
                self.stop(send: true) { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { exit(0) } }
            }
        }
    }

    /// 语音键松开：按住超过 holdToTalk 视为「按住说话」，松手即结束（0 = 关闭）
    func voiceUp(_ settings: WhisperSettings) {
        if isRecording && w.holdToTalk > 0 && Date().timeIntervalSince(downAt) >= w.holdToTalk { stop(send: true) }
    }

    /// 简单的能量断句：说过话之后静音超过 pauseMs，就把这一句的草稿定下来
    private func scan() {
        guard !appleActive else { return }
        let n = recorder.count
        let pauseWindows = Int(w.pauseMs / 100)
        while scanPos + window <= n {
            let r = rms(recorder.slice(scanPos, scanPos + window)[...])
            noiseFloor = min(noiseFloor, max(r, 0.0002))
            let threshold = max(0.0012, noiseFloor * 3)
            if r > threshold { speechInSeg = true; silentWindows = 0 } else { silentWindows += 1 }
            scanPos += window
            let segLen = scanPos - segStart
            if speechInSeg && silentWindows >= pauseWindows && segLen >= 16000 {
                cut(at: scanPos - silentWindows * window / 2)  // 切在静音中间
            } else if speechInSeg && segLen >= Int(w.maxSegmentSeconds * 16000) {
                cut(at: scanPos)
            } else if !speechInSeg && segLen > 8000 {
                segStart = scanPos - 8000  // 一直没说话：只保留最近 0.5 秒
            }
        }
    }

    /// 定时把当前这一句快速识别一遍，更新草稿
    private func previewTick() {
        guard isRecording, speechInSeg, !previewRunning, pendingSegs == 0 else { return }
        let seg = recorder.slice(segStart, recorder.count)
        guard seg.count >= 8000 else { return }
        previewRunning = true
        let gen = segGen, settings = w, ctx = stable
        work.async {
            let text = transcribeSamples(seg, settings, context: ctx)
            DispatchQueue.main.async {
                self.previewRunning = false
                guard gen == self.segGen, self.isRecording, text.contains(where: { $0.isLetter }) else { return }
                self.liveText = text
                if verbose { log("草稿: \(text)") }
                self.requestRender()
            }
        }
    }

    /// 一句说完：识别一次，作为定稿草稿（不再反复识别），当前句草稿清空
    private func cut(at pos: Int) {
        let seg = recorder.slice(segStart, pos)
        segStart = pos
        speechInSeg = false
        silentWindows = 0
        segGen += 1
        guard w.live != "off" else { return }
        let dur = Double(seg.count) / 16000
        guard dur >= 0.4, rms(seg[...]) >= 0.0015 else { return }
        pendingSegs += 1
        let settings = w, ctx = stable
        work.async {
            let text = transcribeSamples(seg, settings, context: ctx)
            DispatchQueue.main.async {
                self.pendingSegs -= 1
                guard self.finalText == nil else { return }
                self.stable = joinText(self.stable, text)
                self.liveText = ""
                self.requestRender()
            }
        }
    }

    /// send=false 放弃录音并删掉草稿；then 在准确版替换之后执行（比如回车）
    func stop(send: Bool, then: (() -> Void)? = nil) {
        maxTimer?.invalidate(); maxTimer = nil
        vadTimer?.invalidate(); vadTimer = nil
        previewTimer?.invalidate(); previewTimer = nil
        let all = recorder.stop()
        recorder.onBuffer = nil
        if appleActive { apple.stop(); appleActive = false }
        segGen += 1
        guard send else {
            sound("Funk"); log("已取消录音")
            finish(with: "", then: nil)
            return
        }
        sound("Pop")
        let dur = Double(all.count) / 16000
        let level = rms(all[...])
        log(String(format: "录音结束，共 %.1f 秒（RMS %.4f）", dur, level))
        if dur < 0.4 || level < 0.0015 {
            log("太短或太安静，忽略")
            finish(with: stable + liveText, then: then)
            return
        }
        if w.live == "hud" { hud.set("⏳ " + (stable + liveText).ifEmpty("识别中…")) }
        // 留一份最近一次的录音，方便排查识别问题（每次覆盖）
        try? wavData(all).write(to: URL(fileURLWithPath: NSString(string: "~/Library/Application Support/vibekeyd/last.wav").expandingTildeInPath))
        let settings = w
        let t0 = Date()
        work.async {
            let text = transcribeSamples(all, settings, context: "")
            let took = Date().timeIntervalSince(t0)
            DispatchQueue.main.async {
                log(String(format: "整段识别 %.2f 秒（含排队），%d 个字", took, text.count)
                    + (verbose || dryRun ? "：\(text)" : ""))
                // 准确版为空（比如识别失败）就保留草稿
                self.finish(with: text.isEmpty ? self.stable + self.liveText : text, then: then)
            }
        }
    }

    private func finish(with text: String, then: (() -> Void)?) {
        finalText = text
        onFinal = then
        requestRender()
    }

    /// 把当前状态画出来；太频繁时合并
    private func requestRender() {
        guard !renderScheduled else { return }
        if inline && !draft.ready {
            renderScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                self.renderScheduled = false
                self.requestRender()
            }
            return
        }
        if let final = finalText {
            if inline {
                draft.show(final)
            } else {
                hud.hide()
                if !final.isEmpty && !dryRun { ClipboardKeeper.shared.paste(final) }
            }
            draft.reset()
            finalText = nil
            if let then = onFinal {
                onFinal = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: then)
            }
            return
        }
        guard isRecording else { return }
        let text = joinText(stable, liveText)
        switch w.live {
        case "inline": draft.show(text)
        case "hud": hud.set("🎙 " + text.ifEmpty("正在听…"))
        default: break
        }
    }
}

extension String {
    func ifEmpty(_ s: String) -> String { isEmpty ? s : self }
}
