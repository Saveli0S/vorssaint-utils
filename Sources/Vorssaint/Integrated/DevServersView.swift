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
  let ports: [Int]
  let managed: Bool
  let scheme: String?

  func browserURL(route: String = "/") -> URL? {
    guard status == "Running",
          let listener = port.flatMap({ ports.contains($0) ? $0 : nil }) ?? (ports.count == 1 ? ports.first : nil),
          route.hasPrefix("/"), !route.hasPrefix("//"),
          var url = URLComponents(string: route), url.host == nil, url.scheme == nil
    else { return nil }
    url.scheme = scheme == "https" ? "https" : "http"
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
  var pinnedPortBusy: Bool? = nil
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

struct DevServerPin: Codable, Equatable {
  let project: String
  let branch: String
  var name: String { URL(fileURLWithPath:project).lastPathComponent }
}

@MainActor final class ServerModel: ObservableObject {
  static let shared = ServerModel()
  nonisolated static let activityChanged = Notification.Name("notchDeskDevServerActivityChanged")
  @Published private(set) var pin: DevServerPin? = ServerModel.preferences.data(forKey:"islandServerPin")
    .flatMap { try? JSONDecoder().decode(DevServerPin.self, from:$0) }
  @Published private(set) var pinStatus = "Stopped"
  @Published var comparisonRoute = "/"
  @Published private(set) var comparisonIDs: [String] = []
  private var comparisonTask: Task<Void,Never>?
  private var pinTask: Task<Void,Never>?

  var pinnedServer: DevServer? {
    guard let pin else { return nil }
    let rows = inventory.servers.filter { $0.project == pin.project && $0.branch == pin.branch }
    return rows.first(where: { $0.status != "Exited" }) ?? rows.first
  }

  func selectPin(project: String, branch: String) {
    let candidate = DevServerPin(project:project, branch:branch)
    pin = pin == candidate ? nil : candidate
    Self.preferences.set(pin.flatMap { try? JSONEncoder().encode($0) }, forKey:"islandServerPin")
    pinStatus = pinnedServer?.status == "Running" ? "Ready" : "Stopped"
    NotificationCenter.default.post(name:Self.activityChanged,object:nil)
    monitorPin()
  }

  func monitorPin() {
    if pin == nil { pinTask?.cancel(); pinTask = nil; return }
    guard pinTask == nil else { return }
    pinTask = Task {
      while !Task.isCancelled {
        await refresh()
        try? await Task.sleep(for:.seconds(4))
      }
    }
  }

  private func updatePin(portBusy: Bool) {
    guard pin != nil else { return }
    let next: String
    switch pinnedServer?.status {
    case "Running": next = "Ready"
    case "Starting": next = "Starting"
    default: next = portBusy ? "Port busy" : "Stopped"
    }
    if pinStatus != next {
      pinStatus = next
      NotificationCenter.default.post(name:Self.activityChanged,object:nil)
    }
  }

  func activatePin() {
    if let url = pinnedServer?.browserURL() {
      NSWorkspace.shared.open(url)
    } else if let server = pinnedServer, !server.log.isEmpty {
      NSWorkspace.shared.open(URL(fileURLWithPath:server.log))
    } else {
      NotchService.shared.open(.devServers)
    }
  }

  var comparisonServers: [DevServer] {
    comparisonIDs.compactMap { id in inventory.servers.first { $0.id == id } }
  }

  private func comparisonURLs(_ route: String) -> [URL]? {
    let urls = comparisonServers.compactMap { $0.browserURL(route:route) }
    return urls.count == 2 && urls[0].port != urls[1].port ? urls : nil
  }

  func compare(_ project: DevServerProject) async {
    guard !working, !selectedBranch.isEmpty else { return }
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
    } catch {
      message = error.localizedDescription
      working = false
      return
    }
    comparisonTask = Task {
      for _ in 0..<30 {
        if Task.isCancelled { return }
        if let urls = comparisonURLs(route) {
          urls.forEach { NSWorkspace.shared.open($0) }
          return
        }
        await refresh()
        try? await Task.sleep(for:.seconds(1))
      }
      if !Task.isCancelled { message = "Waiting for both branches on separate ports. Check their server logs." }
    }
  }

  func openComparisonBranch(_ server: DevServer) {
    if let url = server.browserURL(route:comparisonRoute) { NSWorkspace.shared.open(url) }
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
      if trimmed.isEmpty {
        saved.removeValue(forKey:name)
      } else if trimmed.utf8.count <= 5, trimmed.utf8.allSatisfy({ (48...57).contains($0) }),
                let number = Int(trimmed), (1...65535).contains(number) {
        saved[name] = trimmed
      } else { return }
      Self.preferences.set(saved,forKey:key)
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
      let pinnedPort = pin.flatMap { pin in
        (Self.preferences.dictionary(forKey:"branchPorts:" + pin.project) as? [String:String])?[pin.branch]
      }
      let updated = try await DevServerBackend.call(["list",card ?? "",pinnedPort ?? ""],as:DevServerInventory.self)
      if revision == token {
        inventory = updated
        updatePin(portBusy:updated.pinnedPortBusy == true)
        if selection == cardToken, let latest = updated.currentBranch { current = latest }
      }
    } catch {
      if revision == token {
        message = error.localizedDescription
        if pin != nil, pinStatus != "Unavailable" {
          pinStatus = "Unavailable"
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
    do { inventory = try await DevServerBackend.call(args,as:DevServerInventory.self) }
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
  private func row(_ server:DevServer, nested:Bool=false)->some View {
    HStack(spacing:10){
      Circle().fill(server.status=="Running" ? green : server.status=="Starting" ? Color.orange : secondary).frame(width:7,height:7)
      VStack(alignment:.leading,spacing:3){
        Text(nested ? server.branch : server.name).font(.system(size:13,weight:.semibold)).lineLimit(1)
        if let target = server.port, !server.ports.isEmpty, !server.ports.contains(target) {
          Text("Expected :\(target)").font(.caption).foregroundStyle(.orange)
            .help("Check the start command if it uses a fixed port.")
        }
        Text(nested ? server.status : server.branch).font(.system(size:11,design:.monospaced)).foregroundStyle(secondary).lineLimit(1)
      }.help(server.path)
      Spacer()
      Text(server.ports.isEmpty ? server.status : server.ports.map { ":\($0)" }.joined(separator:" "))
        .font(.system(size:11,weight:.medium,design:.monospaced)).foregroundStyle(server.ports.isEmpty ? secondary : green)
        .padding(.horizontal,7).padding(.vertical,4).background(Color.white.opacity(0.05),in:Capsule())
      icon(model.pin == DevServerPin(project:server.project,branch:server.branch) ? "pin.fill" : "pin",
           "Pin \(server.branch) in the island") {
        model.selectPin(project:server.project,branch:server.branch)
      }
      if !server.log.isEmpty {
        icon("doc.plaintext","Open server log") { NSWorkspace.shared.open(URL(fileURLWithPath:server.log)) }
      }
      Button(server.status=="Exited" ? "Dismiss" : "Stop") {
        Task { await model.perform([server.status=="Exited" ? "dismiss":"stop",server.id]) }
      }.controlSize(.small).disabled(model.working)
      .help("PID \(server.pid) · " + (server.managed ? "Started here" : "Detected on this Mac"))
    }.padding(.horizontal,12).padding(.vertical,8)
  }
  private func card(_ project:DevServerProject)->some View {
    let open = model.expanded==project.path
    let selected = model.selectedBranch
    let port = model.portField(for:project)
    let occupied = model.inventory.servers.contains {
      $0.project == project.path && $0.branch == selected && $0.status != "Exited"
    }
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
                .accessibilityLabel("Port").help("Saved for this branch. Leave empty to pick a free port on each start.")
            }.frame(width:60)
            Button {
              let args = ["start",project.path,model.branch,model.command,port.wrappedValue,selected]
              Task { await model.perform(args) }
            } label: { Label(occupied ? "Running" : "Start",systemImage:occupied ? "checkmark" : "play.fill").font(.system(size:12,weight:.semibold)) }
            .buttonStyle(.borderedProminent).tint(green).foregroundStyle(.black)
            .disabled(model.working || selected.isEmpty || occupied || model.command.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
          }
          HStack {
            TextField("Route", text:$model.comparisonRoute).textFieldStyle(.roundedBorder)
              .accessibilityLabel("Comparison route")
            Button("Compare with main") { Task { await model.compare(project) } }
              .disabled(model.working || selected.isEmpty || selected == "main" || model.command.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            icon(model.pin == DevServerPin(project:project.path,branch:selected) ? "pin.fill":"pin",
                 "Pin selected branch in the island") {
              model.selectPin(project:project.path,branch:selected)
            }.disabled(selected.isEmpty)
          }
          if model.comparisonServers.first?.project == project.path {
            HStack {
              ForEach(model.comparisonServers) { server in
                Button("Open " + server.branch) { model.openComparisonBranch(server) }
                  .disabled(server.browserURL(route:model.comparisonRoute) == nil)
              }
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
