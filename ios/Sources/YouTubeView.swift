import AVFoundation
import AVKit
import SwiftUI

// The YouTube part of the app, laid out like YouTube's own iPhone app: a tab bar with Home, Shorts, Download,
// Subscriptions and You; feeds of full-width cards; the watch page with "up next"; a swipeable Shorts player.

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
    case search
    case history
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
        case .home, .foryou: return "All"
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

    /// the chips next to "All" on the Home tab
    static let topics: [Feed] = [.music, .gaming, .news, .sports, .podcasts, .live]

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

/// the sign-in state every tab looks at
@MainActor
final class YTSession: ObservableObject {
    @Published private(set) var signedIn = Account.shared.signedIn
    @Published var showSignIn = false
    /// goes up when someone signs in or out, so the feeds load again
    @Published private(set) var version = 0

    func didSignIn() {
        signedIn = true
        version += 1
    }

    func signOut() {
        Task {
            await Account.shared.signOut()
            signedIn = false
            version += 1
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
    /// the Shorts found in a normal feed: the shelf between the cards
    @Published private(set) var shelf: [Video] = []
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
        shelf = []
        page = nil
        do {
            let p = try await source()
            guard g == gen else { return }
            page = p
            videos = keep(p.videos)
            addShelf(p.videos)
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
                addShelf(n.videos)
                if n.videos.isEmpty { page?.next = "" }
            } else {
                page?.next = ""
            }
        } catch {
            if g == gen && !(error is CancellationError) { page?.next = "" }
        }
        if g == gen { loading = false }
    }

    private func addShelf(_ v: [Video]) {
        guard !portrait, shelf.count < 24 else { return }
        let have = Set(shelf.map(\.id))
        shelf += v.filter { $0.isShort && !have.contains($0.id) }
    }

    /// Shorts have their own tab: a normal grid shows only normal videos
    private func keep(_ v: [Video]) -> [Video] {
        portrait ? v : v.filter { !$0.isShort }
    }
}

// MARK: - the tab bar

struct MainTabs: View {
    @Binding var tab: Int
    @StateObject private var session = YTSession()
    @State private var shorts: ShortsStart?
    @Environment(\.sendToDownload) private var sendToDownload

    static let home = 10, shortsTab = 11, download = 0, subs = 12, you = 13

    var body: some View {
        TabView(selection: $tab) {
            HomeTab()
                .tabItem { Label("Home", systemImage: "house") }
                .tag(MainTabs.home)
            ShortsTab(active: tab == MainTabs.shortsTab)
                .tabItem { Label("Shorts", systemImage: "play.square.stack") }
                .tag(MainTabs.shortsTab)
            DownloadView()
                .tint(Color(red: 0.93, green: 0.22, blue: 0.29))
                .tabItem { Label("Download", systemImage: "arrow.down.circle") }
                .tag(MainTabs.download)
            SubsTab()
                .tabItem { Label("Subscriptions", systemImage: "rectangle.stack.badge.play") }
                .tag(MainTabs.subs)
            YouTab()
                .tabItem { Label("You", systemImage: "person.crop.circle") }
                .tag(MainTabs.you)
        }
        .tint(.primary)
        .environmentObject(session)
        .environment(\.openShorts, { s in shorts = s })
        .sheet(isPresented: $session.showSignIn) {
            SignInSheet { session.didSignIn() }
        }
        .fullScreenCover(item: $shorts) { s in
            ShortsView(start: s)
                .environment(\.sendToDownload, { url in
                    shorts = nil
                    sendToDownload(url)
                })
        }
    }
}

// MARK: - the parts every YouTube screen shares

struct YTLogo: View {
    var body: some View {
        HStack(spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(red: 1, green: 0, blue: 0))
                    .frame(width: 29, height: 20)
                Image(systemName: "play.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.white)
            }
            Text("YouTube")
                .font(.system(size: 20, weight: .bold))
                .tracking(-0.9)
                .foregroundColor(.primary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("YouTube")
    }
}

struct AccountButton: View {
    @EnvironmentObject private var session: YTSession

