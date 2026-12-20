import AVFoundation
import AVKit
import SwiftUI

// The YouTube tab: feeds and search, the player with "up next", a swipeable Shorts player and the sign-in.

// MARK: - hand-offs between screens

private struct SendToDownloadKey: EnvironmentKey {
    static let defaultValue: (String) -> Void = { _ in }
}

private struct OpenShortsKey: EnvironmentKey {
    static let defaultValue: (ShortsStart) -> Void = { _ in }
}

extension EnvironmentValues {
    /// puts a link into the Download tab and switches to it
    var sendToDownload: (String) -> Void {
        get { self[SendToDownloadKey.self] }
        set { self[SendToDownloadKey.self] = newValue }
    }

    var openShorts: (ShortsStart) -> Void {
        get { self[OpenShortsKey.self] }
        set { self[OpenShortsKey.self] = newValue }
    }
}

enum Route: Hashable {
    case watch(Video)
    case channel(id: String, name: String)
}

struct ShortsStart: Identifiable {
    let id = UUID()
    let videos: [Video]
    let index: Int
    let feed: FeedModel?
}

enum Feed: String, Identifiable {
    case home, foryou, subs, shorts, history, music, gaming, news, sports, podcasts, live

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "Home"
        case .foryou: return "For you"
        case .subs: return "Subscriptions"
        case .shorts: return "Shorts"
        case .history: return "History"
        case .music: return "Music"
        case .gaming: return "Gaming"
        case .news: return "News"
        case .sports: return "Sports"
        case .podcasts: return "Podcasts"
        case .live: return "Live"
        }
    }

    static func chips(signedIn: Bool) -> [Feed] {
        let topics: [Feed] = [.music, .gaming, .news, .sports, .podcasts, .live]
        return (signedIn ? [.foryou, .subs, .shorts, .history] : [.home, .shorts]) + topics
    }

    func load() async throws -> Page {
        switch self {
        case .home: return try await YT.home()
        case .foryou: return try await YT.forYou()
        case .subs: return try await YT.subscriptions()
        case .shorts: return try await YT.shorts()
        case .history: return try await YT.history()
        case .music: return try await YT.search("new music")
        case .gaming: return try await YT.search("gaming")
        case .news: return try await YT.search("news today")
        case .sports: return try await YT.search("sports highlights")
        case .podcasts: return try await YT.search("podcast full episode")
        case .live: return try await YT.search("live", filter: YT.liveFilter)
        }
    }
}

enum YTAudio {
    /// sound even with the silent switch on, and picture in picture
    static func activate() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }
}

// MARK: - a feed

@MainActor
final class FeedModel: ObservableObject {
    @Published private(set) var videos: [Video] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published private(set) var portrait = false
    private var page: Page?
    private var source: () async throws -> Page = { Page() }
    private var gen = 0

    init() {}

    init(portrait: Bool = false, source: @escaping () async throws -> Page) {
        self.portrait = portrait
        self.source = source
    }

    func show(portrait: Bool, source: @escaping () async throws -> Page) {
        self.portrait = portrait
        self.source = source
        Task { await reload() }
    }

    var hasMore: Bool { !(page?.next.isEmpty ?? true) }

    func reload() async {
        gen += 1
        let g = gen
        loading = true
        error = nil
        videos = []
        page = nil
        do {
            let p = try await source()
            guard g == gen else { return }
            page = p
            videos = keep(p.videos)
        } catch {
            guard g == gen else { return }
            if !(error is CancellationError) { self.error = error.localizedDescription }
        }
        loading = false
        // a thin first page (YouTube mixes in Shorts and shelves): fetch on until the screen is full
        var tries = 0
        while g == gen && videos.count < 16 && tries < 5 && hasMore {
            tries += 1
            await more()
        }
    }

    func appeared(_ v: Video) {
        guard let i = videos.firstIndex(where: { $0.id == v.id }), i >= videos.count - 4 else { return }
        Task { await more() }
    }

