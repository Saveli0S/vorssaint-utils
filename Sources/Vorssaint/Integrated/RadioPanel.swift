import AppKit
import ApplicationServices
import SwiftUI

struct RadioEntry: Codable, Identifiable {
  let id: UUID
  let pick: RadioPick
  let after: String
  var previousArtist: String? = nil
  var journey: UUID? = nil
  var playedAt: Date? = nil
}

@MainActor final class RadioModel: ObservableObject {
  @Published var current: RadioSnapshot?
  @Published var anchor: RadioSnapshot?
  @Published var picks: [RadioPick] = []
  @Published var message = ""
  @Published var section = "What played next?"
  @Published var loading = false
  @Published var busy = false
  @Published var settings = false
  @Published var mediaKeysAvailable = false

  // A manual recommendation owns the keys even without Spotify Web API authorization.
  var widgetTrackURI: String? {
    guard activePick != nil, !history.isEmpty else { return nil }
    return current?.uri
  }
  @Published var history: [RadioSnapshot] = []
  @Published var tried = Set<String>()
  private var generation = UUID()
  private var activePick: RadioPick?
  private struct PreviousMenu {
    let activePick: RadioPick?
    let matches: [RadioPick]
    let alternatives: [RadioPick]
  }
  private var previousMenus: [PreviousMenu] = []
  private var manual: (pick: RadioPick, previous: RadioSnapshot)?
  @Published var continuous: Bool {
    didSet {
      defaults.set(continuous, forKey: "continuousRadio")
      if !continuous { stopRadio() }
    }
  }
  @Published private(set) var radioActive = false
  @Published private(set) var entries: [RadioEntry]
  @Published private(set) var bookmarks: [RadioBookmark]
  @Published var queueLabel = ""
  @Published private(set) var showCursor: RadioPick?
  private var journey = UUID()
  private let continueBroadcast: (RadioPick) async throws -> [RadioPick]
  @Published var liking = false
  private let defaults: UserDefaults
  private let authorized: @MainActor () -> Bool
  private let device: @MainActor (String) async throws -> String
  private let enqueue: @MainActor (String,String) async throws -> Void
  private let saveLike: @MainActor (String) async throws -> Void
  private let search: (RadioSnapshot) async throws -> [RadioPick]
  private let recent: (Int) async throws -> [RadioPick]
  private var plan: Task<Void,Never>?
  private var session = UUID()
  private var pending: RadioPick?
  private var submitted = false
  private var radioRecent: [String] = []
  let player: ([String]) async throws -> RadioSnapshot
  let resolve: (RadioPick) async throws -> String
  init(
    player: @escaping ([String]) async throws -> RadioSnapshot = RadioSpotifyPlayer.call,
    resolve: @escaping (RadioPick) async throws -> String = RadioCatalog.resolve,
    defaults: UserDefaults = .standard,
    authorized: @escaping @MainActor () -> Bool = { SpotifyAccount.shared.connected },
    device: @escaping @MainActor (String) async throws -> String = { try await SpotifyAccount.shared.device(playing:$0) },
    enqueue: @escaping @MainActor (String,String) async throws -> Void = { try await SpotifyAccount.shared.enqueue($0,device:$1) },
    saveLike: @escaping @MainActor (String) async throws -> Void = { try await SpotifyAccount.shared.like($0) },
    search: @escaping (RadioSnapshot) async throws -> [RadioPick] = RadioArchive.search,
    recent: @escaping (Int) async throws -> [RadioPick] = { try await RadioArchive.recent(offset:$0) },
    continueBroadcast: @escaping (RadioPick) async throws -> [RadioPick] = RadioArchive.continuation
  ) {
    self.dislikes = Set(defaults.stringArray(forKey:"dislikes") ?? [])
    self.defaults = defaults
    self.continuous = defaults.object(forKey:"continuousRadio") as? Bool ?? true
    self.entries = (try? JSONDecoder().decode([RadioEntry].self, from: defaults.data(forKey:"radioHistory") ?? Data())) ?? []
    self.bookmarks = defaults.data(forKey: "radioBookmarks")
      .flatMap { try? JSONDecoder().decode([RadioBookmark].self, from: $0) } ?? []
    self.authorized = authorized
    self.device = device
    self.enqueue = enqueue
    self.saveLike = saveLike
    self.search = search
    self.recent = recent
    self.continueBroadcast = continueBroadcast
    self.player = player
    self.resolve = resolve
  }
  func searchSpotify(_ pick: RadioPick) {
    guard !busy, let current else { return }
    manual = (pick, current)
    if let query = (pick.artist + " " + pick.title).addingPercentEncoding(
      withAllowedCharacters: .alphanumerics),
      let u = URL(string: "spotify:search:" + query)
    {
      NSWorkspace.shared.open(u)
    }
  }
  private var dislikes: Set<String>
  private var request: Task<Void, Never>?
  private var reading = false
  private var transportRevision = 0
  private var recentOffset = 0
  var choices: [RadioPick] {
    picks.filter { $0.uri == nil || $0.uri != current?.uri }.filter { !tried.contains($0.id) && !dislikes.contains(dislikeKey($0)) }
  }
  private func dislikeKey(_ pick: RadioPick) -> String { (anchor?.uri ?? "") + "|" + pick.id }
  func stopRadio() {
    plan?.cancel()
    session = UUID()
    pending = nil
    submitted = false
    radioActive = false
    queueLabel = ""
  }
  func record(_ pick: RadioPick, after previous: RadioSnapshot) {
    entries.insert(RadioEntry(id:UUID(),pick:pick,after:previous.title,
                             previousArtist:previous.artist,journey:journey,playedAt:Date()),at:0)
    entries = Array(entries.prefix(100))
    if let data = try? JSONEncoder().encode(entries) { defaults.set(data,forKey:"radioHistory") }
  }
  func like(uri: String?, pick: RadioPick? = nil) async {
    guard !liking else { return }
    guard authorized() else { settings = true; message = "Connect Spotify to save to Liked Songs."; return }
    liking = true
    defer { liking = false }
    do {
      let value: String
      if let uri { value = uri } else if let pick { value = try await resolve(pick) } else { return }
      try await saveLike(value)
      message = "Saved to Liked Songs."
    } catch { message = error.localizedDescription }
  }
  private func prepareRadio(_ track: RadioSnapshot, candidates: [RadioPick]) async {
    let key = session
    var options = candidates
    if options.isEmpty, showCursor == nil {
      options = (try? await recent(recentOffset)) ?? []
      guard key == session else { return }
      recentOffset += 12
      if !options.isEmpty { picks = options; section = "More from KEXP" }
    }
    let candidates = Array(options.prefix(showCursor == nil ? 5 : 12))
    var searchError: SpotifySearchError?
    for var pick in candidates + (showCursor == nil ? RadioArchive.archiveShelf : []) {
      guard key == session, radioActive, !Task.isCancelled else { return }
      guard !dislikes.contains(track.uri + "|" + pick.id) else { continue }
      let uri: String
      do {
        uri = try await resolve(pick)
      } catch {
        if let failure = error as? SpotifySearchError { searchError = failure }
        continue
      }
      guard uri != track.uri, !radioRecent.contains(uri) else { continue }
      guard key == session, current?.uri == track.uri else { return }
      pick.uri = uri
      pending = pick
      queueLabel = "Up next · " + pick.title
      if !picks.contains(where: { $0.id == pick.id }) { picks.append(pick) }
      if let now = current { await submitIfDue(now) }
      return
    }
    guard key == session else { return }
    stopRadio()
    message = searchError?.localizedDescription ?? (showCursor != nil
      ? "No playable tracks left in this broadcast." : "No playable radio pick found. Choose a track to restart.")
  }
  private func submitIfDue(_ now: RadioSnapshot) async {
    guard radioActive, now.playing, !submitted, let pick = pending, let uri = pick.uri,
      now.duration.map({ $0 - now.position <= 35 }) ?? false else { return }
    let key = session
    submitted = true
    do {
      let target = try await device(now.uri)
      guard session == key, current?.uri == now.uri else { return }
      try await enqueue(uri,target)
      if session == key { queueLabel = "Queued · " + pick.title }
    } catch {
      guard key == session else { return }
      stopRadio()
      message = error.localizedDescription
    }
  }
  private func advance(_ pick: RadioPick, from old: RadioSnapshot, to now: RadioSnapshot, start: Bool, replacing: Bool = false, followsShow: Bool = false) {
    if !replacing {
      history.append(old)
      previousMenus.append(PreviousMenu(
        activePick: activePick,
        matches: section == "What played next?" ? choices : [],
        alternatives: section == "From other WFMU shows" || section == "More from KEXP" ? choices : []
      ))
    }
    activePick = pick
    showCursor = followsShow ? pick : nil
    record(pick,after:old)
    if start { radioRecent = [old.uri] }
    radioRecent = Array((radioRecent + [now.uri]).suffix(12))
    stopRadio()
    radioActive = continuous && authorized()
    discover(now, keepHistory:true)
    if radioActive { queueLabel = "Finding the next track…" }
    else if continuous { message = "Connect Spotify in Settings for Continuous Radio." }
  }
  func discover(_ snapshot: RadioSnapshot, keepHistory: Bool = false) {
    request?.cancel()
    let token = UUID()
    generation = token
    current = snapshot
    anchor = snapshot
    if !keepHistory {
      history = []
      previousMenus = []
      activePick = nil
      showCursor = nil
      journey = UUID()
    }
    manual = nil
    tried = []
    if let showCursor {
      loadBroadcastContinuation(from:showCursor, track:snapshot, token:token)
      return
    }
    section = "What played next?"
    let local = RadioArchive.local(snapshot)
    picks = local
    if picks.isEmpty { showShelf() }
    loading = true
    message = ""
    request = Task {
      do {
        let more = try await search(snapshot)
        guard generation == token else { return }
        var seen = Set<String>()
        let matches = (local + more).filter { seen.insert($0.id).inserted }
        if !matches.isEmpty { section = "What played next?"; picks = matches }
      } catch {
        guard generation == token else { return }
        message = "The KEXP archive didn’t respond. Refresh to try again."
      }
      if picks.isEmpty { showShelf() }
      loading = false
      if radioActive {
        let candidates = section == "What played next?" ? picks : []
        plan = Task { await prepareRadio(snapshot,candidates:candidates) }
      }
    }
  }
  private func loadBroadcastContinuation(from pick: RadioPick, track: RadioSnapshot, token: UUID) {
    section = "Next in this broadcast"
    picks = []
    loading = true
    message = ""
    request = Task {
      do {
        let more = try await continueBroadcast(pick)
        guard generation == token else { return }
        var seen: Set<String> = [pick.id]
        picks = more.filter { seen.insert($0.id).inserted }
        loading = false
        if choices.isEmpty {
          stopRadio()
          message = "You reached the end of this broadcast. Browse other broadcasts to continue."
        } else if radioActive {
          let candidates = choices
          plan = Task { await prepareRadio(track,candidates:candidates) }
        }
      } catch {
        guard generation == token else { return }
        stopRadio()
        loading = false
        message = error.localizedDescription
      }
    }
  }

