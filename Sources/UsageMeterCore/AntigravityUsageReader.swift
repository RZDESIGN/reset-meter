import Foundation

/// Reads live Antigravity model quotas, reset times, subscription tier, banked resets, and AI credits
/// using purely local, read-only interfaces:
/// 1. Running local Antigravity `language_server` loopback RPC (`RetrieveUserQuotaSummary` + `GetUserStatus`).
/// 2. Official local Antigravity CLI (`agy usage --json` + optional `/credits`), live even when the app is closed.
/// 3. Privacy-safe offline snapshot cache with automatic reset rollover when neither live source is available.
public enum AntigravityUsageReader {
    struct UserStatusMetadata: Equatable, Sendable {
        let planName: String?
        let footnote: String?
    }

    struct LocalServerReading: Equatable, Sendable {
        let usage: ProviderUsage?
        let hasStructuredSummary: Bool
        let metadata: UserStatusMetadata?

        init(
            usage: ProviderUsage?,
            hasStructuredSummary: Bool,
            metadata: UserStatusMetadata? = nil
        ) {
            self.usage = usage
            self.hasStructuredSummary = hasStructuredSummary
            self.metadata = metadata ?? usage.map { UserStatusMetadata(planName: $0.planName, footnote: $0.footnote) }
        }
    }

    public static func fetch(
        account: ProviderAccount = .defaultAccount(for: .antigravity),
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        cacheDirectory: URL = UsageSnapshotCache.defaultDirectory
    ) async throws -> ProviderUsage {
        guard account.isValid, account.provider == .antigravity else {
            throw UsageReadError.antigravityNotRunning
        }

        let previousSnapshot = UsageSnapshotCache.load(accountID: account.id, directory: cacheDirectory)
        return try await fetchLocalLayers(
            languageServer: {
                try await fetchFromLanguageServer(home: home, previousSnapshot: previousSnapshot)
            },
            cli: { inheritedPlan, inheritedFootnote in
                try await fetchFromCLI(
                    home: home,
                    fallbackPlan: inheritedPlan ?? previousSnapshot?.planName,
                    liveFootnote: inheritedFootnote,
                    cachedFootnote: previousSnapshot?.footnote
                )
            },
            offlineCache: {
                cachedFallback(accountID: account.id, now: Date(), cacheDirectory: cacheDirectory)
            },
            onLiveSuccess: { live in
                UsageSnapshotCache.save(live, accountID: account.id, directory: cacheDirectory)
            }
        )
    }