    var body: some View {
        if session.signedIn {
            Menu {
                Button(role: .destructive) { session.signOut() } label: {
                    Label("Sign out", systemImage: "rectangle.portrait.and.arrow.right")
                }
            } label: {
                Image(systemName: "person.crop.circle.fill").font(.title3).foregroundColor(.primary)
            }
            .accessibilityLabel("Account")
        } else {
            Button { session.showSignIn = true } label: {
                Image(systemName: "person.crop.circle").font(.title3).foregroundColor(.primary)
            }
            .accessibilityLabel("Sign in")
        }
    }
}

extension View {
    /// YouTube's top bar: the logo on the left, search and the account on the right
    func ytTopBar() -> some View {
        self
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { YTLogo() }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    NavigationLink(value: Route.search) {
                        Image(systemName: "magnifyingglass").font(.body.weight(.medium)).foregroundColor(.primary)
                    }
                    .accessibilityLabel("Search")
                    AccountButton()
                }
            }
    }

    /// where the cards, channels and search lead to
    func ytDestinations() -> some View {
        navigationDestination(for: Route.self) { r in
            switch r {
            case .watch(let v): WatchView(video: v)
            case .channel(let id, let name): ChannelView(id: id, name: name)
            case .search: SearchView()
            case .history: FeedScreen(title: "History") { try await YT.history() }
            }
        }
    }
}

struct Chip: View {
    let text: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(text)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 12)
                .frame(height: 32)
                .foregroundColor(selected ? Color(uiColor: .systemBackground) : .primary)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(selected ? Color.primary : Color.primary.opacity(0.08))
                )
        }
        .buttonStyle(.plain)
    }
}

struct PillLabel: View {
    let icon: String
    let text: String
    var filled = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
            Text(text)
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 14)
        .frame(height: 34)
        .foregroundColor(filled ? Color(uiColor: .systemBackground) : .primary)
        .background(Capsule().fill(filled ? Color.primary : Color.primary.opacity(0.08)))
    }
}

struct SignInPrompt: View {
    let icon: String
    let title: String
    let text: String
    @EnvironmentObject private var session: YTSession

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 60, weight: .light))
            Text(title).font(.title3.weight(.semibold))
            Text(text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button { session.showSignIn = true } label: {
                Label("Sign in", systemImage: "person.crop.circle")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16)
                    .frame(height: 36)
                    .overlay(Capsule().stroke(Color.secondary.opacity(0.4)))
            }
            .foregroundColor(.blue)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Home

struct HomeTab: View {
    @EnvironmentObject private var session: YTSession
    @StateObject private var feed = FeedModel()
    @State private var chip: Feed? = nil   // nil: "All"

    var body: some View {
        NavigationStack {
            VideoGrid(feed: feed) { chipsBar }
                .ytTopBar()
                .ytDestinations()
        }
        .onAppear { if feed.videos.isEmpty && !feed.loading { select(chip) } }
        .onChange(of: session.version) { _ in select(nil) }
    }

    private var chipsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Chip(text: "All", selected: chip == nil) { select(nil) }
                ForEach(Feed.topics) { f in
                    Chip(text: f.title, selected: chip == f) { select(f) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
        }
    }

    private func select(_ f: Feed?) {
        chip = f
        let src: Feed = f ?? (session.signedIn ? .foryou : .home)
        feed.show(portrait: false) { try await src.load() }
    }
}

// MARK: - Subscriptions

struct SubsTab: View {
    @EnvironmentObject private var session: YTSession
    @StateObject private var feed = FeedModel { try await YT.subscriptions() }

    var body: some View {
        NavigationStack {
            Group {
                if session.signedIn {
                    VideoGrid(feed: feed) { EmptyView() }
                } else {
                    SignInPrompt(icon: "rectangle.stack.badge.play", title: "Don't miss new videos",
                                 text: "Sign in to see the latest from the channels you follow.")
                }
            }
            .ytTopBar()
            .ytDestinations()
        }
        .onAppear { if session.signedIn && feed.videos.isEmpty && !feed.loading { Task { await feed.reload() } } }
        .onChange(of: session.version) { _ in if session.signedIn { Task { await feed.reload() } } }
    }
}

// MARK: - You

