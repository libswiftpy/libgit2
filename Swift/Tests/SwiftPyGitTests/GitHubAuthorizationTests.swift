//
//  GitHubAuthorizationTests.swift
//  SwiftPyGit
//

import Foundation
import Testing
@testable import SwiftPyGit

/// GitHub's answer per path, and the form each request sent.
final class MockGitHub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var replies: [String: (status: Int, body: String)] = [:]
    nonisolated(unsafe) static var forms: [String: [String: String]] = [:]
    /// JSON bodies and queries, by path.
    nonisolated(unsafe) static var bodies: [String: Data] = [:]
    nonisolated(unsafe) static var queries: [String: String] = [:]

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "github.com" || request.url?.host == "api.github.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        // Only a form body: setting percentEncodedQuery to JSON, as creating a
        // repository sends, traps; URLComponents(string:) returns nil instead.
        if request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded",
           let body = bodyData(),
           let components = URLComponents(string: "?" + String(decoding: body, as: UTF8.self)) {
            Self.forms[path] = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        } else if request.value(forHTTPHeaderField: "Content-Type") == "application/json" {
            Self.bodies[path] = bodyData()
        }
        Self.queries[path] = request.url?.query
        let (status, text) = Self.replies[path] ?? (404, "")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func bodyData() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockGitHub.self]
        return URLSession(configuration: configuration)
    }
}

@Suite(.serialized)
struct GitHubAuthorizationTests {
    private let attempt = GitHubAuthorization.Attempt()
    private let redirect = URL(string: "pyprompt://oauth/github")!

    init() {
        MockGitHub.replies = [:]
        MockGitHub.forms = [:]
        MockGitHub.bodies = [:]
        MockGitHub.queries = [:]
    }

    @Test func authorizeURLCarriesStateAndChallenge() throws {
        let url = GitHubAuthorization.authorizeURL(clientID: "client", redirect: redirect, attempt: attempt)
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        #expect(url.host == "github.com")
        #expect(query["client_id"] == "client")
        #expect(query["redirect_uri"] == "pyprompt://oauth/github")
        #expect(query["scope"] == "repo read:org")
        #expect(query["state"] == attempt.state)
        #expect(query["code_challenge"] == attempt.challenge)
        #expect(query["code_challenge_method"] == "S256")
    }

    @Test func callbackGivesTheCodeOnlyForItsAttempt() throws {
        let ok = URL(string: "pyprompt://oauth/github?code=abc&state=\(attempt.state)")!
        #expect(try GitHubAuthorization.code(from: ok, attempt: attempt) == "abc")

        let other = URL(string: "pyprompt://oauth/github?code=abc&state=other")!
        #expect(throws: GitHubSignInError.stateMismatch) { try GitHubAuthorization.code(from: other, attempt: attempt) }

        let denied = URL(string: "pyprompt://oauth/github?error=access_denied&state=\(attempt.state)")!
        #expect(throws: GitHubSignInError.denied) { try GitHubAuthorization.code(from: denied, attempt: attempt) }
    }

