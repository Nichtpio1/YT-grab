import QuickLook
import SwiftUI

struct FileEntry: Identifiable, Hashable {
    let url: URL
    let isFolder: Bool
    let size: Int64
    let date: Date
    var id: URL { url }
}

struct FilesView: View {
    var body: some View {
        NavigationStack {
            FolderView(folder: DownloadModel.documents, title: "Files")
                .navigationDestination(for: FileEntry.self) { e in
                    FolderView(folder: e.url, title: e.url.lastPathComponent)
                }
        }
    }
}

struct FolderView: View {
    @EnvironmentObject var m: DownloadModel
    let folder: URL
    let title: String
    @State private var entries: [FileEntry] = []
    @State private var preview: URL?

    var body: some View {
        List {
            ForEach(entries) { e in
                if e.isFolder {
                    NavigationLink(value: e) { row(e) }
                } else {
                    Button { preview = e.url } label: { row(e) }
                        .foregroundStyle(.primary)
                        .contextMenu {
                            ShareLink(item: e.url)
                            Button(role: .destructive) { delete(e) } label: { Label("Delete", systemImage: "trash") }
                        }
                }
            }
            .onDelete { idx in idx.map { entries[$0] }.forEach(delete) }
        }
        .overlay {
            if entries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle").font(.largeTitle).foregroundStyle(.tertiary)
                    Text("Downloads show up here").foregroundStyle(.secondary)
                    Text("They are also in the Files app, under On My iPhone › YT Grab.")
                        .font(.footnote).foregroundStyle(.tertiary).multilineTextAlignment(.center)
                }
                .padding()
            }
        }
        .navigationTitle(title)
        .toolbar { EditButton() }
        .quickLookPreview($preview)
        .onAppear(perform: reload)
        .onChange(of: m.filesChanged) { _ in reload() }
        .refreshable { reload() }
    }

    private func row(_ e: FileEntry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon(e))
                .font(.title3)
                .foregroundStyle(e.isFolder ? Color.accentColor : .secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(e.url.lastPathComponent).lineLimit(2)
                Text(e.isFolder ? e.date.formatted(date: .abbreviated, time: .shortened)
                                : "\(ByteCountFormatter.string(fromByteCount: e.size, countStyle: .file)) · \(e.date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func icon(_ e: FileEntry) -> String {
        if e.isFolder { return "folder.fill" }
        switch e.url.pathExtension.lowercased() {
        case "mp4", "mov", "m4v": return "film"
        case "m4a", "mp3", "aac", "wav": return "music.note"
        default: return "doc"
        }
    }

    private func reload() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let urls = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                 options: [.skipsHiddenFiles])) ?? []
        entries = urls.compactMap { u in
            let v = try? u.resourceValues(forKeys: Set(keys))
            return FileEntry(url: u, isFolder: v?.isDirectory ?? false, size: Int64(v?.fileSize ?? 0),
                             date: v?.contentModificationDate ?? .distantPast)
        }
        .sorted { $0.date > $1.date }
    }

    private func delete(_ e: FileEntry) {
        try? FileManager.default.removeItem(at: e.url)
        reload()
    }
}