struct YouTab: View {
    @EnvironmentObject private var session: YTSession
    @StateObject private var history = FeedModel { try await YT.history() }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    header
                    if session.signedIn { historySection }
                    VStack(spacing: 0) {
                        NavigationLink(value: FileEntry(url: DownloadModel.documents, isFolder: true, size: 0, date: Date())) {
                            row("arrow.down.circle", "Downloads")
                        }
                        if session.signedIn {
                            NavigationLink(value: Route.history) { row("clock.arrow.circlepath", "History") }
                            Button { session.signOut() } label: { row("rectangle.portrait.and.arrow.right", "Sign out") }
                        }
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 12)
            }
            .ytTopBar()
            .ytDestinations()
            .navigationDestination(for: FileEntry.self) { e in
                FolderView(folder: e.url, title: e.url == DownloadModel.documents ? "Downloads" : e.url.lastPathComponent)
            }
        }
        .onAppear { if session.signedIn && history.videos.isEmpty && !history.loading { Task { await history.reload() } } }
        .onChange(of: session.version) { _ in if session.signedIn { Task { await history.reload() } } }
    }

    private var header: some View {
        HStack(spacing: 16) {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text(session.signedIn ? "Your YouTube account" : "You're not signed in").font(.title3.bold())
                Text(session.signedIn ? "Your feed, subscriptions and history are on."
                                      : "Sign in for your own feed, subscriptions and history.")
                    .font(.footnote).foregroundStyle(.secondary)
                if !session.signedIn {
                    Button { session.showSignIn = true } label: { PillLabel(icon: "person.crop.circle", text: "Sign in", filled: true) }
                        .buttonStyle(.plain)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("History").font(.title3.bold())
                Spacer()
                NavigationLink(value: Route.history) {
                    Text("View all").font(.subheadline.weight(.medium)).padding(.horizontal, 12).frame(height: 30)
                        .overlay(Capsule().stroke(Color.secondary.opacity(0.4)))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            if history.videos.isEmpty {
                Group {
                    if history.loading { ProgressView() } else { Text("Nothing watched yet.").font(.footnote).foregroundStyle(.secondary) }
                }
                .padding(.horizontal, 16)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(history.videos.prefix(20)) { v in
                            NavigationLink(value: Route.watch(v)) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Thumbnail(video: v, corner: 8)
                                    Text(v.title).font(.footnote.weight(.medium)).lineLimit(2).multilineTextAlignment(.leading)
                                    if !v.channel.isEmpty {
                                        Text(v.channel).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                .frame(width: 160)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
    }

    private func row(_ icon: String, _ text: String) -> some View {
        HStack(spacing: 18) {
            Image(systemName: icon).font(.title3).frame(width: 28)
            Text(text).font(.body)
            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(height: 50)
        .contentShape(Rectangle())
    }
}

// MARK: - search

struct SearchView: View {
    @StateObject private var feed = FeedModel()
    @State private var text = ""
    @State private var shown = ""          // the search whose results are on screen
    @State private var suggestions: [String] = []
    @FocusState private var focused: Bool
    @Environment(\.sendToDownload) private var sendToDownload

    var body: some View {
        Group {
            if focused || shown.isEmpty {
                List {
                    ForEach(suggestions, id: \.self) { s in
                        HStack(spacing: 14) {
                            Button { run(s) } label: {
                                HStack(spacing: 14) {
                                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                                    Text(s).foregroundColor(.primary)
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            Button { text = s } label: {
                                Image(systemName: "arrow.up.left").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Use \(s)")
                        }
                    }
                }
                .listStyle(.plain)
            } else {
                VideoGrid(feed: feed) { EmptyView() }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 8) {
                    TextField("Search YouTube", text: $text)
                        .focused($focused)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onSubmit { run(text) }
                    if !text.isEmpty {
                        Button { text = ""; focused = true } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .accessibilityLabel("Clear")
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 36)
                .frame(maxWidth: .infinity)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
            }
        }
        .task(id: text) {
            let q = text.trimmingCharacters(in: .whitespaces)
            guard q.count >= 2, !q.hasPrefix("http") else { suggestions = []; return }
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled { return }
            let s = await YT.suggest(q)
            if !Task.isCancelled { suggestions = s }
        }
        .onAppear {
            if shown.isEmpty { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { focused = true } }
        }
    }

    private func run(_ raw: String) {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        if q.hasPrefix("http") && (q.contains("youtu") || q.contains("music.youtube")) {
            sendToDownload(q)   // a pasted link: that's for downloading
            return
        }
        text = q
        shown = q
        focused = false
        feed.show(portrait: false) { try await YT.search(q) }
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

struct FeedScreen: View {
    let title: String
    @StateObject private var feed: FeedModel

    init(title: String, source: @escaping () async throws -> Page) {
        self.title = title
        _feed = StateObject(wrappedValue: FeedModel(source: source))
    }

    var body: some View {
        VideoGrid(feed: feed) { EmptyView() }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .task { if feed.videos.isEmpty { await feed.reload() } }
    }
}

// MARK: - the feed

struct VideoGrid<Header: View>: View {
    @ObservedObject var feed: FeedModel
    let header: () -> Header
    @Environment(\.openShorts) private var openShorts
    @Environment(\.horizontalSizeClass) private var sizeClass

    init(feed: FeedModel, @ViewBuilder header: @escaping () -> Header) {
        _feed = ObservedObject(wrappedValue: feed)
        self.header = header
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                header()
                if feed.portrait {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], spacing: 8) {
                        ForEach(feed.videos) { v in
                            Button {
                                openShorts(ShortsStart(videos: feed.videos, index: feed.videos.firstIndex(of: v) ?? 0, feed: feed))
                            } label: { ShortCard(video: v) }
                            .buttonStyle(.plain)
                            .onAppear { feed.appeared(v) }
                        }
                    }
                    .padding(.horizontal, 8)
                } else if sizeClass == .regular {
                    if !feed.shelf.isEmpty { ShortsShelf(feed: feed) }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 16)], spacing: 28) {
                        ForEach(feed.videos) { v in
                            VideoCard(video: v).onAppear { feed.appeared(v) }
                        }
                    }
                    .padding(.horizontal, 16)
                } else {
                    LazyVStack(spacing: 24) {
                        ForEach(Array(feed.videos.enumerated()), id: \.element.id) { i, v in
                            VideoCard(video: v, edge: true).onAppear { feed.appeared(v) }
                            if i == 1 && !feed.shelf.isEmpty { ShortsShelf(feed: feed) }
                        }
                    }
                }
                footer.padding(.vertical, 24)
            }
        }
        .refreshable { await feed.reload() }
    }

    @ViewBuilder private var footer: some View {
        if feed.loading {
            ProgressView()
        } else if let e = feed.error {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(.secondary)
                Text(e).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button { Task { await feed.reload() } } label: { PillLabel(icon: "arrow.clockwise", text: "Try again") }
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 32)
        } else if feed.videos.isEmpty {
            Text("Nothing found.").font(.footnote).foregroundStyle(.secondary)
        }
    }
}

struct ShortsShelf: View {
    @ObservedObject var feed: FeedModel
    @Environment(\.openShorts) private var openShorts

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "play.square.stack.fill").foregroundColor(Color(red: 1, green: 0, blue: 0))
                Text("Shorts").font(.title3.bold())
            }
            .padding(.horizontal, 12)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(feed.shelf) { v in
                        Button {
                            openShorts(ShortsStart(videos: feed.shelf, index: feed.shelf.firstIndex(of: v) ?? 0, feed: nil))
                        } label: { ShortCard(video: v).frame(width: 150) }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
            }
        }
    }
}

