import Foundation
import ImageIO
import UniformTypeIdentifiers

struct LookupError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct AlbumQuery: Equatable {
    var album = ""
    var artist = ""
    var barcode = ""
    var catalog = ""

    var expression: String {
        [("release", album), ("artist", artist), ("barcode", barcode), ("catno", catalog)].compactMap { key, raw in
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            let escaped = value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            return "\(key):\"\(escaped)\""
        }.joined(separator: " AND ")
    }
}

struct MBRelease: Decodable, Identifiable {
    struct Credit: Decodable { let name: String; let joinphrase: String? }
    struct LabelInfo: Decodable {
        struct Label: Decodable { let name: String }
        let label: Label?
        let catalog: String?
        enum CodingKeys: String, CodingKey { case label, catalog = "catalog-number" }
    }
    struct Track: Decodable, Identifiable {
        let id: UUID
        let title: String
        let position: Int
        let length: Int?
        let credit: [Credit]?
        enum CodingKeys: String, CodingKey { case id, title, position, length, credit = "artist-credit" }
    }
    struct Medium: Decodable { let position: Int; let format: String?; let tracks: [Track] }
    let id: UUID
    let title: String
    let date, country, barcode, disambiguation: String?
    let credit: [Credit]
    let labels: [LabelInfo]?
    let media: [Medium]
    enum CodingKeys: String, CodingKey {
        case id, title, date, country, barcode, disambiguation, media, credit = "artist-credit", labels = "label-info"
    }
    static func artist(_ credits: [Credit]) -> String { credits.map { $0.name + ($0.joinphrase ?? "") }.joined() }
    var tracks: [Track] { media.flatMap(\.tracks) }
    var edition: String {
        [Self.artist(credit), date, country, labels?.first?.label?.name, labels?.first?.catalog, barcode,
         disambiguation, media.compactMap(\.format).joined(separator: "+"), "\(media.count) disc(s), \(tracks.count) tracks"]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

actor AlbumLookupAPI {
    static let shared = AlbumLookupAPI()
    private let session: URLSession
    private var nextRequest = ContinuousClock.now
    init(session: URLSession = .shared) { self.session = session }

    private func musicBrainz<T: Decodable>(_ path: String, _ items: [URLQueryItem]) async throws -> T {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "musicbrainz.org"
        components.path = "/ws/2/release/" + path
        components.queryItems = items + [.init(name: "fmt", value: "json")]
        // A literal '+' in a catalog number or album title is not a form-encoded space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw LookupError("Invalid MusicBrainz query.") }
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.setValue("MediaTagger/0.1 (https://github.com/Miraculeux/MediaTagger)", forHTTPHeaderField: "User-Agent")
        var retried = false
        while true {
            while ContinuousClock.now < nextRequest { try await Task.sleep(until: nextRequest, clock: .continuous) }
            try Task.checkCancellation()
            nextRequest = .now.advanced(by: .seconds(1))
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, [429, 503].contains(http.statusCode) {
                let delay = max(1, Int(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 2)
                // Long outages should surface immediately rather than trapping the user in a retry.
                if delay <= 30 {
                    nextRequest = max(nextRequest, .now.advanced(by: .seconds(delay)))
                    if !retried { retried = true; continue }
                }
            }
            try Self.check(response, source: "MusicBrainz")
            return try JSONDecoder().decode(T.self, from: data)
        }
    }

    func search(_ query: AlbumQuery, files: [LookupFile]) async throws -> [MBRelease] {
        struct Hit: Decodable { let id: UUID }
        struct Results: Decodable { let releases: [Hit] }
        guard !query.expression.isEmpty else { throw LookupError("Enter an album, artist, barcode or catalog number.") }
        let hits: Results = try await musicBrainz("", [.init(name: "query", value: query.expression), .init(name: "limit", value: "5")])
        var releases: [MBRelease] = []
        for hit in hits.releases {
            let release: MBRelease = try await musicBrainz(hit.id.uuidString.lowercased(),
                [.init(name: "inc", value: "recordings artist-credits labels")])
            releases.append(release)
        }
        return releases.sorted { AlbumMatch.rank($0, files) < AlbumMatch.rank($1, files) }
    }

    static func check(_ response: URLResponse, source: String) throws {
        guard let http = response as? HTTPURLResponse else { throw LookupError("Invalid response from \(source).") }
        guard (200..<300).contains(http.statusCode) else {
            throw LookupError("\(source): HTTP \(http.statusCode) (\(HTTPURLResponse.localizedString(forStatusCode: http.statusCode))).")
        }
    }

    func frontCover(_ id: UUID) async throws -> LookupCover? {
        let url = URL(string: "https://coverartarchive.org")!.appendingPathComponent("release")
            .appendingPathComponent(id.uuidString.lowercased()).appendingPathComponent("front-500")
        let (data, response) = try await session.data(from: url)
        if (response as? HTTPURLResponse)?.statusCode == 404 { return nil }
        try Self.check(response, source: "Cover Art Archive")
        guard let image = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(image) > 0,
              let type = CGImageSourceGetType(image), let mime = UTType(type as String)?.preferredMIMEType,
              ["image/png", "image/jpeg"].contains(mime) else { throw LookupError("Unsupported cover image.") }
        return LookupCover(data: data, mime: mime)
    }
}

struct LookupCover { let data: Data; let mime: String }

struct LookupFile: Identifiable {
    struct Stamp: Equatable {
        let inode: UInt64?
        let bytes: Int
        let modified: Date

        static func read(_ url: URL) throws -> Self {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular, let bytes = attrs[.size] as? Int,
                  let modified = attrs[.modificationDate] as? Date else { throw LookupError("Not a readable regular file: \(url.lastPathComponent)") }
            return Self(inode: attrs[.systemFileNumber] as? UInt64, bytes: bytes, modified: modified)
        }
    }
    let id: URL
    let tags: [MediaMetadata.Tag]
    let hasCover: Bool
    let seconds: Double?
    let folderDisc: Int?
    let stamp: Stamp

    func value(_ key: String) -> String? {
        tags.first { $0.key.caseInsensitiveCompare(key) == .orderedSame && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?.value
    }
    func number(_ key: String) -> Int? {
        value(key)?.components(separatedBy: "/").first.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }
    var disc: Int? { number("DISCNUMBER") ?? folderDisc }

    static func scan(_ folder: URL) async throws -> [Self] {
        let extensions: Set<String> = ["flac", "mp3", "m4a", "m4b", "alac", "aiff", "aif", "aifc", "mka", "dsf", "dff"]
        func children(_ url: URL) throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
                                                        options: [.skipsHiddenFiles]).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }
        var urls: [(URL, Int?)] = []
        func collect(_ url: URL, disc: Int?) throws {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey])
            guard values.isSymbolicLink != true else { return }
            if values.isRegularFile == true, extensions.contains(url.pathExtension.lowercased()) { urls.append((url, disc)) }
            else if values.isDirectory == true, disc == nil,
                    let match = url.lastPathComponent.lowercased().wholeMatch(of: #/(?:cd|disc|disk)[ _-]*(\d+)/#),
                    let n = Int(match.1), n > 0 {
                for child in try children(url) { try collect(child, disc: n) }
            }
        }
        for url in try children(folder) { try collect(url, disc: nil) }
        var result: [Self] = []
        for (url, disc) in urls {
            try Task.checkCancellation()
            do {
                let stamp = try Stamp.read(url)
                let (md, info) = try await MetadataService().readAll(url)
                result.append(Self(id: url, tags: md.tags, hasCover: md.coverArt != nil, seconds: info.durationSeconds, folderDisc: disc, stamp: stamp))
            } catch is CancellationError { throw CancellationError() }
            catch { throw LookupError("\(url.lastPathComponent): \(error.localizedDescription)") }
        }
        guard !result.isEmpty else { throw LookupError("No writable audio files in this folder or its numbered disc folders.") }
        return result
    }
}

enum AlbumMatch {
    static func rank(_ release: MBRelease, _ files: [LookupFile]) -> (Int, Int, Double) {
        let local = files.compactMap(\.seconds).filter { $0.isFinite && $0 > 0 }.sorted()
        let remote = release.tracks.compactMap(\.length).map { Double($0) / 1000 }.sorted()
        let delta = !local.isEmpty && local.count == remote.count ? zip(local, remote).reduce(0.0) { $0 + abs($1.0 - $1.1) } : .infinity
        return (abs(files.count - release.tracks.count), abs(Set(files.map { $0.disc ?? 1 }).count - release.media.count), delta)
    }

