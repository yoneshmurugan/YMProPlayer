// FolderRecursionTests.swift
// ytsplayerTests

import XCTest
import GRDB
@testable import YM_Pro

final class FolderRecursionTests: XCTestCase {

    private var tempDir: URL!
    private var db: DatabasePool!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderRecursionTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempDir = base

        var config = Configuration()
        config.prepareDatabase { dbConn in
            try dbConn.execute(sql: "PRAGMA journal_mode = WAL")
            try dbConn.execute(sql: "PRAGMA foreign_keys = ON")
        }
        db = try DatabasePool(path: base.appendingPathComponent("folder_test.db").path, configuration: config)
        try AppDatabase.migrate(db)
    }

    override func tearDownWithError() throws {
        db = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testFetchTracksRecursivelyEscapesWildcardsAndUsesNaturalOrder() throws {
        let targetFolder = tempDir.appendingPathComponent("100%_Jazz\\Live", isDirectory: true)
        let siblingSimilarFolder = tempDir.appendingPathComponent("100X_Jazz/Live", isDirectory: true)
        let nestedDisc1 = targetFolder.appendingPathComponent("Disc 1", isDirectory: true)
        let nestedDisc2 = targetFolder.appendingPathComponent("Disc 2", isDirectory: true)

        try db.write { dbConn in
            let paths = [
                nestedDisc2.appendingPathComponent("Track 10.flac").path,
                nestedDisc1.appendingPathComponent("Track 2.flac").path,
                nestedDisc1.appendingPathComponent("Track 10.flac").path,
                nestedDisc1.appendingPathComponent("Track 1.flac").path,
                // Sibling path that would falsely match if '%' or '_' or '\\' were unescaped in LIKE
                siblingSimilarFolder.appendingPathComponent("Impostor.flac").path
            ]

            for (idx, path) in paths.enumerated() {
                try dbConn.execute(
                    sql: """
                    INSERT INTO tracks (filePath, title, trackNumber, discNumber, duration, sampleRate, bitDepth, channels)
                    VALUES (?, ?, ?, 1, 180.0, 44100, 16, 2)
                    """,
                    arguments: [path, "Track \(idx)", idx + 1]
                )
            }
        }

        let results = try db.fetchTracksRecursively(inFolder: targetFolder.path)
        XCTAssertEqual(results.count, 4, "Wildcard sibling folder must not match")
        XCTAssertEqual(
            results.map { URL(fileURLWithPath: $0.filePath).lastPathComponent },
            ["Track 1.flac", "Track 2.flac", "Track 10.flac", "Track 10.flac"]
        )
        XCTAssertTrue(results[0].filePath.contains("Disc 1"))
        XCTAssertTrue(results[1].filePath.contains("Disc 1"))
        XCTAssertTrue(results[2].filePath.contains("Disc 1"))
        XCTAssertTrue(results[3].filePath.contains("Disc 2"))
    }
}
