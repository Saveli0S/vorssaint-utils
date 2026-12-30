// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

struct JenkinsPersonalSource: Codable, Equatable, Identifiable {
    struct Parameter: Codable, Equatable {
        let name: String
        let value: String
    }

    let url: URL
    var requiredParameter: Parameter?

    var id: URL { url }
    var name: String { url.lastPathComponent }
}

struct JenkinsPersonalWatch: Codable, Equatable {
    var enabled: Bool
    var since: Date
    var sources: [JenkinsPersonalSource]
    var lastSeen: [String: Int] = [:]

    func watches(_ target: BuildTarget) -> Bool {
        guard enabled, target.provider == .jenkins, !target.tracksMine else { return false }
        let jobPath = Array(target.url.pathComponents.dropLast())
        return sources.contains {
            $0.url.pathComponents == jobPath && BuildWatchAPI.sameOrigin(target.url, as: $0.url) != nil
        }
    }
}

enum JenkinsPersonalRuns {
    struct Run {
        let source: URL
        let target: BuildTarget
        let number: Int
        let time: Date
        let running: Bool
    }

    struct Scan {
        var runs: [Run]
        var checkedJobs: Int
        var totalJobs: Int
    }

    private struct Account: Decodable {
        let authenticated: Bool
        let name: String
    }

    private struct RecentRuns: Decodable {
        let builds: [BuildWatchAPI.JenkinsRun]
    }

    static func scan(project: BuildWatchProject, watch: JenkinsPersonalWatch, credential: String,
                     session: URLSession = .shared) async throws -> Scan {
        let jobs = watch.sources.compactMap { source -> (JenkinsPersonalSource, BuildTarget)? in
            guard let job = BuildTarget(input: source.url.absoluteString), job.provider == .jenkins,
                  job.tracksMine, project.scope.contains(job) else { return nil }
            return (source, job)
        }
        guard let job = jobs.first?.1,
              var whoAmI = URLComponents(url: job.url, resolvingAgainstBaseURL: false) else {
            throw RadioError("No Jenkins jobs configured for this project.")
        }
        let path = whoAmI.percentEncodedPath
        guard let jobPath = path.range(of: "/job/") else { throw RadioError("Invalid Jenkins job URL.") }
        whoAmI.percentEncodedPath = String(path[..<jobPath.lowerBound]) + "/whoAmI/api/json"
        whoAmI.queryItems = [URLQueryItem(name: "tree", value: "name,authenticated")]
        guard let accountURL = whoAmI.url else { throw RadioError("Invalid Jenkins account URL.") }
        let account: Account = try await BuildWatchAPI.get(accountURL, target: job, credential: credential, session: session)
        guard account.authenticated, !account.name.isEmpty, account.name != "anonymous" else {
            throw RadioError("Jenkins could not verify the authenticated account.")
        }

        return await withTaskGroup(of: [Run]?.self) { group in
            for (source, job) in jobs {
                group.addTask {
                    try? await checkedRuns(source: source, job: job, owner: account.name, since: watch.since,
                                           credential: credential, session: session)
                }
            }
            var scan = Scan(runs: [], checkedJobs: 0, totalJobs: watch.sources.count)
            for await result in group {
                if let result {
                    scan.runs.append(contentsOf: result)
                    scan.checkedJobs += 1
                }
            }
            return scan
        }
    }

    private static func checkedRuns(source: JenkinsPersonalSource, job: BuildTarget, owner: String, since: Date,
                                    credential: String, session: URLSession) async throws -> [Run] {
        var api = URLComponents(url: job.url.appending(path: "api/json"), resolvingAgainstBaseURL: false)
        let tree = "builds[number,timestamp,building,result,actions[causes[_class,userId],parameters[name,value]]]{0,30}"
        api?.queryItems = [URLQueryItem(name: "tree", value: tree)]
        guard let url = api?.url else { throw RadioError("Invalid Jenkins job URL.") }
        let reply: RecentRuns = try await BuildWatchAPI.get(url, target: job, credential: credential, session: session)
        return reply.builds.compactMap { run in
            guard run.directlyRequested(by: owner), run.number > 0, let timestamp = run.timestamp, timestamp > 0 else { return nil }
            if let required = source.requiredParameter, !run.hasParameter(name: required.name, value: required.value) { return nil }
            let time = Date(timeIntervalSince1970: Double(timestamp) / 1000)
            guard run.building || time >= since else { return nil }
            let url = job.url.appending(path: String(run.number), directoryHint: .isDirectory)
            guard let target = AgentBuildInbox.exactRun(url.absoluteString) else { return nil }
            return Run(source: source.url, target: target, number: run.number, time: time, running: run.building)
        }
    }
}
