import SwiftUI

@main
struct YTGrabApp: App {
    @StateObject private var model = DownloadModel()
    @State private var tab = 0

    init() {
        // thumbnails of the YouTube tab
        URLCache.shared = URLCache(memoryCapacity: 64 << 20, diskCapacity: 256 << 20)
    }

    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                DownloadView()
                    .tabItem { Label("Download", systemImage: "arrow.down.circle") }
                    .tag(0)
                YouTubeView()
                    .tabItem { Label("YouTube", systemImage: "play.rectangle.fill") }
                    .tag(2)
                FilesView()
                    .tabItem { Label("Files", systemImage: "folder") }
                    .tag(1)
            }
            .environmentObject(model)
            .environment(\.sendToDownload, { link in
                model.url = link
                tab = 0
            })
            .tint(Color(red: 0.93, green: 0.22, blue: 0.29))
            .onOpenURL { url in
                // ytgrab://https://youtu.be/... or a shared YouTube link
                var s = url.absoluteString
                if s.hasPrefix("ytgrab://") { s = String(s.dropFirst("ytgrab://".count)) }
                if s.hasPrefix("http") { model.url = s; tab = 0 }
            }
        }
    }
}
