// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Foundation
import Security
import SwiftUI

struct BuildTarget: Equatable, Codable {
    enum Provider: String, Codable { case gitLab = "GitLab", jenkins = "Jenkins" }
    let provider: Provider
    let url: URL
    let tracksMine: Bool
    let isGitLabJob: Bool

    init?(input: String) {
        guard var components = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "https", let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil
        else { return nil }
        components.scheme = "https"
        let path = components.path
        guard !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        let projectPattern = #"^/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+"#
        let gitLabJob = path.range(of: projectPattern + #"/-/jobs/[1-9][0-9]*/?$"#, options: .regularExpression) != nil
        isGitLabJob = gitLabJob
        if gitLabJob || path.range(of: projectPattern + #"/-/merge_requests/[1-9][0-9]*/?$"#, options: .regularExpression) != nil {
            provider = .gitLab
            tracksMine = false
        } else if path.range(of: #"^(?:/[^/]+)*(/job/[^/]+)+/[1-9][0-9]*/?$"#, options: .regularExpression) != nil {
            provider = .jenkins
            tracksMine = false
        } else if path.range(of: #"^(?:/[^/]+)*(/job/[^/]+)+/?$"#, options: .regularExpression) != nil {
            provider = .jenkins
            tracksMine = true
        } else if path.range(of: projectPattern + #"(?:/-/jobs)?/?$"#, options: .regularExpression) != nil {
            provider = .gitLab
            tracksMine = true
            let project = path.components(separatedBy: "/-/jobs")[0].trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !project.split(separator: "/").contains("-") else { return nil }
            components.path = "/" + (project.hasSuffix(".git") ? String(project.dropLast(4)) : project)
        } else { return nil }
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { return nil }
        self.url = url
    }

    var label: String {
        let path = url.pathComponents.filter { $0 != "/" }
        if tracksMine { return path.last ?? "" }
        if provider == .gitLab, let separator = path.firstIndex(of: "-"), separator > 0 {
            return path[separator - 1] + (isGitLabJob ? " Job #" : " !") + (path.last ?? "")
        }
        return String(path.dropLast().last ?? "") + " #" + (path.last ?? "")
    }

    var linkTitle: String {
        if tracksMine { return provider == .gitLab ? "Open project" : "Open Jenkins job" }
        if isGitLabJob { return "Open GitLab job" }
        return provider == .gitLab ? "Open merge request" : "Open run"
    }

    var gitLabProject: String {
        let path = url.path.components(separatedBy: "/-/")[0]
        return path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    func gitLabAPI(_ endpoint: String, queryItems: [URLQueryItem] = []) -> URL? {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let encoded = gitLabProject.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        components?.percentEncodedPath = "/api/v4/projects/\(encoded)/" + endpoint
        components?.queryItems = queryItems.isEmpty ? nil : queryItems
        return components?.url
    }

    var jenkinsAPI: URL? {
        var components = URLComponents(url: url.appending(path: "api/json"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "tree", value: "number,building,result,timestamp,startTimeInMillis,duration")]
        return components?.url
    }
}

struct BuildStatus: Equatable {
    let title: String
    let detail: String
    let run: URL?
    let failure: URL?
    var jobs: [WatchedJob] = []
    var timing: BuildWatchTiming? = nil
}

enum BuildWatchAPI {
    private struct MergeRequest: Decodable {
        struct Pipeline: Decodable {
            let id, project_id: Int
            let status, sha: String
            let web_url: URL?
            let ref: String?
        }
        let sha: String
        let head_pipeline: Pipeline?
    }

    private struct GitLabCommit: Decodable {
        let parent_ids: [String]
    }

    private struct GitLabJob: Decodable {
        let web_url: URL
    }

    private struct ExactGitLabJob: Decodable {
        let id: Int
        let name, status, ref: String
    }

    struct JenkinsRun: Decodable {
        struct Action: Decodable {
            struct Cause: Decodable {
                let _class, userId: String?
            }
            struct Parameter: Decodable {
                let name: String?
                let value: String?

                init(from decoder: Decoder) throws {
                    let fields = try decoder.container(keyedBy: CodingKeys.self)
                    name = try? fields.decode(String.self, forKey: .name)
                    value = try? fields.decode(String.self, forKey: .value)
                }

                private enum CodingKeys: String, CodingKey { case name, value }
            }
            let causes: [Cause]?
            let parameters: [Parameter]?
        }
        let number: Int
        let building: Bool
        let result: String?
        let actions: [Action]?
        let timestamp, startTimeInMillis, duration: Int64?

        func directlyRequested(by owner: String) -> Bool {
            let direct = ["hudson.model.Cause$UserIdCause", "hudson.cli.BuildCommand$CLICause"]
            return actions?.contains { action in
                action.causes?.contains { $0.userId == owner && direct.contains($0._class ?? "") } == true
            } == true
        }

        func hasParameter(name: String, value: String) -> Bool {
            actions?.contains { action in
                action.parameters?.contains { $0.name == name && $0.value == value } == true
            } == true
        }

        var timing: BuildWatchTiming? {
            BuildWatchTiming(timestamp: startTimeInMillis ?? timestamp,
                             duration: building || result == nil ? nil : duration,
                             estimated: building && startTimeInMillis == nil)
        }

        var status: String {
            switch (building, result) {
            case (true, _): return "Running"
            case (_, "SUCCESS"): return "Passed"
            case (_, "FAILURE"): return "Failed"
            case (_, .some(let result)): return result.capitalized
            default: return "Queued"
            }
        }
    }

    private struct JenkinsRunMetadata: Decodable {
        struct Action: Decodable {
            struct Parameter: Decodable {
                let name: String?
                let value: String?

                init(from decoder: Decoder) throws {
                    let fields = try decoder.container(keyedBy: CodingKeys.self)
                    name = try? fields.decode(String.self, forKey: .name)
                    value = try? fields.decode(String.self, forKey: .value)
                }

                private enum CodingKeys: String, CodingKey { case name, value }
            }
            struct Revision: Decodable {
                struct Branch: Decodable { let name: String? }
                let SHA1: String?
                let branch: [Branch]?
            }
            let parameters: [Parameter]?
            let lastBuiltRevision: Revision?
        }
        let number: Int
        let actions: [Action]?

        var identity: (branch: String?, commit: String?) {
            let parameters = actions?.flatMap { $0.parameters ?? [] } ?? []
            func value(_ keys: [String]) -> String? {
                keys.lazy.compactMap { key in parameters.first { $0.name == key }?.value }.first
            }
            let branch = value(["BRANCH", "BRANCH_NAME", "GIT_BRANCH"])
            let revision = actions?.compactMap(\.lastBuiltRevision).first { candidate in
                guard let branch else { return false }
                return candidate.branch?.contains { item in
                    [branch, "origin/" + branch, "refs/heads/" + branch, "refs/remotes/origin/" + branch]
                        .contains(item.name ?? "")
                } == true
            }
            let commit = value(["GIT_COMMIT", "COMMIT_SHA", "SOURCE_SHA"]) ?? revision?.SHA1
            return (branch, commit?.range(of: #"^[a-fA-F0-9]{7,64}$"#, options: .regularExpression) == nil ? nil : commit)
        }
    }

    static func jenkinsFailure(_ target: BuildTarget, credential: String?, session: URLSession = .shared) async throws -> JenkinsFailure {
        let console = target.url.appending(path: "consoleText")
        async let metadata = jenkinsMetadata(target, credential: credential, session: session)
        let request = try authenticatedRequest(console, target: target, credential: credential, accept: "text/plain")
        let (stream, response) = try await session.bytes(for: request, delegate: NoHTTPRedirects())
        try requireSuccess(response)
        guard response.mimeType == "text/plain" else { throw RadioError("Jenkins didn’t return a plain text console log.") }
        let limit = 4 * 1024 * 1024
        var buffer = Data()
        var truncated = false
        for try await byte in stream {
            if buffer.count == limit {
                stream.task.cancel()
                truncated = true
                break
            }
            buffer.append(byte)
        }
        let identity = await metadata
        return await Task.detached {
            JenkinsFailure.analyze(String(decoding: buffer, as: UTF8.self), run: target.url,
                                   branch: identity?.branch, commit: identity?.commit, truncated: truncated)
        }.value
    }

    private static func jenkinsMetadata(_ target: BuildTarget, credential: String?, session: URLSession) async
        -> (branch: String?, commit: String?)? {
        var api = URLComponents(url: target.url.appending(path: "api/json"), resolvingAgainstBaseURL: false)
        api?.queryItems = [URLQueryItem(name: "tree", value: "number,actions[parameters[name,value],lastBuiltRevision[SHA1,branch[name]]]")]
        guard let url = api?.url,
              let data: JenkinsRunMetadata = try? await get(url, target: target, credential: credential, session: session),
              String(data.number) == target.url.lastPathComponent else { return nil }
        return data.identity
    }

    static func status(_ target: BuildTarget, credential: String?, session: URLSession = .shared) async throws -> BuildStatus {
        if target.tracksMine {
            guard let credential, !credential.isEmpty else { throw RadioError("Add a personal API token to identify your jobs.") }
            return try await MyBuildJobs.status(target, credential: credential, session: session)
        }
        switch target.provider {
        case .gitLab:
            if target.isGitLabJob {
                guard let url = target.gitLabAPI("jobs/" + target.url.lastPathComponent) else {
                    throw RadioError("Invalid GitLab job URL.")
                }
                let job: ExactGitLabJob = try await get(url, target: target, credential: credential, session: session)
                guard String(job.id) == target.url.lastPathComponent else { throw RadioError("GitLab returned a different job.") }
                return BuildStatus(title: MyBuildJobs.gitLabStatus(job.status), detail: job.name + " · " + job.ref,
                                   run: nil, failure: nil)
            }
            guard let url = target.gitLabAPI("merge_requests/" + target.url.lastPathComponent) else { throw RadioError("Invalid GitLab merge request.") }
            let mr: MergeRequest = try await get(url, target: target, credential: credential, session: session)
            let commit = "Commit " + mr.sha.prefix(8)
            guard let pipeline = mr.head_pipeline else {
                return BuildStatus(title: "Awaiting CI", detail: String(commit), run: nil, failure: nil)
            }
            let derived = pipeline.sha != mr.sha
            if derived {
                let mrRef = "refs/merge-requests/\(target.url.lastPathComponent)/"
                guard pipeline.ref == mrRef + "merge" || pipeline.ref == mrRef + "train",
                      pipeline.sha.range(of: "^[a-f0-9]{40,64}$", options: .regularExpression) != nil,
                      var components = URLComponents(url: target.url, resolvingAgainstBaseURL: false) else {
                    return BuildStatus(title: "Awaiting CI", detail: String(commit), run: nil, failure: nil)
                }
                components.path = "/api/v4/projects/\(pipeline.project_id)/repository/commits/\(pipeline.sha)"
                guard let commitURL = components.url else { throw RadioError("Invalid GitLab pipeline commit.") }
                let merged: GitLabCommit = try await get(commitURL, target: target, credential: credential, session: session)
                guard merged.parent_ids.last == mr.sha, merged.parent_ids.count >= 2 else {
                    return BuildStatus(title: "Awaiting CI", detail: String(commit), run: nil, failure: nil)
                }
            }
            let run = sameOrigin(pipeline.web_url, as: target.url)
            let title: String
            switch pipeline.status {
            case "success": title = "Passed"
            case "failed": title = "Failed"
            case "running": title = "Running"
            case "created", "pending", "preparing", "waiting_for_resource", "scheduled": title = "Queued"
            case "manual": title = "Action needed"
            default: title = pipeline.status.capitalized
            }
            var failure: URL?
            if pipeline.status == "failed", var components = URLComponents(url: target.url, resolvingAgainstBaseURL: false) {
                components.path = "/api/v4/projects/\(pipeline.project_id)/pipelines/\(pipeline.id)/jobs"
                components.queryItems = [URLQueryItem(name: "scope[]", value: "failed"), URLQueryItem(name: "per_page", value: "1")]
                if let url = components.url {
                    let jobs: [GitLabJob]? = try? await get(url, target: target, credential: credential, session: session)
                    failure = sameOrigin(jobs?.first?.web_url, as: target.url)
                }
            }
            return BuildStatus(title: title, detail: (derived ? "Merged results · " : "") + commit, run: run, failure: failure)
        case .jenkins:
            guard let url = target.jenkinsAPI else { throw RadioError("Invalid Jenkins run.") }
            let run: JenkinsRun = try await get(url, target: target, credential: credential, session: session)
            guard String(run.number) == target.url.lastPathComponent else {
                throw RadioError("Jenkins returned a different build number.")
            }
            let title = run.status
            return BuildStatus(title: title, detail: "Run #\(run.number)", run: target.url,
                               failure: (title == "Failed" || title == "Unstable") ? target.url.appending(path: "console") : nil,
                               timing: run.timing)
        }
    }

    static func get<T: Decodable>(_ url: URL, target: BuildTarget, credential: String?, session: URLSession,
                                  queryBody: Data? = nil) async throws -> T {
        let request = try authenticatedRequest(url, target: target, credential: credential, accept: "application/json", queryBody: queryBody)
        let (data, response) = try await session.data(for: request, delegate: NoHTTPRedirects())
        try requireSuccess(response)
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw RadioError("The server didn’t return build details. Check the URL and API permissions.") }
    }

    private static func authenticatedRequest(_ url: URL, target: BuildTarget, credential: String?, accept: String,
                                             queryBody: Data? = nil) throws -> URLRequest {
        guard sameOrigin(url, as: target.url) != nil else { throw RadioError("The build API is outside the selected server.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        if let queryBody {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = queryBody
        }
        if let credential, !credential.isEmpty {
            switch target.provider {
            case .gitLab:
                if queryBody == nil { request.setValue(credential, forHTTPHeaderField: "PRIVATE-TOKEN") }
                else { request.setValue("Bearer " + credential, forHTTPHeaderField: "Authorization") }
            case .jenkins: request.setValue("Basic " + Data(credential.utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
            }
        }
        return request
    }

    private static func requireSuccess(_ response: URLResponse) throws {
        guard let code = (response as? HTTPURLResponse)?.statusCode else { throw RadioError("No HTTP response.") }
        switch code {
        case 200: return
        case 401, 403: throw RadioError("Access denied (HTTP \(code)). Add an API token with read access.")
        case 404: throw RadioError("Build not found (HTTP 404). Check the URL and your access.")
        case 300..<400: throw RadioError("Server redirected the API request. Use its final HTTPS URL.")
        default: throw RadioError("Build status request failed (HTTP \(code)).")
        }
    }

    static func sameOrigin(_ url: URL?, as origin: URL) -> URL? {
        guard let url, url.scheme == "https", url.host?.lowercased() == origin.host?.lowercased(),
              (url.port ?? 443) == (origin.port ?? 443), url.user == nil, url.password == nil
        else { return nil }
        return url
    }
}

enum BuildWatchCredentials {
    private static func key(_ project: BuildWatchProject) -> [String: Any] {
        let scope = project.scope
        let account = "project:" + project.id.uuidString + ":" + scope.provider.rawValue + ":"
            + (scope.url.host?.lowercased() ?? "") + ":" + String(scope.url.port ?? 443)
        return [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "NotchDesk.BuildWatch",
                kSecAttrAccount as String: account]
    }

    static func read(_ project: BuildWatchProject) throws -> String? {
        var query = key(project)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw RadioError("Could not read Build Watch credentials from Keychain.") }
        return String(decoding: data, as: UTF8.self)
    }

    static func write(username: String, token: String, project: BuildWatchProject) throws {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty, cleanToken.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw RadioError("Enter a single-line API token.")
        }
        if project.scope.provider == .jenkins {
            guard !user.isEmpty, !user.contains(":"), user.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw RadioError("Enter your Jenkins username along with the API token.")
            }
        }
        let credential = project.scope.provider == .gitLab ? cleanToken : user + ":" + cleanToken
        let query = key(project)
        let attributes = [kSecValueData as String: Data(credential.utf8)]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { first, _ in first } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw RadioError("Could not save the API token in Keychain.") }
    }

    static func remove(_ project: BuildWatchProject) throws {
        let status = SecItemDelete(key(project) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw RadioError("Could not remove the API token from Keychain.") }
    }
}

@MainActor final class BuildWatchModel: ObservableObject {
    static let shared = BuildWatchModel()
    nonisolated static let activityChanged = Notification.Name("notchDeskBuildWatchActivityChanged")
    @Published private(set) var target: BuildTarget?
    @Published private(set) var isWatchingAgent = false
    @Published private(set) var agentReport: AgentBuildInbox.Report?
    @Published private(set) var projects = BuildWatchProjects()
    private let defaults: UserDefaults
    @Published private(set) var result: BuildStatus?
    @Published private(set) var updated: Date?
    @Published private(set) var error = ""
    @Published private(set) var loading = false
    @Published private(set) var credentialBusy = false
    @Published private(set) var credentialNotice = ""
    @Published private(set) var credentialsRequested = false
    @Published private(set) var jenkinsFailure: JenkinsFailure?
    @Published private(set) var failureNotice = ""
    @Published private(set) var loadingFailure = false
    @Published private(set) var commandRuns: [UUID: BuildWatchCommandRun] = [:]
    @Published private(set) var personalWatchReadout: [UUID: String] = [:]
    private(set) var newestPersonalRun: URL?
    private var visibleProjectID: UUID?
    private var poll: Task<Void, Never>?
    private var personalPoll: Task<Void, Never>?
    private var failureTask: Task<Void, Never>?
    private var failureRun: URL?
    private var revision = UUID()
    private var enabled = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: "notchBuildWatchProjects"),
           let saved = try? JSONDecoder().decode(BuildWatchProjects.self, from: data) {
            projects = saved
        } else if let original = defaults.string(forKey: "notchBuildWatchTarget"),
                  let target = BuildTarget(input: original) {
            projects.pin(target)
            persistProjects()
        }
        receiveAgentRun()
        applyProject()
    }

