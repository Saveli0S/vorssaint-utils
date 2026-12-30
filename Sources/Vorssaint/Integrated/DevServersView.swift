import AppKit
import SwiftUI

struct DevServerProject: Decodable, Identifiable {
  let path, command: String
  var id: String { path }
  var name: String { URL(fileURLWithPath:path).lastPathComponent }
}
struct DevServer: Decodable, Identifiable {
  let id, project, path, branch, status, log: String
  let port: Int?
  let pid: Int
  let startedAt: Int?
  let ports: [Int]
  let managed: Bool
  let scheme: String?
  let readOnly: Bool?

  func browserURL(route: String = "/", preferredPort: Int? = nil) -> URL? {
    guard status == "Running",
          let listener = [preferredPort, port].compactMap({ $0 }).first(where: { ports.contains($0) }) ??
            (ports.count == 1 ? ports.first : nil),
          route.hasPrefix("/"), !route.hasPrefix("//"),
          var url = URLComponents(string: route), url.host == nil, url.scheme == nil
    else { return nil }
    url.scheme = (port == nil || listener == port) && scheme == "https" ? "https" : "http"
    url.host = "localhost"
    url.port = listener
    return url.url
  }
  var name: String { URL(fileURLWithPath:project).lastPathComponent }
}
struct DevServerInventory: Decodable {
  let projects: [DevServerProject]
  let servers: [DevServer]
  var currentBranch: String? = nil
  var comparison: [String]? = nil
}
struct DevServerBranches: Decodable { let current: String; let branches: [String]; let aliases: [String:String] }

enum DevServerBackend {
  static func call<T: Decodable>(_ args: [String], as type: T.Type) async throws -> T {
    try await Task.detached {
      let process = Process(), pipe = Pipe()
      process.executableURL = URL(fileURLWithPath:"/usr/bin/python3")
      guard let script = Bundle.main.url(forResource:"servers",withExtension:"py") else {
        throw CocoaError(.fileNoSuchFile)
      }
      process.arguments = [script.path] + args
      process.standardOutput = pipe
      process.standardError = pipe
      try process.run()
      let data = pipe.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else {
        throw NSError(domain:"DevServers",code:1,userInfo:[NSLocalizedDescriptionKey:String(decoding:data,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)])
      }
      return try JSONDecoder().decode(T.self,from:data)
    }.value
  }
}

struct DevServerPin: Codable, Hashable {
  let project: String
  let branch: String
  var name: String { URL(fileURLWithPath:project).lastPathComponent }
}

@MainActor final class ServerModel: ObservableObject {
  static let shared = ServerModel()
  nonisolated static let activityChanged = Notification.Name("notchDeskDevServerActivityChanged")
  @Published private(set) var pin: DevServerPin? = ServerModel.preferences.data(forKey:"islandServerPin")
    .flatMap { try? JSONDecoder().decode(DevServerPin.self, from:$0) }
  @Published private var hiddenInIsland: Set<DevServerPin> = ServerModel.preferences.data(forKey:"hiddenIslandServers")
    .flatMap { try? JSONDecoder().decode(Set<DevServerPin>.self, from:$0) } ?? []
  @Published private(set) var compactTarget: DevServerPin?
  @Published private(set) var compactStatus = "Stopped"
  @Published var comparisonRoute = "/"
  @Published private(set) var health: [String: DevServerChecks.Health] = [:]
  @Published private(set) var capturing = false
  @Published var logServerID: String?
  @Published private(set) var logText = ""
  private var probeTask: Task<Void, Never>?
  @Published private(set) var comparisonIDs: [String] = []
  private var comparisonTask: Task<Void,Never>?
  private var monitorTask: Task<Void,Never>?
  private var healthEndpoints: [String: URL] = [:]

  private var visiblePin: DevServerPin? {
    pin.flatMap { hiddenInIsland.contains($0) ? nil : $0 }
  }