    func more() async {
        guard !loading, let p = page, !p.next.isEmpty else { return }
        let g = gen
        loading = true
        do {
            let n = try await YT.more(p)
            guard g == gen else { return }
            if let n = n {
                let seen = Set(videos.map(\.id))
                let new = keep(n.videos).filter { !seen.contains($0.id) }
                page = n
                videos += new
                if n.videos.isEmpty { page?.next = "" }
            } else {
                page?.next = ""
            }
        } catch {
            if g == gen && !(error is CancellationError) { page?.next = "" }
        }
        if g == gen { loading = false }
    }

    /// Shorts have their own tab: a normal grid shows only normal videos
    private func keep(_ v: [Video]) -> [Video] {
        portrait ? v : v.filter { !$0.isShort }
    }
}

// MARK: - the tab

struct YouTubeView: View {
    @StateObject private var feed = FeedModel()
    @State private var chip: Feed? = nil
    @State private var query = ""
    @State private var heading = "YouTube"
    @State private var suggestions: [String] = []
    @State private var path = NavigationPath()
    @State private var signedIn = Account.shared.signedIn
    @State private var showSignIn = false
    @State private var shorts: ShortsStart?
    @Environment(\.sendToDownload) private var sendToDownload

    var body: some View {
        NavigationStack(path: $path) {
            VideoGrid(feed: feed) { chipsBar }
                .navigationTitle(heading)
                .navigationBarTitleDisplayMode(.inline)
                .searchable(text: $query, prompt: "Search YouTube")
                .searchSuggestions {
                    ForEach(suggestions, id: \.self) { s in
                        Label(s, systemImage: "magnifyingglass").searchCompletion(s)
                    }
                }
                .onSubmit(of: .search) { runSearch(query) }
                .task(id: query) {
                    let q = query.trimmingCharacters(in: .whitespaces)
                    guard q.count >= 2, !q.hasPrefix("http") else { suggestions = []; return }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    if Task.isCancelled { return }
                    let s = await YT.suggest(q)
                    if !Task.isCancelled { suggestions = s }
                }
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) { accountButton }
                }
                .navigationDestination(for: Route.self) { r in
                    switch r {
                    case .watch(let v): WatchView(video: v)
                    case .channel(let id, let name): ChannelView(id: id, name: name)
                    }
                }
        }
        .environment(\.openShorts, { s in shorts = s })
        .sheet(isPresented: $showSignIn) {
            SignInSheet {
                signedIn = true
                select(.foryou)
            }
        }
        .fullScreenCover(item: $shorts) { s in
            ShortsView(start: s)
                .environment(\.sendToDownload, { url in
                    shorts = nil
                    sendToDownload(url)
                })
        }
        .onAppear {
            if chip == nil && feed.videos.isEmpty && !feed.loading { select(signedIn ? .foryou : .home) }
        }
    }

    private var chipsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Feed.chips(signedIn: signedIn)) { f in
                    Button { select(f) } label: {
                        Text(f.title)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .foregroundStyle(chip == f ? Color.white : Color.primary)
                            .background(Capsule().fill(chip == f ? Color.accentColor : Color.secondary.opacity(0.15)))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder private var accountButton: some View {
        if signedIn {
            Menu {
                Button(role: .destructive) {
                    Task {
                        await Account.shared.signOut()
                        signedIn = false
                        select(.home)
                    }
                } label: { Label("Sign out", systemImage: "rectangle.portrait.and.arrow.right") }
            } label: {
                Image(systemName: "person.crop.circle.fill").imageScale(.large)
            }
            .accessibilityLabel("Account")
        } else {
            Button { showSignIn = true } label: {
                Label("Sign in", systemImage: "person.crop.circle").labelStyle(.titleAndIcon)
            }
        }
    }

    private func select(_ f: Feed) {
        chip = f
        heading = f == .home || f == .foryou ? "YouTube" : f.title
        feed.show(portrait: f == .shorts) { try await f.load() }
    }

    private func runSearch(_ text: String) {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        if q.hasPrefix("http") && (q.contains("youtu") || q.contains("music.youtube")) {
            sendToDownload(q)   // a pasted link: that's for downloading
            return
        }
        chip = nil
        heading = q
        feed.show(portrait: false) { try await YT.search(q) }
    }
}

// MARK: - the grid

struct VideoGrid<Header: View>: View {
    @ObservedObject var feed: FeedModel
    let header: () -> Header
    @Environment(\.openShorts) private var openShorts

    init(feed: FeedModel, @ViewBuilder header: @escaping () -> Header) {
        _feed = ObservedObject(wrappedValue: feed)
        self.header = header
    }

    var body: some View {
        ScrollView {
          VStack(spacing: 10) {
            header()
            LazyVGrid(columns: [GridItem(.adaptive(minimum: feed.portrait ? 150 : 300), spacing: 14)], spacing: 20) {
                ForEach(feed.videos) { v in
                    cell(v).onAppear { feed.appeared(v) }
                }
            }
            .padding(.horizontal)
            footer.padding(.vertical, 24)
          }
        }
        .refreshable { await feed.reload() }
    }

    @ViewBuilder private func cell(_ v: Video) -> some View {
        if v.short || feed.portrait {
            Button {
                let list = feed.videos.filter { $0.short || feed.portrait }
                openShorts(ShortsStart(videos: list, index: list.firstIndex(of: v) ?? 0, feed: feed.portrait ? feed : nil))
            } label: { VideoCard(video: v, portrait: true) }
            .buttonStyle(.plain)
        } else {
            NavigationLink(value: Route.watch(v)) { VideoCard(video: v) }
                .buttonStyle(.plain)
        }
    }

    @ViewBuilder private var footer: some View {
        if feed.loading {
            ProgressView()
        } else if let e = feed.error {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(.secondary)
                Text(e).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Try again") { Task { await feed.reload() } }.buttonStyle(.bordered)
            }
            .padding(.horizontal, 32)
        } else if feed.videos.isEmpty {
            Text("Nothing found.").font(.footnote).foregroundStyle(.secondary)
        }
    }
}

