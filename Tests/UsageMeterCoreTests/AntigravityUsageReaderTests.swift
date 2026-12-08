import Foundation
import Testing
@testable import UsageMeterCore

@Test func antigravityGroupsSharedModelQuotaPoolsAndReadsTierAndCredits() throws {
    let json = Data(#"""
    {
      "userStatus": {
        "userTier": {
          "id": "g1-ultra-tier",
          "name": "Google AI Ultra",
          "availableCredits": [
            {"creditType": "GOOGLE_ONE_AI", "creditAmount": "2414", "minimumCreditAmountForUsage": "50"}
          ]
        },
        "planStatus": {"planInfo": {"planName": "Pro"}},
        "cascadeModelConfigData": {
          "clientModelConfigs": [
            {"label": "Gemini 4 Carbon (High)", "quotaInfo": {"remainingFraction": 0.88, "resetTime": "2026-11-11T18:50:48Z"}},
            {"label": "Gemini 4 Carbon (Low)", "quotaInfo": {"remainingFraction": 0.88, "resetTime": "2026-11-11T18:50:48Z"}},
            {"label": "Gemini 3.8 Flash (High)", "quotaInfo": {"remainingFraction": 0.88, "resetTime": "2026-11-11T18:50:48Z"}},
            {"label": "Orchestrator (Neon)", "quotaInfo": {"remainingFraction": 0.88, "resetTime": "2026-11-11T18:50:48Z"}},
            {"label": "Claude Opus 5.5 (High)", "quotaInfo": {"remainingFraction": 0.65, "resetTime": "2026-11-11T18:53:17Z"}},
            {"label": "Claude Sonnet 5.5 (Medium)", "quotaInfo": {"remainingFraction": 0.65, "resetTime": "2026-11-11T18:53:17Z"}},
            {"label": "GPT-OSS 120B (Medium)", "quotaInfo": {"remainingFraction": 0.65, "resetTime": "2026-11-11T18:53:17Z"}}
          ]
        }
      }
    }
    """#.utf8)

    let usage = try AntigravityUsageReader.parse(data: json, now: Date(timeIntervalSince1970: 1_794_400_000))
    #expect(usage.provider == .antigravity)
    #expect(usage.planName == "Google AI Ultra")
    #expect(usage.footnote?.contains("2") == true && usage.footnote?.contains("AI credits") == true)
    #expect(usage.limits.map(\.label) == ["Gemini", "Claude & GPT"])
    #expect(usage.limits.map { Int($0.displayPercent.rounded()) } == [88, 65])
    #expect(usage.headlinePercent == 65)
    #expect(!usage.isStale)
}

@Test func antigravitySplitsDivergedSubPoolsAndHandlesExhaustedZeroQuota() throws {
    // In Protobuf3 JSON, remainingFraction == 0.0 is omitted while resetTime remains set.
    let json = Data(#"""
    {
      "userStatus": {
        "planStatus": {"planInfo": {"planName": "Pro"}},
        "cascadeModelConfigData": {
          "clientModelConfigs": [
            {"label": "Gemini 4 Carbon (High)", "quotaInfo": {"resetTime": "2026-11-11T18:50:48Z"}},
            {"label": "Gemini 3.8 Flash (High)", "quotaInfo": {"remainingFraction": 0.95, "resetTime": "2026-11-11T19:10:00Z"}}
          ]
        }
      }
    }
    """#.utf8)

    let usage = try AntigravityUsageReader.parse(data: json, now: .now)
    #expect(usage.planName == "Pro")
    #expect(usage.limits.map(\.label) == ["Gemini Pro", "Gemini Flash"])
    #expect(usage.limits.map { Int($0.displayPercent.rounded()) } == [0, 95])
    #expect(usage.headlinePercent == 0)
}

@Test func antigravityParsesOfficialCLIUsageSummaryAndCredits() throws {
    let cliJSON = Data(#"""
    {
      "conversation_id": "",
      "status": "SUCCESS",
      "command": {
        "name": "usage",
        "data": {
          "groups": [
            {
              "name": "Gemini Models",
              "buckets": [
                {
                  "id": "gemini-weekly",
                  "name": "Weekly Limit Remaining",
                  "description": "You have used some of your weekly limit, it will fully refresh in 4 days, 11 hours.",
                  "window": "weekly",
                  "remaining_fraction": 0.881669,
                  "reset_time": "2026-12-12T21:51:35Z"
                },
                {
                  "id": "gemini-5h",
                  "name": "Five Hour Limit Remaining",
                  "description": "You have used some of your 5-hour limit, it will fully refresh in 2 hours, 30 minutes.",
                  "window": "5h",
                  "remaining_fraction": 0.93785,
                  "reset_time": "2026-12-08T13:00:48Z"
                }
              ]
            },
            {
              "name": "Claude and GPT models",
              "buckets": [
                {
                  "id": "3p-weekly",
                  "name": "Weekly Limit Remaining",
                  "window": "weekly",
                  "remaining_fraction": 1,
                  "reset_time": "1970-01-01T00:00:00Z"
                },
                {
                  "id": "3p-5h",
                  "name": "Five Hour Limit Remaining",
                  "window": "5h",
                  "remaining_fraction": 1,
                  "reset_time": "1970-01-01T00:00:00Z"
                }
              ]
            },
            {
              "name": "Gemini 4 Argon",
              "buckets": [
                {
                  "id": "gemini-argon-wtu-weekly",
                  "window": "weekly",
                  "reset_time": "2026-12-14T08:00:00Z"
                },
                {
                  "id": "disabled-bucket",
                  "window": "5h",
                  "remaining_fraction": 0,
                  "disabled": true
                },
                {
                  "id": "count-only",
                  "window": "5h",
                  "remaining_amount": 42
                }
              ]
            }
          ],
          "banked_resets": [
            {
              "reset_id": "ag-reset-1",
              "claimable": true,
              "remaining_count": 2,
              "expire_time": "2026-12-20T00:00:00Z"
            },
            {
              "reset_id": "ag-reset-1",
              "claimable": true,
              "remaining_count": 2,
              "expire_time": "2026-12-20T00:00:00Z"
            }
          ]
        }
      }
    }
    """#.utf8)

    let creditsJSON = Data(#"""
    {"status":"SUCCESS","command":{"name":"credits","data":{"remaining_credits":2414}}}
    """#.utf8)
    let credits = try #require(AntigravityUsageReader.parseCLICredits(data: creditsJSON))
    #expect(credits.contains("2") && credits.contains("414") && credits.contains("AI credits"))

    let now = try #require(ISO8601DateFormatter().date(from: "2026-12-08T10:30:00Z"))
    let usage = try AntigravityUsageReader.parseCLIUsage(
        data: cliJSON,
        now: now,
        planName: "Google AI Ultra",
        footnote: credits
    )

    // 5-hour buckets are ordered before Weekly buckets within each model group.
    #expect(usage.limits.map(\.id) == [
        "antigravity-gemini-5h",
        "antigravity-gemini-weekly",
        "antigravity-3p-5h",
        "antigravity-3p-weekly",
        "antigravity-gemini-argon-wtu-weekly",
    ])
    #expect(usage.limits.map(\.label) == [
        "Gemini · 5-hour",
        "Gemini · Weekly",
        "Claude & GPT · 5-hour",
        "Claude & GPT · Weekly",
        "Gemini 4 Argon · Weekly",
    ])
    #expect(usage.limits.map { Int($0.displayPercent.rounded()) } == [94, 88, 100, 100, 0])
    #expect(usage.limits.map(\.durationMinutes) == [300, 10_080, 300, 10_080, 10_080])
    #expect(usage.limits[0].resetsAt != nil)
    #expect(usage.limits[1].resetsAt != nil)
    // Epoch-zero reset timestamps on untouched 100% buckets must be stripped.
    #expect(usage.limits[2].resetsAt == nil)
    #expect(usage.limits[3].resetsAt == nil)
    // Exhausted bucket with omitted remaining_fraction preserves its reset timestamp.
    #expect(usage.limits[4].resetsAt != nil)
    #expect(usage.planName == "Google AI Ultra")
    #expect(usage.footnote == credits)
    #expect(usage.bankedResets?.availableCount == 2)
    #expect(usage.bankedResets?.credits?.count == 2)
    #expect(usage.bankedResets?.missingDetailCount == 0)
    #expect(usage.sourceDescription == "Live local Antigravity CLI")

    let cliError = Data(#"{"status":"ERROR","command":{"name":"usage"}}"#.utf8)
    #expect(throws: UsageReadError.antigravityNotRunning) {
        try AntigravityUsageReader.parse(data: cliError, now: now)
    }
}

@Test func antigravityParsesLanguageServerQuotaSummaryAndStripsRollingUntouchedResets() throws {
    let now = try #require(ISO8601DateFormatter().date(from: "2026-12-08T10:16:04Z"))
    let rpcJSON = Data(#"""
    {
      "response": {
        "groups": [
          {
            "displayName": "Gemini Models",
            "buckets": [
              {
                "bucketId": "gemini-5h",
                "window": "5h",
                "remainingFraction": 0.85,
                "resetTime": "2026-12-08T13:29:53Z",
                "description": "You have used some of your 5-hour limit."
              },
              {
                "bucketId": "gemini-weekly",
                "window": "weekly",
                "remainingFraction": 0.96,
                "resetTime": "2026-12-15T08:29:53Z",
                "description": "You have used some of your weekly limit."
              }
            ]
          },
          {
            "displayName": "Claude and GPT models",
            "buckets": [
              {
                "bucketId": "3p-5h",
                "window": "5h",
                "remainingFraction": 1,
                "resetTime": "2026-12-08T15:16:05Z"
              },
              {
                "bucketId": "3p-weekly",
                "window": "weekly",
                "remainingFraction": 1,
                "resetTime": "2026-12-15T10:16:05Z"
              }
            ]
          }
        ]
      }
    }
    """#.utf8)

    let usage = try AntigravityUsageReader.parseQuotaSummary(
        data: rpcJSON,
        now: now,
        planName: "Google AI Ultra",
        footnote: "2,414 AI credits available"
    )
    #expect(usage.limits.map(\.label) == [
        "Gemini · 5-hour",
        "Gemini · Weekly",
        "Claude & GPT · 5-hour",
        "Claude & GPT · Weekly",
    ])
    #expect(usage.limits[0].resetsAt != nil)
    #expect(usage.limits[1].resetsAt != nil)
    // Rolling full-window resets on untouched 100% buckets without a description must be omitted.
    #expect(usage.limits[2].resetsAt == nil)
    #expect(usage.limits[3].resetsAt == nil)
    #expect(usage.headlinePercent == 85)
}

@Test func antigravityDiscoversProcessEnvAndDaemonFilesAndStripsAPIKeysForCLI() throws {
    let psOutput = """
      82926 /Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone --override_ide_name antigravity --csrf_token synthetic-csrf-123 --app_data_dir antigravity
      91002 /Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone --app_data_dir antigravity
      99999 /usr/sbin/other_daemon
    """
    let lsofOutput = """
    COMMAND   PID USER   FD   TYPE DEVICE SIZE/OFF NODE NAME
    language_ 82926 user  7u  IPv4 0x01   0t0      TCP 127.0.0.1:63203 (LISTEN)
    language_ 82926 user  8u  IPv4 0x02   0t0      TCP 127.0.0.1:63204 (LISTEN)
    """
    let targets = AntigravityUsageReader.parseTargets(
        psOutput: psOutput,
        envProvider: { pid in
            if pid == "91002" {
                return "91002 /Applications/Antigravity.app/Contents/Resources/bin/language_server ANTIGRAVITY_SERVER_CSRF_TOKEN=env-csrf-456 PATH=/usr/bin"
            }
            return nil
        },
        portsProvider: { pid in
            if pid == "82926" {
                return AntigravityUsageReader.parseListeningPorts(lsofOutput: lsofOutput)
            }
            if pid == "91002" {
                return [59737]
            }
            return []
        }
    )
    #expect(targets.count == 2)
    #expect(targets[0].csrfToken == "synthetic-csrf-123")
    #expect(targets[0].ports == [63203, 63204])
    #expect(targets[1].pid == "91002")
    #expect(targets[1].csrfToken == "env-csrf-456")
    #expect(targets[1].ports == [59737])

    // Daemon discovery files filter out dead/stale PIDs and preserve exact https/http ports.
    let fm = FileManager.default
    let daemonDir = fm.temporaryDirectory.appending(path: "ResetMeterAGDaemon-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: daemonDir) }
    try fm.createDirectory(at: daemonDir, withIntermediateDirectories: true)
    try Data(#"{"pid":43608,"httpsPort":59737,"httpPort":59738,"csrfToken":"daemon-live-tok"}"#.utf8)
        .write(to: daemonDir.appending(path: "hub_59738.json"))
    try Data(#"{"pid":43609,"httpsPort":59739,"httpPort":59740,"csrfToken":"daemon-stale-tok"}"#.utf8)
        .write(to: daemonDir.appending(path: "hub_59740.json"))

    let daemonTargets = AntigravityUsageReader.discoverDaemonTargets(directory: daemonDir) { pid in
        pid == "43608"
    }
    #expect(daemonTargets.count == 1)
    #expect(daemonTargets.first?.pid == "43608")
    #expect(daemonTargets.first?.csrfToken == "daemon-live-tok")
    #expect(daemonTargets.first?.httpsPort == 59737)
    #expect(daemonTargets.first?.httpPort == 59738)
    // Known daemon https/http ports must only probe their declared scheme.
    #expect(daemonTargets.first?.candidateEndpoints.map { "\($0.scheme):\($0.port)" } == [
        "https:59737",
        "http:59738",
    ])

    // CLI executable discovery and API-key stripping.
    let fakeHome = fm.temporaryDirectory.appending(path: "ResetMeterAgyHome-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: fakeHome) }
    let agy = fakeHome.appending(path: ".local/bin/agy")
    try fm.createDirectory(at: agy.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: agy)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agy.path)

    let found = AntigravityUsageReader.findAgyExecutable(home: fakeHome, environment: [:], systemDirectories: [])
    #expect(found?.resolvingSymlinksInPath().path == agy.resolvingSymlinksInPath().path)
    let env = AntigravityUsageReader.cliEnvironment(
        executable: agy,
        inherited: ["PATH": "/usr/bin", "GEMINI_API_KEY": "secret-1", "GOOGLE_API_KEY": "secret-2"]
    )
    #expect(env["GEMINI_API_KEY"] == nil)
    #expect(env["GOOGLE_API_KEY"] == nil)
    #expect(env["PATH"]?.hasPrefix(agy.deletingLastPathComponent().path + ":") == true)
}

@Test func antigravityPipelinePrefersStructuredSummaryEnrichesCLIAndFallsBackToCache() async throws {
    let legacyServer = ProviderUsage(
        provider: .antigravity,
        limits: [UsageLimit(id: "legacy", label: "Gemini", usedPercent: 10, resetsAt: nil, displayMode: .remaining)],
        updatedAt: .now,
        sourceDescription: "Live local Antigravity status",
        planName: "Google AI Ultra",
        footnote: "2,414 AI credits available"
    )
    let cliSummary = ProviderUsage(
        provider: .antigravity,
        limits: [
            UsageLimit(id: "antigravity-gemini-5h", label: "Gemini · 5-hour", usedPercent: 6, resetsAt: nil, durationMinutes: 300, displayMode: .remaining),
            UsageLimit(id: "antigravity-gemini-weekly", label: "Gemini · Weekly", usedPercent: 12, resetsAt: nil, durationMinutes: 10_080, displayMode: .remaining),
        ],
        updatedAt: .now,
        sourceDescription: "Live local Antigravity CLI",
        planName: "Google AI Ultra",
        footnote: "2,414 AI credits available"
    )

    // 1. Legacy language_server without summary merges its live plan + credits into CLI summary.
    let upgraded = try await AntigravityUsageReader.fetchLocalLayers(
        languageServer: { AntigravityUsageReader.LocalServerReading(usage: legacyServer, hasStructuredSummary: false) },
        cli: { plan, footnote in
            #expect(plan == "Google AI Ultra")
            #expect(footnote == "2,414 AI credits available")
            return cliSummary
        },
        offlineCache: { nil }
    )
    #expect(upgraded.limits.count == 2)
    #expect(upgraded.sourceDescription == "Live local Antigravity CLI")

    // 2. Metadata-only language_server reading still forwards live plan + credits to CLI.
    let metadataEnriched = try await AntigravityUsageReader.fetchLocalLayers(
        languageServer: {
            AntigravityUsageReader.LocalServerReading(
                usage: nil,
                hasStructuredSummary: false,
                metadata: AntigravityUsageReader.UserStatusMetadata(
                    planName: "Google AI Ultra",
                    footnote: "2,414 AI credits available"
                )
            )
        },
        cli: { plan, footnote in
            #expect(plan == "Google AI Ultra")
            #expect(footnote == "2,414 AI credits available")
            return cliSummary
        },
        offlineCache: { nil }
    )
    #expect(!metadataEnriched.isStale)
    #expect(metadataEnriched.headlinePercent == 88)

    // 3. When language_server is not running, official CLI serves live usage without cache staleness.
    let cliOnly = try await AntigravityUsageReader.fetchLocalLayers(
        languageServer: { nil },
        cli: { _, _ in cliSummary },
        offlineCache: { nil }
    )
    #expect(!cliOnly.isStale)
    #expect(cliOnly.headlinePercent == 88)

    // 3. Offline cache fallback rolls over expired windows cleanly.
    let cacheDir = FileManager.default.temporaryDirectory.appending(path: "ResetMeterAGCache-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: cacheDir) }

    let pastReset = Date(timeIntervalSince1970: 1_000)
    let futureReset = Date(timeIntervalSince1970: 5_000)
    let saved = ProviderUsage(
        provider: .antigravity,
        limits: [
            UsageLimit(id: "g", label: "Gemini · 5-hour", usedPercent: 80, resetsAt: pastReset, displayMode: .remaining),
            UsageLimit(id: "c", label: "Claude & GPT · Weekly", usedPercent: 40, resetsAt: futureReset, displayMode: .remaining),
        ],
        updatedAt: Date(timeIntervalSince1970: 900),
        sourceDescription: "Live",
        planName: "Google AI Ultra"
    )
    UsageSnapshotCache.save(saved, accountID: "antigravity:default", directory: cacheDir)

    let fallback = try await AntigravityUsageReader.fetchLocalLayers(
        languageServer: { nil },
        cli: { _, _ in nil },
        offlineCache: {
            AntigravityUsageReader.cachedFallback(
                accountID: "antigravity:default",
                now: Date(timeIntervalSince1970: 2_000),
                cacheDirectory: cacheDir
            )
        }
    )
    #expect(fallback.isStale)
    #expect(fallback.limits[0].displayPercent == 100) // Past reset window cleared to 100% remaining.
    #expect(fallback.limits[0].resetsAt == nil)
    #expect(fallback.limits[1].displayPercent == 60)
    #expect(fallback.limits[1].resetsAt == futureReset)
}