  func saveBroadcastSpot() {
    guard let pick = showCursor, pick.uri == current?.uri, let id = pick.episodeID else { return }
    bookmarks.removeAll { $0.id == id }
    bookmarks.insert(RadioBookmark(id: id, pick: pick, savedAt: Date()), at: 0)
    persistBookmarks()
    message = "Broadcast position saved."
  }

  func removeBookmark(_ bookmark: RadioBookmark) {
    bookmarks.removeAll { $0.id == bookmark.id }
    persistBookmarks()
  }

  private func persistBookmarks() {
    if let data = try? JSONEncoder().encode(bookmarks) { defaults.set(data, forKey: "radioBookmarks") }
  }

  func resumeBroadcast(_ bookmark: RadioBookmark) async -> Bool {
    if current == nil { await sync() }
    guard current != nil else {
      message = "Open Spotify and start a track to resume the broadcast."
      return false
    }
    return await play(bookmark.pick, follow: true)
  }

  func playEpisode(_ episode: RadioEpisode) async -> Bool {
    if current == nil { await sync() }
    guard !busy, let old = current else {
      message = "Open Spotify and start a track to play this broadcast."
      return false
    }
    busy = true
    transportRevision += 1
    message = ""
    defer { busy = false }
    do {
      let tracks = try await RadioArchive.wfmuPlaylist(episode.playlist, broadcast: episode.title)
      for pick in tracks.prefix(12) {
        do {
          let uri = try await resolve(pick)
          try await startPlayback(pick, uri: uri, from: old, followsShow: true)
          return true
        } catch is RadioCatalogNoMatch {
          continue
        }
      }
      message = "No Spotify match among the first 12 tracks. Open the station playlist for this episode."
    } catch { message = error.localizedDescription }
    return false
  }