    var currentProject: BuildWatchProject? { projects.current }

    private var currentJenkinsRun: URL? {
        guard let target, target.provider == .jenkins else { return nil }
        if !target.tracksMine { return target.url }
        guard let job = result?.jobs.first else { return nil }
        return target.url.appending(path: String(job.id))
    }

    var failedJenkinsRun: URL? {
        guard let result, ["Failed", "Unstable"].contains(result.title) else { return nil }
        return currentJenkinsRun
    }

    func loadJenkinsFailure(force: Bool = false) {
        let run = enabled ? failedJenkinsRun : nil
        guard force || run != failureRun else { return }
        failureTask?.cancel()
        failureRun = run
        jenkinsFailure = nil
        failureNotice = ""
        loadingFailure = false
        guard let run, let exact = BuildTarget(input: run.absoluteString),
              let project = currentProject, project.scope.contains(exact) else { return }
        if let supplied = agentReport?.failure {
            jenkinsFailure = supplied
            return
        }
        loadingFailure = true
        failureTask = Task {
            do {
                let credentials = try await Task.detached { try BuildWatchCredentials.read(project) }.value
                let summary = try await BuildWatchAPI.jenkinsFailure(exact, credential: credentials)
                guard !Task.isCancelled else { return }
                jenkinsFailure = summary
            } catch {
                guard !Task.isCancelled else { return }
                failureNotice = error.localizedDescription
            }
            loadingFailure = false
        }
    }

