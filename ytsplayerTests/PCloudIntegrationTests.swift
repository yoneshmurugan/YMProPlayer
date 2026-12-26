// PCloudIntegrationTests.swift
// ytsplayerTests
//
// Self-contained integration tests for pCloud URL/OAuth normalization, mock URLProtocol API client,
// TagLib HTTP Range stream metadata extraction, DB schema v13 & CloudMediaURI, cloud scanner sync
// & local prune isolation, rolling LRU stream cache, and cloud playback helper logic.

import XCTest
import Foundation
import GRDB
@testable import YM_Pro

final class PCloudIntegrationTests: XCTestCase {

    private var tempDir: URL!
    private var db: DatabasePool!
    private var defaultsSuiteName: String!
    private var isolatedDefaults: UserDefaults!
    private var keychainService: String!
    private var tokenStore: PCloudTokenStore!

    override func setUpWithError() throws {
        try super.setUpWithError()

        MockPCloudURLState.shared.reset()

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("YMProPCloudTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempDir = base

        var config = Configuration()
        config.prepareDatabase { dbConn in
            try dbConn.execute(sql: "PRAGMA journal_mode = WAL")
            try dbConn.execute(sql: "PRAGMA synchronous = NORMAL")
            try dbConn.execute(sql: "PRAGMA foreign_keys = ON")
        }
        let dbURL = base.appendingPathComponent("pcloud_test_library.db")
        db = try DatabasePool(path: dbURL.path, configuration: config)
        try AppDatabase.migrate(db)

        defaultsSuiteName = "com.yonesh.ympro.tests.pcloud.\(UUID().uuidString)"
        isolatedDefaults = UserDefaults(suiteName: defaultsSuiteName)!
        isolatedDefaults.removePersistentDomain(forName: defaultsSuiteName)

        keychainService = "com.yonesh.ympro.tests.keychain.\(UUID().uuidString)"
        tokenStore = PCloudTokenStore(
            service: keychainService,
            defaults: isolatedDefaults,
            infoDictionary: [:]
        )
    }

    override func tearDownWithError() throws {
        MockPCloudURLState.shared.reset()
        try? tokenStore?.deleteAllCredentials()
        tokenStore = nil
        if let defaultsSuiteName {
            isolatedDefaults?.removePersistentDomain(forName: defaultsSuiteName)
        }
        isolatedDefaults = nil
        defaultsSuiteName = nil
        keychainService = nil
        db = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    // MARK: - 1. URL & OAuth Normalization

    func testPubLinkTargetParsingAndRegionNormalization() throws {
        let httpShort = try PCloudPubLinkTarget.parse("http://u.pc.cd/SLurtalK")
        XCTAssertEqual(httpShort.code, "SLurtalK")
        XCTAssertNil(httpShort.preferredRegion)
        XCTAssertEqual(httpShort.originalURLString, "http://u.pc.cd/SLurtalK")

        let httpsShort = try PCloudPubLinkTarget.parse("https://u.pc.cd/SLurtalK")
        XCTAssertEqual(httpsShort.code, "SLurtalK")
        XCTAssertNil(httpsShort.preferredRegion)
        XCTAssertEqual(httpsShort.originalURLString, "https://u.pc.cd/SLurtalK")

        let usLink = try PCloudPubLinkTarget.parse(
            "https://u.pcloud.link/publink/show?code=kZhMjeJZhm64Rz45ymYvzTtSTioUiyJVsPQ"
        )
        XCTAssertEqual(usLink.code, "kZhMjeJZhm64Rz45ymYvzTtSTioUiyJVsPQ")
        XCTAssertEqual(usLink.preferredRegion, .us)

        let euLink = try PCloudPubLinkTarget.parse("https://e.pcloud.link/publink/show?code=XYZ123")
        XCTAssertEqual(euLink.code, "XYZ123")
        XCTAssertEqual(euLink.preferredRegion, .eu)

        let myUS = try PCloudPubLinkTarget.parse("https://my.pcloud.com/publink/show?code=ABCD")
        XCTAssertEqual(myUS.code, "ABCD")
        XCTAssertEqual(myUS.preferredRegion, .us)

        let myEU = try PCloudPubLinkTarget.parse("https://e.pcloud.com/publink/show?code=ABCD")
        XCTAssertEqual(myEU.code, "ABCD")
        XCTAssertEqual(myEU.preferredRegion, .eu)

        let fragmentLink = try PCloudPubLinkTarget.parse("https://e.pcloud.com/#page=publink&code=FRAG9876")
        XCTAssertEqual(fragmentLink.code, "FRAG9876")
        XCTAssertEqual(fragmentLink.preferredRegion, .eu)

        let rawCode = try PCloudPubLinkTarget.parse("kZhMjeJZhm64Rz45ymYvzTtSTioUiyJVsPQ")
        XCTAssertEqual(rawCode.code, "kZhMjeJZhm64Rz45ymYvzTtSTioUiyJVsPQ")
        XCTAssertNil(rawCode.preferredRegion)

        let webShort = PCloudAPIClient.webPubLinkURL(targetOrCode: "http://u.pc.cd/SLurtalK")
        XCTAssertEqual(webShort?.absoluteString, "https://u.pc.cd/SLurtalK")

        let invalidInputs = [
            "",
            "   \n  ",
            "abc",
            "https://example.com/publink/show?code=XYZ123",
            "https://u.pcloud.link/publink/show",
            "https://my.pcloud.com/publink/show?code=ABC",
            "not a valid share code!"
        ]
        for invalid in invalidInputs {
            XCTAssertThrowsError(try PCloudPubLinkTarget.parse(invalid), "Expected failure for \(invalid)") { error in
                XCTAssertEqual(error as? PCloudAPIError, .unsupportedFormat)
            }
        }
    }

    func testOAuthCallbackURLParsingAndAuthorizationURL() throws {
        let usAuthURL = try PCloudOAuthManager.authorizationURL(region: .us, clientID: "client_123")
        XCTAssertEqual(usAuthURL.host, "my.pcloud.com")
        XCTAssertEqual(usAuthURL.path, "/oauth2/authorize")
        let usComponents = try XCTUnwrap(URLComponents(url: usAuthURL, resolvingAgainstBaseURL: false))
        let usQuery = Dictionary(uniqueKeysWithValues: (usComponents.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(usQuery["client_id"], "client_123")
        XCTAssertEqual(usQuery["response_type"], "token")
        XCTAssertEqual(usQuery["redirect_uri"], "ympro://oauth")

        let euAuthURL = try PCloudOAuthManager.authorizationURL(region: .eu, clientID: "client_456")
        XCTAssertEqual(euAuthURL.host, "e.pcloud.com")

        XCTAssertThrowsError(try PCloudOAuthManager.authorizationURL(region: .us, clientID: "   ")) { error in
            XCTAssertEqual(error as? PCloudAPIError, .missingClientID)
        }

        let usCallback = try XCTUnwrap(URL(string: "ympro://oauth#access_token=tok_us_99&userid=42001&locationid=1"))
        let parsedUS = try PCloudOAuthManager.parseOAuthCallbackURL(usCallback, fallbackRegion: .eu)
        XCTAssertEqual(parsedUS.accessToken, "tok_us_99")
        XCTAssertEqual(parsedUS.userId, "42001")
        XCTAssertEqual(parsedUS.region, .us)

        let euCallback = try XCTUnwrap(URL(string: "ympro://oauth#access_token=tok_eu_88&userid=99002&locationid=2"))
        let parsedEU = try PCloudOAuthManager.parseOAuthCallbackURL(euCallback, fallbackRegion: .us)
        XCTAssertEqual(parsedEU.accessToken, "tok_eu_88")
        XCTAssertEqual(parsedEU.userId, "99002")
        XCTAssertEqual(parsedEU.region, .eu)

        let deniedCallback = try XCTUnwrap(URL(string: "ympro://oauth#error=access_denied&error_description=Cancelled"))
        XCTAssertThrowsError(try PCloudOAuthManager.parseOAuthCallbackURL(deniedCallback)) { error in
            XCTAssertEqual(error as? PCloudAPIError, .authCancelled)
        }

        let serverErrCallback = try XCTUnwrap(URL(string: "ympro://oauth#error=server_error"))
        XCTAssertThrowsError(try PCloudOAuthManager.parseOAuthCallbackURL(serverErrCallback)) { error in
            XCTAssertEqual(error as? PCloudAPIError, .invalidRedirect)
        }

        let missingTokenCallback = try XCTUnwrap(URL(string: "ympro://oauth#userid=42001&locationid=1"))
        XCTAssertThrowsError(try PCloudOAuthManager.parseOAuthCallbackURL(missingTokenCallback)) { error in
            XCTAssertEqual(error as? PCloudAPIError, .invalidRedirect)
        }
    }

    // MARK: - 2. Mock URLProtocol pCloud API Client

    func testListFolderNonRecursiveFolderIdAndRecursivePath() async throws {
        let client = makeMockAPIClient()

        MockPCloudURLState.shared.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })

            if query["recursive"] == "0" {
                let json = #"""
                {
                  "result": 0,
                  "metadata": {
                    "name": "HiRes Root",
                    "isfolder": true,
                    "folderid": 1234,
                    "contents": [
                      {
                        "name": "SubAlbum",
                        "isfolder": true,
                        "folderid": 5678,
                        "contents": [
                          {
                            "name": "IgnoredWhenNonRecursive.flac",
                            "isfolder": false,
                            "fileid": 9999,
                            "size": 1024
                          }
                        ]
                      },
                      {
                        "name": "01_Opening.flac",
                        "isfolder": false,
                        "fileid": 9001,
                        "parentfolderid": 1234,
                        "size": 365198,
                        "hash": 1844674407370955161,
                        "modified": 1735200000,
                        "contenttype": "audio/flac"
                      }
                    ]
                  }
                }
                """#
                return (Self.httpResponse(url: url, statusCode: 200), Data(json.utf8))
            } else {
                let json = #"""
                {
                  "result": 0,
                  "metadata": {
                    "name": "Music",
                    "isfolder": true,
                    "folderid": 500,
                    "contents": [
                      {
                        "name": "Artist One",
                        "isfolder": true,
                        "folderid": 501,
                        "contents": [
                          {
                            "name": "Album A",
                            "isfolder": true,
                            "folderid": 502,
                            "contents": [
                              {
                                "name": "02_Deep.flac",
                                "isfolder": false,
                                "fileid": 9002,
                                "parentfolderid": 502,
                                "size": 524288,
                                "hash": 444555666,
                                "modified": "Sat, 26 Dec 2026 12:00:00 +0000",
                                "contenttype": "audio/flac"
                              }
                            ]
                          }
                        ]
                      },
                      {
                        "name": "RootTrack.flac",
                        "isfolder": false,
                        "fileid": 9003,
                        "parentfolderid": 500,
                        "size": 111222
                      }
                    ]
                  }
                }
                """#
                return (Self.httpResponse(url: url, statusCode: 200), Data(json.utf8))
            }
        }

        let nonRecursive = try await client.listFolder(
            apiHost: "api.pcloud.com",
            accessToken: "oauth_token_1",
            folderId: "1234",
            recursive: false
        )
        XCTAssertEqual(nonRecursive.folderName, "HiRes Root")
        XCTAssertEqual(nonRecursive.entries.count, 2)
        XCTAssertTrue(nonRecursive.entries[0].isFolder)
        XCTAssertEqual(nonRecursive.entries[0].folderId, "5678")
        XCTAssertFalse(nonRecursive.entries[1].isFolder)
        XCTAssertEqual(nonRecursive.entries[1].fileId, "9001")
        XCTAssertEqual(nonRecursive.entries[1].relativeFolderPath, "")
        XCTAssertEqual(nonRecursive.entries[1].hash, "1844674407370955161")
        XCTAssertEqual(nonRecursive.entries[1].modifiedAt, 1735200000)

        let recursive = try await client.listFolder(
            apiHost: "api.pcloud.com",
            accessToken: "oauth_token_1",
            folderId: "/Music",
            recursive: true
        )
        XCTAssertEqual(recursive.folderName, "Music")
        let files = recursive.entries.filter { !$0.isFolder }
        XCTAssertEqual(files.count, 2)
        let deep = try XCTUnwrap(files.first(where: { $0.fileId == "9002" }))
        XCTAssertEqual(deep.relativeFolderPath, "Artist One/Album A")
        XCTAssertEqual(deep.folderId, "502")
        XCTAssertNotNil(deep.modifiedAt)

        let rootFile = try XCTUnwrap(files.first(where: { $0.fileId == "9003" }))
        XCTAssertEqual(rootFile.relativeFolderPath, "")

        let requests = MockPCloudURLState.shared.recordedRequestsSnapshot()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].headers["Authorization"], "Bearer oauth_token_1")
        XCTAssertTrue(requests[0].url?.query?.contains("folderid=1234") == true)
        XCTAssertTrue(requests[0].url?.query?.contains("recursive=0") == true)
        XCTAssertTrue(requests[1].url?.query?.contains("path=/Music") == true)
        XCTAssertTrue(requests[1].url?.query?.contains("recursive=1") == true)
    }

    func testShowPubLinkRetriesEUHostOnError7002AndHandlesDouble7002() async throws {
        let client = makeMockAPIClient()

        MockPCloudURLState.shared.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            if url.host == "api.pcloud.com" {
                let notFound = #"{"result": 7002, "error": "Invalid link"}"#
                return (Self.httpResponse(url: url, statusCode: 200), Data(notFound.utf8))
            }
            let euSuccess = #"""
            {
              "result": 0,
              "metadata": {
                "name": "EU Shared Hi-Res",
                "isfolder": true,
                "folderid": 8800,
                "contents": [
                  {
                    "name": "Live",
                    "isfolder": true,
                    "folderid": 8801,
                    "contents": [
                      {
                        "name": "01_Berlin.flac",
                        "isfolder": false,
                        "fileid": 77001,
                        "parentfolderid": 8801,
                        "size": 365198,
                        "hash": 999888777
                      }
                    ]
                  }
                ]
              }
            }
            """#
            return (Self.httpResponse(url: url, statusCode: 200), Data(euSuccess.utf8))
        }

        let target = try PCloudPubLinkTarget.parse("http://u.pc.cd/SLurtalK")
        let result = try await client.showPubLink(target: target)
        XCTAssertEqual(result.apiHost, "eapi.pcloud.com")
        XCTAssertEqual(result.code, "SLurtalK")
        XCTAssertEqual(result.rootName, "EU Shared Hi-Res")
        let files = result.entries.filter { !$0.isFolder }
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].fileId, "77001")
        XCTAssertEqual(files[0].relativeFolderPath, "Live")

        let hosts = MockPCloudURLState.shared.recordedRequestsSnapshot().compactMap { $0.url?.host }
        XCTAssertEqual(hosts, ["api.pcloud.com", "eapi.pcloud.com"])

        // Both US and EU returning 7002 must surface .linkNotFound
        MockPCloudURLState.shared.reset()
        MockPCloudURLState.shared.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            let notFound = #"{"result": 7002, "error": "Invalid link"}"#
            return (Self.httpResponse(url: url, statusCode: 200), Data(notFound.utf8))
        }

        do {
            _ = try await client.showPubLink(target: target)
            XCTFail("Expected PCloudAPIError.linkNotFound")
        } catch let error as PCloudAPIError {
            XCTAssertEqual(error, .linkNotFound)
        }
    }

    func testGetFileLinkGetPubLinkDownloadUploadOverwriteAndRangeRequests() async throws {
        let client = makeMockAPIClient()

        let localUploadURL = tempDir.appendingPathComponent("upload_sample.flac")
        let uploadBytes = Data("fLaC_MOCK_UPDATED_PAYLOAD_1234567890".utf8)
        try uploadBytes.write(to: localUploadURL)

        let rangePayload = Data((0..<4096).map { UInt8($0 & 0xFF) })

        MockPCloudURLState.shared.setHandler { request, bodyData in
            let url = try XCTUnwrap(request.url)
            switch url.path {
            case "/getfilelink":
                let json = #"""
                {
                  "result": 0,
                  "hosts": ["p-fra1.pcloud.com", "p-fra2.pcloud.com"],
                  "path": "/dl/test%20song.flac",
                  "expires": "Sat, 26 Dec 2026 22:00:00 +0000"
                }
                """#
                return (Self.httpResponse(url: url, statusCode: 200), Data(json.utf8))

            case "/getpublinkdownload":
                let json = #"""
                {
                  "result": 0,
                  "hosts": ["p-lax1.pcloud.com"],
                  "path": "/pub/public_track.flac",
                  "expires": 1798329600
                }
                """#
                return (Self.httpResponse(url: url, statusCode: 200), Data(json.utf8))

            case "/uploadfile":
                let bodyText = bodyData.flatMap { String(data: $0, encoding: .isoLatin1) } ?? ""
                XCTAssertTrue(bodyText.contains("name=\"file\"; filename=\"upload_sample.flac\""))
                XCTAssertTrue(bodyText.contains("fLaC_MOCK_UPDATED_PAYLOAD_1234567890"))
                let json = #"""
                {
                  "result": 0,
                  "fileids": [554433],
                  "metadata": [{
                    "name": "upload_sample.flac",
                    "isfolder": false,
                    "fileid": 554433,
                    "parentfolderid": 77,
                    "size": 36,
                    "hash": 99887766,
                    "modified": 1735201234
                  }]
                }
                """#
                return (Self.httpResponse(url: url, statusCode: 200), Data(json.utf8))

            case "/range_206":
                let rangeHeader = request.value(forHTTPHeaderField: "Range")
                XCTAssertEqual(rangeHeader, "bytes=1024-2047")
                let slice = rangePayload.subdata(in: 1024..<2048)
                return (Self.httpResponse(url: url, statusCode: 206), slice)

            case "/range_200":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=100-199")
                return (Self.httpResponse(url: url, statusCode: 200), rangePayload)

            default:
                return (Self.httpResponse(url: url, statusCode: 404), Data("Not Found".utf8))
            }
        }

        let fileLink = try await client.getFileLink(apiHost: "api.pcloud.com", accessToken: "tok_a", fileId: "42")
        XCTAssertEqual(fileLink.url.absoluteString, "https://p-fra1.pcloud.com/dl/test%20song.flac")
        XCTAssertNotNil(fileLink.expiresAt)

        let pubLink = try await client.getPubLinkDownload(apiHost: "eapi.pcloud.com", code: "SLurtalK", fileId: "77001")
        XCTAssertEqual(pubLink.url.absoluteString, "https://p-lax1.pcloud.com/pub/public_track.flac")
        XCTAssertEqual(pubLink.expiresAt?.timeIntervalSince1970 ?? 0, 1798329600, accuracy: 0.1)

        let uploaded = try await client.uploadFileOverwrite(
            apiHost: "api.pcloud.com",
            accessToken: "tok_a",
            folderId: "77",
            filename: "upload_sample.flac",
            localFileURL: localUploadURL
        )
        XCTAssertEqual(uploaded.fileId, "554433")
        XCTAssertEqual(uploaded.folderId, "77")
        XCTAssertEqual(uploaded.name, "upload_sample.flac")
        XCTAssertEqual(uploaded.size, 36)
        XCTAssertEqual(uploaded.hash, "99887766")

        let data206 = try await client.readByteRange(
            url: URL(string: "https://cdn-mock.pcloud.com/range_206")!,
            offset: 1024,
            length: 1024
        )
        XCTAssertEqual(data206, rangePayload.subdata(in: 1024..<2048))

        let data200 = try await client.readByteRange(
            url: URL(string: "https://cdn-mock.pcloud.com/range_200")!,
            offset: 100,
            length: 100
        )
        XCTAssertEqual(data200, rangePayload.subdata(in: 100..<200))

        let recorded = MockPCloudURLState.shared.recordedRequestsSnapshot()
        XCTAssertEqual(recorded[0].headers["Authorization"], "Bearer tok_a")
        XCTAssertNil(recorded[1].headers["Authorization"])
        XCTAssertEqual(recorded[2].method, "POST")
        XCTAssertTrue(recorded[2].url?.query?.contains("nopartial=1") == true)
        XCTAssertTrue(recorded[2].url?.query?.contains("renameifexists=0") == true)
        XCTAssertTrue(recorded[2].headers["Content-Type"]?.hasPrefix("multipart/form-data; boundary=") == true)
    }

    func testAPIClientErrorMappings2000And7005AndHTTPErrors() async throws {
        let client = makeMockAPIClient()

        // 2000 -> .invalidToken
        MockPCloudURLState.shared.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            return (Self.httpResponse(url: url, statusCode: 200), Data(#"{"result": 2000, "error": "Log in failed."}"#.utf8))
        }
        do {
            _ = try await client.fetchUserInfo(apiHost: "api.pcloud.com", accessToken: "bad")
            XCTFail("Expected invalidToken")
        } catch let error as PCloudAPIError {
            XCTAssertEqual(error, .invalidToken)
        }

        // 7005 -> .trafficLimitExceeded
        MockPCloudURLState.shared.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            return (Self.httpResponse(url: url, statusCode: 200), Data(#"{"result": 7005, "error": "Traffic limit exceeded."}"#.utf8))
        }
        do {
            _ = try await client.getPubLinkDownload(apiHost: "api.pcloud.com", code: "SLurtalK", fileId: "1")
            XCTFail("Expected trafficLimitExceeded")
        } catch let error as PCloudAPIError {
            XCTAssertEqual(error, .trafficLimitExceeded)
        }

        // Non-2xx HTTP 503 -> .httpError
        MockPCloudURLState.shared.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            return (Self.httpResponse(url: url, statusCode: 503), Data("Service Unavailable".utf8))
        }
        do {
            _ = try await client.getFileLink(apiHost: "api.pcloud.com", accessToken: "tok", fileId: "1")
            XCTFail("Expected httpError(503)")
        } catch let error as PCloudAPIError {
            XCTAssertEqual(error, .httpError(503, "Service Unavailable"))
        }

        // Non-2xx HTTP 401 embedding result 2000 -> .invalidToken
        MockPCloudURLState.shared.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            return (Self.httpResponse(url: url, statusCode: 401), Data(#"{"result": 2000, "error": "Unauthorized"}"#.utf8))
        }
        do {
            _ = try await client.listFolder(apiHost: "api.pcloud.com", accessToken: "expired")
            XCTFail("Expected invalidToken")
        } catch let error as PCloudAPIError {
            XCTAssertEqual(error, .invalidToken)
        }
    }

    // MARK: - 3. TagLib Byte-Range Stream Extraction

    func testExtractMetadataFromStreamOnRealFLACAndTaggedFLAC() throws {
        let flacURL = Self.precisionRingFLACURL()
        XCTAssertTrue(FileManager.default.fileExists(atPath: flacURL.path), "Missing fixture: \(flacURL.path)")

        let flacData = try Data(contentsOf: flacURL)
        let reader = StreamSliceReader(data: flacData)
        let rawCtx = Unmanaged.passUnretained(reader).toOpaque()

        var streamMeta = ExtractedTrackMetadata()
        let ok = ExtractMetadataFromStream(
            flacURL.lastPathComponent,
            UInt64(flacData.count),
            StreamSliceReader.callback,
            rawCtx,
            &streamMeta
        )
        defer { ExtractedMetadata_FreeArtwork(&streamMeta) }

        XCTAssertTrue(ok)
        XCTAssertEqual(streamMeta.sampleRate, 48_000)
        XCTAssertEqual(streamMeta.channels, 6)
        XCTAssertEqual(streamMeta.bitDepth, 24)
        XCTAssertEqual(streamMeta.duration, 2.8, accuracy: 0.02)
        XCTAssertGreaterThan(reader.callCount, 0)
        XCTAssertGreaterThan(reader.totalBytesRead, 0)
        XCTAssertLessThan(
            reader.totalBytesRead,
            flacData.count,
            "TagLib byte-range extraction should read header/metadata chunks without downloading the whole FLAC file"
        )

        // Compare directly against file-based ExtractFLACMetadata
        var fileMeta = ExtractedTrackMetadata()
        XCTAssertTrue(ExtractFLACMetadata(flacURL.path, &fileMeta))
        defer { ExtractedMetadata_FreeArtwork(&fileMeta) }
        XCTAssertEqual(streamMeta.sampleRate, fileMeta.sampleRate)
        XCTAssertEqual(streamMeta.channels, fileMeta.channels)
        XCTAssertEqual(streamMeta.bitDepth, fileMeta.bitDepth)
        XCTAssertEqual(streamMeta.duration, fileMeta.duration, accuracy: 0.001)

        // Copy fixture to tempDir, write explicit tags via TagLib, and verify full title/tag extraction via stream
        let taggedURL = tempDir.appendingPathComponent("Tagged_Precision_Ring_5_1.flac")
        try FileManager.default.copyItem(at: flacURL, to: taggedURL)
        let updated = UpdateFLACMetadata(
            taggedURL.path,
            "Precision Ring 5.1",
            "YM Pro Test",
            "Surround Suite",
            "YM Pro Test",
            2026,
            4,
            1,
            "Test Tone",
            nil,
            nil,
            nil,
            nil,
            0
        )
        XCTAssertTrue(updated)

        let taggedData = try Data(contentsOf: taggedURL)
        let taggedReader = StreamSliceReader(data: taggedData)
        let taggedCtx = Unmanaged.passUnretained(taggedReader).toOpaque()

        var taggedMeta = ExtractedTrackMetadata()
        let taggedOK = ExtractMetadataFromStream(
            taggedURL.lastPathComponent,
            UInt64(taggedData.count),
            StreamSliceReader.callback,
            taggedCtx,
            &taggedMeta
        )
        defer { ExtractedMetadata_FreeArtwork(&taggedMeta) }

        XCTAssertTrue(taggedOK)
        XCTAssertEqual(Self.readCString(taggedMeta.title, capacity: 512), "Precision Ring 5.1")
        XCTAssertEqual(Self.readCString(taggedMeta.artist, capacity: 512), "YM Pro Test")
        XCTAssertEqual(Self.readCString(taggedMeta.album, capacity: 512), "Surround Suite")
        XCTAssertEqual(taggedMeta.year, 2026)
        XCTAssertEqual(taggedMeta.trackNumber, 4)
        XCTAssertEqual(taggedMeta.sampleRate, 48_000)
        XCTAssertEqual(taggedMeta.channels, 6)
        XCTAssertEqual(taggedMeta.bitDepth, 24)
        XCTAssertEqual(taggedMeta.duration, 2.8, accuracy: 0.02)
        XCTAssertLessThan(taggedReader.totalBytesRead, taggedData.count)
    }

    func testExtractMetadataFromStreamHandlesEmptyTruncatedCorruptAndIOErrorCleanly() throws {
        // 1. Empty stream (totalLength == 0)
        let emptyReader = StreamSliceReader(data: Data())
        var emptyMeta = ExtractedTrackMetadata()
        let emptyOK = ExtractMetadataFromStream(
            "empty.flac",
            0,
            StreamSliceReader.callback,
            Unmanaged.passUnretained(emptyReader).toOpaque(),
            &emptyMeta
        )
        defer { ExtractedMetadata_FreeArtwork(&emptyMeta) }
        XCTAssertFalse(emptyOK)

        // 2. Empty virtual filename
        var noNameMeta = ExtractedTrackMetadata()
        let noNameOK = ExtractMetadataFromStream(
            "",
            1024,
            StreamSliceReader.callback,
            Unmanaged.passUnretained(emptyReader).toOpaque(),
            &noNameMeta
        )
        defer { ExtractedMetadata_FreeArtwork(&noNameMeta) }
        XCTAssertFalse(noNameOK)

        // 3. Truncated FLAC header (first 24 bytes only)
        let realData = try Data(contentsOf: Self.precisionRingFLACURL())
        let truncatedData = realData.prefix(24)
        let truncatedReader = StreamSliceReader(data: Data(truncatedData))
        var truncatedMeta = ExtractedTrackMetadata()
        let truncatedOK = ExtractMetadataFromStream(
            "truncated.flac",
            UInt64(truncatedData.count),
            StreamSliceReader.callback,
            Unmanaged.passUnretained(truncatedReader).toOpaque(),
            &truncatedMeta
        )
        defer { ExtractedMetadata_FreeArtwork(&truncatedMeta) }
        XCTAssertFalse(truncatedOK)

        // 4. Corrupt random-pattern payload
        let corruptData = Data(repeating: 0xAB, count: 4096)
        let corruptReader = StreamSliceReader(data: corruptData)
        var corruptMeta = ExtractedTrackMetadata()
        let corruptOK = ExtractMetadataFromStream(
            "corrupt.flac",
            UInt64(corruptData.count),
            StreamSliceReader.callback,
            Unmanaged.passUnretained(corruptReader).toOpaque(),
            &corruptMeta
        )
        defer { ExtractedMetadata_FreeArtwork(&corruptMeta) }
        XCTAssertFalse(corruptOK)

        // 5. I/O callback error (-1)
        let errorReader = StreamSliceReader(data: realData, forceError: true)
        var errorMeta = ExtractedTrackMetadata()
        let errorOK = ExtractMetadataFromStream(
            "io_error.flac",
            UInt64(realData.count),
            StreamSliceReader.callback,
            Unmanaged.passUnretained(errorReader).toOpaque(),
            &errorMeta
        )
        defer { ExtractedMetadata_FreeArtwork(&errorMeta) }
        XCTAssertFalse(errorOK)
        XCTAssertNil(errorMeta.artworkData)
        XCTAssertNil(errorMeta.lyricsData)
    }

    // MARK: - 4. Database Schema v13 & Cloud Scanner Isolation

    func testSchemaV13CloudSourcesCRUDVirtualChildrenAndCloudMediaURI() throws {
        let appliedMigrations = try db.read { conn in
            try String.fetchAll(conn, sql: "SELECT identifier FROM grdb_migrations")
        }
        XCTAssertTrue(appliedMigrations.contains("v13_cloud_sources"))

        // CloudMediaURI round-trips
        XCTAssertTrue(CloudMediaURI.isCloudURI("ymcloud://pcloud/src1/Album/01.flac"))
        XCTAssertFalse(CloudMediaURI.isCloudURI("/Users/music/01.flac"))
        XCTAssertEqual(CloudMediaURI.virtualRoot(sourceId: "/src/1/"), "ymcloud://pcloud/src_1")

        let builtURI = CloudMediaURI.virtualPath(sourceId: "src1", relativePath: "Artist/Album", fileName: "01.flac")
        XCTAssertEqual(builtURI, "ymcloud://pcloud/src1/Artist/Album/01.flac")
        let parsed = CloudMediaURI.parse(builtURI)
        XCTAssertEqual(parsed?.sourceId, "src1")
        XCTAssertEqual(parsed?.relativePath, "Artist/Album/01.flac")

        let rootBuilt = CloudMediaURI.virtualPath(sourceId: "src1", relativePath: "", fileName: "root.flac")
        XCTAssertEqual(rootBuilt, "ymcloud://pcloud/src1/root.flac")
        let parsedRoot = CloudMediaURI.parse("ymcloud://pcloud/src1")
        XCTAssertEqual(parsedRoot?.sourceId, "src1")
        XCTAssertEqual(parsedRoot?.relativePath, "")
        XCTAssertNil(CloudMediaURI.parse("/local/song.flac"))
        XCTAssertNil(CloudMediaURI.parse("ymcloud://pcloud/"))

        // cloud_sources CRUD
        let srcA = CloudSourceRecord(
            id: "srcA",
            provider: CloudProviderKind.pcloudOAuth.rawValue,
            accountId: "user_1",
            apiHost: "api.pcloud.com",
            rootIdentifier: "100",
            displayName: "Beta Cloud",
            virtualRoot: CloudMediaURI.virtualRoot(sourceId: "srcA"),
            lastSyncedAt: nil
        )
        let srcB = CloudSourceRecord(
            id: "srcB",
            provider: CloudProviderKind.pcloudPubLink.rawValue,
            accountId: nil,
            apiHost: "eapi.pcloud.com",
            rootIdentifier: "SLurtalK",
            displayName: "Alpha Share",
            virtualRoot: CloudMediaURI.virtualRoot(sourceId: "srcB"),
            lastSyncedAt: 1700000000
        )

        try db.upsertCloudSource(srcA)
        try db.upsertCloudSource(srcB)
        XCTAssertEqual(try db.fetchCloudSources().map(\.id), ["srcB", "srcA"])
        XCTAssertEqual(try db.fetchCloudSource(id: "srcA")?.providerKind, .pcloudOAuth)
        XCTAssertEqual(try db.fetchCloudSource(id: "srcB")?.providerKind, .pcloudPubLink)

        // Seed tracks under srcA and srcB to test virtual hierarchy + ON CONFLICT DO UPDATE preservation
        try db.write { conn in
            try conn.execute(sql: "INSERT INTO artists (name) VALUES ('Cloud Artist')")
            let artistId = conn.lastInsertedRowID
            try conn.execute(sql: "INSERT INTO albums (title, artistId, year) VALUES ('Cloud Album', ?, 2026)", arguments: [artistId])
            let albumId = conn.lastInsertedRowID

            let paths = [
                ("ymcloud://pcloud/srcA/Rock/01.flac", "Track 01", "srcA", "f1"),
                ("ymcloud://pcloud/srcA/Rock/02.flac", "Track 02", "srcA", "f2"),
                ("ymcloud://pcloud/srcA/Jazz/Sub/03.flac", "Track 03", "srcA", "f3"),
                ("ymcloud://pcloud/srcA/root_song.flac", "Root Song", "srcA", "f4"),
                ("ymcloud://pcloud/srcB/other.flac", "Other Song", "srcB", "f5")
            ]
            for (path, title, sourceId, fileId) in paths {
                try conn.execute(
                    sql: """
                        INSERT INTO tracks (
                            filePath, title, albumId, artistId, duration, sampleRate, bitDepth, channels,
                            cloudSourceId, cloudFileId
                        ) VALUES (?, ?, ?, ?, 180.0, 48000, 24, 2, ?, ?)
                        """,
                    arguments: [path, title, albumId, artistId, sourceId, fileId]
                )
            }
        }

        // Upserting srcA must NOT cascade-delete its child tracks
        var updatedSrcA = srcA
        updatedSrcA.displayName = "Beta Cloud Renamed"
        try db.upsertCloudSource(updatedSrcA)
        try db.updateCloudSourceSyncTimestamp(id: "srcA", syncedAt: 1766000000)
        XCTAssertEqual(try db.fetchCloudSource(id: "srcA")?.displayName, "Beta Cloud Renamed")
        XCTAssertEqual(try db.fetchCloudSource(id: "srcA")?.lastSyncedAt, 1766000000)
        XCTAssertEqual(try db.fetchCloudTrackIndex(forSourceId: "srcA").count, 4)

        // fetchCloudVirtualChildren hierarchy
        let rootChildren = try db.fetchCloudVirtualChildren(virtualPrefix: "ymcloud://pcloud")
        XCTAssertEqual(rootChildren.map(\.name), ["srcA", "srcB"])
        XCTAssertTrue(rootChildren.allSatisfy(\.isDirectory))

        let srcAChildren = try db.fetchCloudVirtualChildren(virtualPrefix: "ymcloud://pcloud/srcA")
        XCTAssertEqual(srcAChildren.map(\.name), ["Jazz", "Rock", "root_song.flac"])
        XCTAssertEqual(srcAChildren.map(\.isDirectory), [true, true, false])
        XCTAssertTrue(srcAChildren[2].track?.isCloudTrack == true)

        let rockChildren = try db.fetchCloudVirtualChildren(virtualPrefix: "ymcloud://pcloud/srcA/Rock/")
        XCTAssertEqual(rockChildren.map(\.name), ["01.flac", "02.flac"])
        XCTAssertTrue(rockChildren.allSatisfy { !$0.isDirectory && $0.track != nil })

        let recursiveSrcA = try db.fetchTracksRecursively(inFolder: "ymcloud://pcloud/srcA")
        XCTAssertEqual(recursiveSrcA.count, 4)

        // deleteCloudSource cascades tracks & cleans up
        try db.deleteCloudSource(id: "srcA")
        XCTAssertNil(try db.fetchCloudSource(id: "srcA"))
        XCTAssertEqual(try db.countAllTracks(), 1)
    }

    @MainActor
    func testCloudScannerSyncSkipUnchangedMovePruneAndLocalPruneIsolation() async throws {
        // Prepare real tagged FLAC bytes served over mock HTTP Range requests
        let sourceFLAC = Self.precisionRingFLACURL()
        let tagged1URL = tempDir.appendingPathComponent("cloud1.flac")
        let tagged2URL = tempDir.appendingPathComponent("cloud2.flac")
        try FileManager.default.copyItem(at: sourceFLAC, to: tagged1URL)
        try FileManager.default.copyItem(at: sourceFLAC, to: tagged2URL)
        XCTAssertTrue(UpdateFLACMetadata(tagged1URL.path, "Cloud One", "Artist Cloud", "Cloud Album", "Artist Cloud", 2026, 1, 1, nil, nil, nil, nil, nil, 0))
        XCTAssertTrue(UpdateFLACMetadata(tagged2URL.path, "Cloud Two", "Artist Cloud", "Cloud Album", "Artist Cloud", 2026, 2, 1, nil, nil, nil, nil, nil, 0))

        let flacBytes1 = try Data(contentsOf: tagged1URL)
        let flacBytes2 = try Data(contentsOf: tagged2URL)

        let creds = PCloudAccountCredentials(
            userId: "user_oauth_1",
            email: "tester@example.com",
            accessToken: "oauth_sync_tok",
            apiHost: "api.pcloud.com"
        )
        try tokenStore.saveCredentials(creds)

        let oauthSource = CloudSourceRecord(
            id: "oauth_src_1",
            provider: CloudProviderKind.pcloudOAuth.rawValue,
            accountId: "user_oauth_1",
            apiHost: "api.pcloud.com",
            rootIdentifier: "200",
            displayName: "OAuth Hi-Res",
            virtualRoot: CloudMediaURI.virtualRoot(sourceId: "oauth_src_1"),
            lastSyncedAt: nil
        )
        try db.upsertCloudSource(oauthSource)

        final class SyncMockCounters: @unchecked Sendable {
            private let lock = NSLock()
            var mode = 1 // 1 = initial, 2 = unchanged, 3 = move track1 + delete track2
            var getFileLinkCalls = 0
            var rangeCalls = 0

            func snapshot() -> (mode: Int, links: Int, ranges: Int) {
                lock.lock()
                defer { lock.unlock() }
                return (mode, getFileLinkCalls, rangeCalls)
            }
            func resetCounts(newMode: Int) {
                lock.lock()
                mode = newMode
                getFileLinkCalls = 0
                rangeCalls = 0
                lock.unlock()
            }
            func recordLink() {
                lock.lock(); getFileLinkCalls += 1; lock.unlock()
            }
            func recordRange() {
                lock.lock(); rangeCalls += 1; lock.unlock()
            }
        }

        let counters = SyncMockCounters()
        let client = makeMockAPIClient()

        MockPCloudURLState.shared.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            let state = counters.snapshot()

            switch url.path {
            case "/listfolder":
                let json: String
                if state.mode == 1 || state.mode == 2 {
                    json = """
                    {
                      "result": 0,
                      "metadata": {
                        "name": "OAuth Hi-Res",
                        "isfolder": true,
                        "folderid": 200,
                        "contents": [
                          {
                            "name": "Surround",
                            "isfolder": true,
                            "folderid": 201,
                            "contents": [
                              {
                                "name": "01_Cloud.flac",
                                "isfolder": false,
                                "fileid": 1001,
                                "parentfolderid": 201,
                                "size": \(flacBytes1.count),
                                "hash": 111111,
                                "modified": 1735200000
                              },
                              {
                                "name": "cover.jpg",
                                "isfolder": false,
                                "fileid": 1003,
                                "size": 2048
                              }
                            ]
                          },
                          {
                            "name": "02_Cloud.flac",
                            "isfolder": false,
                            "fileid": 1002,
                            "parentfolderid": 200,
                            "size": \(flacBytes2.count),
                            "hash": 222222,
                            "modified": 1735200000
                          },
                          {
                            "name": ".hidden.flac",
                            "isfolder": false,
                            "fileid": 1004,
                            "size": 1024
                          }
                        ]
                      }
                    }
                    """
                } else {
                    // Mode 3: 1001 moved to "Moved/Renamed.flac" with SAME size+hash; 1002 deleted
                    json = """
                    {
                      "result": 0,
                      "metadata": {
                        "name": "OAuth Hi-Res",
                        "isfolder": true,
                        "folderid": 200,
                        "contents": [
                          {
                            "name": "Moved",
                            "isfolder": true,
                            "folderid": 202,
                            "contents": [
                              {
                                "name": "Renamed.flac",
                                "isfolder": false,
                                "fileid": 1001,
                                "parentfolderid": 202,
                                "size": \(flacBytes1.count),
                                "hash": 111111,
                                "modified": 1735200500
                              }
                            ]
                          }
                        ]
                      }
                    }
                    """
                }
                return (Self.httpResponse(url: url, statusCode: 200), Data(json.utf8))

            case "/getfilelink":
                counters.recordLink()
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let fileId = items.first(where: { $0.name == "fileid" })?.value ?? ""
                let json = """
                {
                  "result": 0,
                  "hosts": ["cdn-sync.pcloud.com"],
                  "path": "/stream/\(fileId).flac"
                }
                """
                return (Self.httpResponse(url: url, statusCode: 200), Data(json.utf8))

            case "/stream/1001.flac":
                counters.recordRange()
                return Self.serveByteRange(request: request, url: url, fullData: flacBytes1)

            case "/stream/1002.flac":
                counters.recordRange()
                return Self.serveByteRange(request: request, url: url, fullData: flacBytes2)

            case "/showpublink":
                if url.host == "api.pcloud.com" {
                    return (Self.httpResponse(url: url, statusCode: 200), Data(#"{"result": 7002, "error": "Not found"}"#.utf8))
                }
                let json = """
                {
                  "result": 0,
                  "metadata": {
                    "name": "PubLink EU",
                    "isfolder": true,
                    "folderid": 300,
                    "contents": [
                      {
                        "name": "PubTrack.flac",
                        "isfolder": false,
                        "fileid": 2001,
                        "parentfolderid": 300,
                        "size": \(flacBytes1.count),
                        "hash": 333333
                      }
                    ]
                  }
                }
                """
                return (Self.httpResponse(url: url, statusCode: 200), Data(json.utf8))

            case "/getpublinkdownload":
                counters.recordLink()
                let json = #"""
                {
                  "result": 0,
                  "hosts": ["cdn-sync.pcloud.com"],
                  "path": "/pubstream/2001.flac"
                }
                """#
                return (Self.httpResponse(url: url, statusCode: 200), Data(json.utf8))

            case "/pubstream/2001.flac":
                counters.recordRange()
                return Self.serveByteRange(request: request, url: url, fullData: flacBytes1)

            default:
                return (Self.httpResponse(url: url, statusCode: 404), Data())
            }
        }

        let scanner = LibraryScanner(db: db)

        // 1. Initial OAuth sync inserts 2 audio tracks (skips cover.jpg & .hidden.flac)
        let firstCount = try await scanner.syncCloudSource(oauthSource, apiClient: client, tokenStore: tokenStore)
        XCTAssertEqual(firstCount, 2)
        let snap1 = counters.snapshot()
        XCTAssertEqual(snap1.links, 2)
        XCTAssertGreaterThan(snap1.ranges, 0)

        let t1 = try XCTUnwrap(try db.fetchTrack(byPath: "ymcloud://pcloud/oauth_src_1/Surround/01_Cloud.flac"))
        let t2 = try XCTUnwrap(try db.fetchTrack(byPath: "ymcloud://pcloud/oauth_src_1/02_Cloud.flac"))
        XCTAssertTrue(t1.isCloudTrack)
        XCTAssertEqual(t1.cloudSourceId, "oauth_src_1")
        XCTAssertEqual(t1.cloudFileId, "1001")
        XCTAssertEqual(t1.cloudHash, "111111")
        XCTAssertEqual(t1.title, "Cloud One")
        XCTAssertEqual(t1.sampleRate, 48_000)
        XCTAssertEqual(t1.channels, 6)
        XCTAssertEqual(t1.bitDepth, 24)
        XCTAssertNotNil(try db.fetchCloudSource(id: "oauth_src_1")?.lastSyncedAt)

        // Attach playlist membership, playCount, and favorite to t1
        let playlistId = try db.createPlaylist(name: "Cloud Favorites")
        try db.addTracksToPlaylist(playlistId: playlistId, trackIds: [t1.id])
        try db.incrementPlayCount(forTrackId: t1.id)
        try db.incrementPlayCount(forTrackId: t1.id)
        XCTAssertTrue(try db.toggleFavorite(forTrackId: t1.id))

        // 2. Second sync (unchanged fileSize + cloudHash) -> skips with ZERO getFileLink / Range fetches
        counters.resetCounts(newMode: 2)
        let secondCount = try await scanner.syncCloudSource(oauthSource, apiClient: client, tokenStore: tokenStore)
        XCTAssertEqual(secondCount, 0)
        let snap2 = counters.snapshot()
        XCTAssertEqual(snap2.links, 0, "Unchanged cloud tracks must not call /getfilelink")
        XCTAssertEqual(snap2.ranges, 0, "Unchanged cloud tracks must perform 0 byte-range fetches")

        // 3. Third sync: t1 moved in-place (preserving id/playlist/playCount/favorite), t2 pruned
        counters.resetCounts(newMode: 3)
        let thirdCount = try await scanner.syncCloudSource(oauthSource, apiClient: client, tokenStore: tokenStore)
        XCTAssertEqual(thirdCount, 0)
        let snap3 = counters.snapshot()
        XCTAssertEqual(snap3.links, 0)
        XCTAssertEqual(snap3.ranges, 0, "Moved cloud track with unchanged size+hash must update path without byte-range re-fetch")

        XCTAssertNil(try db.fetchTrack(byPath: t2.filePath), "Deleted cloud track must be pruned")
        XCTAssertNil(try db.fetchTrack(byPath: t1.filePath), "Old virtual path must be replaced")

        let movedT1 = try XCTUnwrap(try db.fetchTrack(byPath: "ymcloud://pcloud/oauth_src_1/Moved/Renamed.flac"))
        XCTAssertEqual(movedT1.id, t1.id, "Moved cloud track must preserve track ID")
        XCTAssertEqual(movedT1.playCount, 2, "Moved cloud track must preserve playCount")
        XCTAssertTrue(movedT1.isFavorite, "Moved cloud track must preserve isFavorite")
        XCTAssertEqual(try db.fetchTracksForPlaylist(playlistId: playlistId).map(\.id), [t1.id])

        // 4. PubLink folder sync (US 7002 fallback -> EU)
        let pubSource = CloudSourceRecord(
            id: "pub_src_1",
            provider: CloudProviderKind.pcloudPubLink.rawValue,
            accountId: nil,
            apiHost: "api.pcloud.com",
            rootIdentifier: "SLurtalK",
            displayName: "Shared Mix",
            virtualRoot: CloudMediaURI.virtualRoot(sourceId: "pub_src_1"),
            lastSyncedAt: nil
        )
        try db.upsertCloudSource(pubSource)
        counters.resetCounts(newMode: 1)
        let pubCount = try await scanner.syncCloudSource(pubSource, apiClient: client, tokenStore: tokenStore)
        XCTAssertEqual(pubCount, 1)
        let pubTrack = try XCTUnwrap(try db.fetchTrack(byPath: "ymcloud://pcloud/pub_src_1/PubTrack.flac"))
        XCTAssertEqual(pubTrack.cloudSourceId, "pub_src_1")
        XCTAssertEqual(pubTrack.cloudFileId, "2001")
        XCTAssertEqual(try db.fetchCloudSource(id: "pub_src_1")?.apiHost, "eapi.pcloud.com")

        // 5. CRITICAL: Local pruneMissingFiles must NEVER delete ymcloud:// / cloudSourceId != nil tracks
        let localDir = tempDir.appendingPathComponent("LocalMusic", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        let localKeep = localDir.appendingPathComponent("keep.wav")
        let localDelete = localDir.appendingPathComponent("delete.wav")
        try Self.writeWAVWithID3Tag(
            at: localKeep,
            sampleRate: 44100,
            bitsPerSample: 16,
            durationSeconds: 0.1,
            title: "Local Keep",
            artist: "Local Artist",
            album: "Local Album",
            year: 2025
        )
        try Self.writeWAVWithID3Tag(
            at: localDelete,
            sampleRate: 44100,
            bitsPerSample: 16,
            durationSeconds: 0.1,
            title: "Local Delete",
            artist: "Local Artist",
            album: "Local Album",
            year: 2025
        )

        await scanner.scan(folders: [localDir])
        XCTAssertEqual(try db.countAllTracks(), 4) // 2 cloud + 2 local

        try FileManager.default.removeItem(at: localDelete)
        let prunedLocal = await scanner.pruneMissingFiles(in: [localDir])
        XCTAssertEqual(prunedLocal, 1)
        XCTAssertNil(try db.fetchTrack(byPath: localDelete.path))
        XCTAssertNotNil(try db.fetchTrack(byPath: localKeep.path))
        XCTAssertNotNil(try db.fetchTrack(byId: movedT1.id), "Local prune must never delete OAuth cloud track")
        XCTAssertNotNil(try db.fetchTrack(byId: pubTrack.id), "Local prune must never delete PubLink cloud track")
    }

    @MainActor
    func testCloudScannerProbesDolbyM4AContainerWhenNotLightweight() async throws {
        let m4aURL = Self.dolbyCheckM4AURL()
        XCTAssertTrue(FileManager.default.fileExists(atPath: m4aURL.path), "Missing fixture: \(m4aURL.path)")
        let m4aData = try Data(contentsOf: m4aURL)

        let lightweightKey = ScanThrottleMode.lightweightCloudScanDefaultsKey
        let previousLightweight = UserDefaults.standard.object(forKey: lightweightKey)
        UserDefaults.standard.set(false, forKey: lightweightKey)
        defer {
            if let previousLightweight {
                UserDefaults.standard.set(previousLightweight, forKey: lightweightKey)
            } else {
                UserDefaults.standard.removeObject(forKey: lightweightKey)
            }
        }

        let creds = PCloudAccountCredentials(
            userId: "user_dolby_1",
            email: "dolby@example.com",
            accessToken: "oauth_dolby_tok",
            apiHost: "api.pcloud.com"
        )
        try tokenStore.saveCredentials(creds)

        let source = CloudSourceRecord(
            id: "dolby_oauth_src",
            provider: CloudProviderKind.pcloudOAuth.rawValue,
            accountId: "user_dolby_1",
            apiHost: "api.pcloud.com",
            rootIdentifier: "400",
            displayName: "Dolby Cloud",
            virtualRoot: CloudMediaURI.virtualRoot(sourceId: "dolby_oauth_src"),
            lastSyncedAt: nil
        )
        try db.upsertCloudSource(source)

        let client = makeMockAPIClient()
        MockPCloudURLState.shared.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            switch url.path {
            case "/listfolder":
                let json = """
                {
                  "result": 0,
                  "metadata": {
                    "name": "Dolby Cloud",
                    "isfolder": true,
                    "folderid": 400,
                    "contents": [
                      {
                        "name": "01_Channel_Check_EAC3.m4a",
                        "isfolder": false,
                        "fileid": 7777,
                        "parentfolderid": 400,
                        "size": \(m4aData.count),
                        "hash": 555666,
                        "modified": 1735200100,
                        "contenttype": "audio/mp4"
                      }
                    ]
                  }
                }
                """
                return (Self.httpResponse(url: url, statusCode: 200), Data(json.utf8))

            case "/getfilelink":
                let json = """
                {
                  "result": 0,
                  "hosts": ["cdn-dolby.pcloud.com"],
                  "path": "/stream/7777.m4a"
                }
                """
                return (Self.httpResponse(url: url, statusCode: 200), Data(json.utf8))

            case "/stream/7777.m4a":
                return Self.serveByteRange(request: request, url: url, fullData: m4aData, contentType: "audio/mp4")

            default:
                return (Self.httpResponse(url: url, statusCode: 404), Data())
            }
        }

        let scanner = LibraryScanner(db: db)
        let synced = try await scanner.syncCloudSource(source, apiClient: client, tokenStore: tokenStore)
        XCTAssertEqual(synced, 1)

        let track = try XCTUnwrap(try db.fetchTrack(byPath: "ymcloud://pcloud/dolby_oauth_src/01_Channel_Check_EAC3.m4a"))
        XCTAssertTrue(track.isCloudTrack)
        XCTAssertEqual(track.cloudSourceId, "dolby_oauth_src")
        XCTAssertEqual(track.cloudFileId, "7777")
        XCTAssertEqual(track.codecName, "E-AC-3")
        XCTAssertEqual(track.channelLayout, "5.1")
        XCTAssertEqual(track.channels, 6)
        XCTAssertEqual(track.sampleRate, 48_000)
    }

    @MainActor
    func testPlaylistPortabilityExportAndImportCloudTracks() async throws {
        let musicDir = tempDir.appendingPathComponent("Music", isDirectory: true)
        let playlistsDir = tempDir.appendingPathComponent("Playlists", isDirectory: true)
        try FileManager.default.createDirectory(at: musicDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: playlistsDir, withIntermediateDirectories: true)

        let cloudSource = CloudSourceRecord(
            id: "pl_cloud_src",
            provider: CloudProviderKind.pcloudOAuth.rawValue,
            accountId: "user_pl",
            apiHost: "api.pcloud.com",
            rootIdentifier: "500",
            displayName: "Cloud Mix",
            virtualRoot: CloudMediaURI.virtualRoot(sourceId: "pl_cloud_src")
        )
        try db.upsertCloudSource(cloudSource)

        let localURL = musicDir.appendingPathComponent("LocalTrack.wav")
        try Self.writeWAVWithID3Tag(
            at: localURL,
            sampleRate: 44_100,
            bitsPerSample: 16,
            durationSeconds: 0.1,
            title: "Local Track",
            artist: "Local Artist",
            album: "Local Album",
            year: 2025
        )
        let scanner = LibraryScanner(db: db)
        await scanner.scan(folders: [musicDir])
        let localTrack = try XCTUnwrap(try db.fetchTrack(byPath: localURL.path))

        let cloudPath = "ymcloud://pcloud/pl_cloud_src/Surround/Track%20One.flac"
        try await db.write { conn in
            try conn.execute(sql: "INSERT INTO artists (name) VALUES ('Cloud Artist')")
            let artistId = conn.lastInsertedRowID
            try conn.execute(sql: "INSERT INTO albums (title, artistId, year) VALUES ('Cloud Album', ?, 2026)", arguments: [artistId])
            let albumId = conn.lastInsertedRowID
            try conn.execute(
                sql: """
                    INSERT INTO tracks (
                        filePath, title, albumId, artistId, trackNumber, discNumber, duration,
                        sampleRate, bitDepth, channels, cloudSourceId, cloudFileId
                    ) VALUES (?, 'Cloud Song', ?, ?, 1, 1, 210.0, 48000, 24, 6, ?, '9090')
                    """,
                arguments: [cloudPath, albumId, artistId, cloudSource.id]
            )
        }
        let cloudTrack = try XCTUnwrap(try db.fetchTrack(byPath: cloudPath))

        let exportURL = playlistsDir.appendingPathComponent("MixedCloud.m3u8")
        try PlaylistPortability.exportM3U8(
            name: "MixedCloud",
            tracks: [cloudTrack, localTrack],
            to: exportURL,
            useRelativePaths: true
        )

        let exportedText = try String(contentsOf: exportURL, encoding: .utf8)
        let exportedLines = exportedText.components(separatedBy: .newlines)
        XCTAssertTrue(
            exportedLines.contains(cloudPath),
            "Cloud URI must be exported verbatim even when useRelativePaths == true: \(exportedText)"
        )
        XCTAssertTrue(exportedLines.contains("../Music/LocalTrack.wav"))

        let importResult = try await PlaylistPortability.importPlaylist(
            from: exportURL,
            playlistName: "Imported Mixed Cloud",
            into: db,
            scanner: scanner
        )
        XCTAssertEqual(importResult.playlistName, "Imported Mixed Cloud")
        XCTAssertEqual(importResult.matchedCount, 2)
        XCTAssertEqual(importResult.importedCount, 0)
        XCTAssertTrue(importResult.missingPaths.isEmpty)

        let importedTracks = try db.fetchTracksForPlaylist(playlistId: importResult.playlistId)
        XCTAssertEqual(importedTracks.map(\.id), [cloudTrack.id, localTrack.id])

        // Missing ymcloud:// entry must be reported verbatim without FileManager resolution mangling
        let missingCloudPath = "ymcloud://pcloud/pl_cloud_src/DoesNotExist.flac"
        let missingM3U8URL = playlistsDir.appendingPathComponent("WithMissingCloud.m3u8")
        let missingContent = """
        #EXTM3U
        \(cloudPath)
        \(missingCloudPath)
        """
        try missingContent.write(to: missingM3U8URL, atomically: true, encoding: .utf8)

        let missingResult = try await PlaylistPortability.importPlaylist(
            from: missingM3U8URL,
            into: db,
            scanner: scanner
        )
        XCTAssertEqual(missingResult.matchedCount, 1)
        XCTAssertEqual(missingResult.importedCount, 0)
        XCTAssertEqual(missingResult.missingPaths, [missingCloudPath])
    }

    // MARK: - 5. Rolling LRU Stream Cache

    func testCloudAudioCacheDeduplicationPinnedLRUAndClearCache() async throws {
        let cacheDir = tempDir.appendingPathComponent("StreamCache", isDirectory: true)
        let cacheSession = makeMockSession()

        // Configure 1 MB budget via isolated UserDefaults (exercising maxCacheMB limit)
        isolatedDefaults.set(1, forKey: CloudAudioCacheManager.maxCacheMBDefaultsKey)
        let cache = CloudAudioCacheManager(
            cacheRootURL: cacheDir,
            session: cacheSession,
            userDefaults: isolatedDefaults
        )
        XCTAssertEqual(cache.maxCacheSizeMB, 1)
        XCTAssertEqual(cache.maxCacheSizeBytes, 1_048_576)

        final class DownloadTracker: @unchecked Sendable {
            private let lock = NSLock()
            var resolverCalls = 0
            var networkHitsByPath: [String: Int] = [:]

            func recordResolver() {
                lock.lock(); resolverCalls += 1; lock.unlock()
            }
            func recordNetwork(path: String) {
                lock.lock(); networkHitsByPath[path, default: 0] += 1; lock.unlock()
            }
            func snapshot() -> (resolvers: Int, hits: [String: Int]) {
                lock.lock()
                defer { lock.unlock() }
                return (resolverCalls, networkHitsByPath)
            }
        }

        let tracker = DownloadTracker()
        let entrySize = 450 * 1024 // 450 KB -> 3 entries = 1,350 KB > 1,048,576 bytes (1 MB)
        let payloads: [String: Data] = [
            "/dl/k1.flac": Data(repeating: 0x11, count: entrySize),
            "/dl/k2.flac": Data(repeating: 0x22, count: entrySize),
            "/dl/k3.flac": Data(repeating: 0x33, count: entrySize),
            "/dl/k4.flac": Data(repeating: 0x44, count: entrySize)
        ]

        MockPCloudURLState.shared.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            tracker.recordNetwork(path: url.path)
            if let payload = payloads[url.path] {
                let response = Self.httpResponse(
                    url: url,
                    statusCode: 200,
                    headers: ["Content-Length": "\(payload.count)"]
                )
                return (response, payload)
            }
            return (Self.httpResponse(url: url, statusCode: 404), Data())
        }

        // 1. Concurrent resolveOrDownload deduplication for same key -> 1 resolver + 1 download
        let dedupResults = try await withThrowingTaskGroup(of: URL.self, returning: [URL].self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await cache.resolveOrDownload(
                        cacheKey: "src_k1",
                        expectedSize: Int64(entrySize),
                        fileExtension: "flac"
                    ) {
                        tracker.recordResolver()
                        try await Task.sleep(nanoseconds: 50_000_000)
                        return URL(string: "https://cdn-cache.pcloud.com/dl/k1.flac")!
                    }
                }
            }
            var urls: [URL] = []
            for try await url in group {
                urls.append(url)
            }
            return urls
        }

        XCTAssertEqual(dedupResults.count, 5)
        XCTAssertEqual(Set(dedupResults).count, 1)
        let snapAfterDedup = tracker.snapshot()
        XCTAssertEqual(snapAfterDedup.resolvers, 1)
        XCTAssertEqual(snapAfterDedup.hits["/dl/k1.flac"], 1)
        XCTAssertEqual(try Data(contentsOf: dedupResults[0]), payloads["/dl/k1.flac"])

        // 2. Pin src_k1, insert unpinned src_k2 and src_k3 -> exceeds 1 MB, so unpinned oldest (src_k2) is evicted while pinned src_k1 survives
        cache.setPinnedKeys(["src_k1"])
        try await Task.sleep(nanoseconds: 30_000_000)

        let k2URL = try await cache.resolveOrDownload(
            cacheKey: "src_k2",
            expectedSize: Int64(entrySize),
            fileExtension: "flac"
        ) {
            URL(string: "https://cdn-cache.pcloud.com/dl/k2.flac")!
        }
        try await Task.sleep(nanoseconds: 30_000_000)

        let k3URL = try await cache.resolveOrDownload(
            cacheKey: "src_k3",
            expectedSize: Int64(entrySize),
            fileExtension: "flac"
        ) {
            URL(string: "https://cdn-cache.pcloud.com/dl/k3.flac")!
        }

        XCTAssertLessThanOrEqual(cache.currentCacheSizeBytes(), cache.maxCacheSizeBytes)
        XCTAssertNotNil(cache.cachedFileURLIfPresent(cacheKey: "src_k1", expectedSize: Int64(entrySize), fileExtension: "flac"))
        XCTAssertNotNil(cache.cachedFileURLIfPresent(cacheKey: "src_k3", expectedSize: Int64(entrySize), fileExtension: "flac"))
        XCTAssertNil(cache.cachedFileURLIfPresent(cacheKey: "src_k2", expectedSize: Int64(entrySize), fileExtension: "flac"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: k2URL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: k3URL.path))

        // 3. Unpin src_k1, touch src_k1 (making it newer than src_k3), then insert src_k4 -> src_k3 (oldest unpinned) is evicted
        cache.setPinnedKeys([])
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertNotNil(cache.cachedFileURLIfPresent(cacheKey: "src_k1", expectedSize: Int64(entrySize), fileExtension: "flac"))
        try await Task.sleep(nanoseconds: 30_000_000)

        _ = try await cache.resolveOrDownload(
            cacheKey: "src_k4",
            expectedSize: Int64(entrySize),
            fileExtension: "flac"
        ) {
            URL(string: "https://cdn-cache.pcloud.com/dl/k4.flac")!
        }

        XCTAssertLessThanOrEqual(cache.currentCacheSizeBytes(), cache.maxCacheSizeBytes)
        XCTAssertNotNil(cache.cachedFileURLIfPresent(cacheKey: "src_k1", expectedSize: Int64(entrySize), fileExtension: "flac"))
        XCTAssertNotNil(cache.cachedFileURLIfPresent(cacheKey: "src_k4", expectedSize: Int64(entrySize), fileExtension: "flac"))
        XCTAssertNil(cache.cachedFileURLIfPresent(cacheKey: "src_k3", expectedSize: Int64(entrySize), fileExtension: "flac"))

        // 4. clearCache() removes all cached audio files cleanly
        try cache.clearCache()
        XCTAssertEqual(cache.currentCacheSizeBytes(), 0)
        XCTAssertNil(cache.cachedFileURLIfPresent(cacheKey: "src_k1", expectedSize: Int64(entrySize), fileExtension: "flac"))
        XCTAssertNil(cache.cachedFileURLIfPresent(cacheKey: "src_k4", expectedSize: Int64(entrySize), fileExtension: "flac"))
    }

    // MARK: - 6. Cloud Playback Helper Logic

    @MainActor
    func testPlaybackViewModelCanSyncTagsToPCloud() throws {
        let oauthSource = CloudSourceRecord(
            id: "oauth_pb",
            provider: CloudProviderKind.pcloudOAuth.rawValue,
            accountId: "user_1",
            apiHost: "api.pcloud.com",
            rootIdentifier: "100",
            displayName: "OAuth Library",
            virtualRoot: CloudMediaURI.virtualRoot(sourceId: "oauth_pb")
        )
        let pubLinkSource = CloudSourceRecord(
            id: "pub_pb",
            provider: CloudProviderKind.pcloudPubLink.rawValue,
            accountId: nil,
            apiHost: "eapi.pcloud.com",
            rootIdentifier: "SLurtalK",
            displayName: "PubLink Share",
            virtualRoot: CloudMediaURI.virtualRoot(sourceId: "pub_pb")
        )
        try db.upsertCloudSource(oauthSource)
        try db.upsertCloudSource(pubLinkSource)

        let engine = CoreAudioHALEngine()
        let vm = PlaybackViewModel(halEngine: engine, db: db)
        defer {
            vm.clearQueue()
            _ = engine.setHogModeSafe(false)
            engine.stopPlayback()
        }

        let localTrack = TrackViewModel(
            id: 1,
            filePath: "/Users/music/local.flac",
            title: "Local",
            trackNumber: 1,
            discNumber: 1,
            duration: 180,
            sampleRate: 44100,
            bitDepth: 16,
            artistName: "Artist",
            albumTitle: "Album",
            albumArtworkPath: nil,
            fileSize: 1000,
            bitrate: 900_000,
            channels: 2,
            playCount: 0,
            isFavorite: false
        )
        let oauthTrack = TrackViewModel(
            id: 2,
            filePath: "ymcloud://pcloud/oauth_pb/song.flac",
            title: "OAuth Track",
            trackNumber: 1,
            discNumber: 1,
            duration: 180,
            sampleRate: 48000,
            bitDepth: 24,
            artistName: "Artist",
            albumTitle: "Album",
            albumArtworkPath: nil,
            fileSize: 2000,
            bitrate: 1_200_000,
            channels: 2,
            playCount: 0,
            isFavorite: false,
            cloudSourceId: oauthSource.id,
            cloudFileId: "5001"
        )
        let pubLinkTrack = TrackViewModel(
            id: 3,
            filePath: "ymcloud://pcloud/pub_pb/song.flac",
            title: "PubLink Track",
            trackNumber: 1,
            discNumber: 1,
            duration: 180,
            sampleRate: 48000,
            bitDepth: 24,
            artistName: "Artist",
            albumTitle: "Album",
            albumArtworkPath: nil,
            fileSize: 2000,
            bitrate: 1_200_000,
            channels: 2,
            playCount: 0,
            isFavorite: false,
            cloudSourceId: pubLinkSource.id,
            cloudFileId: "5002"
        )
        let missingSourceTrack = TrackViewModel(
            id: 4,
            filePath: "ymcloud://pcloud/nonexistent/song.flac",
            title: "Missing Source",
            trackNumber: 1,
            discNumber: 1,
            duration: 180,
            sampleRate: 48000,
            bitDepth: 24,
            artistName: "Artist",
            albumTitle: "Album",
            albumArtworkPath: nil,
            fileSize: 2000,
            bitrate: 1_200_000,
            channels: 2,
            playCount: 0,
            isFavorite: false,
            cloudSourceId: "nonexistent",
            cloudFileId: "5003"
        )

        XCTAssertFalse(localTrack.isCloudTrack)
        XCTAssertTrue(oauthTrack.isCloudTrack)
        XCTAssertTrue(pubLinkTrack.isCloudTrack)

        XCTAssertFalse(vm.canSyncTagsToPCloud(for: localTrack))
        XCTAssertFalse(vm.canSyncTagsToPCloud(for: pubLinkTrack))
        XCTAssertTrue(vm.canSyncTagsToPCloud(for: oauthTrack))
        XCTAssertFalse(vm.canSyncTagsToPCloud(for: missingSourceTrack))

        let dbLessEngine = CoreAudioHALEngine()
        let dbLessVM = PlaybackViewModel(halEngine: dbLessEngine, db: nil)
        defer {
            dbLessVM.clearQueue()
            _ = dbLessEngine.setHogModeSafe(false)
            dbLessEngine.stopPlayback()
        }
        XCTAssertFalse(dbLessVM.canSyncTagsToPCloud(for: oauthTrack))
    }

    // MARK: - Helpers

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockPCloudURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeMockAPIClient() -> PCloudAPIClient {
        PCloudAPIClient(session: makeMockSession())
    }

    private static func precisionRingFLACURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("TestAudio/04_Precision_Ring_5_1.flac")
    }

    private static func dolbyCheckM4AURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("TestAudio/YM_Pro_5_1_Channel_Check_EAC3.m4a")
    }

    private static func httpResponse(
        url: URL,
        statusCode: Int,
        headers: [String: String] = ["Content-Type": "application/json"]
    ) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    private static func serveByteRange(
        request: URLRequest,
        url: URL,
        fullData: Data,
        contentType: String = "audio/flac"
    ) -> (HTTPURLResponse, Data) {
        if let rangeHeader = request.value(forHTTPHeaderField: "Range"),
           rangeHeader.hasPrefix("bytes=") {
            let spec = rangeHeader.dropFirst("bytes=".count)
            let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 2,
               let start = Int(parts[0]),
               start >= 0 {
                guard start < fullData.count else {
                    return (httpResponse(url: url, statusCode: 416), Data())
                }
                let requestedEnd = Int(parts[1]) ?? (fullData.count - 1)
                let end = min(fullData.count - 1, max(start, requestedEnd))
                let slice = fullData.subdata(in: start..<(end + 1))
                let headers = [
                    "Content-Type": contentType,
                    "Content-Range": "bytes \(start)-\(end)/\(fullData.count)",
                    "Content-Length": "\(slice.count)"
                ]
                return (httpResponse(url: url, statusCode: 206, headers: headers), slice)
            }
        }
        let headers = [
            "Content-Type": contentType,
            "Content-Length": "\(fullData.count)"
        ]
        return (httpResponse(url: url, statusCode: 200, headers: headers), fullData)
    }

    private static func readCString<T>(_ tuple: T, capacity: Int) -> String {
        withUnsafePointer(to: tuple) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: capacity) { cStr in
                String(cString: cStr)
            }
        }
    }

    private static func writeWAVWithID3Tag(
        at url: URL,
        sampleRate: UInt32,
        bitsPerSample: UInt16,
        channels: UInt16 = 2,
        durationSeconds: Double,
        title: String,
        artist: String,
        album: String,
        year: Int
    ) throws {
        var frames = Data()
        func appendTextFrame(_ id: String, value: String) {
            var payload = Data([0x03])
            payload.append(contentsOf: value.utf8)
            frames.append(contentsOf: id.utf8)
            var lenBE = UInt32(payload.count).bigEndian
            withUnsafeBytes(of: &lenBE) { frames.append(contentsOf: $0) }
            var flagsBE = UInt16(0).bigEndian
            withUnsafeBytes(of: &flagsBE) { frames.append(contentsOf: $0) }
            frames.append(payload)
        }
        appendTextFrame("TIT2", value: title)
        appendTextFrame("TPE1", value: artist)
        appendTextFrame("TALB", value: album)
        appendTextFrame("TYER", value: String(year))

        let frameCount32 = UInt32(frames.count)
        let syncsafe = [
            UInt8((frameCount32 >> 21) & 0x7F),
            UInt8((frameCount32 >> 14) & 0x7F),
            UInt8((frameCount32 >> 7) & 0x7F),
            UInt8(frameCount32 & 0x7F)
        ]
        var id3 = Data("ID3".utf8)
        id3.append(contentsOf: [0x03, 0x00, 0x00])
        id3.append(contentsOf: syncsafe)
        id3.append(frames)

        let bytesPerSample = UInt32(bitsPerSample / 8)
        let frameCount = max(1, UInt32(Double(sampleRate) * durationSeconds))
        let pcmBytes = frameCount * UInt32(channels) * bytesPerSample
        let blockAlign = channels * (bitsPerSample / 8)
        let byteRate = sampleRate * UInt32(blockAlign)

        func appendLE<T: FixedWidthInteger>(_ v: T, to data: inout Data) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        var chunks = Data("fmt ".utf8)
        appendLE(UInt32(16), to: &chunks)
        appendLE(UInt16(1), to: &chunks)
        appendLE(channels, to: &chunks)
        appendLE(sampleRate, to: &chunks)
        appendLE(byteRate, to: &chunks)
        appendLE(blockAlign, to: &chunks)
        appendLE(bitsPerSample, to: &chunks)

        chunks.append(contentsOf: "data".utf8)
        appendLE(pcmBytes, to: &chunks)
        chunks.append(Data(count: Int(pcmBytes)))
        if pcmBytes % 2 == 1 { chunks.append(0) }

        chunks.append(contentsOf: "id3 ".utf8)
        appendLE(UInt32(id3.count), to: &chunks)
        chunks.append(id3)
        if id3.count % 2 == 1 { chunks.append(0) }

        var riff = Data("RIFF".utf8)
        appendLE(UInt32(4 + chunks.count), to: &riff)
        riff.append(contentsOf: "WAVE".utf8)
        riff.append(chunks)
        try riff.write(to: url)
    }
}

// MARK: - Supporting Test Doubles

private final class StreamSliceReader: @unchecked Sendable {
    let data: Data
    let forceError: Bool
    private let lock = NSLock()
    private var _callCount = 0
    private var _totalBytesRead = 0

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _callCount
    }

    var totalBytesRead: Int {
        lock.lock()
        defer { lock.unlock() }
        return _totalBytesRead
    }

    init(data: Data, forceError: Bool = false) {
        self.data = data
        self.forceError = forceError
    }

    func read(offset: UInt64, requestedLength: Int, outBuffer: UnsafeMutablePointer<UInt8>) -> Int64 {
        lock.lock()
        _callCount += 1
        lock.unlock()

        if forceError {
            return -1
        }
        guard requestedLength >= 0 else { return -1 }
        if requestedLength == 0 || offset >= UInt64(data.count) {
            return 0
        }

        let start = Int(offset)
        let available = data.count - start
        let count = min(requestedLength, available)
        data.copyBytes(to: outBuffer, from: start..<(start + count))

        lock.lock()
        _totalBytesRead += count
        lock.unlock()

        return Int64(count)
    }

    static let callback: MetadataStreamReadCallback = { rawContext, offset, requestedLength, outBuffer in
        guard let rawContext, let outBuffer else { return -1 }
        let reader = Unmanaged<StreamSliceReader>.fromOpaque(rawContext).takeUnretainedValue()
        return reader.read(offset: offset, requestedLength: requestedLength, outBuffer: outBuffer)
    }
}

private struct RecordedPCloudRequest: Sendable {
    let url: URL?
    let method: String?
    let headers: [String: String]
    let bodyData: Data?
}

private final class MockPCloudURLState: @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data?) throws -> (HTTPURLResponse, Data)

    static let shared = MockPCloudURLState()

    private let lock = NSLock()
    private var handler: Handler?
    private var recorded: [RecordedPCloudRequest] = []

    func reset() {
        lock.lock()
        handler = nil
        recorded.removeAll()
        lock.unlock()
    }

    func setHandler(_ newHandler: Handler?) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    func recordAndHandle(_ request: URLRequest, bodyData: Data?) throws -> (HTTPURLResponse, Data) {
        lock.lock()
        recorded.append(
            RecordedPCloudRequest(
                url: request.url,
                method: request.httpMethod,
                headers: request.allHTTPHeaderFields ?? [:],
                bodyData: bodyData
            )
        )
        let activeHandler = handler
        lock.unlock()

        guard let activeHandler else {
            throw URLError(.cannotConnectToHost)
        }
        return try activeHandler(request, bodyData)
    }

    func recordedRequestsSnapshot() -> [RecordedPCloudRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

private final class MockPCloudURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = Self.extractBodyData(from: request)
        do {
            let (response, data) = try MockPCloudURLState.shared.recordAndHandle(request, bodyData: body)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func extractBodyData(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return nil
        }
        stream.open()
        defer { stream.close() }
        var result = Data()
        let bufferSize = 16 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read > 0 {
                result.append(buffer, count: read)
            } else {
                break
            }
        }
        return result
    }
}
