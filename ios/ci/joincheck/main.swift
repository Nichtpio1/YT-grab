// macOS test of MediaJoin.swift (the same file the app uses). Usage: joincheck <samples dir> <out dir>
import AVFoundation
import Foundation

let args = CommandLine.arguments
let samples = URL(fileURLWithPath: args[1])
let out = URL(fileURLWithPath: args[2])
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
var failures = 0

func describe(_ url: URL) async -> (Double, Int, Int, CGSize) {
    let a = AVURLAsset(url: url)
    let d = (try? await a.load(.duration))?.seconds ?? -1
    let v = (try? await a.loadTracks(withMediaType: .video)) ?? []
    let au = (try? await a.loadTracks(withMediaType: .audio)) ?? []
    var size = CGSize.zero
    if let t = v.first, let s = try? await t.load(.naturalSize) { size = s }
    return (d, v.count, au.count, size)
}

func check(_ name: String, _ url: URL, seconds: Double, video: Int, audio: Int) async {
    let (d, v, a, size) = await describe(url)
    let ok = abs(d - seconds) < 0.35 && v == video && a == audio
    if !ok { failures += 1 }
    print("\(ok ? "PASS" : "FAIL") \(name): \(String(format: "%.2f", d))s video=\(v) audio=\(a) size=\(Int(size.width))x\(Int(size.height))")
}

func run(_ name: String, _ body: () async throws -> Void) async {
    do { try await body() } catch { failures += 1; print("FAIL \(name): \(error.localizedDescription)") }
}

let vLand = samples.appendingPathComponent("v_land.mp4")
let a44 = samples.appendingPathComponent("a_44k.m4a")
let portrait = samples.appendingPathComponent("av_portrait.mp4")
let dash = samples.appendingPathComponent("a_dash.m4a")

let merged = out.appendingPathComponent("merged.mp4")
await run("merge") {
    try await MediaJoin.merge(video: vLand, audio: a44, to: merged)
    await check("merge video+audio", merged, seconds: 2, video: 1, audio: 1)
}
await run("merge muxed") {
    let o = out.appendingPathComponent("merged-muxed.mp4")
    try await MediaJoin.merge(video: portrait, audio: nil, to: o)
    await check("merge already-muxed", o, seconds: 2, video: 1, audio: 1)
}
await run("remux") {
    let o = out.appendingPathComponent("remuxed.m4a")
    try await MediaJoin.remuxAudio(dash, to: o)
    await check("remux fragmented m4a", o, seconds: 3, video: 0, audio: 1)
}
await run("concat audio") {
    let o = out.appendingPathComponent("joined.m4a")
    let starts = try await MediaJoin.concatAudio([a44, dash, a44], to: o)
    await check("join audio (44.1k + 48k)", o, seconds: 7, video: 0, audio: 1)
    print("     starts \(starts)")
}
await run("concat video same") {
    let o = out.appendingPathComponent("joined-same.mp4")
    try await MediaJoin.concatVideo([merged, merged], to: o)
    await check("join video, same size", o, seconds: 4, video: 1, audio: 1)
}
await run("concat video mixed") {
    let o = out.appendingPathComponent("joined-mixed.mp4")
    try await MediaJoin.concatVideo([merged, portrait, vLand], to: o)
    await check("join video, landscape + portrait + silent", o, seconds: 6, video: 1, audio: 1)
}
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
