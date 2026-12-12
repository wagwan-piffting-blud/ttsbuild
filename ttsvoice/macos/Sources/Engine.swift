import AVFAudio
import Foundation
import os

let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ttsvoice", category: "ttsvoice")

/// One voice from `--ttsvoice voices`.
struct EngineVoice {
    let id: String
    let name: String
    let lang: String
    let gender: String
    let age: String
    let sampleRate: Int
}

struct VoiceList {
    var product = ""
    var version = ""
    var voices: [EngineVoice] = []
}

/// The helper and voice folders build_appex.sh wrote into the extension's
/// Info.plist: TTSVoiceHelper, an executable in Contents/MacOS, and
/// TTSVoiceDirs, folders passed to it as --voices, "~/" meaning the user's
/// real home rather than the sandbox container's.
struct Config {
    let helper: URL
    let dirs: [String]

    init(bundle: Bundle) {
        let name = bundle.object(forInfoDictionaryKey: "TTSVoiceHelper") as? String ?? "ttsvoice-helper"
        helper = bundle.bundleURL.appendingPathComponent("Contents/MacOS").appendingPathComponent(name)
        let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        let raw = bundle.object(forInfoDictionaryKey: "TTSVoiceDirs") as? [String] ?? []
        dirs = raw.map { $0.hasPrefix("~/") ? home + $0.dropFirst() : $0 }
    }

    var voicesArgs: [String] {
        dirs.flatMap { ["--voices", $0] }
    }
}

/// 16-bit PCM at the voice's rate in, Float32 at the output rate out.
final class Resampler {
    private let ratio: Double
    private let converter: AVAudioConverter?
    private let inFormat: AVAudioFormat
    private let outFormat: AVAudioFormat

    init(from inRate: Double, to outRate: Double) {
        ratio = outRate / inRate
        inFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: inRate, channels: 1, interleaved: true)!
        outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outRate, channels: 1, interleaved: false)!
        converter = inRate == outRate ? nil : AVAudioConverter(from: inFormat, to: outFormat)
    }

    func process(_ pcm: Data) -> [Float] {
        let n = pcm.count / 2
        guard let converter else {
            return pcm.withUnsafeBytes { raw in
                raw.bindMemory(to: Int16.self).prefix(n).map { Float(Int16(littleEndian: $0)) / 32768 }
            }
        }
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(n)) else {
            return []
        }
        buf.frameLength = AVAudioFrameCount(n)
        pcm.withUnsafeBytes { raw in
            _ = memcpy(buf.int16ChannelData![0], raw.baseAddress!, n * 2)
        }
        var given = false
        return drain(converter, frames: n) { status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return buf
        }
    }

    func finish() -> [Float] {
        guard let converter else { return [] }
        return drain(converter, frames: 0) { status in
            status.pointee = .endOfStream
            return nil
        }
    }

    private func drain(_ c: AVAudioConverter, frames: Int,
                       input: @escaping (UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer?) -> [Float] {
        var out: [Float] = []
        let cap = AVAudioFrameCount(Double(frames) * ratio) + 4096
        while let ob = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) {
            var err: NSError?
            let st = c.convert(to: ob, error: &err) { _, status in input(status) }
            if let p = ob.floatChannelData?[0] {
                out.append(contentsOf: UnsafeBufferPointer(start: p, count: Int(ob.frameLength)))
            }
            if st != .haveData {
                if let err { logger.error("resampling: \(err.localizedDescription, privacy: .public)") }
                break
            }
        }
        return out
    }
}

/// One speak request: the samples the render block hands out, at the output rate.
final class Job {
    var samples: [Float] = []
    var read = 0
    var done = false
    var cancelled = false
    var resampler: Resampler?
}

/// The engine's `--ttsvoice serve`, one process kept running, and the
/// requests in flight to it. Every field below `cond` is guarded by it.
final class EngineClient {
    let config: Config
    /// The output rate to offer: the highest of the voices'.
    let preferredRate: Double

