import Foundation
import Security

struct RadioError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}
func radioNormalized(_ s: String) -> String {
  s.folding(
    options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX")
  )
  .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(
    separator: " ")
}
struct RadioPick: Identifiable, Equatable, Codable {
  let artist, title, broadcast: String
  var uri: String? = nil
  var recording: String? = nil
  var broadcastURL: URL? = nil
  var cursor: RadioBroadcastCursor? = nil
  var wfmuRow: Int? = nil

  var episodeID: String? {
    if let cursor { return "kexp:\(cursor.show)" }
    return wfmuBroadcastURL.map { "wfmu:" + $0.lastPathComponent }
  }

  var canFollowBroadcast: Bool { cursor != nil || wfmuBroadcastURL != nil }

  var wfmuBroadcastURL: URL? {
    guard let url = broadcastURL, url.scheme == "https",
          ["wfmu.org", "www.wfmu.org"].contains(url.host ?? ""),
          url.path.range(of: #"^/playlists/shows/[0-9]+$"#, options:.regularExpression) != nil
    else { return nil }
    return url
  }
  var id: String { radioNormalized(artist) + "|" + radioNormalized(title) }
}
struct RadioBroadcastCursor: Codable, Equatable {
  let show, play: Int
  let airdate: String
}

struct RadioSnapshot: Decodable {
  let title, artist, uri: String
  let position: Double
  let playing: Bool
  var duration: Double? = nil
  var startedURI: String? = nil
}
enum RadioArchive {
  struct Play: Decodable {
    let id, show: Int
    let artist, song, recording_id: String?
    let airdate: String
  }
  struct Result: Decodable { let results: [Play] }
  static func plays(_ pairs: [(String, String)]) async throws -> [Play] {
    var url = URLComponents(string: "https://api.kexp.org/v2/plays/")!
    url.queryItems = pairs.map { URLQueryItem(name: $0.0, value: $0.1) }
    var request = URLRequest(url: url.url!)
    request.timeoutInterval = 10
    let (data, response): (Data, URLResponse)
    do {
      (data, response) = try await URLSession.shared.data(for: request)
    } catch let error as URLError where error.code == .timedOut {
      // Give the archive a moment, and let a new search cancel the pending retry.
      try await Task.sleep(for: .milliseconds(500))
      (data, response) = try await URLSession.shared.data(for: request)
    }
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
      throw RadioError("The KEXP archive is temporarily unavailable.")
    }
    return try JSONDecoder().decode(Result.self, from: data).results
  }
  static func broadcastURL(_ airdate:String) -> URL? {
    let format = ISO8601DateFormatter()
    format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    guard let date = format.date(from: airdate) ?? ISO8601DateFormatter().date(from: airdate) else { return nil }
    return URL(string:"https://www.kexp.org/archive/?t="+String(Int64(date.timeIntervalSince1970*1000)))
  }
  static let archiveShelf = [
    RadioPick(
      artist: "Yazmin Lacey", title: "Legacy", broadcast: "WFMU · Mona · 24.03.2023",
      uri: "spotify:track:6VuhGcZXZobwzMTTC7nAji", broadcastURL:URL(string:"https://wfmu.org/playlists/shows/126002")),
    RadioPick(
      artist: "Flying Saucer Attack", title: "In the Light of Time",
      broadcast: "WFMU · Airborne Event · 04.05.2024", uri: "spotify:track:01dZiTlQNke5Dw1Q4AbhYu", broadcastURL:URL(string:"https://www.wfmu.org/playlists/shows/139554")),
    RadioPick(
      artist: "Massive Attack", title: "Teardrop", broadcast: "WFMU · Mona · 24.03.2023",
      uri: "spotify:track:67Hna13dNDkZvBpTXRIaOJ", broadcastURL:URL(string:"https://wfmu.org/playlists/shows/126002")),
  ]
  static func recent(offset: Int) async throws -> [RadioPick] {
    let rows = try await plays([("limit", "12"), ("offset", String(offset))])
    return rows.compactMap { row in
      guard let artist = row.artist, let title = row.song else { return nil }
      return RadioPick(
        artist: artist, title: title, broadcast: "KEXP · " + String(row.airdate.prefix(10)),
        recording: row.recording_id, broadcastURL:broadcastURL(row.airdate),
        cursor: RadioBroadcastCursor(show:row.show,play:row.id,airdate:row.airdate))
    }
  }
  static func lookup(_ title: String) async throws -> [RadioPick] {
    let rows = try await plays([("song", title), ("limit", "20")])
    var seen = Set<String>()
    return rows.compactMap { row in
      guard let artist = row.artist, let song = row.song,
        radioNormalized(song).contains(radioNormalized(title))
      else { return nil }
      let saved = archiveShelf.first {
        radioNormalized($0.title) == radioNormalized(song) && radioNormalized($0.artist) == radioNormalized(artist)
      }
      let pick = RadioPick(
        artist: artist, title: song, broadcast: "KEXP · " + String(row.airdate.prefix(10)),
        uri: saved?.uri, recording: row.recording_id, broadcastURL:broadcastURL(row.airdate),
        cursor: RadioBroadcastCursor(show:row.show,play:row.id,airdate:row.airdate))
      return seen.insert(pick.id).inserted ? pick : nil
    }
  }
  static func continuation(after pick: RadioPick) async throws -> [RadioPick] {
    if let cursor = pick.cursor {
      let plays = try await plays([("airdate_after", cursor.airdate), ("ordering", "airdate"), ("limit", "100")])
      guard let index = plays.firstIndex(where:{ $0.show == cursor.show && $0.id == cursor.play }) else {
        throw RadioError("Could not find this play in its broadcast.")
      }
      let ordered = plays.dropFirst(index + 1).prefix { $0.show == cursor.show }
      return ordered.compactMap { play in
        guard let artist = play.artist, !artist.isEmpty, let title = play.song, !title.isEmpty else { return nil }
        return RadioPick(artist:artist, title:title, broadcast:pick.broadcast,
                         recording:play.recording_id, broadcastURL:pick.broadcastURL,
                         cursor:RadioBroadcastCursor(show:play.show,play:play.id,airdate:play.airdate))
      }
    }
    guard let url = pick.wfmuBroadcastURL else { return [] }
    let rows = try await wfmuPlaylist(url, broadcast: pick.broadcast)
    guard let index = rows.firstIndex(where: { row in
      if let wfmuRow = pick.wfmuRow { return row.wfmuRow == wfmuRow }
      return row.id == pick.id
    }) else {
      throw RadioError("Could not find this track in the WFMU broadcast.")
    }
    return Array(rows.dropFirst(index + 1))
  }

