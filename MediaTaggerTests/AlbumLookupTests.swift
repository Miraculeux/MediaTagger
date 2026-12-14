import XCTest
@testable import MediaTagger

private let releaseJSON = """
{"id":"00000000-0000-0000-0000-000000000001","title":"Edition","artist-credit":[{"name":"A","joinphrase":" & "},{"name":"B"}],
"date":"2020","country":"GB","barcode":"123","label-info":[{"label":{"name":"Label"},"catalog-number":"C+1"}],
"media":[{"position":1,"format":"CD","tracks":[{"id":"00000000-0000-0000-0000-000000000002","position":1,
"title":"Intro","length":120000,"artist-credit":[{"name":"Performer"}]}]}]}
"""

private final class AlbumProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let body: String
        var status = 200
        if url.host == "coverartarchive.org" {
            XCTAssertTrue(url.path.hasSuffix("/front-500"))
            status = 404; body = ""
        } else if items.contains(where: { $0.name == "query" }) {
            XCTAssertEqual(url.host, "musicbrainz.org")
            XCTAssertTrue(request.value(forHTTPHeaderField: "User-Agent")?.contains("MediaTagger") == true)
            XCTAssertEqual(items.first { $0.name == "query" }?.value, #"release:"A \"title\"" AND catno:"C+1""#)
            body = #"{"releases":[{"id":"00000000-0000-0000-0000-000000000001"}]}"#
        } else {
            XCTAssertEqual(items.first { $0.name == "inc" }?.value, "recordings artist-credits labels")
            body = releaseJSON
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class AlbumLookupTests: XCTestCase {
    func testReleaseLookupEscapesSearchFieldsAndHandlesMissingArtwork() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AlbumProtocol.self]
        let api = AlbumLookupAPI(session: URLSession(configuration: config))
        let hits = try await api.search(.init(album: #"A "title""#, catalog: "C+1"), files: [])
        let release = try XCTUnwrap(hits.first)
        XCTAssertEqual(MBRelease.artist(release.credit), "A & B")
        XCTAssertEqual(release.labels?.first?.catalog, "C+1")
        let art = try await api.frontCover(release.id)
        XCTAssertNil(art)
    }

    func testPreviewAndConfirmedWritePreserveLocalDataAndRejectStaleFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let disc = folder.appendingPathComponent("CD1")
        try FileManager.default.createDirectory(at: disc, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = disc.appendingPathComponent("01 Intro.mp3")
        let audio = Data("TEST AUDIO".utf8)
        let originalCover = Data("ORIGINAL".utf8)
        try audio.write(to: url)
        try ID3v2File.write(url: url, entries: [("ARTIST", "Keep artist"), ("COMMENT", "Keep note")], cover: (originalCover, "image/png"))
        let before = try Data(contentsOf: url)
        let files = try await LookupFile.scan(folder)
        let file = try XCTUnwrap(files.first)
        XCTAssertEqual(file.folderDisc, 1)
        let release = try JSONDecoder().decode(MBRelease.self, from: Data(releaseJSON.utf8))
        let track = try XCTUnwrap(release.tracks.first)
        XCTAssertEqual(AlbumMatch.suggestions(release, files: files)[file.id], track.id)
        let edit = try XCTUnwrap(LookupEdit(file: file, release: release, trackID: track.id, cover: .init(data: Data(), mime: "image/png")))
        XCTAssertNil(edit.cover)
        XCTAssertFalse(edit.fields.contains { $0.key == "ARTIST" })
        XCTAssertEqual(try Data(contentsOf: url), before)
        try await edit.write()
        let after = try await MetadataService().read(url)
        XCTAssertEqual(after.artist, "Keep artist")
        XCTAssertEqual(after.first("COMMENT"), "Keep note")
        XCTAssertEqual(after.title, "Intro")
        XCTAssertEqual(after.coverArt, originalCover)
        XCTAssertEqual(try Data(contentsOf: url).suffix(audio.count), audio)
        do {
            try await edit.write()
            XCTFail("Stale edits must not be written")
        } catch is LookupError {}
    }

    func testAmbiguousAssignmentsAreSkippedAndDurationBreaksEditionTie() throws {
        let release = try JSONDecoder().decode(MBRelease.self, from: Data(releaseJSON.utf8))
        let other = try JSONDecoder().decode(MBRelease.self, from: Data(releaseJSON.replacingOccurrences(of: "120000", with: "180000").utf8))
        func file(_ path: String) -> LookupFile {
            LookupFile(id: URL(fileURLWithPath: path), tags: [.init(key: "TITLE", value: "Intro")], hasCover: false,
                       seconds: 121, folderDisc: nil, stamp: .init(inode: nil, bytes: 0, modified: .distantPast))
        }
        let first = file("/one.mp3")
        XCTAssertTrue(AlbumMatch.rank(release, [first]) < AlbumMatch.rank(other, [first]))
        XCTAssertTrue(AlbumMatch.suggestions(release, files: [first, file("/two.mp3")]).isEmpty)
    }

    func testMissingCoverIsOnlyEmbeddedWhenIncluded() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp3")
        try Data("TEST AUDIO".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = LookupFile(id: url, tags: [], hasCover: false, seconds: nil, folderDisc: nil, stamp: try .read(url))
        let release = try JSONDecoder().decode(MBRelease.self, from: Data(releaseJSON.utf8))
        let track = try XCTUnwrap(release.tracks.first)
        let data = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="))
        XCTAssertNil(LookupEdit(file: file, release: release, trackID: track.id, cover: nil)?.cover)
        let edit = try XCTUnwrap(LookupEdit(file: file, release: release, trackID: track.id, cover: .init(data: data, mime: "image/png")))
        try await edit.write()
        let stored = try await MetadataService().read(url)
        XCTAssertEqual(stored.coverArt, data)
        XCTAssertEqual(stored.coverMimeType, "image/png")
    }
}