    private let cond = NSCondition()
    /// The rate every reply is converted to: the output bus's.
    private var outputRate: Double
    private var list: VoiceList
    private var listed = Date()
    private var process: Process?
    private var input: FileHandle?
    /// Requests sent whose replies have not ended, oldest first.
    private var pending: [Job] = []
    /// The request the render block is playing.
    private var current: Job?

    init(bundle: Bundle) {
        signal(SIGPIPE, SIG_IGN)
        config = Config(bundle: bundle)
        list = EngineClient.query(config)
        preferredRate = Double(list.voices.map(\.sampleRate).max() ?? 22050)
        outputRate = preferredRate
        EngineClient.announce(list)
    }

    /// Tells the system the voices changed when they differ from those the
    /// last instance of this extension saw, so voices put on disk since show up.
    private static func announce(_ l: VoiceList) {
        guard Bundle.main.bundleURL.pathExtension == "appex" else { return }
        let ids = l.voices.map(\.id)
        let d = UserDefaults.standard
        if d.stringArray(forKey: "voices") != ids {
            d.set(ids, forKey: "voices")
            AVSpeechSynthesisProviderVoice.updateSpeechVoices()
        }
    }

    func setOutputRate(_ r: Double) {
        cond.lock()
        outputRate = r
        cond.unlock()
    }

    static func query(_ config: Config) -> VoiceList {
        let p = Process()
        p.executableURL = config.helper
        p.arguments = ["--ttsvoice", "voices"] + config.voicesArgs
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            logger.error("cannot run \(config.helper.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return VoiceList()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            logger.error("--ttsvoice voices failed with \(p.terminationStatus)")
            return VoiceList()
        }
        var l = VoiceList()
        l.product = doc["product"] as? String ?? ""
        l.version = doc["version"] as? String ?? ""
        for v in doc["voices"] as? [[String: Any]] ?? [] {
            guard let id = v["id"] as? String, let name = v["name"] as? String,
                  let lang = v["lang"] as? String, let rate = v["sample_rate"] as? Int else { continue }
            l.voices.append(EngineVoice(id: id, name: name, lang: lang, gender: v["gender"] as? String ?? "",
                                        age: v["age"] as? String ?? "", sampleRate: rate))
        }
        logger.info("\(l.voices.count) voices from \(config.helper.lastPathComponent, privacy: .public)")
        return l
    }

    /// The voice list, asked again when it is more than 30 s old.
    func voices() -> VoiceList {
        cond.lock()
        let stale = Date().timeIntervalSince(listed) > 30
        cond.unlock()
        if stale {
            let l = EngineClient.query(config)
            cond.lock()
            list = l
            listed = Date()
            cond.unlock()
            EngineClient.announce(l)
        }
        cond.lock()
        defer { cond.unlock() }
        return list
    }