    static func fetchLocalLayers(
        languageServer: @Sendable () async throws -> LocalServerReading?,
        cli: @Sendable (_ inheritedPlan: String?, _ inheritedFootnote: String?) async throws -> ProviderUsage?,
        offlineCache: @Sendable () -> ProviderUsage?,
        onLiveSuccess: @Sendable (ProviderUsage) -> Void = { _ in }
    ) async throws -> ProviderUsage {
        var sawMalformed = false
        var legacyReading: ProviderUsage?
        var serverMetadata: UserStatusMetadata?

        do {
            if let serverReading = try await languageServer() {
                try Task.checkCancellation()
                if serverReading.hasStructuredSummary, let usage = serverReading.usage {
                    onLiveSuccess(usage)
                    return usage
                }
                legacyReading = serverReading.usage
                serverMetadata = serverReading.metadata
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch UsageReadError.malformedAntigravityResponse {
            sawMalformed = true
        } catch {
            // Fall through to CLI or offline cache.
        }

        do {
            let inheritedPlan = serverMetadata?.planName ?? legacyReading?.planName
            let inheritedFootnote = serverMetadata?.footnote ?? legacyReading?.footnote
            if let cliUsage = try await cli(inheritedPlan, inheritedFootnote) {
                try Task.checkCancellation()
                onLiveSuccess(cliUsage)
                return cliUsage
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch UsageReadError.malformedAntigravityResponse {
            sawMalformed = true
        } catch {
            // Fall through to legacy server reading or offline cache.
        }

        if let legacyReading {
            onLiveSuccess(legacyReading)
            return legacyReading
        }

        if !sawMalformed, let cached = offlineCache() {
            return cached
        }
        throw sawMalformed ? UsageReadError.malformedAntigravityResponse : UsageReadError.antigravityNotRunning
    }

    static func cachedFallback(
        accountID: String,
        now: Date,
        cacheDirectory: URL
    ) -> ProviderUsage? {
        UsageSnapshotCache.staleFallback(
            accountID: accountID,
            now: now,
            sourceDescription: "Antigravity cache · sign in to agy or open Antigravity to update",
            directory: cacheDirectory
        )
    }

    // MARK: - Layer 1: Local language_server RPC

    private static func fetchFromLanguageServer(
        home: URL,
        previousSnapshot: ProviderUsage?
    ) async throws -> LocalServerReading? {
        let targets = await Task.detached(priority: .utility) {
            discoverTargets(home: home)
        }.value
        guard !targets.isEmpty else {
            return nil
        }

        var sawMalformed = false
        var bestMetadata: UserStatusMetadata?

        for target in targets {
            for endpoint in target.candidateEndpoints {
                try Task.checkCancellation()
                async let summaryAttempt = queryLoopbackOptional(
                    scheme: endpoint.scheme,
                    port: endpoint.port,
                    path: "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary",
                    body: Data(#"{"forceRefresh":true}"#.utf8),
                    csrfToken: target.csrfToken
                )
                async let statusAttempt = queryLoopbackOptional(
                    scheme: endpoint.scheme,
                    port: endpoint.port,
                    path: "/exa.language_server_pb.LanguageServerService/GetUserStatus",
                    body: Data(#"{"metadata":{"ideName":"antigravity","extensionName":"antigravity","locale":"en"}}"#.utf8),
                    csrfToken: target.csrfToken
                )

                let (summaryData, statusData) = await (summaryAttempt, statusAttempt)
                try Task.checkCancellation()
                if summaryData == nil && statusData == nil {
                    continue
                }

                let now = Date()
                let statusMetadata = statusData.flatMap(parseUserStatusMetadata)
                if let statusMetadata {
                    bestMetadata = statusMetadata
                }
                let resolvedPlan = statusMetadata?.planName ?? previousSnapshot?.planName
                let resolvedFootnote = statusMetadata?.footnote ?? previousSnapshot?.footnote

                if let summaryData {
                    do {
                        let usage = try parseQuotaSummary(
                            data: summaryData,
                            now: now,
                            planName: resolvedPlan,
                            footnote: resolvedFootnote,
                            sourceDescription: "Live local Antigravity status"
                        )
                        return LocalServerReading(usage: usage, hasStructuredSummary: true)
                    } catch UsageReadError.malformedAntigravityResponse {
                        sawMalformed = true
                    }
                }

                if let statusData {
                    do {
                        let legacy = try parse(data: statusData, now: now)
                        return LocalServerReading(usage: legacy, hasStructuredSummary: false)
                    } catch UsageReadError.malformedAntigravityResponse {
                        sawMalformed = true
                    }
                }
            }
        }

        if let bestMetadata {
            return LocalServerReading(usage: nil, hasStructuredSummary: false, metadata: bestMetadata)
        }
        if sawMalformed {
            throw UsageReadError.malformedAntigravityResponse
        }
        return nil
    }

    private static func queryLoopbackOptional(
        scheme: String,
        port: Int,
        path: String,
        body: Data,
        csrfToken: String
    ) async -> Data? {
        guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)\(path)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 3
        request.httpShouldHandleCookies = false
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(csrfToken, forHTTPHeaderField: "x-codeium-csrf-token")

        let client = scheme == "https" ? loopbackTLSClient : plainLoopbackClient
        guard let (data, response) = try? await client.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        return data
    }

    // MARK: - Layer 2: Official `agy` CLI

    private static func fetchFromCLI(
        home: URL,
        fallbackPlan: String?,
        liveFootnote: String?,
        cachedFootnote: String?
    ) async throws -> ProviderUsage? {
        guard let executable = findAgyExecutable(home: home) else {
            return nil
        }
        let environment = cliEnvironment(executable: executable)

        async let usageData = runAgy(
            executable: executable,
            arguments: ["usage", "--json"],
            environment: environment,
            currentDirectoryURL: home,
            timeout: 15
        )
        async let creditsData: Data? = liveFootnote == nil
            ? runAgy(
                executable: executable,
                arguments: ["-p", "/credits", "--output-format", "json"],
                environment: environment,
                currentDirectoryURL: home,
                timeout: 12
            )
            : nil

        let (rawUsage, rawCredits) = try await (usageData, creditsData)
        try Task.checkCancellation()
        guard let rawUsage else { return nil }

        let resolvedCredits = liveFootnote ?? rawCredits.flatMap(parseCLICredits) ?? cachedFootnote
        return try parseCLIUsage(
            data: rawUsage,
            now: Date(),
            planName: fallbackPlan,
            footnote: resolvedCredits
        )
    }

    private static func runAgy(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        currentDirectoryURL: URL,
        timeout: TimeInterval
    ) async throws -> Data? {
        let cancellation = CommandCancellation()
        return try await withTaskCancellationHandler {
            let result = await Task.detached(priority: .utility) {
                SubprocessRunner.run(
                    executable: executable,
                    arguments: arguments,
                    environment: environment,
                    currentDirectoryURL: currentDirectoryURL,
                    timeout: timeout,
                    cancellation: cancellation
                )
            }.value
            if cancellation.isCancelled { throw CancellationError() }
            guard let result, result.succeeded, !result.stdout.isEmpty else {
                return nil
            }
            return result.stdout
        } onCancel: {
            cancellation.cancel()
        }
    }

    private static let plainLoopbackClient = URLSession(configuration: .ephemeral)
    private static let loopbackTLSClient = URLSession(
        configuration: .ephemeral,
        delegate: LoopbackTLSDelegate(),
        delegateQueue: nil
    )
}

/// Accepts self-signed TLS certificates strictly on `127.0.0.1` for Antigravity's local language_server.
private final class LoopbackTLSDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           challenge.protectionSpace.host == "127.0.0.1",
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