struct Thumbnail: View {
    let video: Video
    var portrait = false

    var body: some View {
        Color.secondary.opacity(0.15)
            .aspectRatio(portrait ? 9.0 / 16.0 : 16.0 / 9.0, contentMode: .fit)
            .overlay {
                AsyncImage(url: video.thumb) { img in
                    img.resizable().scaledToFill()
                } placeholder: {
                    Color.clear
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(alignment: .bottomTrailing) {
                if video.live {
                    badge("LIVE", Color.red)
                } else if !video.length.isEmpty && !portrait {
                    badge(video.length, Color.black.opacity(0.75))
                }
            }
    }

    private func badge(_ text: String, _ bg: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(bg))
            .padding(6)
    }
}

struct VideoCard: View {
    let video: Video
    var portrait = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Thumbnail(video: video, portrait: portrait)
            Text(video.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            if !video.channel.isEmpty {
                Text(video.channel).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if !video.meta.isEmpty {
                Text(video.meta).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct ChannelView: View {
    let name: String
    @StateObject private var feed: FeedModel

    init(id: String, name: String) {
        self.name = name
        _feed = StateObject(wrappedValue: FeedModel { try await YT.channel(id) })
    }

    var body: some View {
        VideoGrid(feed: feed) { EmptyView() }
            .navigationTitle(name.isEmpty ? "Channel" : name)
            .navigationBarTitleDisplayMode(.inline)
            .task { if feed.videos.isEmpty { await feed.reload() } }
    }
}

// MARK: - the player

@MainActor
final class WatchModel: ObservableObject {
    static weak var active: WatchModel?

    @Published private(set) var video: Video
    @Published private(set) var streams: Streams?
    @Published private(set) var error: String?
    @Published private(set) var upNext: [Video] = []
    @Published private(set) var upNextNote = ""
    @Published var quality: Int { didSet { UserDefaults.standard.set(quality, forKey: "ytQuality"); applyQuality() } }
    @Published var autoplay: Bool { didSet { UserDefaults.standard.set(autoplay, forKey: "ytAutoplay") } }
    let player = AVPlayer()
    private var endObserver: NSObjectProtocol?

    init(video: Video) {
        self.video = video
        quality = UserDefaults.standard.integer(forKey: "ytQuality")
        autoplay = UserDefaults.standard.object(forKey: "ytAutoplay") as? Bool ?? true
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil,
                                                             queue: .main) { [weak self] n in
            let item = n.object as AnyObject?
            Task { @MainActor in self?.ended(item) }
        }
    }

    deinit {
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
    }

    func open(_ v: Video) {
        if WatchModel.active !== self { WatchModel.active?.player.pause() }
        WatchModel.active = self
        video = v
        streams = nil
        error = nil
        upNext = []
        upNextNote = "Loading…"
        player.replaceCurrentItem(with: nil)
        let id = v.id
        Task {
            do {
                let s = try await YT.streams(id)
                guard video.id == id else { return }
                streams = s
                guard let url = s.hls ?? s.muxed else { throw YTError("This video cannot be played.") }
                let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": s.ua]])
                let item = AVPlayerItem(asset: asset)
                player.replaceCurrentItem(with: item)
                applyQuality()
                YTAudio.activate()
                player.play()
            } catch {
                if video.id == id { self.error = error.localizedDescription }
            }
        }
        loadUpNext(id, tries: 2)
    }

    private func loadUpNext(_ id: String, tries: Int) {
        Task {
            do {
                let vids = try await YT.related(id)
                guard video.id == id else { return }
                upNext = vids.filter { !$0.isShort }
                upNextNote = upNext.isEmpty ? "Nothing to show." : ""
            } catch {
                guard video.id == id else { return }
                if tries > 1 {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    loadUpNext(id, tries: tries - 1)
                } else {
                    upNextNote = "Up next could not be loaded: \(error.localizedDescription)"
                }
            }
        }
    }

    /// the biggest picture AVPlayer may pick from the HLS list (0 = as good as the connection allows)
    private func applyQuality() {
        guard let item = player.currentItem else { return }
        let side = CGFloat(quality) * 16 / 9
        item.preferredMaximumResolution = quality > 0 ? CGSize(width: side, height: side) : .zero
    }

    private func ended(_ item: AnyObject?) {
        guard let item = item, item === player.currentItem, autoplay, let next = upNext.first else { return }
        open(next)
    }

    func pause() { player.pause() }
}

struct PlayerController: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let c = AVPlayerViewController()
        c.player = player
        c.allowsPictureInPicturePlayback = true
        c.canStartPictureInPictureAutomaticallyFromInline = true
        c.videoGravity = .resizeAspect
        return c
    }

    func updateUIViewController(_ c: AVPlayerViewController, context: Context) {
        if c.player !== player { c.player = player }
    }
}

struct WatchView: View {
    @StateObject private var vm: WatchModel
    @State private var moreText = false
    @State private var copied = false
    @Environment(\.sendToDownload) private var sendToDownload
    private let first: Video