    var compactActivityURL: URL? {
        guard let run = currentJenkinsRun else { return target?.url }
        return projects.isJenkinsRunDismissed(run) ? nil : run
    }

    var dismissibleJenkinsRun: URL? {
        guard let run = currentJenkinsRun, let result,
              result.title != "Queued", result.title != "Running",
              !result.jobs.contains(where: { $0.status == "Queued" || $0.status == "Running" }),
              !projects.isJenkinsRunDismissed(run) else { return nil }
        return run
    }

    func dismissJenkinsNotification(for run: URL) {
        guard run == dismissibleJenkinsRun else { return }
        projects.dismissJenkinsRun(run)
        persistProjects()
        NotificationCenter.default.post(name: Self.activityChanged, object: nil)
    }

    func requestCredentials() { credentialsRequested = true }

    func consumeCredentialsRequest() -> Bool {
        guard credentialsRequested else { return false }
        credentialsRequested = false
        return currentProject != nil
    }

    func receiveAgentRun() {
        let events = AgentBuildInbox.pending()
        guard !events.isEmpty else { return }
        var next = projects
        for event in events {
            if event.entry.report != nil, next.projects.contains(where: {
                $0.personalWatch?.watches(event.target) == true
            }) { continue }
            next.receive(event.entry, target: event.target)
        }
        projects = next
        persistProjects()
        AgentBuildInbox.acknowledge(events)
        applyProject()
    }

