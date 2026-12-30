import AppKit
import CryptoKit
import Network
import Security

/// Spotify authorizes the listener in their browser; only the refresh token persists.
@MainActor final class SpotifyAccount: ObservableObject {
  static let shared = SpotifyAccount()
  static let callback = "http://127.0.0.1:48763/callback"
  private nonisolated static var key: [String:Any] { [
    kSecClass as String:kSecClassGenericPassword,
    kSecAttrService as String:"RadioAfter.SpotifyUser",
    kSecAttrAccount as String:"pkce"
  ] }
  private struct Grant: Codable, Sendable { let client, refresh: String }
  private struct Tokens: Decodable {
    let access_token: String
    let refresh_token: String?
    let expires_in: Int
  }
  @Published private(set) var connected = false
  @Published private(set) var connecting = false
  @Published var status = ""
  private var grant: Grant?
  private var storedGrant: Task<Grant?, Never>?
  private var access = ""
  private var expiry = Date.distantPast
  private var renewal: Task<String,Error>?
  private var listener: NWListener?
  private var timeout: Task<Void,Never>?
  private var pending: CheckedContinuation<String,Error>?
  init() {
    storedGrant = Task.detached { Self.readStoredGrant() }
    Task { await restoreStoredGrant() }
  }

  private nonisolated static func readStoredGrant() -> Grant? {
    var query = Self.key
    query[kSecReturnData as String] = true
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else {
      return nil
    }
    return try? JSONDecoder().decode(Grant.self, from: data)
  }

  private func restoreStoredGrant() async {
    guard let storedGrant else { return }
    let saved = await storedGrant.value
    guard self.storedGrant != nil else { return }
    self.storedGrant = nil
    if grant == nil {
      grant = saved
      connected = saved != nil
    }
  }

  func readyForPlayback() async -> Bool {
    await restoreStoredGrant()
    return connected
  }