// MARK: - cards

struct Thumbnail: View {
    let video: Video
    var corner: CGFloat = 12

    var body: some View {
        Color.secondary.opacity(0.15)
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay {
                AsyncImage(url: video.thumb) { img in
                    img.resizable().scaledToFill()
                } placeholder: {
                    Color.clear
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay(alignment: .bottomTrailing) {
                if video.live {
                    badge("LIVE", Color(red: 0.8, green: 0, blue: 0))
                } else if !video.length.isEmpty && video.length != "SHORT" {
                    badge(video.length, Color.black.opacity(0.75))
                }
            }
    }

    private func badge(_ text: String, _ bg: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundColor(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(bg))
            .padding(6)
    }
}

/// the round channel picture; a coloured letter when YouTube sent none
struct ChannelAvatar: View {
    let url: URL?
    let name: String
    var size: CGFloat = 36

    var body: some View {
        ZStack {
            Circle().fill(color)
            if let c = name.first {
                Text(String(c).uppercased()).font(.system(size: size * 0.45, weight: .medium)).foregroundColor(.white)
            } else {
                Image(systemName: "person.fill").font(.system(size: size * 0.45)).foregroundColor(.white)
            }
            if let u = url {
                AsyncImage(url: u) { img in img.resizable().scaledToFill() } placeholder: { Color.clear }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    private var color: Color {
        var h: UInt32 = 0
        for u in name.unicodeScalars { h = h &* 31 &+ u.value }
        return Color(hue: Double(h % 360) / 360, saturation: 0.45, brightness: 0.62)
    }
}

/// opens a video: on the stack, or with `action` (the watch page plays "up next" in place)
struct OpenVideo<Content: View>: View {
    let video: Video
    let action: ((Video) -> Void)?
    let content: Content

    init(video: Video, action: ((Video) -> Void)?, @ViewBuilder content: () -> Content) {
        self.video = video
        self.action = action
        self.content = content()
    }

    var body: some View {
        if let a = action {
            Button { a(video) } label: { content }.buttonStyle(.plain)
        } else {
            NavigationLink(value: Route.watch(video)) { content }.buttonStyle(.plain)
        }
    }
}

struct ChannelLink<Content: View>: View {
    let id: String
    let name: String
    let content: Content

    init(id: String, name: String, @ViewBuilder content: () -> Content) {
        self.id = id
        self.name = name
        self.content = content()
    }

    var body: some View {
        if id.isEmpty {
            content
        } else {
            NavigationLink(value: Route.channel(id: id, name: name)) { content }.buttonStyle(.plain)
        }
    }
}

struct VideoMenu: View {
    let video: Video
    @Environment(\.sendToDownload) private var sendToDownload

    var body: some View {
        Menu {
            Button { sendToDownload(video.url) } label: { Label("Download", systemImage: "arrow.down.circle") }
            if let u = URL(string: video.url) {
                ShareLink(item: u) { Label("Share", systemImage: "square.and.arrow.up") }
            }
            Button { UIPasteboard.general.string = video.url } label: { Label("Copy link", systemImage: "link") }
        } label: {
            Image(systemName: "ellipsis")
                .rotationEffect(.degrees(90))
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.primary)
                .frame(width: 26, height: 32)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("More")
    }
}

/// a feed card the way the YouTube app draws it: the picture, then the channel picture, title and "channel · views · date"
struct VideoCard: View {
    let video: Video
    var edge = false                      // phones: the picture runs from edge to edge
    var open: ((Video) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            OpenVideo(video: video, action: open) { Thumbnail(video: video, corner: edge ? 0 : 12) }
            HStack(alignment: .top, spacing: 12) {
                ChannelLink(id: video.channelId, name: video.channel) {
                    ChannelAvatar(url: video.avatarURL, name: video.channel)
                }
                OpenVideo(video: video, action: open) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(video.title)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        if !video.byline.isEmpty {
                            Text(video.byline).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                VideoMenu(video: video)
            }
            .padding(.horizontal, edge ? 12 : 0)
        }
    }
}

struct ShortCard: View {
    let video: Video

    var body: some View {
        Color.secondary.opacity(0.15)
            .aspectRatio(9.0 / 16.0, contentMode: .fit)
            .overlay {
                AsyncImage(url: video.thumb) { img in img.resizable().scaledToFill() } placeholder: { Color.clear }
            }
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(video.title).font(.subheadline.weight(.semibold)).lineLimit(2).multilineTextAlignment(.leading)
                    if !video.views.isEmpty { Text(video.views).font(.caption) }
                }
                .foregroundColor(.white)
                .shadow(radius: 3)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(LinearGradient(colors: [Color.clear, Color.black.opacity(0.65)], startPoint: .top, endPoint: .bottom))
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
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
    @Published private(set) var info = WatchInfo()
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
        info = WatchInfo()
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
                let got = try await YT.watchNext(id)
                guard video.id == id else { return }
                info = got.info
                upNext = got.videos.filter { !$0.isShort }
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
    @Environment(\.horizontalSizeClass) private var sizeClass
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
                        .foregroundColor(.white)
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
                VStack(alignment: .leading, spacing: 14) {
                    titleBlock.padding(.horizontal, 12).padding(.top, 12)
                    channelRow.padding(.horizontal, 12)
                    pills
                    description.padding(.horizontal, 12)
                    upNextHeader.padding(.horizontal, 12).padding(.top, 6)
                    if !vm.upNextNote.isEmpty {
                        Text(vm.upNextNote).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 12)
                    }
                    LazyVStack(spacing: 22) {
                        ForEach(vm.upNext) { v in
                            VideoCard(video: v, edge: sizeClass != .regular, open: { vm.open($0) })
                        }
                    }
                    .padding(.horizontal, sizeClass == .regular ? 12 : 0)
                    .padding(.bottom, 24)
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if vm.streams == nil && vm.error == nil && vm.player.currentItem == nil { vm.open(first) } }
    }

    private var title: String {
        if let s = vm.streams, !s.title.isEmpty { return s.title }
        return vm.video.title
    }

    private var views: String {
        if let s = vm.streams, !s.views.isEmpty { return s.views }
        return vm.video.views
    }

    private var metaLine: String {
        var parts = [views, vm.info.date.isEmpty ? vm.video.published : vm.info.date]
        if !vm.info.likes.isEmpty { parts.append(vm.info.likes + " likes") }
        return parts.filter { !$0.isEmpty }.joined(separator: "  ·  ")
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 18, weight: .bold))
                .lineLimit(moreText ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
            if !metaLine.isEmpty {
                Text(metaLine).font(.caption).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation { moreText.toggle() } }
    }

    private var channelRow: some View {
        let channel = vm.streams.map { $0.author.isEmpty ? vm.video.channel : $0.author } ?? vm.video.channel
        let cid = vm.streams.map { $0.channelId.isEmpty ? vm.video.channelId : $0.channelId } ?? vm.video.channelId
        let pic = vm.info.avatar.isEmpty ? vm.video.avatar : vm.info.avatar
        return HStack(spacing: 10) {
            ChannelLink(id: cid, name: channel) {
                HStack(spacing: 10) {
                    ChannelAvatar(url: URL(string: pic), name: channel)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(channel.isEmpty ? "Channel" : channel)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        if !vm.info.subs.isEmpty {
                            Text(vm.info.subs).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
            }
            Spacer(minLength: 8)
            Button { sendToDownload(vm.video.url) } label: {
                PillLabel(icon: "arrow.down.to.line", text: "Download", filled: true)
            }
            .buttonStyle(.plain)
        }
    }

    private var pills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if let u = URL(string: vm.video.url) {
                    ShareLink(item: u) { PillLabel(icon: "arrowshape.turn.up.right", text: "Share") }
                        .buttonStyle(.plain)
                }
                Button {
                    UIPasteboard.general.string = vm.video.url
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    PillLabel(icon: copied ? "checkmark" : "link", text: copied ? "Copied" : "Copy link")
                }
                .buttonStyle(.plain)
                Menu {
                    Picker("Quality", selection: $vm.quality) {
                        ForEach(qualities, id: \.self) { q in Text(qualityName(q)).tag(q) }
                    }
                } label: {
                    PillLabel(icon: "gearshape", text: qualityName(vm.quality))
                }
            }
            .padding(.horizontal, 12)
        }
    }

    @ViewBuilder private var description: some View {
        if let d = vm.streams?.description, !d.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(d)
                    .font(.subheadline)
                    .lineLimit(moreText ? nil : 3)
                    .fixedSize(horizontal: false, vertical: true)
                Text(moreText ? "Show less" : "...more").font(.subheadline.weight(.semibold))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.07)))
            .contentShape(Rectangle())
            .onTapGesture { withAnimation { moreText.toggle() } }
        }
    }

    private var upNextHeader: some View {
        HStack {
            Text("Up next").font(.headline)
            Spacer()
            Text("Autoplay").font(.caption).foregroundStyle(.secondary)
            Toggle("Autoplay", isOn: $vm.autoplay).labelsHidden()
        }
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

/// the Shorts tab: YouTube's Shorts, one after another, full screen
struct ShortsTab: View {
    let active: Bool
    @EnvironmentObject private var session: YTSession
    @StateObject private var feed = FeedModel(portrait: true) { try await YT.shorts() }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if !feed.videos.isEmpty {
                ShortsView(start: ShortsStart(videos: feed.videos, index: 0, feed: feed), closable: false, active: active)
            } else if let e = feed.error, !feed.loading {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").font(.title2)
                    Text(e).font(.footnote).multilineTextAlignment(.center)
                    Button { Task { await feed.reload() } } label: {
                        Text("Try again").font(.subheadline.weight(.medium)).padding(.horizontal, 16).frame(height: 34)
                            .overlay(Capsule().stroke(Color.white.opacity(0.5)))
                    }
                }
                .foregroundColor(.white)
                .padding(32)
            } else {
                ProgressView().tint(.white).controlSize(.large)
            }
        }
        .toolbarBackground(Color.black, for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
        .toolbarColorScheme(.dark, for: .tabBar)
        .task { if feed.videos.isEmpty && !feed.loading { await feed.reload() } }
        .onChange(of: session.version) { _ in Task { await feed.reload() } }
    }
}