    init(video: Video) {
        first = video
        _vm = StateObject(wrappedValue: WatchModel(video: video))
    }

    private let qualities = [0, 1080, 720, 480, 360]
    private func qualityName(_ q: Int) -> String { q == 0 ? "Auto" : "\(q)p" }

    var body: some View {
        VStack(spacing: 0) {
            PlayerController(player: vm.player)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .background(Color.black)
                .overlay {
                    if let e = vm.error {
                        VStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle").font(.title2)
                            Text(e).font(.footnote).multilineTextAlignment(.center)
                            Button("Try again") { vm.open(vm.video) }.buttonStyle(.bordered).tint(.white)
                        }
                        .foregroundStyle(.white)
                        .padding()
                    } else if vm.streams == nil {
                        ZStack {
                            AsyncImage(url: vm.video.thumb) { $0.resizable().scaledToFill() } placeholder: { Color.black }
                                .clipped()
                            ProgressView().tint(.white).controlSize(.large)
                        }
                    }
                }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    info
                    Divider()
                    HStack {
                        Text("Up next").font(.headline)
                        Spacer()
                        Toggle("Autoplay", isOn: $vm.autoplay).labelsHidden()
                        Text("Autoplay").font(.caption).foregroundStyle(.secondary)
                    }
                    if !vm.upNextNote.isEmpty {
                        Text(vm.upNextNote).font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(vm.upNext) { v in
                        Button { vm.open(v) } label: { UpNextRow(video: v) }.buttonStyle(.plain)
                    }
                }
                .padding()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if vm.streams == nil && vm.error == nil && vm.player.currentItem == nil { vm.open(first) } }
    }

