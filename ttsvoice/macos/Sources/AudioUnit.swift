import AVFAudio
import AudioToolbox
import Foundation

/// The extension's principal class (NSExtensionPrincipalClass).
@objc(TTSVoiceAudioUnitFactory)
public final class AudioUnitFactory: NSObject, AUAudioUnitFactory {
    public func beginRequest(with context: NSExtensionContext) {}

    public func createAudioUnit(with componentDescription: AudioComponentDescription) throws -> AUAudioUnit {
        try SpeechAudioUnit(componentDescription: componentDescription, options: [])
    }
}

/// Every voice of the engine whose helper sits beside this extension's
/// executable, as a system voice. Each voice's identifier is the engine's
/// voice id; the system shows it as the extension's bundle id, a dot and that.
final class SpeechAudioUnit: AVSpeechSynthesisProviderAudioUnit {
    /// The extension's bundle; test/au_render.swift points it at a built one.
    static var bundle = Bundle.main

    private let engine: EngineClient
    private let prefix: String
    private var busses: AUAudioUnitBusArray!
    /// Somewhere to render when the host passes no buffer of its own.
    private var scratch: UnsafeMutablePointer<Float>?

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        engine = EngineClient(bundle: Self.bundle)
        prefix = (Self.bundle.bundleIdentifier ?? "ttsvoice") + "."
        try super.init(componentDescription: componentDescription, options: options)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: engine.preferredRate,
                                   channels: 1, interleaved: false)!
        busses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [try AUAudioUnitBus(format: format)])
    }

    deinit {
        engine.stop()
        scratch?.deallocate()
    }

    override var outputBusses: AUAudioUnitBusArray {
        busses
    }

    override var speechVoices: [AVSpeechSynthesisProviderVoice] {
        get {
            let l = engine.voices()
            return l.voices.map { v in
                let name = l.product.isEmpty || v.name.hasPrefix(l.product) ? v.name : "\(l.product) \(v.name)"
                let pv = AVSpeechSynthesisProviderVoice(name: name, identifier: v.id,
                                                        primaryLanguages: [v.lang], supportedLanguages: [v.lang])
                pv.gender = v.gender == "male" ? .male : v.gender == "female" ? .female : .unspecified
                pv.age = ["child": 8, "teen": 15, "senior": 70][v.age] ?? 0
                pv.version = l.version
                return pv
            }
        }
        set {}
    }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        // the host may have set a rate of its own; replies are converted to it
        engine.setOutputRate(busses[0].format.sampleRate)
        scratch?.deallocate()
        scratch = .allocate(capacity: Int(maximumFramesToRender) * Int(busses[0].format.channelCount))
    }

    override func synthesizeSpeechRequest(_ request: AVSpeechSynthesisProviderRequest) {
        logger.debug("ssml:\(request.ssmlRepresentation, privacy: .public)")
        let u = SSML.parse(request.ssmlRepresentation)
        // the bare id comes back, but take the system's prefixed form as well
        var id = request.voice.identifier
        while id.hasPrefix(prefix) {
            id.removeFirst(prefix.count)
        }
        engine.speak(voice: id, u)
    }

    override func cancelSpeechRequest() {
        engine.cancel()
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let engine = self.engine
        return { [weak self] flags, _, frames, _, list, _, _ in
            let abl = UnsafeMutableAudioBufferListPointer(list)
            let n = Int(frames)
            guard abl.count > 0 else { return kAudioUnitErr_InvalidParameter }
            for i in 0..<abl.count where abl[i].mData == nil {
                guard let s = self?.scratch else { return kAudioUnitErr_Uninitialized }
                abl[i].mData = UnsafeMutableRawPointer(s + i * n)
            }
            let first = abl[0].mData!.assumingMemoryBound(to: Float.self)
            if engine.fill(first, n) {
                flags.pointee.insert(.offlineUnitRenderAction_Complete)
            }
            for i in 0..<abl.count {
                abl[i].mDataByteSize = UInt32(n * MemoryLayout<Float>.size)
                if i > 0 {
                    abl[i].mData!.copyMemory(from: first, byteCount: n * MemoryLayout<Float>.size)
                }
            }
            return noErr
        }
    }
}
