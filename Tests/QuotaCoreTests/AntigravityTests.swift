import Foundation
import Testing
@testable import QuotaCore

// All fixtures below are made-up data.

private let now = Dates.parseISO("2030-03-15T12:00:00Z")!

@Suite struct AntigravityParsingTests {
    let status = """
    {"userStatus":{"name":"Test User","email":"test@example.com",
      "planStatus":{"planInfo":{"planName":"Demo","monthlyPromptCredits":"500"},"availablePromptCredits":125},
      "cascadeModelConfigData":{"clientModelConfigs":[
        {"label":"Model B","modelOrAlias":{"model":"MODEL_B"},
         "quotaInfo":{"remainingFraction":0.25,"resetTime":"2030-03-15T14:00:00Z"}},
        {"label":"Model A","modelOrAlias":{"model":"MODEL_A"},
         "quotaInfo":{"remainingFraction":1,"resetTime":"2030-03-15T17:00:00.123456Z"}},
        {"label":"Model C","modelOrAlias":{"model":"MODEL_C"},"quotaInfo":{"resetTime":"2030-03-15T13:00:00Z"}},
        {"label":"No quota","modelOrAlias":{"model":"MODEL_D"}}]}}}
    """

    @Test func perModelMetersWithoutSummary() throws {
        let snap = try AntigravityProvider.parse(status: Data(status.utf8), summary: nil, now: now)
        #expect(snap.meters.map(\.label) == ["Model A", "Model B", "Model C", "Prompt credits"])
        #expect(snap.meters.map(\.percent) == [0, 75, 100, 75])
        #expect(snap.meters[0].resetsAt != nil)
        #expect(snap.meters[3].caption == "125 of 500 left")
        #expect(snap.breakdowns.first?.rows.map(\.value) == [100, 25, 0])
        #expect(snap.notes == ["Demo plan"])
    }

    @Test func neverSurfacesAccountIdentifiers() throws {
        let snap = try AntigravityProvider.parse(status: Data(status.utf8), summary: nil, now: now)
        let text = (snap.notes + snap.meters.map(\.label) + snap.meters.compactMap(\.caption)).joined(separator: " ")
        #expect(!text.contains("example.com"))
        #expect(!text.contains("Test User"))
    }

    @Test func pooledSummaryReplacesModelMeters() throws {
        let summary = """
        {"response":{"groups":[
          {"displayName":"Gemini models","buckets":[
            {"bucketId":"gemini-5h","window":"5h","remainingFraction":0.4,"resetTime":"2030-03-15T15:00:00Z"},
            {"bucketId":"gemini-weekly","window":"weekly","remainingFraction":0.9,"resetTime":"2030-03-20T00:00:00Z"}]},
          {"displayName":"Other models","buckets":[
            {"bucketId":"3p-5h","window":"5h","resetTime":"2030-03-15T15:00:00Z"},
            {"bucketId":"off","window":"weekly","disabled":true,"remainingFraction":0.1}]}]}}
        """
        let snap = try AntigravityProvider.parse(status: Data(status.utf8), summary: Data(summary.utf8), now: now)
        #expect(snap.meters.map(\.id) == ["antigravity.pool.gemini-5h", "antigravity.pool.gemini-weekly",
                                          "antigravity.pool.3p-5h", "antigravity.prompt-credits"])
        #expect(snap.meters.map(\.label).prefix(3) == ["Gemini models · 5 hours", "Gemini models · Weekly", "Other models · 5 hours"])
        #expect(snap.meters.map(\.percent).prefix(3) == [60, 10, 100])
        #expect(snap.breakdowns.first?.title == "Remaining by model")
    }

    @Test func rejectsUnexpectedShapes() {
        #expect(throws: ProviderError.self) {
            try AntigravityProvider.parse(status: Data("{}".utf8), summary: nil, now: now)
        }
        #expect(throws: ProviderError.self) {
            try AntigravityProvider.parse(status: Data(#"{"userStatus":{}}"#.utf8), summary: nil, now: now)
        }
    }
}

@Suite struct AntigravityDiscoveryTests {
    @Test func findsLanguageServerAndToken() {
        let ps = """
          101 /Applications/Antigravity.app/Contents/MacOS/Electron
          202 /Applications/Antigravity.app/Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm --enable_lsp --csrf_token 0000aaaa-bb11-cc22-dd33-eeeeffff0000 --extension_server_port 50001
          303 /usr/local/bin/other_server --csrf_token not-antigravity
          404 /opt/tools/agy --hub --csrf_token=1234-abcd
          505 /Applications/Antigravity.app/x/language_server --csrf_token bad$token
        """
        let found = AntigravityProvider.candidates(psOutput: ps)
        #expect(found.map(\.pid) == [202, 404])
        #expect(found.map(\.token) == ["0000aaaa-bb11-cc22-dd33-eeeeffff0000", "1234-abcd"])
    }

    @Test func parsesOnlyThatProcessesLoopbackPorts() {
        let lsof = """
        COMMAND     PID USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
        language_   202 demo   12u  IPv4 0x0000000000000001      0t0  TCP 127.0.0.1:53412 (LISTEN)
        language_   202 demo   13u  IPv4 0x0000000000000002      0t0  TCP 127.0.0.1:53410 (LISTEN)
        language_   202 demo   14u  IPv6 0x0000000000000003      0t0  TCP [::1]:53410 (LISTEN)
        language_   202 demo   15u  IPv4 0x0000000000000004      0t0  TCP 192.168.1.5:53999 (LISTEN)
        other       999 demo   16u  IPv4 0x0000000000000005      0t0  TCP 127.0.0.1:60000 (LISTEN)
        """
        #expect(AntigravityProvider.listeningPorts(lsofOutput: lsof, pid: 202) == [53410, 53412])
    }

    @Test func notRunningIsANotConfiguredError() async {
        let provider = AntigravityProvider(discover: { [] })
        let context = FetchContext(secrets: EmptySecrets(), history: nil, now: now)
        await #expect(throws: ProviderError.self) { try await provider.fetch(context) }
    }
}

@Suite struct LoopbackClientTests {
    @Test func urlsAlwaysTargetLoopback() throws {
        let url = try LoopbackClient.url(port: 53412, path: "/svc/Method")
        #expect(url.absoluteString == "https://127.0.0.1:53412/svc/Method")
    }

    @Test func refusesBadPortsAndPaths() {
        #expect(throws: ProviderError.self) { try LoopbackClient.url(port: 0, path: "/x") }
        #expect(throws: ProviderError.self) { try LoopbackClient.url(port: 70_000, path: "/x") }
        // A path without a leading slash could otherwise change the authority.
        #expect(throws: ProviderError.self) { try LoopbackClient.url(port: 80, path: "@example.com/x") }
    }

    @Test func refusesLineBreaksInHeaders() async {
        await #expect(throws: ProviderError.self) {
            try await LoopbackClient().postJSON(port: 9, path: "/x", body: Data(), headers: ["X": "a\r\nB: c"])
        }
    }
}
