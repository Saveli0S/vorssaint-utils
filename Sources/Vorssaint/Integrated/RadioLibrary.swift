// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Foundation
import SwiftUI

struct RadioBookmark: Codable, Identifiable {
    let id: String
    let pick: RadioPick
    let savedAt: Date
}

struct RadioShow: Codable, Identifiable {
    let id: String
    let name: String

    static let suggestions = [
        Self(id: "AE", name: "Airborne Event"),
        Self(id: "M1", name: "Mona")
    ]

    static func fromURL(_ input: String) -> Self? {
        guard let url = URL(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme),
              ["wfmu.org", "www.wfmu.org"].contains(url.host?.lowercased() ?? ""),
              url.path.range(of: #"^/playlists/[A-Za-z0-9]{1,12}/?$"#, options: .regularExpression) != nil
        else { return nil }
        let id = url.lastPathComponent.uppercased()
        return suggestions.first { $0.id == id } ?? Self(id: id, name: id)
    }
}

struct RadioEpisode: Codable, Identifiable, Equatable {
    let title: String
    let playlist: URL
    var id: String { playlist.lastPathComponent }
}

enum RadioShowFeed {
    struct Feed {
        let name: String
        let episodes: [RadioEpisode]
    }

    static func download(_ show: RadioShow, session: URLSession = .shared) async throws -> Feed {
        let url = URL(string: "https://www.wfmu.org/playlistfeed/\(show.id).xml")!
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw RadioError("Could not load the WFMU playlist feed for \(show.name).")
        }
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> Feed {
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), !reader.name.isEmpty else { throw RadioError("WFMU returned an invalid playlist feed.") }
        let prefix = "WFMU's recent playlists from "
        let name = reader.name.hasPrefix(prefix) ? String(reader.name.dropFirst(prefix.count)) : reader.name
        var seen = Set<String>()
        return Feed(name: name, episodes: Array(reader.episodes.filter { seen.insert($0.id).inserted }.prefix(8)))
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var name = ""
        var episodes: [RadioEpisode] = []
        private var insideItem = false
        private var title = ""
        private var link = ""
        private var value = ""

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            if name == "item" { insideItem = true; title = ""; link = "" }
            value = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { value += string }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case "title":
                if insideItem { title = text }
                else if self.name.isEmpty { self.name = text }
            case "link":
                if insideItem { link = text }
            case "item":
                insideItem = false
                if !title.isEmpty, var parts = URLComponents(string: link),
                   ["http", "https"].contains(parts.scheme),
                   ["wfmu.org", "www.wfmu.org"].contains(parts.host ?? ""),
                   parts.path.range(of: #"^/playlists/shows/[0-9]+$"#, options: .regularExpression) != nil {
                    parts.scheme = "https"
                    parts.host = "www.wfmu.org"
                    parts.query = nil
                    parts.fragment = nil
                    if let url = parts.url { episodes.append(RadioEpisode(title: title, playlist: url)) }
                }
            default: break
            }
            value = ""
        }
    }
}

struct RadioSubscription: Codable, Identifiable {
    var show: RadioShow
    var episodes: [RadioEpisode] = []
    var unread: Set<String> = []
    var fetched = false
    var id: String { show.id }

    mutating func update(_ feed: RadioShowFeed.Feed) {
        // A temporary empty feed must not erase the comparison baseline.
        guard !feed.episodes.isEmpty else { return }
        if fetched {
            let known = Set(episodes.map(\.id))
            let firstKnown = feed.episodes.firstIndex { known.contains($0.id) } ?? feed.episodes.endIndex
            unread.formUnion(feed.episodes[..<firstKnown].map(\.id))
        }
        unread.formIntersection(feed.episodes.map(\.id))
        episodes = feed.episodes
        show = RadioShow(id: show.id, name: feed.name)
        fetched = true
    }
}

@MainActor final class RadioSubscriptions: ObservableObject {
    static let shared = RadioSubscriptions(defaults: UserDefaults(suiteName: "local.radioafter.companion") ?? .standard)
    @Published private(set) var items: [RadioSubscription]
    @Published private(set) var loading = false
    @Published private(set) var error = ""
    private let defaults: UserDefaults
    private let download: (RadioShow) async throws -> RadioShowFeed.Feed
    private var poll: Task<Void, Never>?

    init(defaults: UserDefaults, download: @escaping (RadioShow) async throws -> RadioShowFeed.Feed = {
        try await RadioShowFeed.download($0)
    }) {
        self.defaults = defaults
        self.download = download
        items = defaults.data(forKey: "radioSubscriptions")
            .flatMap { try? JSONDecoder().decode([RadioSubscription].self, from: $0) } ?? []
    }

    var unreadCount: Int { items.reduce(0) { $0 + $1.unread.count } }

    func follow(_ show: RadioShow) {
        guard !items.contains(where: { $0.id == show.id }) else { return }
        items.append(RadioSubscription(show: show))
        persist()
        Task { await refresh() }
    }

    func unfollow(_ id: String) {
        items.removeAll { $0.id == id }
        persist()
    }