  private var pinnedServer: DevServer? {
    guard let pin = visiblePin else { return nil }
    return inventory.servers.first {
      $0.project == pin.project && $0.branch == pin.branch && $0.status != "Exited"
    }
  }

  private var compactServer: DevServer? {
    if let pinnedServer { return pinnedServer }
    return inventory.servers.filter { server in
      !server.managed && health[server.id] == .ready &&
        !hiddenInIsland.contains(DevServerPin(project:server.project, branch:server.branch))
    }
      .max { ($0.startedAt ?? 0, $0.pid) < ($1.startedAt ?? 0, $1.pid) }
  }

  func hideInIslandField(for server: DevServerPin) -> Binding<Bool> {
    Binding(get: { self.hiddenInIsland.contains(server) }, set: { hidden in
      if hidden {
        self.hiddenInIsland.insert(server)
      } else {
        self.hiddenInIsland.remove(server)
      }
      Self.preferences.set(try? JSONEncoder().encode(self.hiddenInIsland), forKey:"hiddenIslandServers")
      self.updateCompactServer()
    })
  }

  func selectPin(project: String, branch: String) {
    let candidate = DevServerPin(project:project, branch:branch)
    pin = pin == candidate ? nil : candidate
    Self.preferences.set(pin.flatMap { try? JSONEncoder().encode($0) }, forKey:"islandServerPin")
    updateCompactServer()
  }

  func monitor(enabled: Bool) {
    if !enabled { monitorTask?.cancel(); monitorTask = nil; return }
    guard monitorTask == nil else { return }
    monitorTask = Task {
      while !Task.isCancelled {
        await refresh()
        try? await Task.sleep(for:.seconds(5))
      }
    }
  }

  private func updateCompactServer() {
    let server = compactServer
    let target = server.map { DevServerPin(project:$0.project, branch:$0.branch) }
    let next = server.map(status) ?? "Stopped"
    if compactStatus != next || compactTarget != target {
      compactTarget = target
      compactStatus = next
      NotificationCenter.default.post(name:Self.activityChanged,object:nil)
    }
  }

  func activateCompactServer() {
    if let server = compactServer, health[server.id] == .ready, let url = browserURL(for:server) {
      NSWorkspace.shared.open(url)
    } else {
      NotchService.shared.open(.devServers)
      if let server = pinnedServer, !server.log.isEmpty {
        Task { await showLog(server) }
      }
    }
  }

  func status(_ server: DevServer) -> String {
    if server.status == "Exited" { return "Failed" }
    guard server.status == "Running" else { return server.status }
    guard browserURL(for:server) != nil else { return server.ports.count > 1 ? "Choose HTTP port" : "No HTTP port" }
    guard healthURL(for: server) != nil else { return "Invalid health path" }
    return (health[server.id] ?? .checking).title
  }

  func showLog(_ server: DevServer) async {
    logServerID = server.id
    logText = ""
    let tail = await DevServerChecks.logTail(server.log)
    if logServerID == server.id { logText = tail.isEmpty ? "The server log is empty." : tail }
  }

  private static func healthPathKey(_ project: String) -> String { "healthPath:" + project }

  func healthPathField(for project: DevServerProject) -> Binding<String> {
    let key = Self.healthPathKey(project.path)
    return Binding(get: { Self.preferences.string(forKey: key) ?? "" }, set: { value in
      Self.preferences.set(value.trimmingCharacters(in: .whitespacesAndNewlines), forKey: key)
      self.objectWillChange.send()
    })
  }

  private func healthURL(for server: DevServer) -> URL? {
    let path = Self.preferences.string(forKey: Self.healthPathKey(server.project)) ?? ""
    return browserURL(for:server, route:path.isEmpty ? "/" : path)
  }