struct ShortsView: View {
    @StateObject private var vm: ShortsModel
    @State private var drag: CGFloat = 0
    private let closable: Bool
    private let active: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.sendToDownload) private var sendToDownload

    init(start: ShortsStart, closable: Bool = true, active: Bool = true) {
        _vm = StateObject(wrappedValue: ShortsModel(start: start))
        self.closable = closable
        self.active = active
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
                    Text(e).font(.footnote).foregroundColor(.white).multilineTextAlignment(.center).padding(40)
                }
                if vm.paused {
                    Image(systemName: "play.fill").font(.system(size: 56)).foregroundColor(Color.white.opacity(0.85))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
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
            .overlay(alignment: .bottomLeading) { caption.padding(.trailing, 76) }
            .overlay(alignment: .bottomTrailing) { sideButtons }
            .overlay(alignment: .top) { topBar }
        }
        .ignoresSafeArea(edges: closable ? Edge.Set.bottom : Edge.Set())
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden(closable)
        .onAppear { if active { vm.start() } }
        .onDisappear { vm.stop() }
        .onChange(of: active) { on in
            if on { vm.start() } else { vm.stop() }
        }
    }

    private var topBar: some View {
        HStack {
            if closable {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.title3.weight(.semibold)).foregroundColor(.white)
                        .padding(12).background(Circle().fill(Color.black.opacity(0.35)))
                }
                .accessibilityLabel("Close")
            }
            Text("Shorts").font(.title3.bold()).foregroundColor(.white).shadow(radius: 3)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let v = vm.current {
                if !v.channel.isEmpty {
                    HStack(spacing: 8) {
                        ChannelAvatar(url: v.avatarURL, name: v.channel, size: 30)
                        Text(v.channel).font(.subheadline.weight(.semibold)).lineLimit(1)
                    }
                }
                Text(v.title).font(.subheadline).lineLimit(2)
                if !v.views.isEmpty { Text(v.views).font(.caption).opacity(0.85) }
            }
        }
        .foregroundColor(.white)
        .shadow(radius: 4)
        .padding(.horizontal, 14)
        .padding(.bottom, closable ? 40 : 18)
    }

    private var sideButtons: some View {
        VStack(spacing: 20) {
            sideButton(vm.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", vm.muted ? "Muted" : "Sound") {
                vm.muted.toggle()
            }
            if let v = vm.current {
                sideButton("arrow.down.to.line", "Download") { sendToDownload(v.url) }
                if let u = URL(string: v.url) {
                    ShareLink(item: u) { sideLabel("arrowshape.turn.up.right.fill", "Share") }
                }
            }
        }
        .padding(.trailing, 10)
        .padding(.bottom, closable ? 40 : 18)
    }

    private func sideLabel(_ icon: String, _ text: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .semibold))
                .frame(width: 48, height: 48)
                .background(Circle().fill(Color.white.opacity(0.16)))
            Text(text).font(.caption.weight(.semibold))
        }
        .foregroundColor(.white)
        .shadow(radius: 2)
    }

    private func sideButton(_ icon: String, _ text: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { sideLabel(icon, text) }
            .accessibilityLabel(text)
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
