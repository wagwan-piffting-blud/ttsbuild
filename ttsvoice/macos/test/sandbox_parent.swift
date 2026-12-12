// Stands in for the extension's process in sandbox_probe.sh: sandboxed itself,
// it runs the ttsvoice-helper beside it (app-sandbox + inherit) the way
// Engine.swift does, with "~/" taken as the real home, and prints what came back.
//
//     probe <voices dir> [voice id]

import Foundation

let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
let helper = me.deletingLastPathComponent().appendingPathComponent("ttsvoice-helper")
let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
var dir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""
if dir.hasPrefix("~/") {
    dir = home + dir.dropFirst()
}
print("sandbox container home: \(NSHomeDirectory())")

func run(_ args: [String], input: Data = Data()) -> (Int32, Data) {
    let p = Process()
    p.executableURL = helper
    p.arguments = ["--ttsvoice"] + args + ["--voices", dir]
    let out = Pipe(), inp = Pipe()
    p.standardOutput = out
    p.standardInput = inp
    do {
        try p.run()
    } catch {
        print("cannot run the helper: \(error)")
        exit(1)
    }
    inp.fileHandleForWriting.write(input)
    try? inp.fileHandleForWriting.close()
    let d = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, d)
}

let (rc, json) = run(["voices"])
let doc = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
let voices = (doc?["voices"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
print("voices exit \(rc): \(voices.isEmpty ? "none" : voices.joined(separator: ", "))")
if let id = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : voices.first {
    let (rc2, pcm) = run(["speak", "--voice", id], input: Data("Hello from the sandbox.".utf8))
    print("speak \(id) exit \(rc2): \(pcm.count) bytes of PCM")
}