    @ViewBuilder private var info: some View {
        let title = vm.streams?.title.isEmpty == false ? vm.streams!.title : vm.video.title
        Text(title).font(.headline)
        HStack(spacing: 8) {
            let channel = vm.streams?.author ?? vm.video.channel
            let cid = vm.streams?.channelId ?? vm.video.channelId
            if !cid.isEmpty {
                NavigationLink(value: Route.channel(id: cid, name: channel)) {
                    Label(channel.isEmpty ? "Channel" : channel, systemImage: "person.crop.circle")
                        .font(.subheadline.weight(.semibold))
                }
            } else if !channel.isEmpty {
                Text(channel).font(.subheadline.weight(.semibold))
            }
            Spacer()
            Text(vm.streams?.views ?? vm.video.views).font(.caption).foregroundStyle(.secondary)
        }
        HStack(spacing: 10) {
            Button { sendToDownload(vm.video.url) } label: {
                Label("Download", systemImage: "arrow.down.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            if let u = URL(string: vm.video.url) {
                ShareLink(item: u) { Image(systemName: "square.and.arrow.up") }.buttonStyle(.bordered)
            }
            Spacer()
            Menu {
                Picker("Quality", selection: $vm.quality) {
                    ForEach(qualities, id: \.self) { q in Text(qualityName(q)).tag(q) }
                }
            } label: {
                Label(qualityName(vm.quality), systemImage: "slider.horizontal.3")
                    .font(.subheadline)
            }
            .buttonStyle(.bordered)
        }
        if let d = vm.streams?.description, !d.isEmpty {
            Text(d)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(moreText ? nil : 3)
                .onTapGesture { withAnimation { moreText.toggle() } }
                .textSelection(.enabled)
        }
    }
}

struct UpNextRow: View {
    let video: Video

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Thumbnail(video: video).frame(width: 160)
            VStack(alignment: .leading, spacing: 4) {
                Text(video.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                if !video.channel.isEmpty { Text(video.channel).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                if !video.meta.isEmpty { Text(video.meta).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Shorts

final class PlayerLayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var fill = true

    func makeUIView(context: Context) -> PlayerLayerUIView {
        let v = PlayerLayerUIView()
        v.backgroundColor = .black
        v.playerLayer.player = player
        v.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        return v
    }

    func updateUIView(_ v: PlayerLayerUIView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
        v.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
    }
}

@MainActor
final class ShortsModel: ObservableObject {
    @Published private(set) var videos: [Video]
    @Published private(set) var index: Int
    @Published private(set) var ready = false
    @Published private(set) var error: String?
    @Published private(set) var paused = false
    @Published var muted: Bool { didSet { player.isMuted = muted; UserDefaults.standard.set(muted, forKey: "ytShortsMuted") } }
    let player = AVPlayer()
    private let feed: FeedModel?
    private var cache: [String: Streams] = [:]
    private var endObserver: NSObjectProtocol?
    private var readyObserver: NSKeyValueObservation?

    init(start: ShortsStart) {
        videos = start.videos
        index = min(max(0, start.index), max(0, start.videos.count - 1))
        feed = start.feed
        muted = UserDefaults.standard.bool(forKey: "ytShortsMuted")
        player.isMuted = muted
        player.actionAtItemEnd = .none
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil,
                                                             queue: .main) { [weak self] n in
            let item = n.object as AnyObject?
            Task { @MainActor in self?.ended(item) }
        }
    }

    deinit {
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
    }

    var current: Video? { videos.indices.contains(index) ? videos[index] : nil }

    func start() {
        WatchModel.active?.pause()
        YTAudio.activate()
        play()
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    func go(_ step: Int) {
        let n = index + step
        guard videos.indices.contains(n) else { return }
        index = n
        play()
    }

    func toggle() {
        if player.timeControlStatus == .paused {
            player.play()
            paused = false
        } else {
            player.pause()
            paused = true
        }
    }

    private func play() {
        guard let v = current else { return }
        ready = false
        error = nil
        paused = false
        player.replaceCurrentItem(with: nil)
        let id = v.id
        Task {
            do {
                let s = try await streams(id)
                guard current?.id == id else { return }
                guard let url = s.hls ?? s.muxed else { throw YTError("This Short cannot be played.") }
                let item = AVPlayerItem(asset: AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": s.ua]]))
                readyObserver = item.observe(\.status) { [weak self] it, _ in
                    let ok = it.status == .readyToPlay
                    Task { @MainActor in if ok { self?.ready = true } }
                }
                player.replaceCurrentItem(with: item)
                player.play()
            } catch {
                if current?.id == id { self.error = error.localizedDescription }
            }
        }
        prefetch()
    }

    private func streams(_ id: String) async throws -> Streams {
        if let s = cache[id] { return s }
        let s = try await YT.streams(id)
        cache[id] = s
        return s
    }

    /// the links of the next two Shorts ahead of time, and more Shorts when the list runs low
    private func prefetch() {
        for i in [index + 1, index + 2] where videos.indices.contains(i) {
            let id = videos[i].id
            if cache[id] == nil { Task { _ = try? await streams(id) } }
        }
        if let f = feed, index >= videos.count - 4, f.hasMore {
            Task {
                await f.more()
                let have = Set(videos.map(\.id))
                videos += f.videos.filter { !have.contains($0.id) }
            }
        }
    }

    private func ended(_ item: AnyObject?) {
        guard let item = item, item === player.currentItem else { return }
        player.seek(to: .zero)   // Shorts loop
        if !paused { player.play() }
    }
}

struct ShortsView: View {
    @StateObject private var vm: ShortsModel
    @State private var drag: CGFloat = 0
    @Environment(\.dismiss) private var dismiss
    @Environment(\.sendToDownload) private var sendToDownload

    init(start: ShortsStart) {
        _vm = StateObject(wrappedValue: ShortsModel(start: start))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                PlayerLayerView(player: vm.player, fill: geo.size.height > geo.size.width)
                if !vm.ready, let v = vm.current {
                    AsyncImage(url: v.thumb) { $0.resizable().scaledToFill() } placeholder: { Color.black }
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .overlay { if vm.error == nil { ProgressView().tint(.white).controlSize(.large) } }
                }
                if let e = vm.error {
                    Text(e).font(.footnote).foregroundStyle(.white).multilineTextAlignment(.center).padding(40)
                }
                if vm.paused {
                    Image(systemName: "play.fill").font(.system(size: 56)).foregroundStyle(Color.white.opacity(0.85))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .offset(y: drag)
            .contentShape(Rectangle())
            .onTapGesture { vm.toggle() }
            .gesture(
                DragGesture(minimumDistance: 15)
                    .onChanged { drag = $0.translation.height * 0.6 }
                    .onEnded { e in
                        let h = e.translation.height, p = e.predictedEndTranslation.height
                        if h < -70 || p < -300 { vm.go(1) } else if h > 70 || p > 300 { vm.go(-1) }
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { drag = 0 }
                    }
            )
            .overlay(alignment: .bottomLeading) { caption.padding(.trailing, 70) }
            .overlay(alignment: .bottomTrailing) { sideButtons }
            .overlay(alignment: .topLeading) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.title3.weight(.semibold)).foregroundStyle(.white)
                        .padding(12).background(Circle().fill(Color.black.opacity(0.35)))
                }
                .padding(.leading, 12)
                .accessibilityLabel("Close")
            }
        }
        .ignoresSafeArea(edges: .bottom)
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden()
        .onAppear { vm.start() }
        .onDisappear { vm.stop() }
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let v = vm.current {
                if !v.channel.isEmpty { Text(v.channel).font(.subheadline.weight(.semibold)) }
                Text(v.title).font(.subheadline).lineLimit(3)
                if !v.views.isEmpty { Text(v.views).font(.caption).opacity(0.8) }
            }
        }
        .foregroundStyle(.white)
        .shadow(radius: 4)
        .padding(.horizontal, 16)
        .padding(.bottom, 40)
    }

    private var sideButtons: some View {
        VStack(spacing: 22) {
            roundButton(vm.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", vm.muted ? "Sound on" : "Mute") {
                vm.muted.toggle()
            }
            if let v = vm.current {
                roundButton("arrow.down.circle.fill", "Download") { sendToDownload(v.url) }
                if let u = URL(string: v.url) {
                    ShareLink(item: u) {
                        Image(systemName: "square.and.arrow.up").font(.title2).foregroundStyle(.white)
                            .frame(width: 48, height: 48).background(Circle().fill(Color.black.opacity(0.35)))
                    }
                }
            }
            roundButton("chevron.up", "Previous") { vm.go(-1) }
            roundButton("chevron.down", "Next") { vm.go(1) }
        }
        .padding(.trailing, 12)
        .padding(.bottom, 40)
    }

    private func roundButton(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.title2).foregroundStyle(.white)
                .frame(width: 48, height: 48).background(Circle().fill(Color.black.opacity(0.35)))
        }
        .accessibilityLabel(label)
    }
}

// MARK: - sign-in

struct SignInSheet: View {
    let done: () -> Void