    static func suggestions(_ release: MBRelease, files: [LookupFile]) -> [URL: UUID] {
        var result: [URL: UUID] = [:]
        for file in files {
            let title = file.value("TITLE") ?? FilenameCleaner.title(from: file.id.lastPathComponent)
                let candidates = release.media.filter { medium in file.disc.map { $0 == medium.position } ?? true }.flatMap(\.tracks)
            let byTitle = candidates.filter { $0.title.localizedCaseInsensitiveCompare(title) == .orderedSame }
            let number = file.number("TRACKNUMBER")
            let matches = byTitle.filter { number == nil || $0.position == number }
            if matches.count == 1 { result[file.id] = matches[0].id }
            else if byTitle.isEmpty, file.value("TITLE") == nil, let number {
                let numbered = candidates.filter { $0.position == number }
                if numbered.count == 1, let length = numbered[0].length, let seconds = file.seconds,
                   abs(Double(length) / 1000 - seconds) <= 2 { result[file.id] = numbered[0].id }
            }
        }
        let counts = Dictionary(grouping: result.values, by: { $0 })
        return result.filter { counts[$0.value]?.count == 1 }
    }
}

struct LookupEdit: Identifiable {
    let file: LookupFile
    let fields: [(key: String, value: String)]
    let cover: LookupCover?
    var id: URL { file.id }
    var hasChanges: Bool { !fields.isEmpty || cover != nil }