    @Test func exchangesTheCodeWithSecretAndVerifier() async throws {
        MockGitHub.replies["/login/oauth/access_token"] = (200, #"{"access_token":"gho_token","token_type":"bearer","scope":"repo"}"#)
        let token = try await GitHubAuthorization.exchange(
            code: "abc", attempt: attempt, clientID: "client", clientSecret: "s+cret",
            redirect: redirect, session: MockGitHub.session
        )
        #expect(token == "gho_token")
        let form = try #require(MockGitHub.forms["/login/oauth/access_token"])
        #expect(form["client_secret"] == "s+cret")
        #expect(form["code"] == "abc")
        #expect(form["code_verifier"] == attempt.verifier)
    }

    @Test func aRefusedExchangeIsAnError() async throws {
        MockGitHub.replies["/login/oauth/access_token"] = (200, #"{"error":"bad_verification_code","error_description":"The code passed is incorrect or expired."}"#)
        await #expect(throws: GitHubSignInError.oauth(code: "bad_verification_code", description: "The code passed is incorrect or expired.")) {
            try await GitHubAuthorization.exchange(
                code: "abc", attempt: attempt, clientID: "client", clientSecret: "secret",
                redirect: redirect, session: MockGitHub.session
            )
        }
    }

    @Test func readsTheAccount() async throws {
        MockGitHub.replies["/user"] = (200, #"{"login":"octocat","id":583231,"name":"The Octocat"}"#)
        let user = try await GitHubAuthorization.user(token: "gho_token", session: MockGitHub.session)
        #expect(user.login == "octocat" && user.id == 583231 && user.name == "The Octocat")

        MockGitHub.replies["/user"] = (200, #"{"login":"octocat","id":583231,"name":null}"#)
        #expect(try await GitHubAuthorization.user(token: "gho_token", session: MockGitHub.session).name == nil)
    }

    @Test func createsARepository() async throws {
        MockGitHub.replies["/user/repos"] = (201, #"{"name":"demo","clone_url":"https://github.com/octocat/demo.git"}"#)
        let url = try await GitHubAuthorization.createRepository(name: "demo", isPrivate: true, token: "gho_token", session: MockGitHub.session)
        #expect(url == "https://github.com/octocat/demo.git")
    }

    @Test func createsOneInAnOrganization() async throws {
        MockGitHub.replies["/orgs/pyprompt/repos"] = (201, #"{"name":"demo","clone_url":"https://github.com/pyprompt/demo.git"}"#)
        let url = try await GitHubAuthorization.createRepository(name: "demo", isPrivate: false, owner: "pyprompt", token: "gho_token", session: MockGitHub.session)
        #expect(url == "https://github.com/pyprompt/demo.git")
    }

    @Test func listsTheOrganizations() async throws {
        MockGitHub.replies["/user/orgs"] = (200, #"[{"login":"pyprompt","id":1},{"login":"swiftpy","id":2}]"#)
        let organizations = try await GitHubAuthorization.organizations(token: "gho_token", session: MockGitHub.session)
        #expect(organizations == ["pyprompt", "swiftpy"])
    }

    @Test func aTakenNameIsAClearError() async throws {
        MockGitHub.replies["/user/repos"] = (422, #"{"message":"Repository creation failed.","errors":[{"message":"name already exists on this account"}]}"#)
        await #expect(throws: GitHubSignInError.repository("name already exists on this account")) {
            try await GitHubAuthorization.createRepository(name: "demo", isPrivate: true, token: "gho_token", session: MockGitHub.session)
        }
    }
}

// In the same suite: MockGitHub's replies are shared.
extension GitHubAuthorizationTests {
    private var workflow: String { "/repos/pyprompt/solarsystem/actions/workflows/testflight.yml" }

    private func dispatch() async throws -> Int {
        try await GitHubAuthorization.dispatchWorkflow(
            repository: "pyprompt/solarsystem", workflow: "testflight.yml", ref: "testflight-poc",
            inputs: ["upload": "true"], token: "gho_token", session: MockGitHub.session
        )
    }

    @Test func dispatchSendsRefInputsAndAsksForTheRun() async throws {
        MockGitHub.replies[workflow + "/dispatches"] = (200, #"{"workflow_run_id":42,"run_url":"https://api.github.com/repos/pyprompt/solarsystem/actions/runs/42","html_url":"https://github.com/pyprompt/solarsystem/actions/runs/42"}"#)
        #expect(try await dispatch() == 42)
        let body = try #require(MockGitHub.bodies[workflow + "/dispatches"])
        let sent = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(sent["ref"] as? String == "testflight-poc")
        #expect(sent["inputs"] as? [String: String] == ["upload": "true"])
        #expect(sent["return_run_details"] as? Bool == true)
    }

    @Test func aDispatchWithoutDetailsFindsTheNewRun() async throws {
        MockGitHub.replies[workflow + "/dispatches"] = (204, "")
        MockGitHub.replies[workflow + "/runs"] = (200, #"{"total_count":1,"workflow_runs":[{"id":43,"status":"queued"}]}"#)
        #expect(try await dispatch() == 43)
        let query = try #require(MockGitHub.queries[workflow + "/runs"])
        #expect(query.contains("event=workflow_dispatch") && query.contains("branch=testflight-poc") && query.contains("created=%3E%3D"))
    }

    @Test func errorsSayWhatWentWrong() async throws {
        MockGitHub.replies[workflow + "/dispatches"] = (401, #"{"message":"Bad credentials"}"#)
        await #expect(throws: GitHubSignInError.notSignedIn) { try await dispatch() }

        for status in [403, 404] {
            MockGitHub.replies[workflow + "/dispatches"] = (status, #"{"message":"Not Found"}"#)
            let error = await #expect(throws: GitHubSignInError.self) { try await dispatch() }
            #expect(error?.errorDescription?.contains("testflight.yml in pyprompt/solarsystem") == true)
        }

        MockGitHub.replies[workflow + "/dispatches"] = (422, #"{"message":"Workflow does not have 'workflow_dispatch' trigger"}"#)
        await #expect(throws: GitHubSignInError.repository("Workflow does not have 'workflow_dispatch' trigger")) { try await dispatch() }

        await #expect(throws: GitHubSignInError.self) {
            try await GitHubAuthorization.workflowRun(repository: "solarsystem", id: 1, token: "gho_token", session: MockGitHub.session)
        }
    }

    @Test func readsRunsAndJobsAndCancels() async throws {
        let runs = "/repos/pyprompt/solarsystem/actions/runs/42"
        MockGitHub.replies[runs] = (200, #"{"id":42,"status":"waiting","conclusion":null}"#)
        MockGitHub.replies[runs + "/jobs"] = (200, #"{"total_count":0,"jobs":[]}"#)
        MockGitHub.replies[runs + "/cancel"] = (202, "{}")
        #expect(try await GitHubAuthorization.workflowRun(repository: "pyprompt/solarsystem", id: 42, token: "t", session: MockGitHub.session).contains(#""status":"waiting""#))
        #expect(try await GitHubAuthorization.workflowJobs(repository: "pyprompt/solarsystem", id: 42, token: "t", session: MockGitHub.session).contains(#""jobs":[]"#))
        try await GitHubAuthorization.cancelWorkflowRun(repository: "pyprompt/solarsystem", id: 42, token: "t", session: MockGitHub.session)

        MockGitHub.replies[runs + "/cancel"] = (409, #"{"message":"Cannot cancel a workflow run that is completed."}"#)
        await #expect(throws: GitHubSignInError.repository("Cannot cancel a workflow run that is completed.")) {
            try await GitHubAuthorization.cancelWorkflowRun(repository: "pyprompt/solarsystem", id: 42, token: "t", session: MockGitHub.session)
        }
    }
}

@Test func aSecondResumeIsIgnored() async throws {
    let value: Int = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, any Error>) in
        let once = ResumeOnce<Int>(continuation)
        once.resume(with: .success(1))
        once.resume(with: .failure(GitHubSignInError.cancelled))
    }
    #expect(value == 1)
}
