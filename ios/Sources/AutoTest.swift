import AVFoundation
import Foundation

/// Started with the launch argument -autotest (only used by the CI simulator test).
/// Runs real downloads through the normal code path and writes Documents/autotest.json.
@MainActor
enum AutoTest {
    static func run(_ m: DownloadModel) async {
        var report: [String: Any] = [:]
        var steps: [[String: Any]] = []
        let started = Date()
        let docs = DownloadModel.documents
        try? FileManager.default.removeItem(at: docs.appendingPathComponent("autotest.json"))

        // show the lookup on screen for the first screenshot
        m.url = "https://www.youtube.com/watch?v=jNQXAC9IVRw"
        let startErr = await Task.detached { Engine.shared.start() }.value
        report["engine_start_error"] = startErr ?? NSNull()
        report["versions"] = Engine.shared.versions
        report["js_selftest"] = await Engine.shared.call("js_selftest", [:])
        try? await Task.sleep(nanoseconds: 25_000_000_000)

        func step(_ name: String, url: String, mode: String, quality: Int = 360, playlist: Bool = false,
                  join: Bool = false) async -> [URL] {
            m.mode = mode
            m.videoQuality = quality
            m.playlist = playlist
            m.join = join
            m.embedMeta = true
            m.url = url
            let t = Date()
            let files = await m.run()
            var s: [String: Any] = ["name": name, "seconds": Int(Date().timeIntervalSince(t)),
                                    "headline": m.headline, "error": m.errorMessage ?? ""]
            s["files"] = await describe(files)
            steps.append(s)
            return files
        }

        let audio = await step("audio", url: "https://www.youtube.com/watch?v=jNQXAC9IVRw", mode: "audio")
        let video = await step("video 360p", url: "https://www.youtube.com/watch?v=jNQXAC9IVRw", mode: "video")

        // joining, straight through MediaJoin
        var joins: [String: Any] = [:]
        if let a = audio.first {
            let out = docs.appendingPathComponent("joined-audio-test.m4a")
            do { try await MediaJoin.concatAudio([a, a], to: out); joins["audio"] = await describe([out]) }
            catch { joins["audio_error"] = error.localizedDescription }
        }
        if let v = video.first {
            let out = docs.appendingPathComponent("joined-video-test.mp4")
            do { try await MediaJoin.concatVideo([v, v], to: out); joins["video"] = await describe([out]) }
            catch { joins["video_error"] = error.localizedDescription }
        }
        report["joins"] = joins
        report["steps"] = steps
        report["seconds"] = Int(Date().timeIntervalSince(started))
        report["log"] = m.log.suffix(80).map { "[\($0.level)] \($0.text)" }
        m.url = "https://www.youtube.com/watch?v=jNQXAC9IVRw"
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: docs.appendingPathComponent("autotest.json"))
        }
    }

    private static func describe(_ files: [URL]) async -> [[String: Any]] {
        var out: [[String: Any]] = []
        for f in files {
            let asset = AVURLAsset(url: f)
            let dur = (try? await asset.load(.duration))?.seconds ?? -1
            let v = (try? await asset.loadTracks(withMediaType: .video))?.count ?? 0
            let a = (try? await asset.loadTracks(withMediaType: .audio))?.count ?? 0
            let size = (try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? Int) ?? 0
            let meta = (try? await asset.load(.commonMetadata)) ?? []
            var title = ""
            for item in meta where item.commonKey == .commonKeyTitle {
                title = (try? await item.load(.stringValue)) ?? ""
            }
            out.append(["name": f.lastPathComponent, "seconds": (dur * 10).rounded() / 10, "video_tracks": v,
                        "audio_tracks": a, "bytes": size, "title_tag": title])
        }
        return out
    }
}
