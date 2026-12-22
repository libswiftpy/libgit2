//
//  GitHubAccount.swift
//  SwiftPyGit
//

import AuthenticationServices
import Foundation
import os
import SwiftPy
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// A GitHub account signed in through the browser; its token is the keychain
/// secret `GITHUB_TOKEN`, which pygit2 and requests take as they take any.
@MainActor
public final class GitHubAccount {
    public static let shared = GitHubAccount()

    /// The OAuth App's client ID and secret; the host sets them.
    public var clientID: String?
    public var clientSecret: String?

    /// The callback, `<scheme>://oauth/github`, as the OAuth App's callback URL names it.
    public nonisolated static let callbackHost = "oauth"
    public nonisolated static let callbackPath = "/github"

    static let tokenName = "GITHUB_TOKEN"
    private static let loginKey = "GitHubLogin"
    private static let idKey = "GitHubID"
    private static let nameKey = "GitHubName"

    var session = URLSession.shared

    /// The app's own URL scheme, such as `pyprompt`, or one of its own without one.
    static let callbackScheme: String = {
        let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        let schemes = types?.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        return schemes?.first ?? "swiftpy-github"
    }()

    static var redirect: URL { URL(string: "\(callbackScheme)://\(callbackHost)\(callbackPath)")! }

    /// The signed-in login, while its token is still in the keychain.
    public var login: String? {
        guard Keychain.names.contains(Self.tokenName) else { return nil }
        return UserDefaults.standard.string(forKey: Self.loginKey)
    }

    /// The account's name, else its login, and its no-reply email, which GitHub
    /// links to the account; nil signed out or before its id is known.
    var signature: (name: String, email: String)? {
        guard let login, let id = UserDefaults.standard.object(forKey: Self.idKey) as? Int else { return nil }
        let name = UserDefaults.standard.string(forKey: Self.nameKey) ?? login
        return (name, "\(id)+\(login)@users.noreply.github.com")
    }

    /// Signs in in the browser sheet and saves the token; returns the login.
    public func signIn() async throws -> String {
        guard let clientID, !clientID.isEmpty, let clientSecret, !clientSecret.isEmpty else {
            throw GitHubSignInError.notConfigured
        }
        let attempt = GitHubAuthorization.Attempt()
        let url = GitHubAuthorization.authorizeURL(clientID: clientID, redirect: Self.redirect, attempt: attempt)
        let callback = try await SignInSheet.run(url, scheme: Self.callbackScheme)
        let code = try GitHubAuthorization.code(from: callback, attempt: attempt)
        let token = try await GitHubAuthorization.exchange(
            code: code, attempt: attempt, clientID: clientID, clientSecret: clientSecret,
            redirect: Self.redirect, session: session
        )
        let user = try await GitHubAuthorization.user(token: token, session: session)
        try Keychain.set(token, for: Self.tokenName)
        save(user)
        return user.login
    }

    /// For an account signed in before its id and name were saved.
    func fetchUserIfMissing() async {
        guard login != nil, UserDefaults.standard.object(forKey: Self.idKey) == nil,
              let token = Secret(name: Self.tokenName).value,
              let user = try? await GitHubAuthorization.user(token: token, session: session) else { return }
        save(user)
    }

    private func save(_ user: GitHubAuthorization.User) {
        UserDefaults.standard.set(user.login, forKey: Self.loginKey)
        UserDefaults.standard.set(user.id, forKey: Self.idKey)
        UserDefaults.standard.set(user.name, forKey: Self.nameKey)
    }

    /// Creates an empty repository on the signed-in account, or in `owner`, an
    /// organization; returns its HTTPS clone URL.
    public func createRepository(name: String, isPrivate: Bool, owner: String? = nil) async throws -> String {
        guard let token = Secret(name: Self.tokenName).value else { throw GitHubSignInError.notSignedIn }
        return try await GitHubAuthorization.createRepository(name: name, isPrivate: isPrivate, owner: owner, token: token, session: session)
    }

    /// The signed-in account's organizations.
    public func organizations() async throws -> [String] {
        guard let token = Secret(name: Self.tokenName).value else { throw GitHubSignInError.notSignedIn }
        return try await GitHubAuthorization.organizations(token: token, session: session)
    }

    func dispatchWorkflow(repository: String, workflow: String, ref: String, inputs: [String: String]) async throws -> Int {
        try await GitHubAuthorization.dispatchWorkflow(repository: repository, workflow: workflow, ref: ref, inputs: inputs, token: token(), session: session)
    }

    func workflowRun(repository: String, id: Int) async throws -> String {
        try await GitHubAuthorization.workflowRun(repository: repository, id: id, token: token(), session: session)
    }

    func workflowJobs(repository: String, id: Int) async throws -> String {
        try await GitHubAuthorization.workflowJobs(repository: repository, id: id, token: token(), session: session)
    }

    func cancelWorkflowRun(repository: String, id: Int) async throws {
        try await GitHubAuthorization.cancelWorkflowRun(repository: repository, id: id, token: token(), session: session)
    }

    private func token() throws -> String {
        guard let token = Secret(name: Self.tokenName).value else { throw GitHubSignInError.notSignedIn }
        return token
    }

    public func signOut() throws(PythonError) {
        try Keychain.delete(Self.tokenName)
        for key in [Self.loginKey, Self.idKey, Self.nameKey] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

/// GitHub's authorize page in the system browser sheet, until it redirects
/// to the app's scheme.
@MainActor
private final class SignInSheet: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let anchor: ASPresentationAnchor
    // Kept while the sheet shows; nothing else holds it.
    private var session: ASWebAuthenticationSession?

    private init(anchor: ASPresentationAnchor) {
        self.anchor = anchor
    }

    static func run(_ url: URL, scheme: String) async throws -> URL {
        // No window to show the sheet over, as when a shortcut runs it.
        guard let anchor = keyWindow() else { throw GitHubSignInError.cancelled }
        let presenter = SignInSheet(anchor: anchor)
        defer { withExtendedLifetime(presenter) {} }
        return try await withCheckedThrowingContinuation { continuation in
            let once = ResumeOnce(continuation)
            // Called on AuthenticationServices' own queue, not main.
            let session = ASWebAuthenticationSession(url: url, callback: .customScheme(scheme)) { @Sendable callback, error in
                if let callback {
                    once.resume(with: .success(callback))
                } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    once.resume(with: .failure(GitHubSignInError.cancelled))
                } else {
                    once.resume(with: .failure(error ?? GitHubSignInError.cancelled))
                }
            }
            session.presentationContextProvider = presenter
            presenter.session = session
            // A session that can't start may call its handler too.
            if !session.start() {
                once.resume(with: .failure(GitHubSignInError.cancelled))
            }
        }
    }

    private static func keyWindow() -> ASPresentationAnchor? {
        #if canImport(UIKit)
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first
        #else
        return NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first
        #endif
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor
    }
}

/// Resumes its continuation the first time only: a second resume traps.
final class ResumeOnce<Value: Sendable>: Sendable {
    private let continuation: OSAllocatedUnfairLock<CheckedContinuation<Value, any Error>?>

    init(_ continuation: CheckedContinuation<Value, any Error>) {
        self.continuation = OSAllocatedUnfairLock(initialState: continuation)
    }

    func resume(with result: Result<Value, any Error>) {
        let pending = continuation.withLock { pending in
            defer { pending = nil }
            return pending
        }
        pending?.resume(with: result)
    }
}