  static func wfmuPlaylist(_ url: URL, broadcast: String) async throws -> [RadioPick] {
    var request = URLRequest(url:url)
    request.timeoutInterval = 12
    let (data,response) = try await URLSession.shared.data(for:request)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
      throw RadioError("The WFMU archive didn’t respond.")
    }
    let page = String(decoding:data,as:UTF8.self)
    return wfmuTracks(in:page, broadcast:broadcast, url:url)
  }

  static func wfmuTracks(in page: String, broadcast: String, url: URL) -> [RadioPick] {
    // The hidden comment summaries truncate longer labels. Read the two visible
    // playlist cells instead, keeping each match within its row.
    let pattern = #"<tr\b[^>]*\bid="drop_([0-9]+)"[^>]*>\s*<td\b[^>]*\bcol_artist\b[^>]*>(?:(?!</td>).)*?<font\b[^>]*>([^<]*)</font>[^<]*</td>\s*<td\b[^>]*\bcol_song_title\b[^>]*>(?:(?!</td>).)*?<font\b[^>]*>([^<]*)</font>"#
    let expression = try! NSRegularExpression(pattern:pattern,options:.dotMatchesLineSeparators)
    return expression.matches(in:page,range:NSRange(page.startIndex...,in:page)).compactMap { match in
      guard let rowRange = Range(match.range(at:1),in:page),
            let artistRange = Range(match.range(at:2),in:page),
            let titleRange = Range(match.range(at:3),in:page) else { return nil }
      let title = cleanWFMUName(String(page[titleRange]))
      let artist = cleanWFMUName(String(page[artistRange]))
      guard !title.isEmpty, !artist.isEmpty else { return nil }
      let key = radioNormalized(artist) + "|" + radioNormalized(title)
      return RadioPick(artist:artist,title:title,broadcast:broadcast,
                       uri:archiveShelf.first { $0.id == key }?.uri,broadcastURL:url,wfmuRow:Int(page[rowRange]))
    }
  }

  private static func cleanWFMUName(_ text: String) -> String {
    let named = ["&amp;":"&", "&lt;":"<", "&gt;":">", "&apos;":"'", "&quot;":"\"", "&nbsp;":" "]
    let entities = try! NSRegularExpression(pattern:#"&(?:#x[0-9a-fA-F]+|#[0-9]+|[a-z]+);"#)
    var clean = text
    for item in entities.matches(in:text,range:NSRange(text.startIndex...,in:text)).reversed() {
      guard let range = Range(item.range,in:clean) else { continue }
      let entity = String(clean[range])
      if let value = named[entity] {
        clean.replaceSubrange(range,with:value)
      } else if entity.hasPrefix("&#") {
        let hex = entity.hasPrefix("&#x")
        if let code = UInt32(entity.dropFirst(hex ? 3 : 2).dropLast(),radix:hex ? 16 : 10),
           let scalar = Unicode.Scalar(code) {
          clean.replaceSubrange(range,with:String(scalar))
        }
      }
    }
    return clean.trimmingCharacters(in:.whitespacesAndNewlines)
  }

  static func local(_ t: RadioSnapshot) -> [RadioPick] {
    guard radioNormalized(t.artist.components(separatedBy: ",").first ?? "") == "massive attack",
      radioNormalized(t.title) == "teardrop"
    else { return [] }
    return Array(archiveShelf.prefix(2))
  }
  static func search(_ t: RadioSnapshot) async throws -> [RadioPick] {
    let artist = t.artist.components(separatedBy: ", ").first ?? t.artist
    let anchors = try await plays([("artist", artist), ("song", t.title), ("limit", "6")])
    return try await withThrowingTaskGroup(of: (Int, RadioPick?).self) { group in
      for (i, a) in anchors.enumerated()
      where radioNormalized(a.song ?? "") == radioNormalized(t.title)
        && radioNormalized(a.artist ?? "") == radioNormalized(artist)
      {
        group.addTask {
          let rows = try await plays([
            ("airdate_after", a.airdate), ("ordering", "airdate"), ("limit", "10"),
          ])
          guard let index = rows.firstIndex(where: { $0.id == a.id }) else { return (i, nil) }
          let next = rows.dropFirst(index + 1).prefix(while: { $0.show == a.show }).first {
            !($0.song ?? "").isEmpty && !($0.artist ?? "").isEmpty
          }
          guard let next else { return (i, nil) }
          return (
            i,
            RadioPick(
              artist: next.artist!, title: next.song!,
              broadcast: "KEXP · " + String(a.airdate.prefix(10)), recording: next.recording_id, broadcastURL:broadcastURL(a.airdate),
              cursor: RadioBroadcastCursor(show:next.show,play:next.id,airdate:next.airdate))
          )
        }
      }
      var found: [(Int, RadioPick)] = []
      for try await (i, pick) in group { if let pick { found.append((i, pick)) } }
      var seen = Set<String>()
      return found.sorted { $0.0 < $1.0 }.map(\.1).filter {
        seen.insert($0.id).inserted && $0.id != radioNormalized(artist) + "|" + radioNormalized(t.title)
      }
    }
  }
}

