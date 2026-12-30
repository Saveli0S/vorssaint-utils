import AppKit
import ApplicationServices

enum RadioSpotifyPlayer {
  // String values passed as argv, never as executable script text.
  static func call(_ args: [String]) async throws -> RadioSnapshot {
    if args.first == "play" || args.count == 4 {
      return try await changeTrack(args)
    }
    return try await scriptCall(args)
  }

  private static func changeTrack(_ args: [String]) async throws -> RadioSnapshot {
    let named = args.first == "play"
    let expected = named ? args[1] : args[0]
    let uri = named ? args[2] : args[1]
    var before = try await scriptCall([])
    guard before.uri == expected else { throw RadioError("The track changed in Spotify.") }
    if await SpotifyAccount.shared.readyForPlayback() {
      try await SpotifyAccount.shared.start(uri, replacing: expected)
    } else {
      try await localPlay(uri)
    }

    for _ in 0..<18 {
      let now = try await scriptCall([])
      let matched = named && now.uri != before.uri && radioNormalized(now.title) == radioNormalized(args[3])
        && ([now.artist] + now.artist.components(separatedBy:", ")).contains { radioNormalized($0) == radioNormalized(args[4]) }
      if now.uri == uri || matched {
        before.startedURI = now.uri
        if !named { _ = try await scriptCall(["restore", now.uri, args[2], args[3]]) }
        return before
      }
      try await Task.sleep(nanoseconds:120_000_000)
    }
    throw RadioError("Spotify didn’t confirm the track change.")
  }

  @MainActor private static func localPlay(_ uri: String) async throws {
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier:"com.spotify.client").first else {
      throw RadioError("Open Spotify and play a track.")
    }
    let previousApp = NSWorkspace.shared.frontmostApplication
    let hidden = app.isHidden
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    var windows: CFTypeRef?
    let canInspect = AXIsProcessTrusted() && AXUIElementCopyAttributeValue(ax,kAXWindowsAttribute as CFString,&windows) == .success
    let appWindows = windows as? [AXUIElement] ?? []
    let minimized = appWindows.filter { window in
      var flag: CFTypeRef?
      return AXUIElementCopyAttributeValue(window,kAXMinimizedAttribute as CFString,&flag) == .success && flag as? Bool == true
    }
    let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] ?? []
    let visible = rows.contains { ($0[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0 }
    if !hidden && !visible && minimized.isEmpty {
      throw RadioError(canInspect ? "Connect Spotify in Settings to play with its window closed." : "Allow Accessibility in Settings to keep Spotify minimized, or connect your Spotify account.")
    }
    func restorePresentation() {
      for window in minimized {
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(window,kAXMinimizedAttribute as CFString,&value) == .success, value as? Bool == false {
          AXUIElementSetAttributeValue(window,kAXMinimizedAttribute as CFString,kCFBooleanTrue)
        }
      }
      if hidden && !app.isHidden { app.hide() }
      if app.isActive, let previousApp, previousApp.processIdentifier != app.processIdentifier {
        previousApp.activate(options:[])
      }
    }
    let pid = app.processIdentifier
    // Address the running process directly. The event cannot launch Spotify or switch layers.
    defer { restorePresentation() }
    try await Task.detached {
      let command = NSAppleEventDescriptor(eventClass:0x73706679,eventID:0x50437478,
        targetDescriptor:NSAppleEventDescriptor(processIdentifier:pid),returnID:-1,transactionID:0)
      command.setParam(NSAppleEventDescriptor(string:uri),forKeyword:0x2d2d2d2d)
      let reply = try command.sendEvent(options:[.waitForReply,.neverInteract],timeout:3)
      if let error = reply.paramDescriptor(forKeyword:0x6572726e), error.int32Value != 0 {
        throw RadioError("Spotify rejected the playback command (\(error.int32Value)).")
      }
    }.value
    restorePresentation()
    if hidden || !minimized.isEmpty {
      for _ in 0..<4 {
        try await Task.sleep(nanoseconds:60_000_000)
        restorePresentation()
      }
    }
  }

  private static func scriptCall(_ args: [String]) async throws -> RadioSnapshot {
    try await Task.detached {
      let process = Process()
      let output = Pipe()
      let errors = Pipe()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
      process.arguments = ["-l", "JavaScript", "-e", script] + (args.isEmpty ? ["read"] : args)
      process.standardOutput = output
      process.standardError = errors
      try process.run()
      let data = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else {
        let message = String(
          decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if message.contains("NO_SPOTIFY") { throw RadioError("Open Spotify and play a track.") }
        if message.contains("TRACK_CHANGED") {
          throw RadioError("The track changed in Spotify. Refresh your recommendations.")
        }
        if message.contains("PLAY_FAILED") {
          throw RadioError("Spotify didn’t confirm the track change.")
        }
        if message.contains("STATE_TIMEOUT") {
          throw RadioError("Spotify didn’t confirm the playback change. Try again.")
        }
        throw RadioError(
          "Couldn’t read the current track. Play a song in Spotify and allow Radio After to control Spotify in System Settings → Privacy & Security → Automation."
        )
      }
      return try JSONDecoder().decode(RadioSnapshot.self, from: data)
    }.value
  }
  private static let script = """
    function run(args) {
      const app = Application('com.spotify.client');
      if (!app.running()) throw Error('NO_SPOTIFY');
      function snapshot() {
        const t = app.currentTrack();
        return {artist:t.artist(),title:t.name(),uri:t.id(),position:app.playerPosition(),duration:t.duration()/1000,playing:app.playerState()==='playing'};
      }
      const before = snapshot();
      if (args[0] === 'read') return JSON.stringify(before);
      if (args[0] === 'pause' || args[0] === 'resume') {
        if (before.uri !== args[1]) throw Error('TRACK_CHANGED');
        const playing = args[0] === 'resume';
        if (before.playing === playing) return JSON.stringify(before);
        if (playing) app.play(); else app.pause();
        for (let i=0; i<12; i++) {
          const now = snapshot();
          if (now.uri !== before.uri) throw Error('TRACK_CHANGED');
          if (now.playing === playing) return JSON.stringify(now);
          delay(0.1);
        }
        throw Error('STATE_TIMEOUT');
      }
      if (args[0] === 'restore') {
        if (before.uri !== args[1]) throw Error('TRACK_CHANGED');
        app.playerPosition = Number(args[2]);
        if (args[3] === 'paused') app.pause();
      }
      return JSON.stringify(before);
    }
    """
}
