import SwiftUI

struct DownloadView: View {
    @EnvironmentObject var m: DownloadModel
    @State private var showLog = false
    @FocusState private var linkFocused: Bool

    private let videoQualities: [(String, Int)] = [
        ("Best (up to 1080p)", 1080), ("720p", 720), ("480p", 480), ("360p", 360),
    ]

    var body: some View {
        NavigationStack {
            Form {
                linkSection
                if m.busy || m.finishedMessage != nil || m.errorMessage != nil || m.headline == "Cancelled" {
                    progressSection
                }
                formatSection
                playlistSection
                extrasSection
            }
            .navigationTitle("YT Grab")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showLog = true } label: { Image(systemName: "text.alignleft") }
                        .accessibilityLabel("Log")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { linkFocused = false }
                }
            }
            .safeAreaInset(edge: .bottom) { actionBar }
            .sheet(isPresented: $showLog) { LogView() }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    // MARK: sections

    private var linkSection: some View {
        Section {
            HStack(spacing: 10) {
                TextField("YouTube link", text: $m.url)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($linkFocused)
                    .onSubmit { m.start() }
                if m.url.isEmpty {
                    Button {
                        if let s = UIPasteboard.general.string { m.url = s.trimmingCharacters(in: .whitespacesAndNewlines) }
                    } label: {
                        Label("Paste", systemImage: "doc.on.clipboard").labelStyle(.titleAndIcon).font(.subheadline)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button { m.url = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear")
                }
            }
            if let info = m.info {
                InfoRow(info: info)
            } else if !m.lookupText.isEmpty {
                HStack(spacing: 8) {
                    if m.lookupText.hasPrefix("Looking") { ProgressView().controlSize(.small) }
                    Text(m.lookupText).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var progressSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(m.headline).font(.headline).lineLimit(2)
                    Spacer()
                    if !m.position.isEmpty { Text(m.position).font(.subheadline).foregroundStyle(.secondary) }
                }
                if m.busy {
                    if let p = m.progress {
                        ProgressView(value: p).animation(.easeOut(duration: 0.25), value: p)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
                if let err = m.errorMessage {
                    Text(err).font(.footnote).foregroundStyle(.red)
                } else if !m.detail.isEmpty {
                    Text(m.detail).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var formatSection: some View {
        Section {
            Picker("Download as", selection: $m.mode) {
                Text("Video").tag("video")
                Text("Audio").tag("audio")
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())

            if m.mode == "video" {
                Picker("Quality", selection: $m.videoQuality) {
                    ForEach(videoQualities, id: \.1) { Text($0.0).tag($0.1) }
                }
            } else {
                Picker("Quality", selection: $m.smallAudio) {
                    Text("Best").tag(false)
                    Text("Small file").tag(true)
                }
            }
        } header: {
            Text("Format")
        } footer: {
            Text(m.mode == "video"
                 ? "MP4 (H.264 + AAC), plays everywhere on iPhone and iPad."
                 : "M4A (AAC), plays in Files, Music apps and on every device.")
        }
        .disabled(m.busy)
    }

    private var playlistSection: some View {
        Section {
            Toggle("Download the whole playlist", isOn: $m.playlist)
                .onChange(of: m.playlist) { _ in m.playlistSettingChanged() }
            Toggle(m.mode == "video" ? "Join into one video" : "Join into one audio file", isOn: $m.join)
                .disabled(!m.playlist)
            Toggle("Keep the single files too", isOn: $m.keepParts)
                .disabled(!m.playlist || !m.join)
        } header: {
            Text("Playlists")
        } footer: {
            Text(m.playlist
                 ? "Every video goes into a folder named after the playlist."
                 : "Off: a link to a video inside a playlist downloads only that video.")
        }
        .disabled(m.busy)
    }

    private var extrasSection: some View {
        Section("Extras") {
            Toggle("Add title, artist and cover", isOn: $m.embedMeta)
            if m.mode == "video" {
                Toggle("Also save to Photos", isOn: $m.saveToPhotos)
            }
        }
        .disabled(m.busy)
    }

    private var actionBar: some View {
        VStack(spacing: 0) {
            Divider()
            Group {
                if m.busy {
                    Button(role: .destructive) { m.cancel() } label: {
                        Label("Cancel", systemImage: "xmark").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button { linkFocused = false; m.start() } label: {
                        Label("Download", systemImage: "arrow.down").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!m.canStart)
                }
            }
            .controlSize(.large)
            .font(.headline)
            .padding(.horizontal)
            .padding(.vertical, 10)
        }
        .background(.bar)
    }
}

private struct InfoRow: View {
    let info: LinkInfo

    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: info.thumbnail) { img in
                img.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                Rectangle().fill(.quaternary)
            }
            .frame(width: 96, height: 54)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(info.title).font(.subheadline.weight(.medium)).lineLimit(2)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    private var subtitle: String {
        var parts: [String] = []
        if !info.uploader.isEmpty { parts.append(info.uploader) }
        if info.isPlaylist {
            parts.append("\(info.count) videos")
        } else {
            if info.duration > 0 {
                let d = Int(info.duration)
                parts.append(d >= 3600 ? String(format: "%d:%02d:%02d", d / 3600, d / 60 % 60, d % 60)
                                       : String(format: "%d:%02d", d / 60, d % 60))
            }
            if info.maxHeight > 0 { parts.append("up to \(info.maxHeight)p") }
        }
        return parts.joined(separator: " · ")
    }
}

struct LogView: View {
    @EnvironmentObject var m: DownloadModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List(m.log) { line in
                    Text(line.text)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(color(line.level))
                        .textSelection(.enabled)
                        .id(line.id)
                }
                .listStyle(.plain)
                .onAppear { if let last = m.log.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
            .overlay {
                if m.log.isEmpty { Text("Nothing here yet").foregroundStyle(.secondary) }
            }
            .navigationTitle("Log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .navigationBarLeading) {
                    ShareLink(item: m.log.map(\.text).joined(separator: "\n")) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
        }
    }

    private func color(_ level: String) -> Color {
        switch level {
        case "err": return .red
        case "warn": return .orange
        case "ok": return .green
        default: return .primary
        }
    }
}