  func leaveBroadcast() {
    guard let current, !busy else { return }
    showCursor = nil
    stopRadio()
    discover(current, keepHistory:true)
  }

  var canFollowCurrentBroadcast: Bool { activePick?.canFollowBroadcast == true }

  func followCurrentBroadcast() {
    guard !busy, let current, let activePick, activePick.canFollowBroadcast else { return }
    guard !submitted else { message = "A track is already queued in Spotify. Try again after it starts."; return }
    showCursor = activePick
    stopRadio()
    radioActive = continuous && authorized()
    discover(current,keepHistory:true)
  }

  func startFromHistory(_ entry: RadioEntry) async {
    guard !busy, let current, let uri = entry.pick.uri else { return }
    transportRevision += 1
    busy = true
    defer { busy = false }
    do {
      var track = current
      if current.uri != uri {
        let before = try await player(["play",current.uri,uri,entry.pick.title,entry.pick.artist])
        track = RadioSnapshot(title:entry.pick.title,artist:entry.pick.artist,uri:before.startedURI ?? uri,position:0,playing:true)
      }
      stopRadio()
      discover(track)
    } catch { message = error.localizedDescription }
  }

  func showShelf() {
    section = "From other WFMU shows"
    picks = RadioArchive.archiveShelf.filter { $0.uri != current?.uri }
  }
  func anotherBroadcast() {
    guard !busy, !loading else { return }
    if showCursor != nil { leaveBroadcast() }
    request?.cancel()
    generation = UUID()
    let token = generation
    loading = true
    message = ""
    request = Task {
      do {
        let page = try await RadioArchive.recent(offset: recentOffset)
        guard token == generation else { return }
        recentOffset += 12
        var seen = Set<String>()
        let unique = page.filter {
          seen.insert($0.id).inserted && !tried.contains($0.id)
            && !dislikes.contains(dislikeKey($0))
        }
        if unique.isEmpty {
          message = "No new tracks here. Try another broadcast."
        } else {
          section = "More from KEXP"
          picks = unique
        }
      } catch {
        guard token == generation else { return }
        message = error.localizedDescription
      }
      loading = false
    }
  }
  func lookup(_ title: String) {
    let term = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty, !busy else { return }
    if showCursor != nil { leaveBroadcast() }
    request?.cancel()
    generation = UUID()
    let token = generation
    section = "Radio archive search"
    picks = []
    message = ""
    loading = true
    request = Task {
      do {
        let matches = try await RadioArchive.lookup(term)
        guard generation == token else { return }
        picks = matches
        if matches.isEmpty { message = "No matches in the radio archive." }
      } catch {
        guard generation == token else { return }
        message = error.localizedDescription
      }
      loading = false
    }
  }
  func sync(force: Bool = false) async {
    guard !reading, !busy else { return }
    reading = true
    defer { reading = false }
    let token = generation
    let revision = transportRevision
    do {
      let now = try await player([])
      guard !busy, generation == token, revision == transportRevision else { return }
      if !force, let pending = manual, now.uri != pending.previous.uri,
        radioNormalized(pending.pick.title) == radioNormalized(now.title),
        now.artist.components(separatedBy: ", ").contains(where: {
          radioNormalized($0) == radioNormalized(pending.pick.artist)
        })
      {
        advance(pending.pick, from:pending.previous, to:now, start:true, followsShow:showCursor != nil)
      } else if let old = current, old.uri != now.uri, radioActive, submitted, let pick = pending, pick.uri == now.uri {
        advance(pick,from:old,to:now,start:false,followsShow:showCursor != nil)
      } else if current?.uri != now.uri {
        stopRadio()
        discover(now)
      } else if force && !radioActive {
        discover(now, keepHistory:true)
      } else {
        current = now
        await submitIfDue(now)
      }
    } catch {
      guard !busy, generation == token, revision == transportRevision else { return }
      stopRadio()
      showCursor = nil
      if current != nil {
        generation = UUID()
        request?.cancel()
        history = []
        current = nil
        anchor = nil
        picks = []
        loading = false
      }
      message = error.localizedDescription
    }
  }
  func togglePlayback() async {
    guard !busy, let track = current else { return }
    transportRevision += 1
    busy = true
    defer { busy = false }
    do {
      current = try await player([track.playing ? "pause" : "resume", track.uri])
      message = ""
    } catch { message = error.localizedDescription }
  }
  private func startPlayback(_ pick: RadioPick, uri: String, from old: RadioSnapshot, replacingFor seed: RadioSnapshot? = nil, followsShow: Bool = false) async throws {
    let previous = try await player(["play", old.uri, uri, pick.title, pick.artist])
    let actualURI = previous.startedURI ?? uri
    var played = pick
    played.uri = actualURI
    let now = RadioSnapshot(title: pick.title, artist: pick.artist, uri: actualURI, position: 0, playing: true)
    advance(played, from: seed ?? previous, to: now, start: true, replacing: seed != nil, followsShow:followsShow)
  }