    init?(file: LookupFile, release: MBRelease, trackID: UUID?, cover: LookupCover?) {
        guard let medium = release.media.first(where: { $0.tracks.contains { $0.id == trackID } }),
              let track = medium.tracks.first(where: { $0.id == trackID }) else { return nil }
        self.file = file
        self.cover = file.hasCover ? nil : cover
        let values: [(String, String?)] = [
            ("TITLE", track.title), ("ARTIST", track.credit.map(MBRelease.artist)), ("ALBUM", release.title),
            ("ALBUMARTIST", MBRelease.artist(release.credit)), ("DATE", release.date), ("DISCNUMBER", String(medium.position)),
            ("DISCTOTAL", String(release.media.count)), ("TRACKNUMBER", String(track.position)), ("TRACKTOTAL", String(medium.tracks.count)),
            ("LABEL", release.labels?.first?.label?.name), ("CATALOGNUMBER", release.labels?.first?.catalog), ("BARCODE", release.barcode)
        ]
        fields = values.compactMap { key, value in
            guard file.value(key) == nil, let value, !value.isEmpty else { return nil }
            return (key, value)
        }
    }

    func write() async throws {
        let service = MetadataService()
        var md = try await service.read(id)
        // Recheck the preview against disk: an external tagger could have edited the file.
        guard try LookupFile.Stamp.read(id) == file.stamp,
              !fields.contains(where: { field in md.tags.contains { tag in
                  tag.key.caseInsensitiveCompare(field.key) == .orderedSame && !tag.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              } }), cover == nil || md.coverArt == nil else {
            throw LookupError("File changed since preview. Look up this folder again.")
        }
        for (key, value) in fields { md.setTag(key, value) }
        if let cover { md.coverArt = cover.data; md.coverMimeType = cover.mime }
        try service.write(md, to: id)
    }
}
