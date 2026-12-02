import Foundation
import os
import Testing
import BentoZipCore

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    static let handlerLock = OSAllocatedUnfairLock<(@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?>(initialState: nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler = Self.handlerLock.withLock { $0 }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite(.serialized) @MainActor
struct UpdateCheckerTests {
    private func makeMockSession(
        handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    ) -> URLSession {
        MockURLProtocol.handlerLock.withLock { $0 = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    @Test func semVer_parsingAndComparisonOrder() throws {
        let parsed = try #require(SemVer(string: "v1.2.3"))
        #expect(parsed.major == 1)
        #expect(parsed.minor == 2)
        #expect(parsed.patch == 3)
        #expect(parsed.prerelease == nil)
        #expect(parsed.description == "1.2.3")

        let beta = try #require(SemVer(string: "1.2.3-beta.1+build.42"))
        #expect(beta.major == 1)
        #expect(beta.minor == 2)
        #expect(beta.patch == 3)
        #expect(beta.prerelease == "beta.1")

        #expect(try #require(SemVer(string: "1.2.10")) > #require(SemVer(string: "1.2.2")))
        #expect(try #require(SemVer(string: "1.0.0-alpha")) < #require(SemVer(string: "1.0.0-alpha.1")))
        #expect(try #require(SemVer(string: "1.0.0-alpha.1")) < #require(SemVer(string: "1.0.0-beta")))
        #expect(try #require(SemVer(string: "1.0.0-beta")) < #require(SemVer(string: "1.0.0")))
        #expect(try #require(SemVer(string: "1.0.0")) < #require(SemVer(string: "1.0.1")))

        #expect(SemVer(string: "") == nil)
        #expect(SemVer(string: "not-a-version") == nil)
        #expect(SemVer(string: "1.2.3.4") == nil)
    }

    @Test func parseRelease_decodesGitHubJSONAndPrefersDmgOverZip() throws {
        let jsonDmgAndZip = """
        {
          "tag_name": "v2.4.0",
          "name": "BentoZip 2.4.0",
          "body": "Release notes here",
          "html_url": "https://github.com/alikia/BentoZip/releases/tag/v2.4.0",
          "published_at": "2026-11-20T10:30:00Z",
          "assets": [
            {
              "name": "BentoZip-2.4.0.zip",
              "browser_download_url": "https://github.com/alikia/BentoZip/releases/download/v2.4.0/BentoZip-2.4.0.zip"
            },
            {
              "name": "BentoZip-2.4.0.dmg",
              "browser_download_url": "https://github.com/alikia/BentoZip/releases/download/v2.4.0/BentoZip-2.4.0.dmg"
            }
          ]
        }
        """

        let release = try UpdateChecker.parseRelease(from: Data(jsonDmgAndZip.utf8))
        #expect(release.tagName == "v2.4.0")
        #expect(release.name == "BentoZip 2.4.0")
        #expect(release.body == "Release notes here")
        #expect(release.htmlURL.absoluteString == "https://github.com/alikia/BentoZip/releases/tag/v2.4.0")
        #expect(release.publishedAt != nil)
        #expect(release.downloadURL?.lastPathComponent == "BentoZip-2.4.0.dmg")

        let jsonZipOnly = """
        {
          "tag_name": "v2.4.1",
          "html_url": "https://github.com/alikia/BentoZip/releases/tag/v2.4.1",
          "assets": [
            {
              "name": "BentoZip-2.4.1.zip",
              "browser_download_url": "https://github.com/alikia/BentoZip/releases/download/v2.4.1/BentoZip-2.4.1.zip"
            }
          ]
        }
        """

        let zipRelease = try UpdateChecker.parseRelease(from: Data(jsonZipOnly.utf8))
        #expect(zipRelease.name == "v2.4.1")
        #expect(zipRelease.downloadURL?.lastPathComponent == "BentoZip-2.4.1.zip")
    }

    @Test func parseRelease_rejectsNonHTTPSUrls() throws {
        // Non-HTTPS html_url schemes must be rejected
        for unsafeHTML in [
            "http://github.com/alikia/BentoZip/releases/tag/v2.4.2",
            "file:///Applications/BentoZip.app",
            "bentozip://open/something"
        ] {
            let badReleaseJSON = """
            {
              "tag_name": "v2.4.2",
              "html_url": "\(unsafeHTML)",
              "assets": []
            }
            """
            #expect(throws: (any Error).self) {
                _ = try UpdateChecker.parseRelease(from: Data(badReleaseJSON.utf8))
            }
        }

        // Non-HTTPS asset download URLs must be filtered out while preserving valid HTTPS assets
        let mixedAssetsJSON = """
        {
          "tag_name": "v2.4.2",
          "html_url": "https://github.com/alikia/BentoZip/releases/tag/v2.4.2",
          "assets": [
            {
              "name": "BentoZip-2.4.2-insecure.dmg",
              "browser_download_url": "http://example.com/BentoZip-2.4.2.dmg"
            },
            {
              "name": "BentoZip-2.4.2-local.dmg",
              "browser_download_url": "file:///tmp/BentoZip-2.4.2.dmg"
            },
            {
              "name": "BentoZip-2.4.2-scheme.zip",
              "browser_download_url": "bentozip://evil/BentoZip-2.4.2.zip"
            },
            {
              "name": "BentoZip-2.4.2-safe.zip",
              "browser_download_url": "https://github.com/alikia/BentoZip/releases/download/v2.4.2/BentoZip-2.4.2-safe.zip"
            }
          ]
        }
        """
        let filteredRelease = try UpdateChecker.parseRelease(from: Data(mixedAssetsJSON.utf8))
        #expect(filteredRelease.downloadURL?.scheme == "https")
        #expect(filteredRelease.downloadURL?.lastPathComponent == "BentoZip-2.4.2-safe.zip")

        // When all assets have non-HTTPS URLs, downloadURL must be nil
        let allUnsafeAssetsJSON = """
        {
          "tag_name": "v2.4.3",
          "html_url": "https://github.com/alikia/BentoZip/releases/tag/v2.4.3",
          "assets": [
            {
              "name": "BentoZip-2.4.3.dmg",
              "browser_download_url": "http://example.com/BentoZip-2.4.3.dmg"
            },
            {
              "name": "BentoZip-2.4.3.zip",
              "browser_download_url": "file:///tmp/BentoZip-2.4.3.zip"
            }
          ]
        }
        """
        let noDownloadRelease = try UpdateChecker.parseRelease(from: Data(allUnsafeAssetsJSON.utf8))
        #expect(noDownloadRelease.downloadURL == nil)
    }

    @Test func checkForUpdates_returnsUpdateAvailableUpToDateAndFailed() async throws {
        defer { MockURLProtocol.handlerLock.withLock { $0 = nil } }

        let endpoint = URL(string: "https://example.test/releases/latest")!
        let payload = """
        {
          "tag_name": "v1.5.0",
          "name": "1.5.0",
          "body": "Release notes",
          "html_url": "https://github.com/alikia/BentoZip/releases/tag/v1.5.0",
          "assets": [
            {
              "name": "BentoZip-1.5.0.dmg",
              "browser_download_url": "https://github.com/alikia/BentoZip/releases/download/v1.5.0/BentoZip-1.5.0.dmg"
            }
          ]
        }
        """

        // 1. Newer release available
        let sessionAvailable = makeMockSession { req in
            let response = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(payload.utf8))
        }
        let checkerNew = UpdateChecker(endpointURL: endpoint, currentVersion: "1.4.2", session: sessionAvailable)
        let statusNew = await checkerNew.checkForUpdates()
        if case .updateAvailable(let info) = statusNew {
            #expect(info.tagName == "v1.5.0")
            #expect(info.downloadURL?.lastPathComponent == "BentoZip-1.5.0.dmg")
        } else {
            Issue.record("Expected .updateAvailable, got \(statusNew)")
        }
        #expect(checkerNew.lastCheckedAt != nil)

        // 2. Already on latest version
        let checkerCurrent = UpdateChecker(endpointURL: endpoint, currentVersion: "1.5.0", session: sessionAvailable)
        let statusCurrent = await checkerCurrent.checkForUpdates()
        #expect(statusCurrent == .upToDate(currentVersion: "1.5.0"))

        // 3. Server error returns .failed
        let sessionError = makeMockSession { req in
            let response = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }
        let checkerError = UpdateChecker(endpointURL: endpoint, currentVersion: "1.5.0", session: sessionError)
        let statusError = await checkerError.checkForUpdates()
        if case .failed(let message) = statusError {
            #expect(message.contains("503"))
        } else {
            Issue.record("Expected .failed, got \(statusError)")
        }
    }
}
