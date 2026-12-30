// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

struct WatchedJob: Equatable, Identifiable {
    let id: Int
    let name, detail, status: String
    let link: URL
}

enum MyBuildJobs {
    private struct GitLabUser: Decodable {
        let id: Int
        let username: String
    }

    private struct GitLabJob: Decodable {
        struct Owner: Decodable { let id: Int }
        let id: Int
        let name, ref, status: String
        let user: Owner?
        let web_url: URL?
        let started_at: String?

        var hasStarted: Bool {
            if ["manual", "created", "scheduled", "skipped"].contains(status) { return false }
            if status == "canceled" { return started_at != nil }
            return true
        }
    }

    private struct ManualJobsQuery: Decodable {
        struct Flags: Decodable { let manualJob: Bool? }
        struct Data: Decodable { let project: [String: Flags?]? }
        struct QueryError: Decodable { let message: String }
        let data: Data?
        let errors: [QueryError]?
    }

    private struct JenkinsJob: Decodable {
        let builds: [BuildWatchAPI.JenkinsRun]
    }

    static func status(_ target: BuildTarget, credential: String, session: URLSession) async throws -> BuildStatus {
        let jobs: [WatchedJob]
        let owner: String
        switch target.provider {
        case .gitLab:
            (owner, jobs) = try await gitLab(target, credential: credential, session: session)
        case .jenkins:
            owner = String(credential.prefix(while: { $0 != ":" }))
            jobs = try await jenkins(target, user: owner, credential: credential, session: session)
        }
        let active = jobs.filter { ["Running", "Queued"].contains($0.status) }.count
        let label = active > 0 ? "\(active) active" : (jobs.first?.status ?? "No jobs")
        return BuildStatus(title: label, detail: "My Jobs · " + owner, run: nil, failure: nil, jobs: jobs)
    }

    private static func gitLab(_ target: BuildTarget, credential: String, session: URLSession) async throws -> (String, [WatchedJob]) {
        guard let list = target.gitLabAPI("jobs", queryItems: [URLQueryItem(name: "per_page", value: "100")]),
              var base = URLComponents(url: target.url, resolvingAgainstBaseURL: false) else {
            throw RadioError("Invalid GitLab project URL.")
        }
        base.path = "/api/v4/user"
        guard let userURL = base.url else { throw RadioError("Invalid GitLab URL.") }
        let me: GitLabUser = try await BuildWatchAPI.get(userURL, target: target, credential: credential, session: session)
        let recent: [GitLabJob] = try await BuildWatchAPI.get(list, target: target, credential: credential, session: session)
        let owned = recent.filter { $0.user?.id == me.id && $0.hasStarted }
        guard !owned.isEmpty else { return ("@" + me.username, []) }
        base.path = "/api/graphql"
        guard let graphQL = base.url else { throw RadioError("Invalid GitLab URL.") }

        // The REST job's user is also inherited by ordinary pipeline jobs. Check
        // the job's manual-action flag separately before claiming it was played.
        var matches: [WatchedJob] = []
        for offset in stride(from: 0, to: owned.count, by: 20) {
            let batch = owned.dropFirst(offset).prefix(20)
            let fields = batch.map { "j\($0.id): job(id: \"gid://gitlab/Ci::Build/\($0.id)\") { manualJob }" }.joined(separator: " ")
            let query = "query ($project: ID!) { project(fullPath: $project) { \(fields) } }"
            let body = try JSONSerialization.data(withJSONObject: ["query": query, "variables": ["project": target.gitLabProject]])
            let reply: ManualJobsQuery = try await BuildWatchAPI.get(graphQL, target: target, credential: credential,
                                                                    session: session, queryBody: body)
            guard reply.errors?.isEmpty != false, let flags = reply.data?.project else {
                throw RadioError("This GitLab server did not expose manual job data. Check project access and GitLab version.")
            }
            matches += batch.compactMap { job in
                guard let flag = flags["j\(job.id)"] ?? nil, flag.manualJob == true,
                      let url = BuildWatchAPI.sameOrigin(job.web_url, as: target.url) else { return nil }
                return WatchedJob(id: job.id, name: job.name, detail: job.ref + " · #\(job.id)",
                                  status: gitLabStatus(job.status), link: url)
            }
        }
        return ("@" + me.username, matches)
    }

    static func gitLabStatus(_ status: String) -> String {
        switch status {
        case "success": return "Passed"
        case "failed": return "Failed"
        case "pending", "preparing", "waiting_for_resource": return "Queued"
        case "running", "waiting_for_callback": return "Running"
        default: return status.capitalized
        }
    }

    private static func jenkins(_ target: BuildTarget, user: String, credential: String, session: URLSession) async throws -> [WatchedJob] {
        guard !user.isEmpty, var components = URLComponents(url: target.url.appending(path: "api/json"), resolvingAgainstBaseURL: false) else {
            throw RadioError("Enter your Jenkins username and API token.")
        }
        components.queryItems = [URLQueryItem(name: "tree", value: "builds[number,building,result,actions[causes[_class,userId]]]{0,30}")]
        guard let url = components.url else { throw RadioError("Invalid Jenkins job URL.") }
        let job: JenkinsJob = try await BuildWatchAPI.get(url, target: target, credential: credential, session: session)
        return job.builds.compactMap { run in
            guard run.directlyRequested(by: user) else { return nil }
            let runURL = target.url.appending(path: String(run.number), directoryHint: .isDirectory)
            return WatchedJob(id: run.number, name: target.label, detail: "Run #\(run.number)",
                              status: run.status, link: run.status == "Failed" ? runURL.appending(path: "console") : runURL)
        }
    }
}
