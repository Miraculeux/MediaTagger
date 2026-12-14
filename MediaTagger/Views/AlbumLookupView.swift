import SwiftUI

struct AlbumLookupView: View {
    let folder: URL
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var files: [LookupFile] = []
    @State private var query = AlbumQuery()
    @State private var releases: [MBRelease] = []
    @State private var release: MBRelease?
    @State private var mapping: [URL: UUID] = [:]
    @State private var cover: LookupCover?
    @State private var includeCover = true
    @State private var message = ""
    @State private var writeComplete = false
    @State private var confirmWrite = false
    @State private var action: Action = .scan

    private enum Action: Equatable { case idle, scan, search, cover(UUID), write }
    private var edits: [LookupEdit] {
        guard let release else { return [] }
        return files.compactMap { LookupEdit(file: $0, release: release, trackID: mapping[$0.id], cover: includeCover ? cover : nil) }
            .filter(\.hasChanges)
    }
    private var duplicate: Bool { Set(mapping.values).count != mapping.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Find Album Info").font(.title2.bold())
            Text(folder.path).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if let release {
                Text(release.title).font(.headline)
                Text(release.edition).font(.caption)
                Link("View edition on MusicBrainz", destination: URL(string: "https://musicbrainz.org/release/")!.appendingPathComponent(release.id.uuidString.lowercased()))
                if let cover, let image = NSImage(data: cover.data) {
                    HStack {
                        Image(nsImage: image).resizable().scaledToFit().frame(width: 50, height: 50)
                        Toggle("Fill missing covers", isOn: $includeCover).disabled(action == .write || writeComplete)
                    }
                }
                Text("Review each match. Existing tags and artwork are kept. Unmatched files are skipped.")
                List(files) { file in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(file.id.path.replacingOccurrences(of: folder.path + "/", with: "")).font(.headline)
                            if let duration = MediaTechnicalInfo(durationSeconds: file.seconds).formattedDuration {
                                Text(duration).foregroundStyle(.secondary)
                            }
                        }
                        Picker("Track", selection: Binding<UUID?>(
                            get: { mapping[file.id] }, set: { mapping[file.id] = $0 }
                        )) {
                            Text("Skip this file").tag(nil as UUID?)
                            ForEach(release.media, id: \.position) { medium in
                                ForEach(medium.tracks) { track in
                                    let duration = MediaTechnicalInfo(durationSeconds: track.length.map { Double($0) / 1000 }).formattedDuration
                                    Text("\(medium.position)-\(track.position)  \(track.title)\(duration.map { "  [\($0)]" } ?? "")")
                                        .tag(Optional(track.id))
                                }
                            }
                        }
                        if let edit = LookupEdit(file: file, release: release, trackID: mapping[file.id], cover: includeCover ? cover : nil) {
                            if !edit.hasChanges { Text("No missing fields").foregroundStyle(.secondary) }
                            ForEach(edit.fields, id: \.key) { field in
                                Text("\(field.key): (empty) → \(field.value)").font(.caption)
                            }
                            if edit.cover != nil { Text("Cover: (empty) → front artwork").font(.caption) }
                        }
                    }.padding(.vertical, 4)
                }.disabled(action == .write || writeComplete)
                if duplicate { Text("A track is assigned to multiple files. Choose a different track or skip one.").foregroundStyle(.red) }
            } else {
                Grid(alignment: .leading) {
                    GridRow { Text("Album"); TextField("Album title", text: $query.album) }
                    GridRow { Text("Artist"); TextField("Album artist", text: $query.artist) }
                    GridRow { Text("Barcode"); TextField("Optional", text: $query.barcode) }
                    GridRow { Text("Catalog number"); TextField("Optional", text: $query.catalog) }
                }.disabled(action != .idle)
                Text("Only these fields are sent to MusicBrainz. No files are uploaded. Up to five editions are compared by track count, disc count and duration.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Search MusicBrainz") { action = .search }
                    .disabled(action != .idle || files.isEmpty || query.expression.isEmpty)
                List(releases) { candidate in
                    Button {
                        release = candidate
                        mapping = AlbumMatch.suggestions(candidate, files: files)
                        cover = nil
                        message = ""
                        action = .cover(candidate.id)
                    } label: {
                        VStack(alignment: .leading) { Text(candidate.title).bold(); Text(candidate.edition).font(.caption) }
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            if !message.isEmpty { ScrollView { Text(message).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }.frame(maxHeight: 65) }
            HStack {
                if action != .idle { ProgressView().controlSize(.small) }
                if release != nil && !writeComplete {
                    Button("Back to editions") { release = nil; cover = nil; message = ""; action = .idle }
                        .disabled(action == .write)
                }
                Spacer()
                Button("Close") { dismiss() }.disabled(action == .write)
                if release != nil && !writeComplete {
                    Button("Apply to \(edits.count) files…") { confirmWrite = true }
                        .disabled(action != .idle || duplicate || edits.isEmpty)
                }
            }
        }
        .padding(20).frame(minWidth: 620, idealWidth: 740, minHeight: 480, idealHeight: 620)
        .interactiveDismissDisabled(action == .write)
        .onChange(of: query) { _, _ in
            if !releases.isEmpty { releases = []; message = "Search again with the updated fields." }
        }
        .confirmationDialog("Write the reviewed changes to \(edits.count) files?", isPresented: $confirmWrite) {
            Button("Write Missing Tags and Artwork") { action = .write }
            Button("Cancel", role: .cancel) {}
        }
        .task(id: action) { await run(action) }
    }

    @MainActor private func run(_ operation: Action) async {
        guard operation != .idle else { return }
        do {
            switch operation {
            case .scan:
                let scanned = try await LookupFile.scan(folder)
                try Task.checkCancellation()
                files = scanned
                func common(_ key: String) -> String? {
                    let values = Set(scanned.compactMap { $0.value(key) })
                    return values.count == 1 ? values.first : nil
                }
                query = AlbumQuery(album: common("ALBUM") ?? folder.lastPathComponent, artist: common("ALBUMARTIST") ?? common("ARTIST") ?? "",
                                   barcode: common("BARCODE") ?? "", catalog: common("CATALOGNUMBER") ?? "")
                message = "\(files.count) local audio files."
            case .search:
                releases = []
                message = "Looking up release editions…"
                let found = try await AlbumLookupAPI.shared.search(query, files: files)
                try Task.checkCancellation()
                releases = found
                message = found.isEmpty ? "No releases found. Try fewer fields or another spelling." : "Choose the matching edition to preview."
            case .cover(let id):
                let result = try await AlbumLookupAPI.shared.frontCover(id)
                try Task.checkCancellation()
                cover = result
                message = result == nil ? "No front cover available for this edition." : ""
            case .write:
                let pending = edits
                var saved = 0
                var errors: [String] = []
                for edit in pending {
                    message = "Writing \(edit.id.lastPathComponent)…"
                    do { try await edit.write(); saved += 1 }
                    catch { errors.append("\(edit.id.lastPathComponent): \(error.localizedDescription)") }
                }
                if saved > 0 { appState.refreshFiles() }
                writeComplete = true
                message = (["Updated \(saved) of \(pending.count) files."] + errors).joined(separator: "\n")
            case .idle: return
            }
        } catch {
            guard !Task.isCancelled else { return }
            message = error.localizedDescription
        }
        if !Task.isCancelled { action = .idle }
    }
}
