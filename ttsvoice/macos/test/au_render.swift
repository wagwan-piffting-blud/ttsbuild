// Runs the extension's audio unit in this process, against a built
// TTSVoice.appex (its helper and Info.plist), the way the speech service
// drives it: speechVoices, synthesizeSpeechRequest, then the render block
// until it flags the request complete. Writes a WAV; plays nothing.
//
//     swiftc -O -swift-version 5 -parse-as-library -o au_render ../Sources/*.swift au_render.swift
//     au_render <TTSVoice.appex> <out.wav> [voice id] [SSML] [output Hz]
//
// The appex's helper must be signed without the sandbox entitlements here
// (codesign -f -s - on a copy): app-sandbox + inherit needs a sandboxed parent.

import AVFAudio
import AudioToolbox
import Foundation

@main
struct AURender {
    static func main() throws {
        let a = CommandLine.arguments
        guard a.count >= 3, let bundle = Bundle(url: URL(fileURLWithPath: a[1])) else {
            FileHandle.standardError.write(Data("usage: au_render <TTSVoice.appex> <out.wav> [voice id] [SSML] [output Hz]\n".utf8))
            exit(2)
        }
        SpeechAudioUnit.bundle = bundle
        let desc = AudioComponentDescription(componentType: kAudioUnitType_SpeechSynthesizer, componentSubType: 0,
                                             componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0)
        let au = try SpeechAudioUnit(componentDescription: desc, options: [])
        let voices = au.speechVoices
        print("\(voices.count) voices")
        for v in voices {
            print("  \(v.identifier)  \"\(v.name)\"  \(v.primaryLanguages)  gender \(v.gender.rawValue)")
        }
        let pick = a.count > 3 ? voices.first { $0.identifier.hasSuffix("." + a[3]) } : voices.first
        guard let voice = pick else {
            print("no such voice")
            exit(1)
        }
        let ssml = a.count > 4 ? a[4] : "<speak>Hello, this is a test of the system voice.</speak>"

        au.maximumFramesToRender = 512
        // a host that sets a rate of its own gets the replies resampled to it
        if a.count > 5, let rate = Double(a[5]) {
            try au.outputBusses[0].setFormat(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!)
        }
        try au.allocateRenderResources()
        let format = au.outputBusses[0].format
        print("output format: \(format)")
        let t0 = Date()
        au.synthesizeSpeechRequest(AVSpeechSynthesisProviderRequest(ssmlRepresentation: ssml, voice: voice))

        let file = try AVAudioFile(forWriting: URL(fileURLWithPath: a[2]), settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: format.sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let render = au.renderBlock
        var frames = 0
        var peak: Float = 0
        var ts = AudioTimeStamp()
        ts.mFlags = .sampleTimeValid
        while true {
            let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
            buf.frameLength = 512
            var flags = AudioUnitRenderActionFlags()
            let st = render(&flags, &ts, 512, 0, buf.mutableAudioBufferList, nil)
            guard st == noErr else {
                print("render failed: \(st)")
                exit(1)
            }
            try file.write(from: buf)
            frames += 512
            ts.mSampleTime += 512
            for i in 0..<512 { peak = max(peak, abs(buf.floatChannelData![0][i])) }
            if flags.contains(.offlineUnitRenderAction_Complete) { break }
            if frames > Int(format.sampleRate) * 120 {
                print("no end after 120 s of audio")
                exit(1)
            }
        }
        au.deallocateRenderResources()
        print(String(format: "%@: %d frames at %.0f Hz (%.2f s, peak %.3f) in %.2f s -> %@", voice.identifier, frames,
                     format.sampleRate, Double(frames) / format.sampleRate, peak, Date().timeIntervalSince(t0), a[2]))
    }
}
