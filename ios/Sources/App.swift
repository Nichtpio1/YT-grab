import SwiftUI

@main
struct YTGrabApp: App {
    @StateObject private var model = DownloadModel()
    @State private var tab = 0

    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                DownloadView()
                    .tabItem { Label("Download", systemImage: "arrow.down.circle") }
                    .tag(0)
                FilesView()
                    .tabItem { Label("Files", systemImage: "folder") }
                    .tag(1)
            }
            .environmentObject(model)
            .tint(Color(red: 0.93, green: 0.22, blue: 0.29))
            .onOpenURL { url in
                // ytgrab://https://youtu.be/... or a shared YouTube link
                var s = url.absoluteString
                if s.hasPrefix("ytgrab://") { s = String(s.dropFirst("ytgrab://".count)) }
                if s.hasPrefix("http") { model.url = s; tab = 0 }
            }
            .task {
                if ProcessInfo.processInfo.arguments.contains("-autotest") {
                    await AutoTest.run(model)
                }
            }
        }
    }
}