    init(done: @escaping () -> Void) { self.done = done }
    @Environment(\.dismiss) private var dismiss
    @State private var code: SignInCode?
    @State private var status = "Getting a code…"
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("1. Tap the button: it copies the code and opens Google's page.")
                    Text("2. Paste the code there.")
                    Text("3. Pick your Google account and allow it.")
                }
                .font(.subheadline)
                if let c = code {
                    Text(c.user)
                        .font(.system(size: 38, weight: .bold, design: .monospaced))
                        .frame(maxWidth: .infinity)
                        .textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = c.user
                        UIApplication.shared.open(c.url)
                    } label: {
                        Label("Copy the code and open the page", systemImage: "safari").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                } else if !failed {
                    ProgressView().frame(maxWidth: .infinity)
                }
                HStack(spacing: 8) {
                    if code != nil && !failed { ProgressView().controlSize(.small) }
                    Text(status).font(.footnote).foregroundStyle(failed ? Color.red : Color.secondary)
                }
                if failed {
                    Button("Try again") { attempt += 1 }.buttonStyle(.bordered)
                }
                Spacer()
                Text("YT Grab never sees your password: you sign in on Google's own page, and only a sign-in token is kept on this device. Sign out any time from the account button.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding()
            .navigationTitle("Sign in to YouTube")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .task(id: attempt) { await run() }
        }
    }

    private func run() async {
        failed = false
        code = nil
        status = "Getting a code…"
        do {
            let c = try await Account.shared.start()
            code = c
            status = "Waiting for you to enter the code…"
            while !Task.isCancelled {
                try await Task.sleep(nanoseconds: UInt64(c.interval) * 1_000_000_000)
                if try await Account.shared.poll(c) {
                    done()
                    dismiss()
                    return
                }
            }
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled { return }
            status = error.localizedDescription
            failed = true
        }
    }
}
