import Foundation
import Security

// The built-in YouTube: browsing, search, Shorts, the account sign-in and the stream links.
// It talks to YouTube the way its own apps do (the "InnerTube" endpoints under https://www.youtube.com/youtubei/v1/),
// the same as the Windows app (yt_tube.py). It is not an official API, so every client name, version and user agent
// sits in one place below: if YouTube changes something, this is the one place to fix.

struct YTError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct YTClient {
    let name: String
    let version: String
    let id: Int
    let ua: String
    var extra: [String: String] = [:]

    static let web = YTClient(name: "WEB", version: "2.20260101.00.00", id: 1,
        ua: "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
    static let visionOS = YTClient(name: "VISIONOS", version: "0.1", id: 101,
        ua: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
        extra: ["deviceMake": "Apple", "deviceModel": "RealityDevice14,1", "osName": "visionOS", "osVersion": "1.3.21O771"])
    static let ios = YTClient(name: "IOS", version: "20.10.4", id: 5,
        ua: "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
        extra: ["deviceMake": "Apple", "deviceModel": "iPhone16,2", "osName": "iPhone", "osVersion": "18.3.2.22D82"])
    // the TV app: takes the token of the code sign-in
    static let tv = YTClient(name: "TVHTML5", version: "7.20260101.00.00", id: 7,
        ua: "Mozilla/5.0 (ChromiumStylePlatform) Cobalt/Version")
}

struct Video: Identifiable, Hashable {
    let id: String
    var title: String
    var channel = ""
    var channelId = ""
    var length = ""
    var views = ""
    var published = ""
    var live = false
    var short = false
    var avatar = ""        // the channel's picture, when YouTube sends one

    init(id: String, title: String) {
        self.id = id
        self.title = title.isEmpty ? id : title
    }

