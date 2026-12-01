import Foundation

/// User-requested installer metadata only. No phone content, credentials or
/// device identifiers enter this public GitHub request.
public struct CompanionReleaseMetadata: Codable, Sendable, Equatable {
    private static let releasesURL = "https://github.com/SloopWorks/DroidBridge/releases"
    public static let releasesPageURL = URL(string: releasesURL)!
    public static let manifestURL = URL(string: releasesURL + "/latest/download/release-manifest.json")!
    public let version: String
    public let architecture: String
    public let minimumMacOS: String
    public let sizeBytes: Int64
    public let sha256: String
    public let signing: String
    public let downloadURL: String
    public let releaseURL: String
    public let schemaVersion: Int?
    public let teamID: String?
    public let sourceCommit: String?
    public let sourceDirty: Bool?
    public let build: String?
    // Product trust policy; company records remain in SloopWorks/org-facts.md.
    public static let releaseTeamID = "2XAXFD3872"
    enum CodingKeys: String, CodingKey {
        case version, architecture, sha256, signing
        case minimumMacOS = "minimum_macos", sizeBytes = "size_bytes", downloadURL = "download_url", releaseURL = "release_url"
        case schemaVersion = "schema_version", teamID = "team_id", sourceCommit = "source_commit", sourceDirty = "source_dirty", build
    }
    private static func isVersion(_ value: String) -> Bool {
        value.range(of: #"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$"#,
                    options: .regularExpression) == value.startIndex..<value.endIndex
    }
    static func manifestTagVersion(_ url: URL) -> String? {
        let prefix = releasesURL + "/download/v", suffix = "/release-manifest.json"
        let value = url.absoluteString
        guard value.hasPrefix(prefix), value.hasSuffix(suffix) else { return nil }
        let version = String(value.dropFirst(prefix.count).dropLast(suffix.count))
        return isVersion(version) ? version : nil
    }
    public func validate(expectedVersion: String? = nil) throws {
        guard Self.isVersion(version), expectedVersion == nil || version == expectedVersion,
              architecture == "arm64", minimumMacOS == "26.0",
              sizeBytes > 0, sizeBytes <= 268_435_456,
              sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
              downloadURL == Self.releasesURL + "/download/v\(version)/DroidAlly-\(version)-arm64.dmg",
              releaseURL == Self.releasesURL + "/tag/v\(version)" else {
            throw CompanionBoundaryError("invalid_release_metadata", "Official installer metadata did not match this release's version, platform or URL policy.")
        }
        switch signing {
        case "ad_hoc_not_notarized":
            guard schemaVersion == nil || schemaVersion == 1, teamID == nil, sourceCommit == nil, sourceDirty == nil else {
                throw CompanionBoundaryError("invalid_release_metadata", "Development installer metadata cannot assert a release identity.")
            }
        case "developer_id_notarized":
            guard schemaVersion == 2, teamID == Self.releaseTeamID, sourceDirty == false,
                  let sourceCommit, sourceCommit.range(of: "^[a-f0-9]{40}$", options: .regularExpression) != nil,
                  let build, build.range(of: "^[1-9][0-9]*$", options: .regularExpression) != nil else {
                throw CompanionBoundaryError("invalid_release_metadata", "Signed installer metadata is missing its reviewed team, build or source identity.")
            }
        default:
            throw CompanionBoundaryError("invalid_release_metadata", "Unknown installer signing policy.")
        }
    }
    public static func fetch() async throws -> Self {
        let (bytes, version) = try await CompanionReleaseRequest.fetch(manifestURL)
        return try decode(bytes, expectedVersion: version)
    }
    /// Release manifests are bounded, flat JSON objects. Reject duplicate keys
    /// before Foundation's decoder can silently choose one of their values.
    public static func decode(_ bytes: Data, expectedVersion: String? = nil) throws -> Self {
        guard bytes.count <= 16_384, String(data: bytes, encoding: .utf8) != nil else {
            throw CompanionBoundaryError("invalid_release_metadata", "Release metadata exceeds its byte limit or is not valid UTF-8.")
        }
        let source = Array(bytes)
        var index = 0, depth = 0, keys = Set<String>()
        while index < source.count {
            let byte = source[index]
            if byte == 34 {
                let start = index; index += 1
                var escaped = false
                while index < source.count {
                    let value = source[index]; index += 1
                    if escaped { escaped = false }
                    else if value == 92 { escaped = true }
                    else if value == 34 { break }
                }
                var next = index
                while next < source.count && [9, 10, 13, 32].contains(source[next]) { next += 1 }
                if next < source.count && source[next] == 58 {
                    let key = try JSONDecoder().decode(String.self, from: Data(source[start..<index]))
                    guard keys.insert(key).inserted else { throw CompanionBoundaryError("invalid_release_metadata", "Release metadata contains a duplicate key.") }
                }
                continue
            }
            if byte == 123 { depth += 1 }
            else if byte == 125 { depth -= 1 }
            guard depth >= 0, depth <= 1, byte != 91, byte != 93 else {
                throw CompanionBoundaryError("invalid_release_metadata", "Release metadata must be a flat JSON object.")
            }
            index += 1
        }
        let metadata = try JSONDecoder().decode(Self.self, from: bytes)
        try metadata.validate(expectedVersion: expectedVersion); return metadata
    }
    public var installationInstructions: String {
        let trust = signing == "developer_id_notarized"
            ? "The official release reports Developer ID signing and Apple notarization. macOS verifies the downloaded app when you open it. Use the checksum to verify the download."
            : "This development release uses ad-hoc signing and has no Apple notarization. macOS may require explicit approval."
        return "On an Apple silicon Mac with macOS 26 or later, verify SHA-256, open the disk image and copy DroidAlly to Applications. \(trust)"
    }
    public var brokerPayload: [String: CompanionJSON] {
        return ["version": .string(version), "architecture": .string(architecture), "minimum_macos": .string(minimumMacOS),
         "size_bytes": .number(Double(sizeBytes)), "sha256": .string(sha256), "signing": .string(signing),
         "download_url": .string(downloadURL), "release_url": .string(releaseURL),
         "installation": .string(installationInstructions)]
    }
}