    func markRead(_ episode: RadioEpisode, in id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].unread.remove(episode.id)
        persist()
    }

    func monitor(enabled: Bool) {
        if !enabled { poll?.cancel(); poll = nil; return }
        guard poll == nil else { return }
        poll = Task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(1800))
            }
        }
    }

    func refresh() async {
        guard !loading, !items.isEmpty else { return }
        loading = true
        error = ""
        defer { loading = false }
        var attempted = Set<String>()
        while !Task.isCancelled, let show = items.first(where: { !attempted.contains($0.id) })?.show {
            attempted.insert(show.id)
            do {
                let feed = try await download(show)
                guard !Task.isCancelled else { return }
                if let index = items.firstIndex(where: { $0.id == show.id }) {
                    items[index].update(feed)
                    persist()
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) { defaults.set(data, forKey: "radioSubscriptions") }
    }
}

struct RadioLibraryView: View {
    @ObservedObject var model: RadioModel
    let onPlay: () -> Void
    @ObservedObject private var shows = RadioSubscriptions.shared
    @State private var tab = "Saved"
    @State private var selected: RadioBookmark?
    @State private var upcoming: [RadioPick] = []
    @State private var loading = false
    @State private var error = ""
    @State private var showURL = ""

    var body: some View {
        Picker("Radio library", selection: $tab) {
            Text("Saved Broadcasts").tag("Saved")
            Text("Follow Shows").tag("Shows")
        }.pickerStyle(.segmented).labelsHidden()
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if tab == "Saved" { bookmarks } else { subscriptions }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: selected?.id) {
            upcoming = []
            error = ""
            guard let selected else { return }
            loading = true
            defer { if !Task.isCancelled { loading = false } }
            do {
                let picks = try await RadioArchive.continuation(after: selected.pick)
                if !Task.isCancelled { upcoming = Array(picks.prefix(12)) }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    @ViewBuilder private var bookmarks: some View {
        if model.bookmarks.isEmpty {
            Text("Use Save spot while following a broadcast.").foregroundStyle(.secondary)
        }
        ForEach(model.bookmarks) { bookmark in
            VStack(alignment: .leading, spacing: 5) {
                Text(bookmark.pick.broadcast).font(.callout.bold())
                Text(bookmark.pick.title + " · " + bookmark.pick.artist).font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Resume broadcast") {
                        Task { if await model.resumeBroadcast(bookmark) { onPlay() } }
                    }.disabled(model.busy)
                    Button(selected?.id == bookmark.id ? "Hide tracks" : "Upcoming tracks") {
                        selected = selected?.id == bookmark.id ? nil : bookmark
                    }
                    if let url = bookmark.pick.broadcastURL { Link("Open archive", destination: url) }
                    Spacer()
                    Button(role: .destructive) {
                        if selected?.id == bookmark.id { selected = nil }
                        model.removeBookmark(bookmark)
                    } label: { Image(systemName: "trash") }.help("Remove bookmark").accessibilityLabel("Remove bookmark")
                }.controlSize(.small)
                if selected?.id == bookmark.id {
                    if loading { ProgressView().controlSize(.small) }
                    else if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.secondary) }
                    else if upcoming.isEmpty { Text("No more tracks listed.").font(.caption) }
                    ForEach(Array(upcoming.enumerated()), id: \.offset) { _, pick in
                        Text(pick.title + " · " + pick.artist).font(.caption).lineLimit(1)
                    }
                }
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
             .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    @ViewBuilder private var subscriptions: some View {
        HStack {
            Menu("Follow a show") {
                ForEach(RadioShow.suggestions) { show in
                    Button(show.name) { shows.follow(show) }.disabled(shows.items.contains { $0.id == show.id })
                }
            }.fixedSize()
            Spacer()
            if shows.loading { ProgressView().controlSize(.small) }
            Button("Refresh feeds") { Task { await shows.refresh() } }.disabled(shows.loading || shows.items.isEmpty)
        }
        HStack {
            TextField("WFMU show URL", text: $showURL)
            Button("Follow") {
                guard let show = RadioShow.fromURL(showURL) else { return }
                shows.follow(show)
                showURL = ""
            }.disabled(RadioShow.fromURL(showURL) == nil)
        }.controlSize(.small)
        if !shows.error.isEmpty { Text(shows.error).font(.caption).foregroundStyle(.orange) }
        ForEach(shows.items) { subscription in
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(subscription.show.name).font(.callout.bold())
                    Spacer()
                    Button("Unfollow") { shows.unfollow(subscription.id) }.controlSize(.small)
                }
                ForEach(subscription.episodes) { episode in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(episode.title).font(.caption).lineLimit(1)
                        HStack {
                            Button("Open playlist") {
                                shows.markRead(episode, in: subscription.id)
                                NSWorkspace.shared.open(episode.playlist)
                            }
                            Button("Play from start") {
                                Task {
                                    if await model.playEpisode(episode) {
                                        shows.markRead(episode, in: subscription.id)
                                        onPlay()
                                    }
                                }
                            }.disabled(model.busy)
                            if subscription.unread.contains(episode.id) {
                                Text("New episode").font(.caption2.weight(.semibold)).foregroundStyle(.mint)
                            }
                        }.controlSize(.small)
                    }
                }
                if subscription.episodes.isEmpty && !shows.loading {
                    Text("No episodes loaded.").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
             .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}