    func addProject(name: String, scope: BuildWatchScope) {
        let id = projects.add(name: name, scope: scope)
        projects.selected = id
        persistProjects()
        applyProject()
    }

    func removeProject(_ id: UUID) async {
        guard !credentialBusy, let project = projects.projects.first(where: { $0.id == id }) else { return }
        credentialBusy = true
        defer { credentialBusy = false }
        do {
            try await Task.detached { try BuildWatchCredentials.remove(project) }.value
            projects.remove(id)
            commandRuns.removeValue(forKey: id)
            personalWatchReadout.removeValue(forKey: id)
            restartPersonalPolling()
            persistProjects()
            applyProject()
        } catch { credentialNotice = error.localizedDescription }
    }

    func selectProject(_ id: UUID) {
        projects.selected = id
        persistProjects()
        applyProject()
    }

    var isWatchingPersonal: Bool { currentProject?.activeRun?.personalJenkinsRun == true }

    func setPersonalWatch(_ enabled: Bool, projectID: UUID) {
        guard let index = projects.projects.firstIndex(where: { $0.id == projectID }),
              var watch = projects.projects[index].personalWatch, watch.enabled != enabled else { return }
        watch.enabled = enabled
        if enabled { watch.since = .now }
        projects.projects[index].personalWatch = watch
        personalWatchReadout.removeValue(forKey: projectID)
        persistProjects()
        restartPersonalPolling()
    }

    func setCommandFolder(_ path: String, projectID: UUID) {
        guard let index = projects.projects.firstIndex(where: { $0.id == projectID }) else { return }
        projects.projects[index].commandFolder = path
        persistProjects()
    }

