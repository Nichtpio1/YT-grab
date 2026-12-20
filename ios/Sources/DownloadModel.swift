import AVFoundation
import Foundation
import Photos
import SwiftUI
import UIKit

struct LinkInfo: Equatable {
    var title = ""
    var uploader = ""
    var duration = 0.0
    var thumbnail: URL?
    var isPlaylist = false
    var count = 0
    var maxHeight = 0
}

struct LogLine: Identifiable {
    let id = UUID()
    let level: String
    let text: String
}

@MainActor
final class DownloadModel: ObservableObject {
    // settings (kept between launches)
    @Published var mode: String { didSet { save("mode", mode) } }
    @Published var videoQuality: Int { didSet { save("videoQuality", videoQuality) } }
    @Published var smallAudio: Bool { didSet { save("smallAudio", smallAudio) } }
    @Published var playlist: Bool { didSet { save("playlist", playlist) } }
    @Published var join: Bool { didSet { save("join", join) } }
    @Published var keepParts: Bool { didSet { save("keepParts", keepParts) } }
    @Published var embedMeta: Bool { didSet { save("embedMeta", embedMeta) } }
    @Published var saveToPhotos: Bool { didSet { save("saveToPhotos", saveToPhotos) } }

    private func save(_ key: String, _ value: Any) { UserDefaults.standard.set(value, forKey: key) }

    // link + lookup
    @Published var url = "" { didSet { if url != oldValue { scheduleLookup() } } }
    @Published var info: LinkInfo?
    @Published var lookupText = ""

    // download state
    @Published var busy = false
    @Published var headline = ""
    @Published var position = ""
    @Published var progress: Double?      // nil = still working, no percentage
    @Published var detail = ""
    @Published var finishedMessage: String?
    @Published var errorMessage: String?
    @Published var log: [LogLine] = []
    @Published var filesChanged = 0

    private var lookupTask: Task<Void, Never>?
    private var lookupToken = 0
    private var cancelRequested = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    init() {
        let d = UserDefaults.standard
        d.register(defaults: ["mode": "video", "videoQuality": 1080, "smallAudio": false, "playlist": false,
                              "join": false, "keepParts": false, "embedMeta": true, "saveToPhotos": false])
        mode = d.string(forKey: "mode") ?? "video"
        videoQuality = d.integer(forKey: "videoQuality")
        smallAudio = d.bool(forKey: "smallAudio")
        playlist = d.bool(forKey: "playlist")
        join = d.bool(forKey: "join")
        keepParts = d.bool(forKey: "keepParts")
        embedMeta = d.bool(forKey: "embedMeta")
        saveToPhotos = d.bool(forKey: "saveToPhotos")
        Engine.shared.onEvent = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        Thread.detachNewThread { Engine.shared.start() }  // warm up while the user pastes a link
    }

    // MARK: events from Python

    private func handle(_ e: [String: Any]) {
        switch e["t"] as? String {
        case "progress":
            guard busy else { return }
            let pct = e["pct"] as? Double ?? -1
            progress = pct < 0 ? nil : pct / 100
            if let t = e["title"] as? String, !t.isEmpty { headline = t }
            position = e["pos"] as? String ?? ""
            detail = e["text"] as? String ?? ""
        case "log":
            addLog(e["msg"] as? String ?? "", e["level"] as? String ?? "info")
        default:
            break
        }
    }

    func addLog(_ text: String, _ level: String = "info") {
        log.append(LogLine(level: level, text: text))
        if log.count > 600 { log.removeFirst(log.count - 600) }
    }

    // MARK: lookup