  @discardableResult func play(_ pick: RadioPick, follow: Bool = false) async -> Bool {
    guard !busy, let old = current else { return false }
    transportRevision += 1
    busy = true
    message = ""
    defer { busy = false }
    do {
      let uri = try await resolve(pick)
      try await startPlayback(pick, uri: uri, from: old, followsShow:follow || showCursor != nil)
      return true
    } catch { message = error.localizedDescription; return false }
  }

  func next() async {
    guard !busy, !(showCursor != nil && loading), let old = current else { return }
    busy = true
    transportRevision += 1
    message = "Finding a playable track…"
    defer { busy = false }

    let visible = choices
    let recent = history.suffix(12).map { radioNormalized($0.artist) + "|" + radioNormalized($0.title) }
    let pool = visible + (showCursor == nil ? RadioArchive.archiveShelf : [])
    // Keep archive order among fresh tracks. Revisit the least recent first once exhausted.
    let ranked = pool.enumerated().sorted { first, second in
      let a = recent.lastIndex(of:first.element.id) ?? -1
      let b = recent.lastIndex(of:second.element.id) ?? -1
      return a == b ? first.offset < second.offset : a < b
    }.map(\.element)
    let prepared = pending.map { [$0] } ?? []
    let followsShow = showCursor != nil
    let candidates = prepared + (followsShow ? visible : ranked)
    guard let pick = await playable(candidates, seed:old, current:old, skipping:tried, lookupLimit:followsShow ? 12 : 3),
      let uri = pick.uri else {
      message = followsShow ? "No playable tracks left in this broadcast." : "No playable picks here. Try another broadcast."
      return
    }
    do {
      try await startPlayback(pick, uri:uri, from:old, followsShow:followsShow)
      if !visible.contains(where: { $0.id == pick.id }) {
        message = "Playing " + pick.title + " from " + pick.broadcast + "."
      }
    } catch { message = error.localizedDescription }
  }