  func browserURL(for server: DevServer, route: String = "/") -> URL? {
    let ports = Self.preferences.dictionary(forKey:"branchPorts:" + server.project) as? [String:String]
    let preferredPort = server.managed ? nil : ports?[server.branch].flatMap { Int($0) }
    return server.browserURL(route:route, preferredPort:preferredPort)
  }

  private func refreshHealth() {
    probeTask?.cancel()
    let endpoints = inventory.servers.compactMap { server in healthURL(for: server).map { (server.id, $0) } }
    let nextEndpoints = Dictionary(uniqueKeysWithValues:endpoints)
    health = health.filter { nextEndpoints[$0.key] != nil && nextEndpoints[$0.key] == healthEndpoints[$0.key] }
    healthEndpoints = nextEndpoints
    updateCompactServer()
    probeTask = Task {
      await withTaskGroup(of: (String, DevServerChecks.Health).self) { group in
        for (id, url) in endpoints {
          group.addTask { (id, await DevServerChecks.probe(url)) }
        }
        for await (id, result) in group where !Task.isCancelled {
          health[id] = result
          updateCompactServer()
        }
      }
    }
  }

  func captureComparison() async {
    guard !capturing, let urls = comparisonURLs(comparisonRoute) else { return }
    let branches = comparisonServers.map(\.branch)
    capturing = true
    defer { capturing = false }
    do {
      async let after = ComparisonCapture().capture(urls[0])
      async let before = ComparisonCapture().capture(urls[1])
      let image = try await ComparisonCapture.pair(before: before, after: after, base: branches[1], branch: branches[0])
      let panel = NSSavePanel()
      panel.allowedContentTypes = [.png]
      panel.nameFieldStringValue = "Before - After.png"
      guard panel.runModal() == .OK, let output = panel.url else { return }
      guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
        throw RadioError("Could not encode the comparison image.")
      }
      try png.write(to: output, options: .atomic)
      NSWorkspace.shared.activateFileViewerSelecting([output])
    } catch { message = error.localizedDescription }
  }

  var canCaptureComparison: Bool { comparisonURLs(comparisonRoute) != nil }

  var comparisonServers: [DevServer] {
    comparisonIDs.compactMap { id in inventory.servers.first { $0.id == id } }
  }

  private func comparisonURLs(_ route: String) -> [URL]? {
    let urls = comparisonServers.compactMap { health[$0.id] == .ready ? browserURL(for:$0, route:route) : nil }
    return urls.count == 2 && urls[0].port != urls[1].port ? urls : nil
  }

  func compare(_ project: DevServerProject, useActiveTab: Bool = false) async {
    guard !working, !selectedBranch.isEmpty else { return }
    let browserPage: DevServerBrowserPage?
    if useActiveTab {
      do {
        let page = try DevServerBrowserPage.current()
        let branches = [selectedBranch, "main", "origin/main"]
        guard let route = inventory.servers.lazy
          .filter({ $0.project == project.path && branches.contains($0.branch) })
          .compactMap({ page.route(on: self.browserURL(for:$0)) }).first else {
          message = "Open a page on the selected branch or main in your browser."
          return
        }
        comparisonRoute = route
        browserPage = page
      } catch {
        message = error.localizedDescription
        return
      }
    } else {
      browserPage = nil
    }
    let route = comparisonRoute.trimmingCharacters(in:.whitespacesAndNewlines)
    guard route.hasPrefix("/"), !route.hasPrefix("//"),
          let parts = URLComponents(string:route), parts.host == nil, parts.scheme == nil else {
      message = "Enter a route starting with /."
      return
    }
    let ref = branch.trimmingCharacters(in:.whitespacesAndNewlines)
    let selected = ref.isEmpty ? current : ref
    let args = ["compare",project.path,selected,command,branchPorts[selectedBranch] ?? "",branchPorts["main"] ?? branchPorts["origin/main"] ?? ""]
    comparisonTask?.cancel()
    comparisonIDs = []
    working = true
    revision += 1
    message = ""
    do {
      inventory = try await DevServerBackend.call(args,as:DevServerInventory.self)
      comparisonIDs = inventory.comparison ?? []
      working = false
      refreshHealth()
    } catch {
      message = error.localizedDescription
      working = false
      return
    }
    comparisonTask = Task {
      for _ in 0..<30 {
        if Task.isCancelled { return }
        if let urls = comparisonURLs(route) {
          if let browserPage,
             let original = comparisonServers.firstIndex(where: { browserPage.route(on: browserURL(for:$0)) != nil }) {
            let settings = NSWorkspace.OpenConfiguration()
            do {
              _ = try await NSWorkspace.shared.open([urls[1 - original]], withApplicationAt: browserPage.browser,
                                                    configuration: settings)
            } catch {
              message = "Could not open the matching page in the browser. Use Open Both to try again."
            }
          } else if browserPage == nil {
            urls.forEach { NSWorkspace.shared.open($0) }
          } else {
            message = "The original server changed. Use Open Both to open the updated comparison."
          }
          return
        }
        await refresh()
        try? await Task.sleep(for:.seconds(1))
      }
      if !Task.isCancelled { message = "Waiting for both branches to answer HTTP. Check the health path and server logs." }
    }
  }

  func openComparisonBranch(_ server: DevServer) {
    if let url = browserURL(for:server, route:comparisonRoute) { NSWorkspace.shared.open(url) }
  }
  func openComparison() {
    comparisonURLs(comparisonRoute)?.forEach { NSWorkspace.shared.open($0) }
  }
  @Published var inventory = DevServerInventory(projects:[],servers:[])
  @Published var message = ""
  @Published var working = false
  @Published var refreshing = false
  @Published var expanded: String?
  @Published var branch = ""
  @Published private(set) var command = ""
  @Published private var branchPorts: [String:String] = [:]
  private var aliases: [String:String]?
  @Published var suggestions: [String] = []
  @Published var current = ""
  @Published var choosingFolder = false
  private static let preferences = UserDefaults(suiteName:"local.devservers.companion") ?? .standard
  private var revision = 0
  private var selection = UUID()

  func commandField(for project: DevServerProject) -> Binding<String> {
    Binding(get: { self.command }, set: { value in
      guard self.expanded == project.path else { return }
      self.command = value
      Self.preferences.set(value, forKey: Self.commandKey(project))
    })
  }

  private static func commandKey(_ project: DevServerProject) -> String {
    "startCommand:" + project.path
  }

  var selectedBranch: String {
    guard let aliases else { return "" }
    let input = branch.trimmingCharacters(in:.whitespacesAndNewlines)
    return input.isEmpty ? current : (aliases[input] ?? input)
  }

  func portField(for project: DevServerProject) -> Binding<String> {
    let name = selectedBranch
    return Binding(get: { self.branchPorts[name] ?? "" }, set: { value in
      guard self.expanded == project.path, self.selectedBranch == name, !name.isEmpty else { return }
      self.branchPorts[name] = value
      let trimmed = value.trimmingCharacters(in:.whitespacesAndNewlines)
      let key = "branchPorts:" + project.path
      var saved = Self.preferences.dictionary(forKey:key) as? [String:String] ?? [:]
      let previous = saved[name]
      if trimmed.isEmpty {
        saved.removeValue(forKey:name)
      } else if trimmed.utf8.count <= 5, trimmed.utf8.allSatisfy({ (48...57).contains($0) }),
                let number = Int(trimmed), (1...65535).contains(number) {
        saved[name] = trimmed
      } else { return }
      guard saved[name] != previous else { return }
      Self.preferences.set(saved,forKey:key)
      for server in self.inventory.servers where server.project == project.path && server.branch == name && !server.managed {
        self.health.removeValue(forKey:server.id)
      }
      self.refreshHealth()
    })
  }

  func refresh() async {
    guard !refreshing, !working else { return }
    refreshing = true
    defer { refreshing = false }
    let token = revision
    do {
      let card = expanded
      let cardToken = selection
      let updated = try await DevServerBackend.call(["list",card ?? ""],as:DevServerInventory.self)
      if revision == token {
        inventory = updated
        refreshHealth()
        if selection == cardToken, let latest = updated.currentBranch { current = latest }
      }
    } catch {
      if revision == token {
        message = error.localizedDescription
        if compactTarget != nil, compactStatus != "Unavailable" {
          compactStatus = "Unavailable"
          NotificationCenter.default.post(name:Self.activityChanged,object:nil)
        }
      }
    }
  }
  func perform(_ args: [String]) async {
    guard !working else { return }
    working = true
    revision += 1
    message = ""
    defer { working = false }
    do {
      inventory = try await DevServerBackend.call(args,as:DevServerInventory.self)
      refreshHealth()
    }
    catch { message = error.localizedDescription }
  }
  func add() {
    let picker = NSOpenPanel()
    picker.canChooseDirectories = true
    picker.canChooseFiles = false
    picker.allowsMultipleSelection = false
    picker.prompt = "Add DevServerProject"
    choosingFolder = true
    defer { choosingFolder = false }
    if picker.runModal() == .OK, let url = picker.url {
      Task { await perform(["add",url.path]) }
    }
  }
  func remove(_ project: DevServerProject) async {
    guard !working else { return }
    let wasComparing = comparisonServers.contains { $0.project == project.path }
    await perform(["remove",project.path])
    guard !inventory.projects.contains(where: { $0.path == project.path }) else { return }
    if expanded == project.path {
      expanded = nil
      selection = UUID()
    }
    if wasComparing {
      comparisonTask?.cancel()
      comparisonTask = nil
      comparisonIDs = []
    }
    if let pin, pin.project == project.path {
      selectPin(project:pin.project, branch:pin.branch)
    }
  }
  func expand(_ project: DevServerProject) async {
    let token = UUID()
    selection = token
    if expanded == project.path { expanded = nil; return }
    expanded = project.path
    branch = ""; suggestions = []; current = ""; aliases = nil
    branchPorts = Self.preferences.dictionary(forKey:"branchPorts:" + project.path) as? [String:String] ?? [:]
    command = Self.preferences.string(forKey: Self.commandKey(project)) ?? project.command
    do {
      let choices = try await DevServerBackend.call(["branches",project.path],as:DevServerBranches.self)
      guard selection == token else { return }
      aliases = choices.aliases; current = choices.current; suggestions = choices.branches
    } catch { if selection == token { message = error.localizedDescription } }
  }
}