    func saveCommand(_ draft: BuildWatchCommand, projectID: UUID) {
        guard draft.isValid, let index = projects.projects.firstIndex(where: { $0.id == projectID }) else { return }
        var command = draft
        command.name = command.name.trimmingCharacters(in: .whitespacesAndNewlines)
        var commands = projects.projects[index].commands ?? []
        if let existing = commands.firstIndex(where: { $0.id == command.id }) {
            commands[existing] = command
        } else {
            commands.append(command)
        }
        projects.projects[index].commands = commands
        persistProjects()
    }

    func deleteCommand(_ id: UUID, projectID: UUID) {
        guard let index = projects.projects.firstIndex(where: { $0.id == projectID }) else { return }
        projects.projects[index].commands?.removeAll { $0.id == id }
        persistProjects()
    }

    func runCommand(_ command: BuildWatchCommand, projectID: UUID) {
        guard commandRuns[projectID]?.status != .running,
              let project = projects.projects.first(where: { $0.id == projectID }),
              project.commands?.contains(command) == true, command.isValid else { return }
        let path = (project.commandFolder ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let directoryPath = (path as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard directoryPath.hasPrefix("/"), FileManager.default.fileExists(atPath: directoryPath, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            commandRuns[projectID] = .init(command: command, status: .unavailable("Choose a valid working folder."))
            return
        }
        let directory = URL(fileURLWithPath: directoryPath, isDirectory: true)
        let (chunks, output) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(32))
        commandRuns[projectID] = .init(command: command, status: .running)
        let execution = Task.detached(priority: .utility) {
            defer { output.finish() }
            return BoundedProcessRunner.run("/bin/zsh", ["-l", "-c", command.script], timeout: .infinity,
                                            maxOutputBytes: 0, workingDirectory: directory) { chunk in
                output.yield(chunk)
            }.status
        }
        Task {
            var buffer = BuildWatchCommandOutput()
            var linkedRuns = Set<URL>()
            @MainActor func track(_ target: BuildTarget) {
                let watch = projects.projects.first { $0.id == projectID }?.personalWatch
                if watch?.watches(target) == true { return }
                guard linkedRuns.insert(target.url).inserted, projects.trackCommandRun(target, projectID: projectID) else { return }
                persistProjects()
                applyProject()
            }
            for await chunk in chunks {
                for target in buffer.append(chunk) { track(target) }
                commandRuns[projectID]?.output = buffer.text
            }
            if let target = buffer.progressTarget() { track(target) }
            let exitCode = await execution.value
            commandRuns[projectID]?.status = exitCode < 0
                ? .unavailable("Could not start the command.") : .finished(exitCode)
        }
    }

    func selectRun(_ url: String) {
        projects.selectRun(url)
        persistProjects()
        applyProject()
    }

    private func persistProjects() {
        if let data = try? JSONEncoder().encode(projects) { defaults.set(data, forKey: "notchBuildWatchProjects") }
    }

    private func applyProject() {
        let project = currentProject
        let run = project?.activeRun
        let next = project?.target
        let projectChanged = project?.id != visibleProjectID
        let watchingAgent = run != nil && run?.personalJenkinsRun != true
        guard projectChanged || next != target || watchingAgent != isWatchingAgent || run?.report != agentReport else { return }
        if projectChanged { credentialNotice = "" }
        visibleProjectID = project?.id
        isWatchingAgent = watchingAgent
        show(next, report: run?.report)
    }

    private func show(_ target: BuildTarget?, report: AgentBuildInbox.Report? = nil) {
        self.target = target
        result = nil
        updated = nil
        error = ""
        displayAgentReport(report)
        restartPolling()
        loadJenkinsFailure(force: true)
        NotificationCenter.default.post(name: Self.activityChanged, object: nil)
    }

    private func displayAgentReport(_ report: AgentBuildInbox.Report?) {
        agentReport = report
        guard let report, let target else { return }
        let failure = target.provider == .jenkins && ["Failed", "Unstable"].contains(report.title)
            ? target.url.appending(path: "console") : nil
        result = BuildStatus(title: report.title, detail: "Reported by the deploy workflow", run: target.url,
                             failure: failure, timing: report.timing)
        updated = report.date
    }

    var title: String { !error.isEmpty ? "Unavailable" : result?.title ?? "Checking CI" }

    func pin(_ target: BuildTarget) {
        projects.pin(target)
        persistProjects()
        applyProject()
    }

    func unpin() {
        projects.unpinCurrent()
        persistProjects()
        applyProject()
    }

    @discardableResult
    func saveCredentials(username: String, token: String, projectID: UUID) async -> Bool {
        await updateCredentials(projectID: projectID, confirmation: "Credentials saved for this project.") { project in
            try BuildWatchCredentials.write(username: username, token: token, project: project)
        }
    }

    func forgetCredential(projectID: UUID) async {
        await updateCredentials(projectID: projectID, confirmation: "Credentials removed from this project.") { project in
            try BuildWatchCredentials.remove(project)
        }
    }

    @discardableResult
    private func updateCredentials(projectID: UUID, confirmation: String,
                                   operation: @escaping @Sendable (BuildWatchProject) throws -> Void) async -> Bool {
        guard !credentialBusy, let project = projects.projects.first(where: { $0.id == projectID }) else { return false }
        credentialBusy = true
        defer { credentialBusy = false }
        do {
            try await Task.detached { try operation(project) }.value
            if currentProject?.id == project.id {
                credentialNotice = confirmation
                if agentReport == nil { error = "" }
                restartPolling()
                loadJenkinsFailure(force: true)
            }
            restartPersonalPolling()
            return true
        } catch {
            if currentProject?.id == project.id { credentialNotice = error.localizedDescription }
            return false
        }
    }

    func monitor(enabled: Bool) {
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        restartPolling()
        restartPersonalPolling()
        loadJenkinsFailure()
    }

    private func restartPersonalPolling() {
        personalPoll?.cancel()
        personalPoll = nil
        guard enabled, projects.projects.contains(where: { $0.personalWatch?.enabled == true }) else { return }
        personalPoll = Task {
            while !Task.isCancelled {
                for project in projects.projects {
                    if let watch = project.personalWatch, watch.enabled {
                        await refreshPersonalRuns(project, watch: watch)
                    }
                }
                try? await Task.sleep(for: .seconds(25))
            }
        }
    }

    private func refreshPersonalRuns(_ project: BuildWatchProject, watch: JenkinsPersonalWatch) async {
        guard !Task.isCancelled else { return }
        let readout: String
        do {
            let credential = try await Task.detached { try BuildWatchCredentials.read(project) }.value
            guard let credential, !credential.isEmpty else { throw RadioError("Add Jenkins credentials for this project.") }
            let scan = try await JenkinsPersonalRuns.scan(project: project, watch: watch, credential: credential)
            guard !Task.isCancelled,
                  let latest = projects.projects.first(where: { $0.id == project.id })?.personalWatch,
                  latest == watch else { return }
            let previousCheckpoint = latest.lastSeen
            var updated = projects
            let detected = updated.recordPersonalRuns(scan.runs, projectID: project.id)
            if detected != nil || updated.projects.first(where: { $0.id == project.id })?.personalWatch?.lastSeen != previousCheckpoint {
                projects = updated
                persistProjects()
            }
            if let detected {
                newestPersonalRun = detected
                applyProject()
                NotificationCenter.default.post(name: Self.activityChanged, object: nil)
            }
            readout = scan.checkedJobs == scan.totalJobs
                ? "Watching \(scan.checkedJobs) Jenkins jobs"
                : "Checked \(scan.checkedJobs) of \(scan.totalJobs) Jenkins jobs"
        } catch {
            guard !Task.isCancelled else { return }
            readout = error.localizedDescription
        }
        if personalWatchReadout[project.id] != readout { personalWatchReadout[project.id] = readout }
    }

    private func restartPolling() {
        poll?.cancel()
        poll = nil
        revision = UUID()
        loading = false
        guard enabled, target != nil, agentReport == nil else { return }
        poll = Task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(45))
            }
        }
    }

    func refresh() async {
        guard let target, let project = currentProject, project.scope.contains(target), !loading, agentReport == nil else { return }
        loading = true
        let token = revision
        defer { if revision == token { loading = false } }
        do {
            let credential = try await Task.detached { try BuildWatchCredentials.read(project) }.value
            let status = try await BuildWatchAPI.status(target, credential: credential)
            guard !Task.isCancelled, revision == token else { return }
            let previousActivity = compactActivityURL
            let previousDismissibleRun = dismissibleJenkinsRun
            result = status
            updated = Date()
            error = ""
            loadJenkinsFailure()
            if compactActivityURL != previousActivity || dismissibleJenkinsRun != previousDismissibleRun {
                NotificationCenter.default.post(name: Self.activityChanged, object: nil)
            }
        } catch {
            if !Task.isCancelled, revision == token { self.error = error.localizedDescription }
        }
    }
}