  private func playable(_ candidates: [RadioPick], seed: RadioSnapshot, current: RadioSnapshot,
                        skipping: Set<String>, lookupLimit: Int) async -> RadioPick? {
    var seen = skipping
    for track in [seed, current] {
      seen.insert(radioNormalized(track.artist) + "|" + radioNormalized(track.title))
    }
    let excludedURIs = Set([seed.uri, current.uri])
    var lookups = 0
    for var candidate in candidates {
      guard seen.insert(candidate.id).inserted,
        !dislikes.contains(seed.uri + "|" + candidate.id) else { continue }
      if candidate.uri == nil {
        candidate.uri = RadioArchive.archiveShelf.first { $0.id == candidate.id }?.uri
      }
      if candidate.uri == nil {
        guard lookups < lookupLimit else { continue }
        lookups += 1
        candidate.uri = try? await resolve(candidate)
      }
      if let uri = candidate.uri, !excludedURIs.contains(uri) { return candidate }
    }
    return nil
  }

  func dislike() async {
    guard !busy, let seed = history.last, let now = current, let rejected = activePick else { return }
    busy = true
    transportRevision += 1
    defer { busy = false }
    generation = UUID()
    request?.cancel()
    loading = false
    stopRadio()
    dislikes.insert(seed.uri + "|" + rejected.id)
    defaults.set(Array(dislikes), forKey:"dislikes")

    message = "Finding another track after “" + seed.title + "”…"
    do {
      let menu = previousMenus.last
      let knownMatches = RadioArchive.local(seed) + (menu?.matches ?? [])
      var replacement = await playable(knownMatches, seed:seed, current:now, skipping:[], lookupLimit:knownMatches.count)
      var usedAlternative = false
      if replacement == nil {
        var archiveError: Error?
        do {
          let matches = try await search(seed)
          replacement = await playable(matches, seed:seed, current:now, skipping:Set(knownMatches.map(\.id)), lookupLimit:matches.count)
        } catch { archiveError = error }
        if replacement == nil, let alternatives = menu?.alternatives {
          replacement = await playable(alternatives, seed:seed, current:now, skipping:[], lookupLimit:3)
          usedAlternative = replacement != nil
        }
        if replacement == nil, let archiveError { throw archiveError }
      }
      guard let pick = replacement, let uri = pick.uri else {
        message = "No other playable radio picks found after “" + seed.title + "”."
        return
      }
      try await startPlayback(pick, uri:uri, from:now, replacingFor:seed)
      message = usedAlternative
        ? "Playing " + pick.title + " from " + pick.broadcast + "."
        : "After “" + seed.title + "” · Playing " + pick.title + "."
    } catch { message = error.localizedDescription }
  }

