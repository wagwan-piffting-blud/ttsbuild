// Lists the system voices whose identifier starts with a prefix and renders
// one of them into a WAV file with AVSpeechSynthesizer.write. Plays nothing.
//
//     speak_test <identifier or prefix> <out.wav> [text] [rate 0..1]
//     speak_test --au [SUBTYPE MANUFACTURER]
//                         every speech synthesizer audio unit (or the one
//                         named), loaded directly, with the voices it reports
//     speak_test --update tell the system the provider voices changed

import AVFAudio
import AudioToolbox
import Foundation

func fourCC(_ v: UInt32) -> String {
    String(bytes: [24, 16, 8, 0].map { UInt8((v >> $0) & 0xff) }, encoding: .ascii) ?? "\(v)"
}

func probeAudioUnits() -> Never {
    let any = AudioComponentDescription(componentType: kAudioUnitType_SpeechSynthesizer, componentSubType: 0,
                                        componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0)
    var descs: [AudioComponentDescription] = []
    var want = any
    var comp = AudioComponentFindNext(nil, &want)
    while let c = comp {
        var d = AudioComponentDescription()
        var name: Unmanaged<CFString>?
        AudioComponentGetDescription(c, &d)
        AudioComponentCopyName(c, &name)
        print("  \(name?.takeRetainedValue() as String? ?? "?")  subtype \(fourCC(d.componentSubType))  manufacturer \(fourCC(d.componentManufacturer))")
        descs.append(d)
        comp = AudioComponentFindNext(c, &want)
    }
    print("\(descs.count) speech synthesizer audio units")
    // ausp components can be hidden from enumeration; `--au SUBTYPE MANUFACTURER` names one
    let a = CommandLine.arguments
    if a.count == 4, let s = a[2].data(using: .ascii), let m = a[3].data(using: .ascii), s.count == 4, m.count == 4 {
        let code = { (d: Data) in d.reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        descs = [AudioComponentDescription(componentType: kAudioUnitType_SpeechSynthesizer, componentSubType: code(s),
                                           componentManufacturer: code(m), componentFlags: 0, componentFlagsMask: 0)]
    }
    for d in descs {
        print("== \(fourCC(d.componentSubType)) \(fourCC(d.componentManufacturer))")
        var done = false
        AUAudioUnit.instantiate(with: d, options: .loadOutOfProcess) { au, err in
            if let su = au as? AVSpeechSynthesisProviderAudioUnit {
                let vs = su.speechVoices
                print("    \(vs.count) voices; output \(su.outputBusses.count > 0 ? "\(su.outputBusses[0].format)" : "none")")
                for v in vs.prefix(20) {
                    print("      \(v.identifier)  \"\(v.name)\"  \(v.primaryLanguages)")
                }
            } else {
                print("    cannot load: \(err.map { "\($0)" } ?? "not a speech synthesizer")")
            }
            done = true
        }
        let deadline = Date().addingTimeInterval(30)
        while !done && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
    }
    exit(0)
}

if CommandLine.arguments.count >= 2 && CommandLine.arguments[1] == "--au" {
    probeAudioUnits()
}
if CommandLine.arguments.count == 2 && CommandLine.arguments[1] == "--update" {
    AVSpeechSynthesisProviderVoice.updateSpeechVoices()
    RunLoop.main.run(until: Date().addingTimeInterval(5))
    print("asked the system to reload provider voices")
    exit(0)
}

final class Done: NSObject, AVSpeechSynthesizerDelegate {
    var finished = false

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        finished = true
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
        finished = true
    }
}

let args = CommandLine.arguments
guard args.count >= 3 else {
    FileHandle.standardError.write(Data("usage: speak_test <identifier or prefix> <out.wav> [text] [rate 0..1]\n".utf8))
    exit(2)
}
let want = args[1]
let outURL = URL(fileURLWithPath: args[2])
let text = args.count > 3 ? args[3] : "Hello, this is a test of the system voice."

let all = AVSpeechSynthesisVoice.speechVoices()
let mine = all.filter { $0.identifier.hasPrefix(want) }
print("\(all.count) system voices, \(mine.count) under \(want):")
for v in mine {
    print("  \(v.identifier)  \"\(v.name)\"  \(v.language)  gender \(v.gender.rawValue)  quality \(v.quality.rawValue)")
}
guard let voice = mine.first(where: { $0.identifier == want }) ?? mine.first else {
    print("no such voice")
    exit(1)
}

let synth = AVSpeechSynthesizer()
let done = Done()
synth.delegate = done
let u = AVSpeechUtterance(string: text)
u.voice = voice
if args.count > 4, let r = Float(args[4]) {
    u.rate = r
}
var file: AVAudioFile?
var frames = 0
var peak: Float = 0
var failure: String?
synth.write(u) { buffer in
    guard let pcm = buffer as? AVAudioPCMBuffer else { return }
    if pcm.frameLength == 0 {
        done.finished = true
        return
    }
    do {
        let fmt = pcm.format
        if file == nil {
            print("format: \(fmt)")
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: fmt.sampleRate,
                AVNumberOfChannelsKey: fmt.channelCount, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            ]
            file = try AVAudioFile(forWriting: outURL, settings: settings, commonFormat: fmt.commonFormat,
                                   interleaved: fmt.isInterleaved)
        }
        try file!.write(from: pcm)
        frames += Int(pcm.frameLength)
        if let f = pcm.floatChannelData?[0] {
            for i in 0..<Int(pcm.frameLength) { peak = max(peak, abs(f[i])) }
        } else if let s = pcm.int16ChannelData?[0] {
            for i in 0..<Int(pcm.frameLength) { peak = max(peak, abs(Float(s[i]) / 32768)) }
        }
    } catch {
        failure = "\(error)"
        done.finished = true
    }
}
let deadline = Date().addingTimeInterval(60)
while !done.finished && Date() < deadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
}
let rate = file?.processingFormat.sampleRate ?? 0
file = nil
if let failure {
    print("failed: \(failure)")
    exit(1)
}
guard frames > 0 else {
    print("no audio from \(voice.identifier)\(done.finished ? "" : " in 60 s")")
    exit(1)
}
print(String(format: "%@: %d frames at %.0f Hz, %.2f s, peak %.3f -> %@",
             voice.identifier, frames, rate, Double(frames) / rate, peak, outURL.path))
