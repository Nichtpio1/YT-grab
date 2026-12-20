import SwiftUI

@main
struct YTGrabApp: App {
    @StateObject private var model = DownloadModel()
    @State private var tab = MainTabs.home

    init() {
        // thumbnails of the YouTube tab
        URLCache.shared = URLCache(memoryCapacity: 64 << 20, diskCapacity: 256 << 20)
    }

    var body: some Scene {
        WindowGroup {
            MainTabs(tab: $tab)
                .environmentObject(model)
                .environment(\.sendToDownload, { link in
                    model.url = link
                    tab = MainTabs.download
                })
                .onOpenURL { url in
                    // ytgrab://https://youtu.be/... or a shared YouTube link
                    var s = url.absoluteString
                    if s.hasPrefix("ytgrab://") { s = String(s.dropFirst("ytgrab://".count)) }
                    if s.hasPrefix("http") { model.url = s; tab = MainTabs.download }
                }
        }
    }
}