private final class CompanionReleaseRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(Data, String?), Error>?
    private var session: URLSession?
    private var cancelled = false
    private var bytes = Data()
    private var failure: Error?
    private var redirects = 0
    private var selectedVersion: String?
    private let maximumBytes = 16_384
    static func fetch(_ url: URL) async throws -> (Data, String?) {
        let operation = CompanionReleaseRequest()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                let configuration = URLSessionConfiguration.ephemeral
                configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false
                configuration.urlCredentialStorage = nil; configuration.urlCache = nil
                configuration.timeoutIntervalForResource = 10
                configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
                let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
                let session = URLSession(configuration: configuration, delegate: operation, delegateQueue: queue)
                operation.lock.lock()
                if operation.cancelled { operation.lock.unlock(); session.invalidateAndCancel(); continuation.resume(throwing: CancellationError()); return }
                operation.continuation = continuation; operation.session = session
                operation.lock.unlock()
                var request = URLRequest(url: url, timeoutInterval: 10)
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                session.dataTask(with: request).resume()
            }
        }, onCancel: {
            operation.lock.lock(); operation.cancelled = true; let session = operation.session; operation.lock.unlock()
            session?.invalidateAndCancel()
        })
    }
    private func allowed(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return false }
        if url == CompanionReleaseMetadata.manifestURL { return selectedVersion == nil }
        if let version = CompanionReleaseMetadata.manifestTagVersion(url) { return selectedVersion == nil || selectedVersion == version }
        return selectedVersion != nil && ["release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(url.host ?? "")
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        redirects += 1
        guard redirects <= 5, allowed(request.url) else { failure = CompanionBoundaryError("unsafe_release_redirect", "The official release redirected outside its approved HTTPS download hosts."); completionHandler(nil); return }
        if let url = request.url, let version = CompanionReleaseMetadata.manifestTagVersion(url) { selectedVersion = version }
        completionHandler(request)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, allowed(response.url), response.expectedContentLength <= Int64(maximumBytes) else {
            failure = CompanionBoundaryError("release_metadata_unavailable", "Official installer details are unavailable. Open Official Releases to check manually.")
            completionHandler(.cancel); return
        }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.count <= maximumBytes - bytes.count else { failure = CompanionBoundaryError("release_metadata_too_large", "Official release metadata exceeds its size limit."); dataTask.cancel(); return }
        bytes.append(data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let continuation = self.continuation; self.continuation = nil; self.session = nil; let cancelled = self.cancelled; lock.unlock()
        session.finishTasksAndInvalidate()
        if cancelled { continuation?.resume(throwing: CancellationError()) }
        else if let error = failure ?? error { continuation?.resume(throwing: error) }
        else { continuation?.resume(returning: (bytes, selectedVersion)) }
    }
}