  static func encoded(_ data:Data)->String {
    data.base64EncodedString().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
  }
  private func exchange(_ values:[String:String]) async throws -> Tokens {
    var req=URLRequest(url:URL(string:"https://accounts.spotify.com/api/token")!)
    req.httpMethod="POST"; req.timeoutInterval=15
    req.setValue("application/x-www-form-urlencoded",forHTTPHeaderField:"Content-Type")
    var fields=URLComponents()
    fields.queryItems=values.map{ URLQueryItem(name:$0.key,value:$0.value) }
    req.httpBody=Data((fields.percentEncodedQuery ?? "").replacingOccurrences(of:"+",with:"%2B").utf8)
    let (data,response)=try await URLSession.shared.data(for:req)
    guard (response as? HTTPURLResponse)?.statusCode==200 else { throw RadioError("Spotify could not authorize this app. Check the Client ID and redirect URI, then reconnect.") }
    return try JSONDecoder().decode(Tokens.self,from:data)
  }
  private func remember(_ t:Tokens,client:String,previous:String?) throws {
    guard let refresh=t.refresh_token ?? previous else {throw RadioError("Spotify omitted the refresh token. Reconnect your account.")}
    let g=Grant(client:client,refresh:refresh)
    let values=[kSecValueData as String:try JSONEncoder().encode(g)] as [String:Any]
    var result=SecItemUpdate(Self.key as CFDictionary,values as CFDictionary)
    if result==errSecItemNotFound {
      result=SecItemAdd(Self.key.merging(values){ _,v in v } as CFDictionary,nil)
    }
    guard result==errSecSuccess else {throw RadioError("Could not store the Spotify sign-in in Keychain.")}
    grant=g; connected=true; access=t.access_token; expiry=Date().addingTimeInterval(Double(t.expires_in)-60)
  }
  func connect(client input:String) async {
    guard !connecting else {return}
    let client=input.trimmingCharacters(in:.whitespacesAndNewlines)
    guard client.range(of:"^[a-zA-Z0-9]{32}$",options:.regularExpression) != nil else {status="Enter the Client ID from your Spotify Developer Dashboard.";return}
    connecting=true; defer {connecting=false}
    do {
      let verifier=UUID().uuidString+UUID().uuidString
      let state=UUID().uuidString
      var auth=URLComponents(string:"https://accounts.spotify.com/authorize")!
      auth.queryItems=["response_type":"code","client_id":client,"redirect_uri":Self.callback,"state":state,"code_challenge_method":"S256","code_challenge":Self.encoded(Data(SHA256.hash(data:Data(verifier.utf8)))),"scope":"user-library-modify user-modify-playback-state user-read-playback-state"].map{ URLQueryItem(name:$0.key,value:$0.value) }
      status="Finish signing in to Spotify in your browser."
      let code=try await authorize(url:auth.url!,state:state)
      let t=try await exchange(["grant_type":"authorization_code","code":code,"client_id":client,"redirect_uri":Self.callback,"code_verifier":verifier])
      try remember(t,client:client,previous:nil)
      status="Connected to Spotify."
    } catch {status=error.localizedDescription}
  }
  private func finish(_ result: Result<String,Error>) {
    timeout?.cancel(); timeout=nil; listener?.cancel(); listener=nil
    let p=pending; pending=nil; p?.resume(with:result)
  }
  private func authorize(url:URL,state:String) async throws -> String {
    let params=NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host:"127.0.0.1",port:48763)
    let server=try NWListener(using:params); listener=server
    return try await withCheckedThrowingContinuation { continuation in
      pending=continuation
      timeout=Task {
        try? await Task.sleep(nanoseconds:180_000_000_000)
        if !Task.isCancelled { finish(.failure(RadioError("Sign-in timed out. Try again."))) }
      }
      server.stateUpdateHandler={ [weak self] s in
        Task { @MainActor in
          guard let self, self.listener === server else {return}
          switch s {
          case .ready: if !NSWorkspace.shared.open(url) {self.finish(.failure(RadioError("Could not open your browser.")))}
          case .failed: self.finish(.failure(RadioError("Could not open the local sign-in callback on port 48763.")))
          default: break
          }
        }
      }
      server.newConnectionHandler={ [weak self] connection in
        guard let self else { connection.cancel(); return }
        connection.start(queue:.main)
        connection.receive(minimumIncompleteLength:1,maximumLength:16384){data,_,_,_ in
          Task { @MainActor in
            let line=data.flatMap{String(data:$0,encoding:.utf8)}?.components(separatedBy:"\r\n").first ?? ""
            let parts=line.split(separator:" ")
            guard self.listener === server,parts.count==3,parts[0]=="GET",
              let path=URLComponents(string:String(parts[1])),path.path=="/callback",
              path.queryItems?.first(where:{$0.name=="state"})?.value==state else { connection.cancel();return }
            let code=path.queryItems?.first(where:{$0.name=="code"})?.value
            let msg="Return to Radio After to check your connection."
            connection.send(content:Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: \(msg.utf8.count)\r\n\r\n\(msg)".utf8),completion:.contentProcessed{_ in connection.cancel()})
            if let code {self.finish(.success(code))} else {self.finish(.failure(RadioError("Spotify sign-in was cancelled.")))}
          }
        }
      }
      server.start(queue:.main)
    }
  }
  func token() async throws -> String {
    await restoreStoredGrant()
    if expiry>Date(), !access.isEmpty {return access}
    if let renewal {return try await renewal.value}
    guard let g=grant else {throw RadioError("Connect Spotify in Settings to use Liked Songs and Continuous Radio.")}
    let task=Task {
      let t=try await exchange(["grant_type":"refresh_token","client_id":g.client,"refresh_token":g.refresh])
      try remember(t,client:g.client,previous:g.refresh); return t.access_token
    }
    renewal=task; defer {renewal=nil}; return try await task.value
  }
  func token(replacing rejected: String) async throws -> String {
    if access == rejected { expiry = .distantPast }
    return try await token()
  }
  private func request(path:String,method:String,items:[URLQueryItem]=[],body:Data?=nil) async throws -> Data {
    var c=URLComponents(string:"https://api.spotify.com/v1/"+path)!
    if !items.isEmpty {c.queryItems=items}
    var req=URLRequest(url:c.url!);req.timeoutInterval=10;req.httpMethod=method
    if let body {req.httpBody=body;req.setValue("application/json",forHTTPHeaderField:"Content-Type")}
    req.setValue("Bearer "+(try await token()),forHTTPHeaderField:"Authorization")
    let (data,response)=try await URLSession.shared.data(for:req)
    let code=(response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(code) else {
      if code==401 {expiry = .distantPast}
      throw RadioError("Spotify returned HTTP \(code). Check the connected account, active player and app access.")
    }
    return data
  }
  func like(_ uri:String) async throws {
    _ = try await request(path:"me/library",method:"PUT",items:[URLQueryItem(name:"uris",value:uri)])
  }
  func device(playing uri:String) async throws -> String {
    struct Playback: Decodable {
      struct Device: Decodable {let id:String?}
      struct Item: Decodable {let uri:String}
      let device:Device; let item:Item?
    }
    let data=try await request(path:"me/player",method:"GET")
    guard let p=try? JSONDecoder().decode(Playback.self,from:data),p.item?.uri==uri,let id=p.device.id else {throw RadioError("Continuous Radio stopped: the active Spotify player changed.")}
    return id
  }
  func start(_ uri:String, replacing expected:String) async throws {
    let target = try await device(playing:expected)
    let body = try JSONEncoder().encode(["uris":[uri]])
    _ = try await request(path:"me/player/play",method:"PUT",items:[URLQueryItem(name:"device_id",value:target)],body:body)
  }
  func enqueue(_ uri:String,device:String) async throws {
    _ = try await request(path:"me/player/queue",method:"POST",items:[URLQueryItem(name:"uri",value:uri),URLQueryItem(name:"device_id",value:device)])
  }
}
