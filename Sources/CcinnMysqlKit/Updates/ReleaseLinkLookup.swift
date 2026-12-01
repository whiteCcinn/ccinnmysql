import Foundation

/// Finds the latest release through the links anyone can open: where `releases/latest` leads names the tag, and
/// `SHA256SUMS.txt` the files. GitHub's API allows 60 anonymous requests an hour per address, which an address shared by
/// many people (a proxy, an office) has used up before this app asks. Only the notes are missing here.
struct ReleaseLinkLookup: Sendable {
    let repository: GitHubRepository
    let client: any UpdateHTTPClient
    let userAgent: String

    /// The latest release, or nil when there is none. Its files are looked up only if it is newer than `current`.
    func latestRelease(newerThan current: SemanticVersion) async throws -> ReleaseInfo? {
        let links = ProjectLinks(repository)
        let (_, response) = try await answer(to: links.latestRelease, method: "HEAD")
        if response.statusCode == 404 { return nil }
        guard response.statusCode == 200, let page = response.url else {
            throw UpdateError(.invalidResponse, "GitHub answered with status \(response.statusCode).")
        }
        guard let tag = repository.releaseTag(ofPage: page), let version = SemanticVersion(tag) else {
            // Without any release the link leads to the empty list of releases.
            if repository.isReleaseList(page) { return nil }
            throw UpdateError(.invalidResponse, "GitHub's latest release could not be found.")
        }
        let files = version > current ? try await files(of: tag) : nil
        return ReleaseInfo(version: version, tag: tag, name: tag, notes: "The notes of this release are on its release page.",
                           pageURL: page, publishedAt: nil, diskImage: files?.diskImage, checksums: files?.checksums)
    }

    private struct Files {
        let diskImage: ReleaseAsset
        let checksums: ReleaseAsset
    }

    /// The disk image and the checksums, or nil when either cannot be had: the release is announced all the same.
    private func files(of tag: String) async throws -> Files? {
        do {
            guard let checksumURL = repository.releaseDownload("SHA256SUMS.txt", tag: tag) else { return nil }
            let (data, response) = try await answer(to: checksumURL, method: "GET", maxBytes: Int(ReleaseInfo.maxChecksumBytes))
            guard response.statusCode == 200 else { return nil }
            let names = ChecksumList.parse(String(decoding: data, as: UTF8.self)).keys.sorted()
            guard let name = names.first(where: { $0.lowercased().hasSuffix(".dmg") }),
                  let imageURL = repository.releaseDownload(name, tag: tag) else { return nil }
            let (_, image) = try await answer(to: imageURL, method: "HEAD")
            guard image.statusCode == 200, (1...ReleaseInfo.maxDiskImageBytes).contains(image.expectedContentLength) else { return nil }
            return Files(diskImage: ReleaseAsset(name: name, url: imageURL, size: image.expectedContentLength),
                         checksums: ReleaseAsset(name: "SHA256SUMS.txt", url: checksumURL, size: Int64(data.count)))
        } catch let error as UpdateError where error.kind != .cancelled {
            return nil
        }
    }

    private func answer(to url: URL, method: String, maxBytes: Int = 0) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: UpdateChecker.timeout)
        request.httpMethod = method
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return try await UpdateErrors.mapped("GitHub") { try await client.get(request, maxBytes: maxBytes) }
    }
}

extension GitHubRepository {
    /// The tag a release page of this repository is about: `https://github.com/<owner>/<name>/releases/tag/<tag>`.
    func releaseTag(ofPage url: URL) -> String? {
        guard isReleasePage(url), let path = releasePath(of: url), path.count == 2, path[0] == "tag", Self.isPlainName(path[1]) else { return nil }
        return path[1]
    }

    /// `https://github.com/<owner>/<name>/releases`, where `releases/latest` leads when nothing was released.
    func isReleaseList(_ url: URL) -> Bool {
        isReleasePage(url) && releasePath(of: url)?.isEmpty == true
    }

    /// Where a file of a release is downloaded from; nil for a name that would not stay in that release's folder.
    func releaseDownload(_ name: String, tag: String) -> URL? {
        guard Self.isPlainName(name), Self.isPlainName(tag),
              let url = URL(string: "https://github.com/\(owner)/\(self.name)/releases/download/\(tag)/\(name)"),
              isReleaseDownload(url, tag: tag) else { return nil }
        return url
    }

    /// What follows `/<owner>/<name>/releases` in a path.
    private func releasePath(of url: URL) -> [String]? {
        let segments = url.path(percentEncoded: true).split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard segments.count >= 3, segments[2] == "releases" else { return nil }
        return Array(segments.dropFirst(3))
    }

    /// A tag or file name that means itself in a URL: ASCII letters and digits, `.`, `-`, `_` and `+`.
    private static func isPlainName(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 100 && !text.hasPrefix(".")
            && text.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || (48...57).contains($0.value) || "._-+".unicodeScalars.contains($0)) }
    }
}