struct BuildWatchView: View {
    @ObservedObject private var model = BuildWatchModel.shared
    @State private var input = ""
    @State private var username = ""
    @State private var token = ""
    @State private var editingCredentials = false
    @AppStorage("notchBuildWatchShowsCommands") private var showingCommands = false
    @State private var adding = false
    @State private var name = ""
    @State private var projectURL = ""
    @State private var projectToRemove: UUID?
    @State private var copiedFailureRun: URL?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Build Watch", systemImage: "checkmark.seal").font(.headline)
                    projectList
                    if let project = model.currentProject {
                        HStack {
                            Link("Open project", destination: project.scope.url)
                            Spacer()
                            if !project.runs.isEmpty { recentRuns(project) }
                        }.controlSize(.small)
                        DisclosureGroup("Credentials", isExpanded: $editingCredentials) {
                            credentialEditor(project)
                        }.id("projectCredentials")
                        if let watch = project.personalWatch {
                            DisclosureGroup("My Jenkins Runs") {
                                Toggle("Track runs started by me", isOn: Binding(
                                    get: { watch.enabled },
                                    set: { model.setPersonalWatch($0, projectID: project.id) }
                                ))
                                ForEach(watch.sources) { source in
                                    Text(source.name).font(.caption).foregroundStyle(.secondary)
                                }
                                if watch.enabled {
                                    Text(model.personalWatchReadout[project.id] ?? "Checking Jenkins…")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        DisclosureGroup("Commands", isExpanded: $showingCommands) {
                            BuildWatchCommandsView(model: model, project: project) {
                                DispatchQueue.main.async { proxy.scrollTo("buildWatchCommandEditor", anchor: .bottom) }
                            }.id(project.id)
                        }
                    }
                    if !model.credentialNotice.isEmpty {
                        Text(model.credentialNotice).font(.caption).foregroundStyle(.secondary)
                    }
                    if let pin = model.target {
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Text(pin.label).font(.callout.bold()).lineLimit(1)
                                if model.isWatchingAgent { Text("Agent run").font(.caption).foregroundStyle(.secondary) }
                                if model.isWatchingPersonal { Text("My Jenkins run").font(.caption).foregroundStyle(.secondary) }
                                Spacer()
                                if model.loading { ProgressView().controlSize(.small) }
                                BuildWatchReadout(title: model.title, timing: model.result?.timing, compact: false)
                                    .foregroundStyle(statusColor)
                            }
                            if let result = model.result {
                                Text(result.detail).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                            }
                            if let run = model.failedJenkinsRun {
                                failureDetails(run)
                            }
                            if let date = model.updated {
                                Text((model.agentReport == nil ? "Last checked " : "Last reported ") + date.formatted(date: .omitted, time: .shortened))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            HStack {
                                Link(pin.linkTitle, destination: pin.url)
                                if !pin.tracksMine, model.error.isEmpty, let result = model.result {
                                    if let url = result.failure {
                                        Link(pin.provider == .gitLab ? "Open failed job" : "Open console",
                                             destination: model.jenkinsFailure?.consoleURL ?? url)
                                    } else if pin.provider == .gitLab, let url = result.run { Link("Open pipeline", destination: url) }
                                }
                                Spacer()
                                if model.agentReport != nil {
                                    Button("Watch directly") { model.pin(pin) }
                                        .help("Read the run directly from the CI server using this project’s credentials.")
                                } else {
                                    Button("Refresh") { Task { await model.refresh() } }.disabled(model.loading)
                                }
                            }.controlSize(.small)
                            Button(model.isWatchingAgent ? "Dismiss agent run" : (model.isWatchingPersonal ? "Dismiss run" : "Unpin")) {
                                model.unpin()
                            }
                                .controlSize(.small)
                        }.padding(10).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    }
                    if model.error.isEmpty, let result = model.result {
                        ForEach(result.jobs) { job in
                            Link(destination: job.link) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(job.name).font(.callout.bold()).lineLimit(1)
                                        Text(job.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Text(job.status).font(.caption.bold()).foregroundStyle(.secondary)
                                    Image(systemName: "arrow.up.right").font(.caption)
                                }.padding(8).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                            }.buttonStyle(.plain)
                        }
                    }
                    if !model.error.isEmpty { Text(model.error).font(.caption).foregroundStyle(.orange) }
                    let target = BuildTarget(input: input)
                    TextField("GitLab or Jenkins URL", text: $input).textFieldStyle(.roundedBorder)
                    if target?.tracksMine == true {
                        Text(target?.provider == .gitLab
                             ? "My Jobs shows manual jobs from the latest 100 project jobs. Use a personal token with read_api."
                             : "My Jobs shows your direct starts from the latest 30 builds for this job.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button(target?.tracksMine == true ? "Watch my jobs" : (model.target == nil ? "Pin build" : "Update pin")) {
                        guard let target else { return }
                        model.pin(target)
                    }.buttonStyle(.borderedProminent).disabled(target == nil)
                }.padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading)
            }.onAppear {
                 if input.isEmpty { input = model.target?.url.absoluteString ?? "" }
                 openRequestedCredentials(scroll: proxy)
             }
             .onChange(of: model.credentialsRequested) { openRequestedCredentials(scroll: proxy) }
             .onChange(of: editingCredentials) {
                 if editingCredentials {
                     DispatchQueue.main.async { proxy.scrollTo("projectCredentials", anchor: .top) }
                 } else { token = "" }
             }
             .onChange(of: model.target?.url) { old, new in
                 if input.isEmpty || input == old?.absoluteString { input = new?.absoluteString ?? "" }
             }
             .onChange(of: model.projects.selected) {
                 input = model.target?.url.absoluteString ?? ""
                 username = ""
                 token = ""
             }
             .onDisappear { token = "" }
        }
    }

    @ViewBuilder private func failureDetails(_ run: URL) -> some View {
        if let summary = model.jenkinsFailure {
            VStack(alignment: .leading, spacing: 6) {
                Label(summary.reason, systemImage: "exclamationmark.triangle")
                    .font(.caption.bold()).foregroundStyle(.orange)
                if let stage = summary.stage { Text("Stage · " + stage).font(.caption) }
                if !summary.lines.isEmpty {
                    Text(summary.lines.joined(separator: "\n")).font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary).lineLimit(8).textSelection(.enabled)
                }
                if summary.truncated { Text("Log excerpt may be incomplete.").font(.caption2).foregroundStyle(.secondary) }
                HStack {
                    Button(copiedFailureRun == run ? "Copied" : "Copy for Codex") {
                        let board = NSPasteboard.general
                        board.clearContents()
                        if board.setString(summary.context(label: BuildTarget(input: run.absoluteString)?.label ?? "Build", run: run),
                                           forType: .string) {
                            copiedFailureRun = run
                        }
                    }
                    if model.result?.failure == nil { Link("Open console", destination: summary.consoleURL) }
                }.controlSize(.small)
            }.padding(.vertical, 4)
        } else if model.loadingFailure {
            ProgressView("Reading Jenkins console…").controlSize(.small)
        } else if !model.failureNotice.isEmpty {
            HStack {
                Text(model.failureNotice).font(.caption).foregroundStyle(.secondary)
                Button("Retry log") { model.loadJenkinsFailure(force: true) }
            }.controlSize(.small)
        }
    }

    private func openRequestedCredentials(scroll: ScrollViewProxy) {
        guard model.consumeCredentialsRequest() else { return }
        if editingCredentials {
            DispatchQueue.main.async { scroll.scrollTo("projectCredentials", anchor: .top) }
        }
        editingCredentials = true
    }

    private var projectList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Projects").font(.callout.bold())
                Spacer()
                Button(adding ? "Cancel" : "Add project") { adding.toggle() }
                    .controlSize(.small)
            }
            if adding {
                TextField("Project name", text: $name).textFieldStyle(.roundedBorder)
                TextField("Jenkins folder or job URL", text: $projectURL).textFieldStyle(.roundedBorder)
                let target = BuildTarget(input: projectURL)
                let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
                Button("Save project") {
                    guard let target else { return }
                    let scope = BuildWatchScope(target, inferFolder: false)
                    model.addProject(name: title.isEmpty ? scope.name : title, scope: scope)
                    name = ""; projectURL = ""; adding = false
                }.disabled(target == nil)
            }
            ForEach(model.projects.projects) { project in
                HStack {
                    Button {
                        model.selectProject(project.id)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "folder")
                            Text(project.name).font(.callout.bold()).lineLimit(1)
                            Spacer()
                            if let title = project.activeRun?.report?.title {
                                Text(title).font(.caption).foregroundStyle(.secondary)
                            }
                            if model.projects.selected == project.id {
                                Image(systemName: "checkmark").foregroundStyle(.mint)
                            }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("Select " + project.name)
                    Button {
                        projectToRemove = project.id
                    } label: {
                        Image(systemName: "minus.circle")
                    }.buttonStyle(.plain).help("Remove project").accessibilityLabel("Remove " + project.name)
                }.padding(8).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                if projectToRemove == project.id {
                    HStack {
                        Text("Remove " + project.name + " and its saved token?").font(.caption)
                        Spacer()
                        Button("Cancel") { projectToRemove = nil }
                        Button("Remove", role: .destructive) {
                            Task {
                                await model.removeProject(project.id)
                                projectToRemove = nil
                            }
                        }.disabled(model.credentialBusy)
                    }.controlSize(.small)
                }
            }
        }
    }

    private func credentialEditor(_ project: BuildWatchProject) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(project.name + " · " + (project.scope.url.host ?? "")).font(.caption).foregroundStyle(.secondary)
            if project.scope.provider == .jenkins {
                TextField("Jenkins username", text: $username).textFieldStyle(.roundedBorder)
            }
            SecureField("API token", text: $token).textFieldStyle(.roundedBorder)
            HStack {
                Button("Save credentials") {
                    let id = project.id
                    let enteredUser = username
                    let enteredToken = token
                    Task {
                        if await model.saveCredentials(username: enteredUser, token: enteredToken, projectID: id),
                           model.currentProject?.id == id {
                            token = ""
                        }
                    }
                }.disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                           (project.scope.provider == .jenkins && username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                Button("Forget token") { Task { await model.forgetCredential(projectID: project.id) } }
            }.controlSize(.small).disabled(model.credentialBusy)
        }.padding(8).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func recentRuns(_ project: BuildWatchProject) -> some View {
        Menu("Recent runs") {
            ForEach(project.runs, id: \.url) { run in
                if let target = BuildTarget(input: run.url) {
                    Button(target.label + (run.report.map { " · " + $0.title } ?? "")) { model.selectRun(run.url) }
                }
            }
        }.fixedSize()
    }

    private var statusColor: Color {
        switch model.title {
        case "Passed": return .mint
        case "Failed", "Unavailable": return .orange
        default: return .secondary
        }
    }
}