  func back() async {
    guard !busy, let target = history.last, let now = current else { return }
    transportRevision += 1
    busy = true
    defer { busy = false }
    do {
      _ = try await player([
        now.uri, target.uri, String(target.position), target.playing ? "playing" : "paused",
      ])
      history.removeLast()
      stopRadio()
      showCursor = nil
      discover(target, keepHistory:true)
      activePick = previousMenus.popLast()?.activePick
      manual = nil
      message = ""
    } catch { message = error.localizedDescription }
  }
}
private let accent = Color(red: 0.60, green: 0.65, blue: 1.0)
struct RadioView: View {
  @ObservedObject var model: RadioModel
  @State private var searching = false
  @State private var term = ""
  @State private var client = ""
  @ObservedObject private var account = SpotifyAccount.shared
  @State private var showHistory = false
  @State private var showLibrary = false
  @ObservedObject private var subscriptions = RadioSubscriptions.shared
  private let tile = Color(white: 0.085)
  var body: some View {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 2) {
          Text("Radio After").font(.system(size: 13, weight: .semibold))
          Spacer()
          icon("magnifyingglass", "Search the radio archive") {
            showHistory = false
            showLibrary = false
            searching.toggle()
            model.settings = false
          }
          icon("clock.arrow.circlepath", "Listening history") { showHistory.toggle(); showLibrary = false; model.settings = false }
          icon("bookmark", subscriptions.unreadCount == 0 ? "Radio library" : "Radio library, \(subscriptions.unreadCount) new episodes") {
            showLibrary.toggle(); showHistory = false; model.settings = false
          }.overlay(alignment: .topTrailing) {
            if subscriptions.unreadCount > 0 {
              Circle().fill(.mint).frame(width: 6, height: 6).allowsHitTesting(false)
            }
          }
          icon("gearshape", "Settings") { model.settings.toggle(); showHistory = false; showLibrary = false }
        }.frame(height: 28)
      if model.settings {
        ScrollView {
          VStack(alignment:.leading,spacing:10) {
            Toggle("Continuous Radio", isOn:$model.continuous).toggleStyle(.switch)
            Text("Choose a radio pick to start. Turning this off stops future additions to your Spotify queue.").font(.caption).foregroundStyle(.secondary)
            Divider()
            Text("Media keys").font(.headline)
            Text("During radio playback, Next selects a recommendation and Previous dislikes the current pick.").font(.caption).foregroundStyle(.secondary)
            if !model.mediaKeysAvailable {
              Button("Allow Accessibility…") {
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String:true]
                _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
                NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
              }
            }
            Divider()
            Text(account.connected ? "Spotify connected" : "Connect Spotify").font(.headline)
            Text("Create a Web API app with your Premium account and register this redirect URI.").font(.callout)
            HStack {
              Text(SpotifyAccount.callback).font(.system(size:11,design:.monospaced))
              icon("doc.on.doc","Copy redirect URI") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(SpotifyAccount.callback,forType:.string)
              }
            }
            Link("Open Spotify Developer Dashboard",destination:URL(string:"https://developer.spotify.com/dashboard")!)
            HStack {
              TextField("Client ID",text:$client)
              Button(account.connected ? "Reconnect" : "Connect") { Task { await account.connect(client:client) } }.disabled(client.isEmpty || account.connecting)
            }
            if !account.status.isEmpty { Text(account.status).font(.caption) }
          }.padding(12).frame(maxWidth:.infinity,alignment:.leading).background(tile,in:RoundedRectangle(cornerRadius:14))
        }
      } else if showLibrary {
        RadioLibraryView(model: model) { showLibrary = false }
      } else if showHistory {
        Text("Listening journey").font(.headline)
        ScrollView {
          if model.entries.isEmpty { Text("Tracks you play through Radio After appear here.").foregroundStyle(.secondary) }
          let groups = Dictionary(grouping:model.entries) { $0.journey?.uuidString ?? "earlier" }
          let order = model.entries.map { $0.journey?.uuidString ?? "earlier" }
          let journeys = order.enumerated().filter { offset, key in order.firstIndex(of:key) == offset }.map(\.element)
          ForEach(journeys,id:\.self) { id in
            VStack(alignment:.leading,spacing:5) {
              if let date = groups[id]?.first?.playedAt {
                Text(date.formatted(date:.abbreviated,time:.shortened)).font(.caption).foregroundStyle(.secondary)
              } else {
                Text("Earlier listening").font(.caption).foregroundStyle(.secondary)
              }
              ForEach(Array((groups[id] ?? []).reversed())) { entry in
                HStack(spacing:5) {
                  VStack(alignment:.leading,spacing:3) {
                    Text(entry.after + " → " + entry.pick.title).font(.callout.bold())
                    let artists = [entry.previousArtist, entry.pick.artist].compactMap { $0 }
                    Text(artists.joined(separator:" → ") + " · " + entry.pick.broadcast)
                      .font(.caption).foregroundStyle(.secondary)
                  }
                  Spacer()
                  icon("play.circle","Start a new radio journey from " + entry.pick.title) {
                    Task { await model.startFromHistory(entry); showHistory = false }
                  }.disabled(model.busy || entry.pick.uri == nil)
                  icon("heart","Save " + entry.pick.title + " to Liked Songs") {
                    Task { await model.like(uri:entry.pick.uri,pick:entry.pick) }
                  }.disabled(model.liking)
                  if let url = entry.pick.broadcastURL {
                    icon("antenna.radiowaves.left.and.right","Open broadcast") { NSWorkspace.shared.open(url) }
                  }
                }.padding(8).background(tile,in:RoundedRectangle(cornerRadius:10))
              }
            }.padding(.bottom,8)
          }
        }
      } else {
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Label("SPOTIFY", systemImage: "waveform").font(.caption.bold()).foregroundStyle(accent)
            Spacer()
            Text(model.queueLabel).font(.caption).lineLimit(1).foregroundStyle(.secondary)
          }
          Text(model.current?.title ?? "Waiting for Spotify").font(.system(size: 23, weight: .bold))
            .lineLimit(1)
          HStack {
            Text(model.current?.artist ?? "Play a track in Spotify").foregroundStyle(
              .secondary
            ).lineLimit(1)
            Spacer()
            if let uri = model.current?.uri {
              icon("heart", "Save current track to Liked Songs") { Task { await model.like(uri:uri) } }.disabled(model.liking)
            }
            let isPlaying = model.current?.playing == true
            Button {
              Task { await model.togglePlayback() }
            } label: {
              Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .foregroundStyle(.black).frame(width: 30, height: 30)
                .background(accent, in: Circle())
            }
            .buttonStyle(.plain).disabled(model.current == nil || model.busy)
            .accessibilityLabel(isPlaying ? "Pause" : "Play")
            .help(
              model.current == nil ? "Waiting for a Spotify track" : (isPlaying ? "Pause" : "Play"))
            if model.current != nil {
              icon("arrow.clockwise", "Find recommendations for the current track") {
                Task { await model.sync(force: true) }
              }.disabled(model.busy)
            }
          }
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading).background(
          tile, in: RoundedRectangle(cornerRadius: 15))
        if searching {
          HStack {
            TextField("Song title", text: $term).onSubmit { model.lookup(term) }
            Button("Search") { model.lookup(term) }.disabled(model.busy || term.isEmpty)
          }
        }
        HStack {
          Text(
            model.section == "What played next?" && !model.history.isEmpty
              ? "After “" + (model.anchor?.title ?? "") + "”" : model.section
          ).font(.headline).lineLimit(1)
          Spacer()
          if let show = model.showCursor {
            icon("bookmark.fill", "Save spot") { model.saveBroadcastSpot() }.disabled(model.busy)
            Button("Leave broadcast") { model.leaveBroadcast() }.help(show.broadcast)
          } else if model.canFollowCurrentBroadcast {
            Button("Keep this show going") { model.followCurrentBroadcast() }
              .disabled(model.busy)
          }
          if model.current != nil {
            icon("antenna.radiowaves.left.and.right", "More from KEXP") {
              model.anotherBroadcast()
            }.disabled(model.loading || model.busy)
          }
          if model.loading || model.busy { ProgressView().controlSize(.small) }
        }
        ScrollView {
          VStack(spacing: 5) {
            ForEach(model.choices) { pick in
              HStack {
                Button {
                  Task { await model.play(pick) }
                } label: {
                  HStack(spacing: 12) {
                    Image(systemName: "play.fill").foregroundStyle(accent)
                    VStack(alignment: .leading, spacing: 3) {
                      Text(pick.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                      Text(pick.artist + "  ·  " + pick.broadcast).font(.caption).foregroundStyle(
                        .secondary
                      ).lineLimit(1)
                    }
                    Spacer()
                  }.padding(9).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(model.busy || model.current == nil)
                .contextMenu {
                  if pick.canFollowBroadcast {
                    Button("Play and follow this broadcast") { Task { await model.play(pick,follow:true) } }
                      .disabled(model.busy || model.current == nil)
                  }
                }
                if let url = pick.broadcastURL { icon("antenna.radiowaves.left.and.right","Open broadcast") { NSWorkspace.shared.open(url) } }
                icon("heart","Save to Liked Songs") { Task { await model.like(uri:pick.uri,pick:pick) } }.disabled(model.liking)
                icon("magnifyingglass", "Find in Spotify") {
                  model.searchSpotify(pick)
                }.padding(.trailing, 6)
              }.background(tile, in: RoundedRectangle(cornerRadius: 10))
            }
            if model.choices.isEmpty && !model.loading {
              Text(
                model.anchor == nil
                  ? "Open Spotify, then refresh."
                  : "No more recommendations for this track in the available broadcasts."
              ).font(.callout).foregroundStyle(.secondary).padding(.vertical, 8)
            }
          }
        }
        if !model.message.isEmpty {
          Text(model.message).font(.caption).foregroundStyle(.secondary)
        }
        HStack(spacing: 10) {
          icon("arrow.uturn.backward", "Return to the previous track") {
            Task { await model.back() }
          }.disabled(model.history.isEmpty || model.busy)
          Button("Dislike") { Task { await model.dislike() } }.disabled(
            model.history.isEmpty || model.busy)
            .help("Play a different radio pick for the previous track")
          Spacer()
          if model.current != nil {
            Button {
              Task { await model.next() }
            } label: {
              Label("Next", systemImage: "forward.end.fill")
            }.buttonStyle(.borderedProminent).tint(accent).disabled(model.busy || (model.showCursor != nil && model.loading))
          } else {
            Button("Refresh") { Task { await model.sync(force: true) } }.disabled(model.busy)
          }
        }
      }
      if (model.settings || showHistory || showLibrary) && !model.message.isEmpty {
        Text(model.message).font(.caption).foregroundStyle(.secondary).fixedSize(
          horizontal: false, vertical: true)
      }
    }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }
  func icon(_ symbol: String, _ hint: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol).frame(width: 25, height: 25).contentShape(Rectangle())
    }.buttonStyle(.plain).help(hint).accessibilityLabel(hint)
  }
}