    private func scheduleLookup() {
        lookupTask?.cancel()
        lookupToken += 1
        let token = lookupToken
        info = nil
        let link = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard link.hasPrefix("http") else { lookupText = ""; return }
        lookupText = "Looking up the link…"
        let wantPlaylist = playlist
        lookupTask = Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            if Task.isCancelled { return }
            let r = await Engine.shared.call("info", ["url": link, "playlist": wantPlaylist])
            guard token == self.lookupToken else { return }
            if r["ok"] as? Bool == true {
                var i = LinkInfo()
                i.title = r["title"] as? String ?? ""
                i.uploader = r["uploader"] as? String ?? ""
                i.duration = r["duration"] as? Double ?? Double(r["duration"] as? Int ?? 0)
                i.thumbnail = (r["thumbnail"] as? String).flatMap(URL.init(string:))
                i.isPlaylist = r["is_playlist"] as? Bool ?? false
                i.count = r["count"] as? Int ?? 0
                i.maxHeight = r["max_height"] as? Int ?? 0
                self.info = i
                self.lookupText = ""
            } else {
                self.lookupText = Self.friendly(r["error"] as? String ?? "Could not read this link")
            }
        }
    }

    func playlistSettingChanged() { scheduleLookup() }

    // MARK: download

    var canStart: Bool { !busy && url.trimmingCharacters(in: .whitespaces).hasPrefix("http") }

    func start() {
        guard canStart else { return }
        Task { await run() }
    }

    func cancel() {
        cancelRequested = true
        Engine.shared.setCancelled(true)
        headline = "Cancelling…"
    }

    /// The whole job: download (Python), then join / tag / move (here). Returns the saved files.
    @discardableResult
    func run() async -> [URL] {
        busy = true
        cancelRequested = false
        Engine.shared.setCancelled(false)
        finishedMessage = nil
        errorMessage = nil
        headline = "Starting…"
        position = ""
        detail = ""
        progress = nil
        UIApplication.shared.isIdleTimerDisabled = true
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "download") { [weak self] in
            self?.endBackgroundTask()
        }
        defer {
            busy = false
            UIApplication.shared.isIdleTimerDisabled = false
            endBackgroundTask()
            filesChanged += 1
        }

        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("job-\(UUID().uuidString)")
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        let link = url.trimmingCharacters(in: .whitespacesAndNewlines)
        addLog("Download: \(link)")
        var req: [String: Any] = [
            "url": link, "mode": mode, "workdir": work.path, "playlist": playlist,
            "small_audio": smallAudio, "embed_meta": embedMeta,
        ]
        if mode == "video", videoQuality > 0 { req["max_height"] = videoQuality }
        let r = await Engine.shared.call("download", req)
        if cancelRequested || r["cancelled"] as? Bool == true { return finish(cancelled: true) }
        guard r["ok"] as? Bool == true, let items = r["items"] as? [[String: Any]], !items.isEmpty else {
            return finish(error: Self.friendly(r["error"] as? String ?? "The download failed"))
        }
        let failed = r["failed"] as? Int ?? 0
        let listTitle = Self.safeName((r["playlist_title"] as? String) ?? "")
        let isList = items.count > 1 || !listTitle.isEmpty

        // 1. every item into a normal file: video + audio joined, audio rewritten as plain .m4a
        var finals: [(url: URL, item: [String: Any])] = []
        for (n, item) in items.enumerated() {
            if cancelRequested { return finish(cancelled: true) }
            let title = item["title"] as? String ?? "Download"
            headline = title
            position = items.count > 1 ? "\(n + 1) of \(items.count)" : ""
            detail = mode == "video" ? "Putting picture and sound together…" : "Finishing…"
            progress = nil
            let ext = mode == "video" ? "mp4" : "m4a"
            let out = work.appendingPathComponent("done-\(n)").appendingPathComponent("\(Self.safeName(title)).\(ext)")
            try? fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                if mode == "video", let v = item["video"] as? String {
                    try await MediaJoin.merge(video: URL(fileURLWithPath: v),
                                              audio: (item["audio"] as? String).map { URL(fileURLWithPath: $0) }, to: out)
                } else if let a = item["audio"] as? String {
                    try await MediaJoin.remuxAudio(URL(fileURLWithPath: a), to: out)
                } else {
                    continue
                }
            } catch {
                addLog("\(title): \(error.localizedDescription)", "err")
                continue
            }
            if embedMeta {
                await tag(out, title: title, artist: item["uploader"] as? String, album: isList ? listTitle : nil,
                          track: isList ? n + 1 : nil, tracks: items.count, thumb: item["thumb"] as? String)
            }
            finals.append((out, item))
        }
        guard !finals.isEmpty else { return finish(error: "The downloaded files could not be read") }

        // 2. join, then move into Documents
        var saved: [URL] = []
        let docs = Self.documents
        let folderName = listTitle.isEmpty ? "Playlist" : listTitle
        if join && playlist && finals.count > 1 {
            if cancelRequested { return finish(cancelled: true) }
            headline = folderName
            position = ""
            detail = "Joining \(finals.count) files into one…"
            progress = nil
            let ext = mode == "video" ? "mp4" : "m4a"
            let joined = Self.unique(docs.appendingPathComponent("\(folderName).\(ext)"))
            do {
                if mode == "video" {
                    try await MediaJoin.concatVideo(finals.map { $0.url }, to: joined)
                } else {
                    try await MediaJoin.concatAudio(finals.map { $0.url }, to: joined)
                }
                if embedMeta {
                    let first = finals[0].item
                    await tag(joined, title: folderName, artist: first["uploader"] as? String, album: folderName,
                              track: nil, tracks: 0, thumb: first["thumb"] as? String)
                }
                saved.append(joined)
                addLog("Joined \(finals.count) files into \(joined.lastPathComponent)", "ok")
            } catch {
                addLog("Joining failed: \(error.localizedDescription). The single files are kept.", "err")
                saved += moveAll(finals.map { $0.url }, into: docs.appendingPathComponent(folderName, isDirectory: true))
            }
            if keepParts && saved.count == 1 {
                _ = moveAll(finals.map { $0.url }, into: docs.appendingPathComponent(folderName, isDirectory: true))
            }
        } else if isList {
            saved += moveAll(finals.map { $0.url }, into: docs.appendingPathComponent(folderName, isDirectory: true))
        } else {
            saved += moveAll(finals.map { $0.url }, into: docs)
        }

        if saveToPhotos && mode == "video" {
            await addToPhotos(saved)
        }
        var msg = saved.count == 1 ? "Saved \(saved[0].lastPathComponent)" : "Saved \(saved.count) files"
        if failed > 0 { msg += " · \(failed) could not be downloaded" }
        finish(message: msg)
        return saved
    }

    @discardableResult
    private func finish(message: String? = nil, error: String? = nil, cancelled: Bool = false) -> [URL] {
        progress = cancelled || error != nil ? nil : 1
        position = ""
        if cancelled {
            headline = "Cancelled"
            detail = ""
            addLog("Cancelled", "warn")
        } else if let error {
            headline = "Download failed"
            detail = ""
            errorMessage = error
            addLog(error, "err")
        } else {
            headline = "Done"
            detail = message ?? ""
            finishedMessage = message
            addLog(message ?? "Done", "ok")
        }
        return []
    }

    private func endBackgroundTask() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private func tag(_ file: URL, title: String, artist: String?, album: String?, track: Int?, tracks: Int,
                     thumb: String?) async {
        var args: [String: Any] = ["path": file.path, "title": title]
        if let artist, !artist.isEmpty { args["artist"] = artist }
        if let album, !album.isEmpty { args["album"] = album }
        if let track { args["track"] = track; args["tracks"] = tracks }
        if let thumb, !thumb.isEmpty { args["thumb"] = thumb }
        let r = await Engine.shared.call("tag", args)
        if r["ok"] as? Bool != true {
            addLog("Could not add title and cover: \(r["error"] as? String ?? "")", "warn")
        }
    }

    private func moveAll(_ files: [URL], into folder: URL) -> [URL] {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var out: [URL] = []
        for f in files {
            let dest = Self.unique(folder.appendingPathComponent(f.lastPathComponent))
            do {
                try fm.moveItem(at: f, to: dest)
                out.append(dest)
            } catch {
                addLog("Could not save \(f.lastPathComponent): \(error.localizedDescription)", "err")
            }
        }
        return out
    }

    private func addToPhotos(_ files: [URL]) async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            addLog("Photos access was not allowed, so the video is only in Files", "warn")
            return
        }
        for f in files where f.pathExtension.lowercased() == "mp4" {
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: f)
                }
                addLog("Added \(f.lastPathComponent) to Photos", "ok")
            } catch {
                addLog("Could not add to Photos: \(error.localizedDescription)", "warn")
            }
        }
    }

    // MARK: helpers

    static func safeName(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        var name = s.components(separatedBy: bad).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.count > 120 { name = String(name.prefix(120)).trimmingCharacters(in: .whitespaces) }
        return name
    }

    static func unique(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        let dir = url.deletingLastPathComponent()
        var i = 2
        while true {
            let candidate = dir.appendingPathComponent(ext.isEmpty ? "\(base) (\(i))" : "\(base) (\(i)).\(ext)")
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            i += 1
        }
    }

    static func friendly(_ error: String) -> String {
        let e = error.lowercased()
        if e.contains("sign in to confirm") || e.contains("not a bot") {
            return "YouTube is asking this network to prove it isn't a bot. Try again later or on another network (Wi-Fi / mobile data)."
        }
        if e.contains("private video") { return "This video is private." }
        if e.contains("unsupported url") { return "This link isn't supported." }
        if e.contains("is not a valid url") { return "That doesn't look like a link." }
        if e.contains("timed out") || e.contains("network is unreachable") || e.contains("offline") {
            return "No connection to YouTube. Check your internet and try again."
        }
        if let line = error.split(separator: "\n").first { return String(line) }
        return error
    }
}