private let green = Color(red:0.53,green:0.85,blue:0.70)
private let surface = Color(white:0.072)
private let secondary = Color(white:0.64)

struct IslandOutline: Shape {
  func path(in rect:CGRect)->Path {
    let w=rect.width, h=rect.height, s:CGFloat=14, r:CGFloat=28
    var p=Path()
    p.move(to:.zero); p.addLine(to:CGPoint(x:w,y:0))
    p.addArc(tangent1End:CGPoint(x:w-s,y:0),tangent2End:CGPoint(x:w-s,y:s),radius:s)
    p.addArc(tangent1End:CGPoint(x:w-s,y:h),tangent2End:CGPoint(x:w-s-r,y:h),radius:r)
    p.addArc(tangent1End:CGPoint(x:s,y:h),tangent2End:CGPoint(x:s,y:h-r),radius:r)
    p.addArc(tangent1End:CGPoint(x:s,y:0),tangent2End:.zero,radius:s)
    p.closeSubpath();return p
  }
}

struct ServersView: View {
  @ObservedObject var model: ServerModel
  @State private var projectToRemove: String?
  private func icon(_ symbol:String,_ label:String,_ action:@escaping ()->Void)->some View {
    Button(action:action){ Image(systemName:symbol).frame(width:25,height:25) }
      .buttonStyle(.plain).help(label).accessibilityLabel(label)
  }
  private func heading(_ title:String,_ count:Int)->some View {
    HStack(spacing:7){
      Text(title).font(.system(size:14,weight:.semibold))
      Text(String(count)).monospacedDigit().font(.caption.bold()).foregroundStyle(secondary)
    }
  }
  private func hideInIslandCheckbox(_ server: DevServerPin) -> some View {
    Toggle("Hide in island", isOn:model.hideInIslandField(for:server))
      .toggleStyle(.checkbox)
      .controlSize(.small)
      .font(.caption)
      .fixedSize()
      .help("Hide this branch’s status in the collapsed Dynamic Island.")
      .accessibilityLabel("Hide \(server.name), \(server.branch) in island")
  }
  private func row(_ server:DevServer, nested:Bool=false)->some View {
    let displayPorts = model.browserURL(for:server)?.port.map { [$0] } ?? server.ports
    return VStack(alignment: .leading, spacing: 0) {
    HStack(spacing:10){
      Circle().fill(model.health[server.id] == .ready ? green : server.status == "Exited" ? Color.red : Color.orange).frame(width:7,height:7)
      VStack(alignment:.leading,spacing:3){
        Text(nested ? server.branch : server.name).font(.system(size:13,weight:.semibold)).lineLimit(1)
        if let target = server.port, !server.ports.isEmpty, !server.ports.contains(target) {
          Text("Expected :\(target)").font(.caption).foregroundStyle(.orange)
            .help("Check the start command if it uses a fixed port.")
        }
        Text(nested ? model.status(server) : server.branch).font(.system(size:11,design:.monospaced)).foregroundStyle(secondary).lineLimit(1)
      }.help(server.path)
      Spacer()
      Text(model.status(server) + (displayPorts.isEmpty ? "" : " · " + displayPorts.map { ":\($0)" }.joined(separator:" ")))
        .font(.system(size:11,weight:.medium,design:.monospaced))
        .foregroundStyle(model.health[server.id] == .ready ? green :
                         model.health[server.id] == .untrustedCertificate ? Color.orange : secondary)
        .padding(.horizontal,7).padding(.vertical,4).background(Color.white.opacity(0.05),in:Capsule())
        .help(server.ports.count > 1 ? "Listening on ports " + server.ports.map(String.init).joined(separator:", ") : "")
      hideInIslandCheckbox(DevServerPin(project:server.project, branch:server.branch))
      icon(model.pin == DevServerPin(project:server.project,branch:server.branch) ? "pin.fill" : "pin",
           "Pin \(server.branch) in the island") {
        model.selectPin(project:server.project,branch:server.branch)
      }
      if !server.log.isEmpty {
        icon("doc.plaintext","Show recent server log") {
          if model.logServerID == server.id { model.logServerID = nil }
          else { Task { await model.showLog(server) } }
        }
      }
      if server.readOnly == true {
        Image(systemName:"lock").foregroundStyle(secondary)
          .help("Started as root. Stop it from the terminal that launched it.")
          .accessibilityLabel("Started as root")
      } else {
        Button(server.status=="Exited" ? "Dismiss" : "Stop") {
          Task { await model.perform([server.status=="Exited" ? "dismiss":"stop",server.id]) }
        }.controlSize(.small).disabled(model.working)
        .help("PID \(server.pid) · " + (server.managed ? "Started here" : "Detected on this Mac"))
      }
    }.padding(.horizontal,12).padding(.vertical,8)
    if model.logServerID == server.id {
      VStack(alignment: .leading, spacing: 6) {
        if case .failed(let detail) = model.health[server.id] {
          Text(detail).font(.caption).foregroundStyle(.orange)
        }
        Text(model.logText).font(.system(.caption, design: .monospaced)).textSelection(.enabled).lineLimit(8)
        HStack {
          Button("Open full log") { NSWorkspace.shared.open(URL(fileURLWithPath: server.log)) }
          if server.managed, model.inventory.projects.contains(where: { $0.path == server.project }) {
            Button("Restart") { Task { await model.perform(["restart", server.id]) } }.disabled(model.working)
          }
        }.controlSize(.small)
      }.padding([.horizontal, .bottom], 12)
    }
    }
  }
  private func card(_ project:DevServerProject)->some View {
    let open = model.expanded==project.path
    let selected = model.selectedBranch
    let port = model.portField(for:project)
    let occupied = model.inventory.servers.contains {
      $0.project == project.path && $0.branch == selected && $0.status != "Exited"
    }
    let canCompare = !model.working && !selected.isEmpty && selected != "main" && selected != "origin/main"
      && !model.command.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
    return VStack(alignment:.leading,spacing:0){
      HStack(spacing:4){
        Button { Task { await model.expand(project) } } label:{
          HStack(spacing:9){
            Image(systemName:"folder").foregroundStyle(green)
            Text(project.name).font(.system(size:13,weight:.semibold))
            Spacer()
            Image(systemName:open ? "chevron.up":"chevron.down").font(.caption.bold()).foregroundStyle(secondary)
          }.padding(12).contentShape(Rectangle())
        }.buttonStyle(.plain).help(project.path)
        icon("minus.circle","Remove \(project.name) from Dev Servers") { projectToRemove = project.path }
          .foregroundStyle(secondary).padding(.trailing,8).disabled(model.working)
      }
      if projectToRemove == project.path {
        Divider().padding(.horizontal,12)
        HStack(spacing:8) {
          Text("Remove \(project.name) from Dev Servers?").font(.caption)
          Spacer()
          Button("Cancel") { projectToRemove = nil }
          Button("Remove",role:.destructive) {
            projectToRemove = nil
            Task { await model.remove(project) }
          }.disabled(model.working)
        }.controlSize(.small).padding(12)
      } else if open {
        Divider().padding(.horizontal,12)
        VStack(alignment:.leading,spacing:7){
          Text("Branch").font(.caption.weight(.medium)).foregroundStyle(secondary)
          HStack {
            TextField(model.current.isEmpty ? "Current branch" : model.current,text:$model.branch)
              .textFieldStyle(.roundedBorder).font(.system(size:12,design:.monospaced))
            Menu {
              Button("Current checkout") { model.branch = "" }
              Divider()
              ForEach(model.suggestions,id:\.self) { ref in Button(ref) { model.branch=ref } }
            } label:{Image(systemName:"clock.arrow.circlepath")}.menuStyle(.borderlessButton).fixedSize()
            .help("Recently updated branches").accessibilityLabel("Recent branches")
          }
          HStack(alignment:.bottom,spacing:9){
            VStack(alignment:.leading,spacing:5) {
              Text("Start command").font(.caption.weight(.medium)).foregroundStyle(secondary)
              TextField("e.g. npm run dev",text:model.commandField(for:project)).textFieldStyle(.roundedBorder).font(.system(size:12,design:.monospaced))
                .accessibilityLabel("Start command")
                .help("Saved automatically for this project. Runs in the selected checkout with the chosen $PORT.")
            }
            VStack(alignment:.leading,spacing:5) {
              Text("Port").font(.caption.weight(.medium)).foregroundStyle(secondary)
              TextField("Auto",text:port).textFieldStyle(.roundedBorder).font(.system(size:12,design:.monospaced))
                .disabled(selected.isEmpty)
                .accessibilityLabel("Port").help("Set a port to start or monitor this branch. Auto picks a free port on start.")
            }.frame(width:60)
            Button {
              let args = ["start",project.path,model.branch,model.command,port.wrappedValue,selected]
              Task { await model.perform(args) }
            } label: { Label(occupied ? "Running" : "Start",systemImage:occupied ? "checkmark" : "play.fill").font(.system(size:12,weight:.semibold)) }
            .buttonStyle(.borderedProminent).tint(green).foregroundStyle(.black)
            .disabled(model.working || selected.isEmpty || occupied || model.command.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
          }
          TextField("Health path (default /)", text: model.healthPathField(for: project))
            .textFieldStyle(.roundedBorder).accessibilityLabel("HTTP health path")
            .help("A local path that should respond when this project is ready, such as /health.")
          if !selected.isEmpty {
            hideInIslandCheckbox(DevServerPin(project:project.path, branch:selected))
          }
          HStack {
            TextField("Route", text:$model.comparisonRoute).textFieldStyle(.roundedBorder)
              .accessibilityLabel("Comparison route")
            Button("Compare with main") { Task { await model.compare(project) } }
              .disabled(!canCompare)
            Button("Same Page") { Task { await model.compare(project, useActiveTab: true) } }
              .disabled(!canCompare)
              .help("Open the active browser route on the other branch.")
            icon(model.pin == DevServerPin(project:project.path,branch:selected) ? "pin.fill":"pin",
                 "Pin selected branch in the island") {
              model.selectPin(project:project.path,branch:selected)
            }.disabled(selected.isEmpty)
          }
          if model.comparisonServers.first?.project == project.path {
            HStack {
              Button("Open Both") { model.openComparison() }.disabled(!model.canCaptureComparison)
              ForEach(model.comparisonServers) { server in
                Button("Open " + server.branch) { model.openComparisonBranch(server) }
                  .disabled(model.health[server.id] != .ready || model.browserURL(for:server, route:model.comparisonRoute) == nil)
              }
              Button(model.capturing ? "Capturing…" : "Capture both") {
                Task { await model.captureComparison() }
              }.disabled(!model.canCaptureComparison || model.capturing)
            }
          }
        }.padding(12)
        ForEach(model.inventory.servers.filter{$0.project==project.path}) { server in
          Divider().padding(.horizontal,12)
          row(server,nested:true)
        }
      }
    }.background(surface,in:RoundedRectangle(cornerRadius:13))
  }
  var body: some View {
    VStack(alignment:.leading,spacing:8){
      HStack{
        Image(systemName:"terminal").foregroundStyle(green)
        Text("Dev Servers").font(.system(size:13,weight:.semibold))
        Spacer()
        if model.working { ProgressView().controlSize(.small) }
        icon("arrow.clockwise","Refresh servers") { Task { await model.refresh() } }
      }.frame(height:34)
      if !model.message.isEmpty {
        HStack {
          Text(model.message).font(.caption).foregroundStyle(.orange).lineLimit(4).textSelection(.enabled).help(model.message)
          Spacer(); icon("xmark","Dismiss message"){model.message=""}
        }
      }
      ScrollView {
        VStack(alignment:.leading,spacing:8){
          heading("Running servers",model.inventory.servers.filter{$0.status != "Exited"}.count).padding(.top,5)
          if model.inventory.servers.isEmpty {
            Text("No development servers detected.").font(.callout).foregroundStyle(secondary).padding(.vertical,10)
          }
          ForEach(model.inventory.servers){ server in row(server).background(surface,in:RoundedRectangle(cornerRadius:12)) }
          HStack {
            heading("Projects",model.inventory.projects.count); Spacer()
            Button { model.add() } label:{Label("Add project",systemImage:"plus")}.buttonStyle(.plain).foregroundStyle(green).font(.callout)
          }.padding(.top,9)
          if model.inventory.projects.isEmpty {
            Text("Add a Git repository to launch a branch.").font(.callout).foregroundStyle(secondary)
          }
          ForEach(model.inventory.projects){ project in card(project) }
        }.frame(maxWidth:.infinity,alignment:.leading).padding(.bottom,8)
      }
    }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.top)
    .foregroundStyle(.white)
  }
}