    private func startHelper() -> Bool {
        let p = Process()
        p.executableURL = config.helper
        p.arguments = ["--ttsvoice", "serve"] + config.voicesArgs
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty {
                logger.info("helper: \(String(decoding: d, as: UTF8.self), privacy: .public)")
            }
        }
        do {
            try p.run()
        } catch {
            logger.error("cannot run \(self.config.helper.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
        process = p
        input = inPipe.fileHandleForWriting
        let fd = outPipe.fileHandleForReading.fileDescriptor
        let t = Thread { [weak self] in self?.readReplies(fd: fd, pipe: outPipe, process: p) }
        t.name = "ttsvoice replies"
        t.start()
        return true
    }

    private func readExactly(_ fd: Int32, _ n: Int) -> Data? {
        var d = Data(count: n)
        var got = 0
        let ok = d.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Bool in
            while got < n {
                let r = read(fd, raw.baseAddress! + got, n - got)
                if r > 0 {
                    got += r
                } else if r < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        return ok ? d : nil
    }

    private func readReplies(fd: Int32, pipe: Pipe, process p: Process) {
        while let head = readExactly(fd, 5) {
            let kind = head[0]
            let len = Int(head[1]) | Int(head[2]) << 8 | Int(head[3]) << 16 | Int(head[4]) << 24
            guard let body = readExactly(fd, len) else { break }
            cond.lock()
            let job = pending.first
            cond.unlock()
            guard let job else { continue }
            switch kind {
            case UInt8(ascii: "F"):
                let rate = body.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
                cond.lock()
                let to = outputRate
                cond.unlock()
                job.resampler = Resampler(from: Double(UInt32(littleEndian: rate)), to: to)
            case UInt8(ascii: "A"):
                let f = job.resampler?.process(body) ?? []
                cond.lock()
                if !job.cancelled { job.samples += f }
                cond.broadcast()
                cond.unlock()
            case UInt8(ascii: "E"), UInt8(ascii: "X"):
                if kind == UInt8(ascii: "X") {
                    logger.error("engine: \(String(decoding: body, as: UTF8.self), privacy: .public)")
                }
                let tail = job.resampler?.finish() ?? []
                cond.lock()
                if !job.cancelled { job.samples += tail }
                job.done = true
                pending.removeFirst()
                cond.broadcast()
                cond.unlock()
            default:
                logger.error("unknown frame \(kind)")
            }
        }
        logger.error("the helper's output ended")
        p.waitUntilExit()
        cond.lock()
        if process === p {
            process = nil
            input = nil
            for j in pending { j.done = true }
            pending.removeAll()
        }
        cond.broadcast()
        cond.unlock()
        _ = pipe
    }

    private func write(_ h: FileHandle, _ d: Data) -> Bool {
        d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            var off = 0
            while off < d.count {
                let r = Darwin.write(h.fileDescriptor, raw.baseAddress! + off, d.count - off)
                if r > 0 {
                    off += r
                } else if !(r < 0 && errno == EINTR) {
                    return false
                }
            }
            return true
        }
    }

    func speak(voice: String, _ u: Utterance) {
        let job = Job()
        let text = Data(u.text.utf8)
        // whole numbers: PROTOCOL.md does not promise engines parse fractions
        let head = "speak \(voice) \(Int(u.rate.rounded())) \(Int(u.pitch.rounded())) \(Int(u.volume.rounded())) \(text.count)\n"
        cond.lock()
        current?.cancelled = true
        current = job
        if process == nil && !startHelper() {
            job.done = true
            cond.unlock()
            return
        }
        pending.append(job)
        let h = input!
        cond.unlock()
        if !write(h, Data(head.utf8) + text) {
            logger.error("cannot write to the helper")
            cond.lock()
            if let i = pending.firstIndex(where: { $0 === job }) {
                pending.remove(at: i)
            }
            job.done = true
            process?.terminate()
            cond.broadcast()
            cond.unlock()
        }
    }

    func cancel() {
        cond.lock()
        current?.cancelled = true
        current = nil
        cond.broadcast()
        cond.unlock()
    }

    /// Fills `out` with the next `n` samples and says whether the request
    /// has ended. Waits for an engine still rendering rather than leave a gap.
    func fill(_ out: UnsafeMutablePointer<Float>, _ n: Int) -> Bool {
        cond.lock()
        defer { cond.unlock() }
        guard let job = current else {
            out.initialize(repeating: 0, count: n)
            return true
        }
        let deadline = Date().addingTimeInterval(30)
        while job.samples.count - job.read < n && !job.done && !job.cancelled {
            if !cond.wait(until: deadline) {
                logger.error("no audio from the engine in 30 s")
                job.done = true
                break
            }
        }
        let k = min(n, job.samples.count - job.read)
        if k > 0 {
            job.samples.withUnsafeBufferPointer { src in
                out.update(from: src.baseAddress! + job.read, count: k)
            }
        }
        (out + k).initialize(repeating: 0, count: n - k)
        job.read += k
        if job.read > 1 << 16 {
            job.samples.removeFirst(job.read)
            job.read = 0
        }
        if job.cancelled || (job.done && job.read >= job.samples.count) {
            if current === job { current = nil }
            return true
        }
        return false
    }

    func stop() {
        cond.lock()
        let h = input
        input = nil
        cond.unlock()
        try? h?.close()
    }
}