    var url: String { short ? "https://www.youtube.com/shorts/\(id)" : "https://www.youtube.com/watch?v=\(id)" }
    var thumb: URL? { URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg") }
    var meta: String { [views, published].filter { !$0.isEmpty }.joined(separator: " · ") }
    /// "channel · views · date", the line under a card's title
    var byline: String { [channel, views, published].filter { !$0.isEmpty }.joined(separator: " · ") }
    var avatarURL: URL? { avatar.isEmpty ? nil : URL(string: avatar) }
    var isShort: Bool { short || length == "SHORT" }
}

/// One part of a feed; `more` fetches the next part with the `next` token.
struct Page {
    var videos: [Video] = []
    var next = ""
    var more: ((String) async throws -> Page)? = nil
}

struct Streams {
    var id = ""
    var title = ""
    var author = ""
    var channelId = ""
    var description = ""
    var views = ""
    var seconds = 0
    var live = false
    var hls: URL?          // YouTube's HLS list: every quality, what AVPlayer plays natively
    var muxed: URL?        // a direct link with picture and sound (360p), when there is no HLS list
    var ua = ""
}

/// what the watch page shows under the title (from the same answer as "up next")
struct WatchInfo {
    var avatar = ""
    var subs = ""
    var date = ""
    var likes = ""
}

struct SignInCode {
    let user: String
    let url: URL
    let device: String
    let interval: Int
    let expires: Date
}

// MARK: - reading YouTube's answers

func jget(_ o: Any?, _ path: Any...) -> Any? { jgetPath(o, path) }

func jgetPath(_ o: Any?, _ path: [Any]) -> Any? {
    var cur = o
    for k in path {
        if let key = k as? String, let d = cur as? [String: Any] {
            cur = d[key]
        } else if let i = k as? Int, let a = cur as? [Any], i >= 0, i < a.count {
            cur = a[i]
        } else {
            return nil
        }
    }
    return cur
}

/// YouTube text: {"simpleText": ...}, {"runs": [{"text": ...}]} or {"content": ...}
func ytText(_ o: Any?) -> String {
    if let s = o as? String { return s }
    guard let d = o as? [String: Any] else { return "" }
    for k in ["simpleText", "content"] {
        if let s = d[k] as? String, !s.isEmpty { return s }
    }
    if let runs = d["runs"] as? [Any] {
        return runs.compactMap { ($0 as? [String: Any])?["text"] as? String }.joined()
    }
    return ""
}

func findAll(_ o: Any?, _ key: String) -> [[String: Any]] {
    var out: [[String: Any]] = []
    findAll(o, key, &out, 0)
    return out
}

private func findAll(_ o: Any?, _ key: String, _ out: inout [[String: Any]], _ depth: Int) {
    if depth > 90 { return }
    if let d = o as? [String: Any] {
        for k in d.keys.sorted() {
            let v = d[k]
            if k == key, let vd = v as? [String: Any] { out.append(vd) }
            findAll(v, key, &out, depth + 1)
        }
    } else if let a = o as? [Any] {
        for x in a { findAll(x, key, &out, depth + 1) }
    }
}

private func isVideoId(_ s: String?) -> Bool {
    guard let s = s, s.count == 11 else { return false }
    return s.unicodeScalars.allSatisfy { c in
        (c.value >= 48 && c.value <= 57) || (c.value >= 65 && c.value <= 90) || (c.value >= 97 && c.value <= 122)
            || c == "_" || c == "-"
    }
}

/// the biggest picture of a thumbnails / sources list, as a full https link
func ytPic(_ list: Any?) -> String {
    guard let a = list as? [Any] else { return "" }
    for t in a.reversed() {
        if let u = (t as? [String: Any])?["url"] as? String, !u.isEmpty {
            return u.hasPrefix("//") ? "https:" + u : u
        }
    }
    return ""
}

/// the channel picture somewhere inside a video's renderer
func ytAvatar(_ o: Any?) -> String {
    for a in findAll(o, "avatarViewModel") {
        let u = ytPic(jget(a, "image", "sources"))
        if !u.isEmpty { return u }
    }
    for key in ["channelThumbnailWithLinkRenderer", "channelThumbnail"] {
        for a in findAll(o, key) {
            let u = ytPic(jget(a, "thumbnail", "thumbnails") ?? a["thumbnails"])
            if !u.isEmpty { return u }
        }
    }
    return ""
}

private func isDuration(_ s: String) -> Bool {
    s.range(of: #"^\d{1,2}(:\d{2}){1,2}$"#, options: .regularExpression) != nil
}

// MARK: - the engine

enum YT {
    static let shortsFilter = "EgIYAQ=="       // search filter: under 4 minutes
    static let liveFilter = "EgJAAQ=="
    static let channelVideos = "EgZ2aWRlb3PyBgQKAjoA"

    static let region: String = {
        if let r = Locale.current.region?.identifier, r.count == 2 { return r.uppercased() }
        return "US"
    }()

    private static let lock = NSLock()
    private static var _visitor = ""
    static var visitor: String {
        get { lock.lock(); defer { lock.unlock() }; return _visitor }
        set { lock.lock(); _visitor = newValue; lock.unlock() }
    }

    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()

    static func post(_ endpoint: String, _ c: YTClient, _ fields: [String: Any], token: String? = nil) async throws -> [String: Any] {
        var client: [String: Any] = ["clientName": c.name, "clientVersion": c.version, "hl": "en", "gl": region]
        for (k, v) in c.extra { client[k] = v }
        let vis = visitor
        if !vis.isEmpty && c.name != YTClient.tv.name { client["visitorData"] = vis }
        var body: [String: Any] = ["context": ["client": client]]
        for (k, v) in fields { body[k] = v }

        var rq = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false")!)
        rq.httpMethod = "POST"
        rq.httpBody = try JSONSerialization.data(withJSONObject: body)
        rq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        rq.setValue(c.ua, forHTTPHeaderField: "User-Agent")
        rq.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        rq.setValue(String(c.id), forHTTPHeaderField: "X-YouTube-Client-Name")
        rq.setValue(c.version, forHTTPHeaderField: "X-YouTube-Client-Version")
        rq.setValue("SOCS=CAI", forHTTPHeaderField: "Cookie")
        if let t = token {
            rq.setValue("Bearer " + t, forHTTPHeaderField: "Authorization")
        } else if !vis.isEmpty {
            rq.setValue(vis, forHTTPHeaderField: "X-Goog-Visitor-Id")
        }

        let data: Data
        let resp: URLResponse
        do {
            let got = try await session.data(for: rq)
            data = got.0
            resp = got.1
        } catch {
            if (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw YTError("YouTube did not answer (\(error.localizedDescription)).")
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 && token != nil { throw YTError("Your YouTube sign-in ran out. Sign in again.") }
        if code == 429 { throw YTError("YouTube is limiting requests from this connection. Wait a minute.") }
        if code != 200 { throw YTError("YouTube did not answer (HTTP \(code)).") }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw YTError("YouTube sent an answer YT Grab could not read.")
        }
        if let v = jget(root, "responseContext", "visitorData") as? String, !v.isEmpty { visitor = v }
        return root
    }

    // MARK: videos out of an answer

    private static func fromRenderer(_ r: [String: Any]) -> Video? {
        guard let vid = r["videoId"] as? String, isVideoId(vid) else { return nil }
        var v = Video(id: vid, title: ytText(r["title"]))
        v.channel = [ytText(r["ownerText"]), ytText(r["longBylineText"]), ytText(r["shortBylineText"])].first(where: { !$0.isEmpty }) ?? ""
        v.length = ytText(r["lengthText"])
        let short = ytText(r["shortViewCountText"])
        v.views = short.isEmpty ? ytText(r["viewCountText"]) : short
        v.published = ytText(r["publishedTimeText"])
        let runs = ((jget(r, "ownerText", "runs") as? [Any]) ?? []) + ((jget(r, "longBylineText", "runs") as? [Any]) ?? [])
        for run in runs {
            if let bid = jget(run, "navigationEndpoint", "browseEndpoint", "browseId") as? String, bid.hasPrefix("UC") {
                v.channelId = bid
                break
            }
        }
        for b in (r["badges"] as? [Any]) ?? [] {
            if (jget(b, "metadataBadgeRenderer", "style") as? String) == "BADGE_STYLE_TYPE_LIVE_NOW" { v.live = true }
        }
        if v.views.lowercased().contains("watching") { v.live = true }
        v.avatar = ytAvatar(r)
        return v
    }

    private static func fromLockup(_ l: [String: Any]) -> Video? {
        guard (l["contentType"] as? String) == "LOCKUP_CONTENT_TYPE_VIDEO",
              let vid = l["contentId"] as? String, isVideoId(vid) else { return nil }
        let meta = (jget(l, "metadata", "lockupMetadataViewModel") as? [String: Any]) ?? [:]
        var v = Video(id: vid, title: ytText(meta["title"]))
        var rows = (jget(meta, "metadata", "contentMetadataViewModel", "metadataRows") as? [Any]) ?? []
        if rows.count == 1 {
            let parts = (jget(rows[0], "metadataParts") as? [Any]) ?? []
            let first = ytText(jget(parts.first, "text")).lowercased()
            if ["view", "watching", "ago"].contains(where: { first.contains($0) }) {
                rows.insert([String: Any](), at: 0)   // a channel's own page: only views and date
            } else {                                   // one row: channel · views · date
                let a: [String: Any] = ["metadataParts": Array(parts.prefix(1))]
                let b: [String: Any] = ["metadataParts": Array(parts.dropFirst())]
                rows = [a, b]
            }
        }
        for (i, row) in rows.prefix(2).enumerated() {
            let parts = (jget(row, "metadataParts") as? [Any]) ?? []
            if i == 0, let p = parts.first {
                v.channel = ytText(jget(p, "text"))
            } else if i == 1 {
                if let p = parts.first { v.views = ytText(jget(p, "text")) }
                if parts.count > 1 { v.published = ytText(jget(parts[1], "text")) }
            }
        }
        if v.views.lowercased().contains("watching") { v.live = true }
        for badge in findAll(l["contentImage"], "thumbnailBadgeViewModel") {
            let t = (badge["text"] as? String) ?? "", st = (badge["badgeStyle"] as? String) ?? ""
            if st.contains("LIVE") || t.uppercased() == "LIVE" {
                v.live = true
            } else if v.length.isEmpty && isDuration(t) {
                v.length = t
            }
        }
        for ep in findAll(meta["metadata"], "browseEndpoint") + findAll(meta["image"], "browseEndpoint") {
            if let b = ep["browseId"] as? String, b.hasPrefix("UC") { v.channelId = b; break }
        }
        v.avatar = ytAvatar(meta["image"])
        return v
    }

    /// the TV app's tiles (signed-in feeds)
    private static func fromTile(_ t: [String: Any]) -> Video? {
        let typ = (t["contentType"] as? String) ?? ""
        let short = typ == "TILE_CONTENT_TYPE_SHORTS"
        if !typ.isEmpty && typ != "TILE_CONTENT_TYPE_VIDEO" && !short { return nil }
        guard let vid = t["contentId"] as? String, isVideoId(vid) else { return nil }
        let meta = (jget(t, "metadata", "tileMetadataRenderer") as? [String: Any]) ?? [:]
        var v = Video(id: vid, title: ytText(meta["title"]))
        for (i, line) in ((meta["lines"] as? [Any]) ?? []).prefix(2).enumerated() {
            let items = (jget(line, "lineRenderer", "items") as? [Any]) ?? []
            let parts = items.map { ytText(jget($0, "lineItemRenderer", "text")) }.filter { !$0.isEmpty && $0 != "\u{2022}" }
            guard let first = parts.first else { continue }
            if i == 0 {
                v.channel = first
            } else {
                v.views = first
                if parts.count > 1 { v.published = parts[parts.count - 1] }
            }
        }
        for ov in (jget(t, "header", "tileHeaderRenderer", "thumbnailOverlays") as? [Any]) ?? [] {
            guard let st = jget(ov, "thumbnailOverlayTimeStatusRenderer") as? [String: Any] else { continue }
            if (st["style"] as? String) == "LIVE" {
                v.live = true
            } else if v.length.isEmpty {
                v.length = ytText(st["text"])
            }
        }
        for ep in findAll(t, "browseEndpoint") {
            if let b = ep["browseId"] as? String, b.hasPrefix("UC") { v.channelId = b; break }
        }
        if v.views.lowercased().contains("watching") { v.live = true }
        v.short = short
        return v
    }

    private static func fromReel(_ r: [String: Any]) -> Video? {
        guard let vid = r["videoId"] as? String, isVideoId(vid) else { return nil }
        var v = Video(id: vid, title: ytText(r["headline"]))
        v.views = ytText(r["viewCountText"])
        v.short = true
        return v
    }

    private static func fromShortsLockup(_ l: [String: Any]) -> Video? {
        var vid = (jget(l, "onTap", "innertubeCommand", "reelWatchEndpoint", "videoId") as? String) ?? ""
        if !isVideoId(vid), let e = l["entityId"] as? String, e.count >= 11 { vid = String(e.suffix(11)) }
        guard isVideoId(vid) else { return nil }
        var v = Video(id: vid, title: ytText(jget(l, "overlayMetadata", "primaryText")))
        v.views = ytText(jget(l, "overlayMetadata", "secondaryText"))
        v.short = true
        return v
    }

    private static let makers: [String: ([String: Any]) -> Video?] = [
        "videoRenderer": fromRenderer, "compactVideoRenderer": fromRenderer, "gridVideoRenderer": fromRenderer,
        "lockupViewModel": fromLockup, "tileRenderer": fromTile, "reelItemRenderer": fromReel,
        "shortsLockupViewModel": fromShortsLockup,
    ]
    // a playlist / channel / mix tile: nothing to play directly, and nothing inside to look at
    private static let skipIfNone: Set<String> = ["tileRenderer", "reelItemRenderer", "shortsLockupViewModel", "lockupViewModel"]

    static func collect(_ o: Any?, _ res: inout [Video], _ seen: inout Set<String>, _ depth: Int = 0) {
        if depth > 90 { return }
        if let d = o as? [String: Any] {
            for k in d.keys.sorted() {
                let val = d[k]
                if let mk = makers[k], let vd = val as? [String: Any] {
                    if let v = mk(vd) {
                        if seen.insert(v.id).inserted { res.append(v) }
                        continue
                    }
                    if skipIfNone.contains(k) { continue }
                }
                collect(val, &res, &seen, depth + 1)
            }
        } else if let a = o as? [Any] {
            for x in a { collect(x, &res, &seen, depth + 1) }
        }
    }

    /// the token for the next part of a feed: the "load more" item at the end of the list
    static func lastToken(_ root: [String: Any]) -> String {
        var tok = ""
        for item in findAll(root, "continuationItemRenderer") {
            if let t = jget(item, "continuationEndpoint", "continuationCommand", "token") as? String, !t.isEmpty { tok = t }
        }
        if !tok.isEmpty { return tok }
        for c in findAll(root, "continuationCommand") {
            if let t = c["token"] as? String, !t.isEmpty { tok = t }
        }
        if !tok.isEmpty { return tok }
        for key in ["nextContinuationData", "reloadContinuationData"] {
            for c in findAll(root, key) {
                if let t = c["continuation"] as? String, !t.isEmpty { return t }
            }
        }
        return ""
    }

    static func page(_ root: [String: Any], skip: Set<String> = [], endpoint: String = "browse",
                     client: YTClient = .web, signed: Bool = false) -> Page {
        var vids: [Video] = []
        var seen = skip
        collect(root, &vids, &seen)
        let next = lastToken(root)
        if next.isEmpty { return Page(videos: vids) }
        return Page(videos: vids, next: next, more: { tok in
            var t: String? = nil
            if signed { t = try await Account.shared.token() }
            let r = try await YT.post(endpoint, client, ["continuation": tok], token: t)
            return YT.page(r, endpoint: endpoint, client: client, signed: signed)
        })
    }

    /// the next part of a feed (nil when there is no more)
    static func more(_ p: Page) async throws -> Page? {
        guard !p.next.isEmpty, let m = p.more else { return nil }
        return try await m(p.next)
    }

    private static func shortLength(_ d: String) -> Bool {
        let parts = d.split(separator: ":")
        guard parts.count == 2, let m = Int(parts[0]), let s = Int(parts[1]) else { return false }
        return m * 60 + s <= 180
    }

    // MARK: feeds

    static func search(_ query: String, filter: String = "") async throws -> Page {
        var f: [String: Any] = ["query": query]
        if !filter.isEmpty { f["params"] = filter }
        return page(try await post("search", .web, f), endpoint: "search")
    }

    /// what YouTube shows everyone; signed out this is often thin, then what is trending
    static func home() async throws -> Page {
        if let root = try? await post("browse", .web, ["browseId": "FEwhat_to_watch"]) {
            let p = page(root)
            if p.videos.count >= 8 && !p.next.isEmpty { return p }
        }
        return try await search("trending now")
    }

    private static func browseSignedIn(_ id: String) async throws -> Page {
        guard let tok = try await Account.shared.token() else { throw YTError("Sign in first.") }
        return page(try await post("browse", .tv, ["browseId": id], token: tok), client: .tv, signed: true)
    }

    static func forYou() async throws -> Page { try await browseSignedIn("FEwhat_to_watch") }
    static func subscriptions() async throws -> Page { try await browseSignedIn("FEsubscriptions") }
    static func history() async throws -> Page { try await browseSignedIn("FEhistory") }

    /// signed in: the Shorts of your own feed first, then YouTube's #shorts search
    static func shorts() async throws -> Page {
        if Account.shared.signedIn, let mine = try? await forYou() {
            var own = mine.videos.filter { $0.short || shortLength($0.length) }
            if let rest = try? await search("#shorts", filter: shortsFilter) {
                var seen = Set(own.map(\.id))
                for v in rest.videos where seen.insert(v.id).inserted { own.append(v) }
                for i in own.indices { own[i].short = true }
                return Page(videos: own, next: rest.next, more: rest.more.map(markShorts))
            }
        }
        var p = try await search("#shorts", filter: shortsFilter)
        for i in p.videos.indices { p.videos[i].short = true }
        p.more = p.more.map(markShorts)
        return p
    }

    private static func markShorts(_ more: @escaping (String) async throws -> Page) -> (String) async throws -> Page {
        return { tok in
            var p = try await more(tok)
            for i in p.videos.indices { p.videos[i].short = true }
            p.more = p.more.map(YT.markShorts)
            return p
        }
    }

    static func channel(_ id: String) async throws -> Page {
        page(try await post("browse", .web, ["browseId": id, "params": channelVideos]))
    }

    /// "up next" for a video (the column next to the player on the website)
    static func related(_ id: String) async throws -> [Video] {
        try await watchNext(id).videos
    }

    /// "up next" plus the channel picture, subscribers, date and likes of the video
    static func watchNext(_ id: String) async throws -> (videos: [Video], info: WatchInfo) {
        let root = try await post("next", .web, ["videoId": id])
        let col = jget(root, "contents", "twoColumnWatchNextResults", "secondaryResults", "secondaryResults")
        var vids: [Video] = []
        var seen: Set<String> = [id]
        collect(col ?? root, &vids, &seen)
        var info = WatchInfo()
        if let own = findAll(root, "videoOwnerRenderer").first {
            info.avatar = ytPic(jget(own, "thumbnail", "thumbnails"))
            info.subs = ytText(own["subscriberCountText"])
        }
        info.date = ytText(findAll(root, "relativeDateText").first)
        if info.date.isEmpty { info.date = ytText(findAll(root, "dateText").first) }
        for b in findAll(root, "likeButtonViewModel") {
            if let t = jget(b, "toggleButtonViewModel", "toggleButtonViewModel", "defaultButtonViewModel",
                            "buttonViewModel", "title") as? String, !t.isEmpty {
                info.likes = t
                break
            }
        }
        return (vids, info)
    }

    /// what YouTube suggests for a few typed letters
    static func suggest(_ q: String) async -> [String] {
        guard let qq = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://suggestqueries.google.com/complete/search?client=firefox&ds=yt&hl=en&gl=\(region)&q=\(qq)")
        else { return [] }
        var rq = URLRequest(url: url)
        rq.timeoutInterval = 6
        rq.setValue(YTClient.web.ua, forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await session.data(for: rq),
              let top = (try? JSONSerialization.jsonObject(with: data)) as? [Any],
              top.count > 1, let list = top[1] as? [Any] else { return [] }
        return list.prefix(8).compactMap { $0 as? String }
    }

    // MARK: streams

    /// the stream links of a video: the HLS list (all qualities) or a direct link
    static func streams(_ id: String) async throws -> Streams {
        if visitor.isEmpty { _ = try? await post("visitor_id", .web, [:]) }
        var why: String?
        for c in [YTClient.visionOS, YTClient.ios] {
            let root: [String: Any]
            do {
                root = try await post("player", c, [
                    "videoId": id, "contentCheckOk": true, "racyCheckOk": true,
                    "playbackContext": ["contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"]],
                ])
            } catch let e as YTError {
                why = e.message
                continue
            }
            let status = (jget(root, "playabilityStatus", "status") as? String) ?? ""
            if !status.isEmpty && status != "OK" {
                let reason = (jget(root, "playabilityStatus", "reason") as? String) ?? ""
                let sub = ytText(jget(root, "playabilityStatus", "errorScreen", "playerErrorMessageRenderer", "subreason"))
                why = !reason.isEmpty ? reason : (!sub.isEmpty ? sub : "YouTube says: \(status)")
                continue
            }
            let det = (root["videoDetails"] as? [String: Any]) ?? [:]
            let sd = (root["streamingData"] as? [String: Any]) ?? [:]
            var s = Streams()
            s.id = id
            s.ua = c.ua
            s.title = (det["title"] as? String) ?? ""
            s.author = (det["author"] as? String) ?? ""
            s.channelId = (det["channelId"] as? String) ?? ""
            s.seconds = Int((det["lengthSeconds"] as? String) ?? "") ?? 0
            s.live = (det["isLive"] as? Bool) ?? false
            s.description = (det["shortDescription"] as? String) ?? ""
            if let vc = det["viewCount"] as? String, let n = Int(vc) {
                let f = NumberFormatter()
                f.numberStyle = .decimal
                s.views = (f.string(from: NSNumber(value: n)) ?? vc) + " views"
            }
            if let h = sd["hlsManifestUrl"] as? String { s.hls = URL(string: h) }
            var best = 0
            for f in (sd["formats"] as? [Any]) ?? [] {
                guard let d = f as? [String: Any], let u = d["url"] as? String,
                      ((d["mimeType"] as? String) ?? "").hasPrefix("video/mp4") else { continue }
                let h = (d["height"] as? Int) ?? 0
                if h >= best { best = h; s.muxed = URL(string: u) }
            }
            if s.hls == nil && s.muxed == nil {
                why = "YouTube gave no playable stream for this video."
                continue
            }
            return s
        }
        throw YTError(why ?? "This video cannot be played.")
    }
}

// MARK: - the account (TV-style code sign-in: you type a code on Google's page, YT Grab never sees your password)

actor Account {
    static let shared = Account()

    private static let clientId = "861556708454-d6dlm3lh05idd8npek18k6be8ba3oc68.apps.googleusercontent.com"
    private static let clientSecret = "SboVhoG9s0rNafixCSGGKXAT"
    private static let scope = "http://gdata.youtube.com https://www.googleapis.com/auth/youtube-paid-content"
    private static let codeURL = URL(string: "https://www.youtube.com/o/oauth2/device/code")!
    private static let tokenURL = URL(string: "https://www.youtube.com/o/oauth2/token")!

    private var access = ""
    private var until = Date.distantPast

    nonisolated var signedIn: Bool { !(TokenStore.load() ?? "").isEmpty }

    func signOut() {
        TokenStore.delete()
        access = ""
    }

    /// a valid access token (renewed when it is about to run out); nil when nobody is signed in
    func token() async throws -> String? {
        guard let refresh = TokenStore.load(), !refresh.isEmpty else { return nil }
        if !access.isEmpty && Date() < until.addingTimeInterval(-60) { return access }
        let a = try await Account.postJSON(Account.tokenURL, [
            "client_id": Account.clientId, "client_secret": Account.clientSecret,
            "grant_type": "refresh_token", "refresh_token": refresh,
        ])
        let err = (a["error"] as? String) ?? ""
        if err == "invalid_grant" {
            signOut()
            throw YTError("Your YouTube sign-in is no longer valid. Sign in again.")
        }
        if !err.isEmpty { throw YTError("YouTube would not renew the sign-in (\(err)).") }
        guard let tok = a["access_token"] as? String, !tok.isEmpty else { throw YTError("YouTube sent no sign-in token.") }
        access = tok
        until = Date().addingTimeInterval(TimeInterval(max(60, (a["expires_in"] as? Int) ?? 0)))
        return tok
    }

    func start() async throws -> SignInCode {
        let a = try await Account.postJSON(Account.codeURL, [
            "client_id": Account.clientId, "scope": Account.scope,
            "device_id": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(), "model_name": "ytlr::",
        ])
        guard let user = a["user_code"] as? String, let device = a["device_code"] as? String else {
            throw YTError("YouTube did not give a sign-in code.")
        }
        let url = URL(string: (a["verification_url"] as? String) ?? "") ?? URL(string: "https://www.youtube.com/activate")!
        return SignInCode(user: user, url: url, device: device,
                          interval: max(3, min(30, (a["interval"] as? Int) ?? 5)),
                          expires: Date().addingTimeInterval(TimeInterval(max(60, (a["expires_in"] as? Int) ?? 300))))
    }

    /// one check: true once the code was typed in and allowed
    func poll(_ code: SignInCode) async throws -> Bool {
        if Date() > code.expires { throw YTError("The code ran out. Start the sign-in again.") }
        let a = try await Account.postJSON(Account.tokenURL, [
            "client_id": Account.clientId, "client_secret": Account.clientSecret, "code": code.device,
            "grant_type": "http://oauth.net/grant_type/device/1.0",
        ])
        let err = (a["error"] as? String) ?? ""
        if err == "authorization_pending" || err == "slow_down" { return false }
        if err == "access_denied" { throw YTError("The sign-in was cancelled on the YouTube page.") }
        if err == "expired_token" { throw YTError("The code ran out. Start the sign-in again.") }
        if !err.isEmpty { throw YTError("YouTube refused the sign-in (\(err)).") }
        guard let refresh = a["refresh_token"] as? String, !refresh.isEmpty else { return false }
        TokenStore.save(refresh)
        access = (a["access_token"] as? String) ?? ""
        until = Date().addingTimeInterval(TimeInterval(max(60, (a["expires_in"] as? Int) ?? 0)))
        return true
    }

    private static func postJSON(_ url: URL, _ body: [String: Any]) async throws -> [String: Any] {
        var rq = URLRequest(url: url)
        rq.httpMethod = "POST"
        rq.httpBody = try JSONSerialization.data(withJSONObject: body)
        rq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        rq.setValue(YTClient.tv.ua, forHTTPHeaderField: "User-Agent")
        let data: Data
        do {
            data = try await YT.session.data(for: rq).0   // OAuth errors come as 400 with {"error": ...}
        } catch {
            if (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw YTError("YouTube did not answer (\(error.localizedDescription)).")
        }
        guard let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw YTError("YouTube sent an answer YT Grab could not read.")
        }
        return d
    }
}

/// Keeps the sign-in token (never a password) in the Keychain; sideloaded builds sometimes get no Keychain access,
/// then it goes to the app's own protected folder (not the Files folder).
enum TokenStore {
    private static let service = "com.ytgrab.youtube"
    private static let account = "refresh-token"
    private static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("youtube-account")
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func load() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
           let s = String(data: d, encoding: .utf8), !s.isEmpty {
            return s
        }
        if let d = try? Data(contentsOf: file), let s = String(data: d, encoding: .utf8), !s.isEmpty { return s }
        return nil
    }

    static func save(_ token: String) {
        delete()
        var q = query
        q[kSecValueData as String] = Data(token.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        if SecItemAdd(q as CFDictionary, nil) != errSecSuccess {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(token.utf8).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    static func delete() {
        SecItemDelete(query as CFDictionary)
        try? FileManager.default.removeItem(at: file)
    }
}
