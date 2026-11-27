import SwiftUI

struct IntegratedUpdatesView: View {
    private struct Build: Decodable {
        let upstreamTag: String
        let archive: String
    }

    private static let upstream = URL(string: "https://github.com/vorssaint/vorssaint-utils/releases/latest")!
    private static let repository = URL(string: "https://github.com/Saveli0S/vorssaint-utils")!
    private static let manifest = repository.appending(path: "releases/latest/download/integrated-update.json")

    @State private var upstreamTag: String?
    @State private var build: Build?
    @State private var issue: String?
    @State private var isChecking = false

    private var installed: String { "v" + AppInfo.version }
    private var latestBuildURL: URL {
        Self.repository.appending(path: "releases/latest/download")
            .appending(path: build?.archive ?? "Notch-Desk.zip")
    }

    var body: some View {
        Section("Updates") {
            LabeledContent("Installed upstream version", value: installed)
            LabeledContent("Latest stable Vorssaint", value: upstreamTag ?? "—")
            LabeledContent("Latest Notch Desk build", value: build?.upstreamTag ?? "—")
            if let issue {
                Text(issue).foregroundStyle(.secondary)
            } else if let upstreamTag {
                if upstreamTag == build?.upstreamTag {
                    Label("Build for \(upstreamTag) is ready", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label("Build for \(upstreamTag) is pending", systemImage: "clock")
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Check Now") { Task { await refresh() } }
                    .disabled(isChecking)
                if isChecking { ProgressView().controlSize(.small) }
                if upstreamTag == build?.upstreamTag, build != nil {
                    Link("Download build", destination: latestBuildURL)
                }
                Link("Build logs", destination: Self.repository.appending(path: "actions/workflows/integrated-release.yml"))
            }
        }
        .task { await refresh() }
    }

    @MainActor private func refresh() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        upstreamTag = nil
        build = nil
        issue = nil
        do {
            async let latest = Self.fetch(Self.upstream)
            async let manifest = Self.fetch(Self.manifest)
            let (_, upstreamResponse) = try await latest
            guard upstreamResponse.statusCode == 200,
                  let url = upstreamResponse.url,
                  url.host == "github.com",
                  url.path.hasPrefix("/vorssaint/vorssaint-utils/releases/tag/v"),
                  url.lastPathComponent.range(of: #"^v[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil
            else { throw URLError(.badServerResponse) }
            upstreamTag = url.lastPathComponent
            let (data, response) = try await manifest
            if response.statusCode == 404 { return }
            guard response.statusCode == 200 else { throw URLError(.badServerResponse) }
            let candidate = try JSONDecoder().decode(Build.self, from: data)
            guard candidate.archive == "Notch-Desk.zip",
                  candidate.upstreamTag.range(of: #"^v[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil
            else { throw URLError(.badServerResponse) }
            build = candidate
        } catch {
            if !Task.isCancelled { issue = "Could not check \(upstreamTag == nil ? "Vorssaint releases" : "the Notch Desk build"). Try again." }
        }
    }

    private static func fetch(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("Notch Desk update check", forHTTPHeaderField: "User-Agent")
        let (data, result) = try await URLSession.shared.data(for: request)
        guard let response = result as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, response)
    }
}
