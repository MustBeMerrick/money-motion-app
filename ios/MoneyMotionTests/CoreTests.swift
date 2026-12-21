import Foundation
import Testing
@testable import MoneyMotion

struct CoreTests {
    /// Marc's sheet on 2026-08-16, as in lib/core/core.test.ts.
    @Test func reproducesTheSheetsPiggyColumns() async throws {
        struct Input: Encodable, Sendable { var date: String; var buckets: [PiggyBucket] }
        let core = try BudgetCore()
        let buckets = [
            bucket("ring", "SPREAD", start: "2026-06-23", principal: 189_000, rate: -1_400, target: 0, total: 319_000),
            // no target: nil is left out of the JSON, which must not become NaN
            bucket("clothes", "SAVE", start: "2026-03-21", principal: -14_000, rate: -100, target: nil, total: nil),
        ]
        let out: [BucketStatus] = try await core.call("buckets", Input(date: "2026-08-16", buckets: buckets))
        #expect(out[0].valueCents == 113_400)
        #expect(out[0].daysLeft == 81)
        #expect(out[0].completionDate == "2026-11-05")
        #expect(out[1].valueCents == -28_800)
        #expect(out[1].daysLeft == nil)
    }

    @Test func reportsMathErrorsInsteadOfBlankNumbers() async throws {
        let core = try BudgetCore()
        await #expect(throws: BudgetCore.Failure.self) {
            let _: Int = try await core.call("nope", ["a": 1])
        }
        let cents: Int? = try await core.call("amountCents", ["text": "12.50+"])
        #expect(cents == nil)
    }

    @Test func formatsMoneyLikeTheWebsite() {
        #expect(dollars(-217_703) == "-$2,177.03")
        #expect(dollars(7_300) == "$73.00")
        #expect(dollars(5, signed: true) == "+$0.05")
        #expect(dollars(0, signed: true) == "$0.00")
    }

    @Test func todayIsTheLocalCalendarDate() throws {
        // 2027-01-01 05:00 UTC is still New Year's Eve in Los Angeles
        let instant = Date(timeIntervalSince1970: 1_798_779_600)
        #expect(LocalDate.today(instant, in: try #require(TimeZone(identifier: "America/Los_Angeles"))) == "2026-12-31")
        #expect(LocalDate.today(instant, in: .gmt) == "2027-01-01")
        #expect(LocalDate.short("2027-01-04", today: "2026-12-20") == "Jan 4, 2027")
        #expect(LocalDate.numeric("2026-12-05") == "12/5")
    }

    @Test func tidiesServerAddresses() throws {
        #expect(try SyncAPI.serverURL(from: " example.com/ ").absoluteString == "https://example.com")
        #expect(try SyncAPI.serverURL(from: "http://localhost:3000/login").absoluteString == "http://localhost:3000")
        #expect(throws: SyncError.badAddress) { try SyncAPI.serverURL(from: "ftp://example.com") }
        #expect(throws: SyncError.badAddress) { try SyncAPI.serverURL(from: "") }
    }
}

func bucket(_ id: String, _ kind: String, start: String, principal: Int, rate: Int, target: Int?, total: Int?) -> PiggyBucket {
    PiggyBucket(
        id: id, name: id, kind: kind, startedOn: start, startDate: start, principalCents: principal,
        ratePerDayCents: rate, targetCents: target, totalCents: total, archived: false, createdAt: stamp, updatedAt: stamp
    )
}

let stamp = "2026-12-20T10:00:00.000Z"