struct NotchBuildWatchStrip: View {
    var size: CGSize? = nil
    var geometry: NotchGeometry? = nil
    @ObservedObject private var model = BuildWatchModel.shared

    var body: some View {
        if model.title == "Running", let timing = model.result?.timing {
            TimelineView(.periodic(from: timing.startedAt, by: 1)) { context in
                strip(at: context.date)
            }
        } else {
            strip(at: .now)
        }
    }

    private func strip(at date: Date) -> some View {
        let run = model.dismissibleJenkinsRun
        let reservedWidth = run == nil ? 0 : NotchLayout.buildWatchDismissWidth
        return ZStack(alignment: .trailing) {
            openRun(at: date, reservedWidth: reservedWidth)
            if let run {
                Button {
                    model.dismissJenkinsNotification(for: run)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: NotchLayout.buildWatchDismissWidth, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NotchButtonStyle(cornerRadius: 6, lifts: false))
                .help("Clear Jenkins notification")
                .accessibilityLabel("Clear Jenkins notification")
                .accessibilityIdentifier("notch.buildWatch.dismiss")
                .padding(.trailing, 4)
            }
        }
    }

    private func openRun(at date: Date, reservedWidth: CGFloat) -> some View {
        Button {
            NotchService.shared.open(.buildWatch)
        } label: {
            if let geometry {
                let wing = geometry.compactActivityWingWidth
                let height = geometry.compactActivityContentHeight
                HStack(spacing: 0) {
                    mark.padding(.leading, 9).frame(width: wing, height: height, alignment: .leading)
                    Color.clear.frame(width: geometry.compactActivityCameraGap)
                    status(at: date).padding(.trailing, 9 + reservedWidth)
                        .frame(width: wing, height: height, alignment: .trailing)
                }
            } else {
                HStack(spacing: 6) { mark; status(at: date) }
                    .padding(.trailing, reservedWidth)
                    .frame(width: size?.width, height: size?.height)
            }
        }.buttonStyle(.plain)
         .foregroundStyle(model.title == "Passed" ? .mint : (model.title == "Failed" ? .orange : .secondary))
         .accessibilityLabel("Build Watch")
         .accessibilityValue([model.currentProject?.name, model.target?.label, model.jenkinsFailure?.reason ?? model.title,
                              model.result?.timing?.label(at: date, running: model.title == "Running")]
            .compactMap { $0 }.joined(separator: ", "))
    }

    private var mark: some View { HStack(spacing: 4) {
        Image(systemName: "checkmark.seal").font(.system(size: 12, weight: .medium))
        if let name = model.currentProject?.name {
            Text(name).font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.tail)
        }
    } }
    @ViewBuilder private func status(at date: Date) -> some View {
        if let reason = model.jenkinsFailure?.reason {
            Text([reason, model.result?.timing?.label(at: date, running: false)]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 10, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
                .help([model.title, model.result?.timing?.label(at: date, running: false)]
                    .compactMap { $0 }.joined(separator: " · "))
        } else {
            BuildWatchReadout(title: model.title, timing: model.result?.timing, compact: true, clockDate: date)
        }
    }
}
