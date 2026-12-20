import AVFoundation
import CoreGraphics
import Foundation

/// Joining and remuxing with AVFoundation (iOS has no ffmpeg). Also compiled into a macOS test.
enum MediaJoin {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Puts a video-only MP4 and an audio-only M4A into one MP4 without re-encoding.
    static func merge(video: URL, audio: URL?, to output: URL) async throws {
        let comp = AVMutableComposition()
        let vAsset = AVURLAsset(url: video)
        guard let vSrc = try await vAsset.loadTracks(withMediaType: .video).first else {
            throw Failure(message: "The video part has no picture")
        }
        let vRange = try await vSrc.load(.timeRange)
        let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try vTrack.insertTimeRange(CMTimeRange(start: .zero, duration: vRange.duration), of: vSrc, at: .zero)
        vTrack.preferredTransform = try await vSrc.load(.preferredTransform)

        let audioAsset = AVURLAsset(url: audio ?? video)
        if let aSrc = try await audioAsset.loadTracks(withMediaType: .audio).first {
            let aRange = try await aSrc.load(.timeRange)
            let aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
            try aTrack.insertTimeRange(CMTimeRange(start: .zero, duration: aRange.duration), of: aSrc, at: .zero)
        }
        try await export(comp, preset: AVAssetExportPresetPassthrough, type: .mp4, to: output)
    }

    /// Rewrites an audio file as a normal .m4a without re-encoding (YouTube sends DASH-style files).
    static func remuxAudio(_ input: URL, to output: URL) async throws {
        let asset = AVURLAsset(url: input)
        guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else {
            throw Failure(message: "The audio file has no sound")
        }
        try await export(asset, preset: AVAssetExportPresetPassthrough, type: .m4a, to: output)
    }

    /// One audio file after another, as a single .m4a (re-encoded to AAC). Returns each part's start time.
    @discardableResult
    static func concatAudio(_ inputs: [URL], to output: URL) async throws -> [Double] {
        let comp = AVMutableComposition()
        let track = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
        var cursor = CMTime.zero
        var starts: [Double] = []
        for url in inputs {
            let asset = AVURLAsset(url: url)
            guard let src = try await asset.loadTracks(withMediaType: .audio).first else { continue }
            let range = try await src.load(.timeRange)
            starts.append(cursor.seconds)
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: range.duration), of: src, at: cursor)
            cursor = cursor + range.duration
        }
        guard !starts.isEmpty else { throw Failure(message: "Nothing to join") }
        try await export(comp, preset: AVAssetExportPresetAppleM4A, type: .m4a, to: output)
        return starts
    }

    /// One video after another as a single MP4. Different sizes are fitted into one frame (re-encoded);
    /// if every part has the same size the streams are copied.
    @discardableResult
    static func concatVideo(_ inputs: [URL], to output: URL) async throws -> [Double] {
        struct Part { let asset: AVURLAsset; let video: AVAssetTrack; let audio: AVAssetTrack?
                      let duration: CMTime; let size: CGSize; let natural: CGSize; let transform: CGAffineTransform }
        var parts: [Part] = []
        for url in inputs {
            let asset = AVURLAsset(url: url)
            guard let v = try await asset.loadTracks(withMediaType: .video).first else { continue }
            let a = try await asset.loadTracks(withMediaType: .audio).first
            let range = try await v.load(.timeRange)
            let natural = try await v.load(.naturalSize)
            let t = try await v.load(.preferredTransform)
            let shown = natural.applying(t)
            parts.append(Part(asset: asset, video: v, audio: a, duration: range.duration,
                              size: CGSize(width: abs(shown.width), height: abs(shown.height)), natural: natural, transform: t))
        }
        guard let first = parts.first else { throw Failure(message: "Nothing to join") }

        let comp = AVMutableComposition()
        let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        let aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
        var cursor = CMTime.zero
        var starts: [Double] = []
        var instructions: [AVMutableVideoCompositionInstruction] = []
        let sameLayout = parts.allSatisfy { $0.size == first.size && $0.transform == first.transform }
        // output frame: the largest part, capped at 1920 wide, kept even
        let maxW = min(parts.map(\.size.width).max() ?? 1280, 1920)
        let maxH = parts.map { $0.size.height * min(1, maxW / max($0.size.width, 1)) }.max() ?? 720
        let render = CGSize(width: (maxW / 2).rounded() * 2, height: (maxH / 2).rounded() * 2)

        for p in parts {
            starts.append(cursor.seconds)
            let range = CMTimeRange(start: .zero, duration: p.duration)
            try vTrack.insertTimeRange(range, of: p.video, at: cursor)
            if let a = p.audio {
                let aRange = try await a.load(.timeRange)
                let dur = CMTimeMinimum(aRange.duration, p.duration)
                try aTrack.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: a, at: cursor)
                if dur < p.duration {
                    aTrack.insertEmptyTimeRange(CMTimeRange(start: cursor + dur, duration: p.duration - dur))
                }
            } else {
                aTrack.insertEmptyTimeRange(CMTimeRange(start: cursor, duration: p.duration))
            }
            let ins = AVMutableVideoCompositionInstruction()
            ins.timeRange = CMTimeRange(start: cursor, duration: p.duration)
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: vTrack)
            let scale = min(render.width / p.size.width, render.height / p.size.height)
            let shown = CGSize(width: p.size.width * scale, height: p.size.height * scale)
            // rotate (preferredTransform) -> move into positive space -> scale -> centre
            var t = p.transform
            let rect = CGRect(origin: .zero, size: p.natural).applying(p.transform)
            t = t.concatenating(CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            t = t.concatenating(CGAffineTransform(scaleX: scale, y: scale))
            t = t.concatenating(CGAffineTransform(translationX: (render.width - shown.width) / 2,
                                                  y: (render.height - shown.height) / 2))
            layer.setTransform(t, at: cursor)
            ins.layerInstructions = [layer]
            instructions.append(ins)
            cursor = cursor + p.duration
        }
        if sameLayout {
            vTrack.preferredTransform = first.transform
            try await export(comp, preset: AVAssetExportPresetPassthrough, type: .mp4, to: output)
        } else {
            let vc = AVMutableVideoComposition()
            vc.renderSize = render
            vc.frameDuration = CMTime(value: 1, timescale: 30)
            vc.instructions = instructions
            try await export(comp, preset: AVAssetExportPresetHighestQuality, type: .mp4, to: output, video: vc)
        }
        return starts
    }

    private static func export(_ asset: AVAsset, preset: String, type: AVFileType, to output: URL,
                               video: AVVideoComposition? = nil) async throws {
        try? FileManager.default.removeItem(at: output)
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw Failure(message: "This file can't be converted on this device")
        }
        session.outputURL = output
        session.outputFileType = type
        session.shouldOptimizeForNetworkUse = true
        if let video { session.videoComposition = video }
        let box = SessionBox(session)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            box.session.exportAsynchronously { cont.resume() }
        }
        if session.status != .completed {
            try? FileManager.default.removeItem(at: output)
            throw Failure(message: session.error?.localizedDescription ?? "Joining failed")
        }
    }
}

private final class SessionBox: @unchecked Sendable {
    let session: AVAssetExportSession
    init(_ s: AVAssetExportSession) { session = s }
}