struct RadioCatalogNoMatch: LocalizedError {
  var errorDescription: String? { "No exact match. Use the search icon to choose a version in Spotify." }
}

struct SpotifySearchError: LocalizedError {
  let status: Int

  var errorDescription: String? {
    switch status {
    case 401: return "Spotify rejected the search authorization (HTTP 401). Reconnect in Radio After Settings."
    case 403: return "Spotify denied catalog search (HTTP 403). Check Web API access in the Spotify Developer Dashboard."
    case 429: return "Spotify is limiting catalog searches (HTTP 429). Try again later."
    default: return "Spotify catalog search failed (HTTP \(status)). Try again."
    }
  }
}

enum RadioCatalog {
  static let service = "RadioAfter.SpotifyCatalog"
  static var stored: Data? {
    let q: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrAccount as String: "credentials", kSecReturnData as String: true,
    ]
    var item: CFTypeRef?
    return SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess ? item as? Data : nil
  }
  static func save(_ id: String, _ secret: String) throws {
    guard !id.isEmpty, !secret.isEmpty else {
      throw RadioError("Enter your Spotify app’s client ID and client secret.")
    }
    let q: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrAccount as String: "credentials",
    ]
    let values: [String: Any] = [kSecValueData as String: Data("\(id):\(secret)".utf8)]
    var status = SecItemUpdate(q as CFDictionary, values as CFDictionary)
    if status == errSecItemNotFound {
      status = SecItemAdd(q.merging(values) { _, v in v } as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw RadioError("Couldn’t save your credentials to Keychain.") }
  }
  static func resolve(_ p: RadioPick) async throws -> String {
    if let uri = p.uri { return uri }
    if let mbid = p.recording, UUID(uuidString: mbid) != nil,
      let url = URL(
        string: "https://labs.api.listenbrainz.org/spotify-id-from-mbid/json?recording_mbid=" + mbid
      )
    {
      struct Mapping: Decodable {
        let recording_mbid: String
        let spotify_track_ids: [String]?
      }
      var request = URLRequest(url: url)
      request.timeoutInterval = 5
      if let (data, response) = try? await URLSession.shared.data(for: request),
        (response as? HTTPURLResponse)?.statusCode == 200,
        let rows = try? JSONDecoder().decode([Mapping].self, from: data),
        let id = rows.first(where: { $0.recording_mbid == mbid })?.spotify_track_ids?.first,
        id.range(of: "^[A-Za-z0-9]{22}$", options: .regularExpression) != nil
      {
        return "spotify:track:" + id
      }
    }
    struct Artist: Decodable { let name: String }
    struct Track: Decodable {
      let name, uri: String
      let artists: [Artist]
      let is_playable: Bool?
    }
    struct Items: Decodable { let items: [Track] }
    struct Reply: Decodable { let tracks: Items }
    let body = try await search(p)
    let tracks = try JSONDecoder().decode(Reply.self, from: body).tracks.items
    guard
      let hit = tracks.first(where: {
        $0.is_playable != false && radioNormalized($0.name) == radioNormalized(p.title)
          && $0.artists.contains { radioNormalized($0.name) == radioNormalized(p.artist) }
      })
    else {
      throw RadioCatalogNoMatch()
    }
    return hit.uri
  }

  private static func search(_ pick: RadioPick) async throws -> Data {
    var components = URLComponents(string: "https://api.spotify.com/v1/search")!
    components.queryItems = [
      URLQueryItem(name: "q", value: "track:\(pick.title) artist:\(pick.artist)"),
      URLQueryItem(name: "type", value: "track"), URLQueryItem(name: "limit", value: "10"),
    ]
    components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    var request = URLRequest(url: components.url!, timeoutInterval: 12)
    let account = await SpotifyAccount.shared
    let connected = await account.readyForPlayback()
    var accessToken = try await (connected ? account.token() : catalogToken())
    var canRetry = true
    while true {
      request.setValue("Bearer " + accessToken, forHTTPHeaderField: "Authorization")
      let (body, response) = try await URLSession.shared.data(for: request)
      guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
      let status = http.statusCode
      if status == 200 { return body }
      guard canRetry else { throw SpotifySearchError(status: status) }
      canRetry = false
      let retryAfter = Int(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 1
      switch status {
      case 401 where connected:
        accessToken = try await account.token(replacing: accessToken)
      case 429 where (0...5).contains(retryAfter):
        try await Task.sleep(for: .seconds(retryAfter))
      case 500, 502, 503, 504:
        try await Task.sleep(for: .seconds(1))
      default:
        throw SpotifySearchError(status: status)
      }
    }
  }

  private static func catalogToken() async throws -> String {
    guard let credentials = stored else {
      throw RadioError(
        "Connect your Spotify app in Settings for automatic lookup, or use the search icon next to a track to find it in Spotify."
      )
    }
    var req = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
    req.httpMethod = "POST"
    req.timeoutInterval = 12
    req.setValue("Basic " + credentials.base64EncodedString(), forHTTPHeaderField: "Authorization")
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    req.httpBody = Data("grant_type=client_credentials".utf8)
    struct Token: Decodable { let access_token: String }
    let (data, response) = try await URLSession.shared.data(for: req)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
      throw RadioError("Spotify rejected these credentials. Reconnect your Spotify account in Settings.")
    }
    return try JSONDecoder().decode(Token.self, from: data).access_token
  }

}
