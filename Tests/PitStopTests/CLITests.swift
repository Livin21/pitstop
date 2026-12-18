import XCTest
@testable import PitStop

final class CLITests: XCTestCase {
    func testParse() {
        XCTAssertNil(CLI.parse(["pitstop"]))
        XCTAssertNil(CLI.parse(["pitstop", "--check"]))
        XCTAssertNil(CLI.parse(["pitstop", "--preview"]))
        XCTAssertEqual(CLI.parse(["pitstop", "--check", "--json"]), .checkJSON)
        XCTAssertEqual(CLI.parse(["pitstop", "--json", "--check"]), .checkJSON)
        XCTAssertEqual(CLI.parse(["pitstop", "--switch", "a@b.com"]), .switchTo("a@b.com"))
        XCTAssertEqual(CLI.parse(["pitstop", "--switch", "soonest-reset"]), .switchTo("soonest-reset"))
        guard case .usageError = CLI.parse(["pitstop", "--switch"]) else { return XCTFail() }
        guard case .usageError = CLI.parse(["pitstop", "--switch", "--check"]) else { return XCTFail() }
        guard case .usageError = CLI.parse(["pitstop", "--json"]) else { return XCTFail() }
    }

    private func acct(_ email: String, active: Bool = false, five: Double? = 10, week: Double? = 20,
                      reset: TimeInterval? = 86400, error: String? = nil) -> CLI.Candidate {
        CLI.Candidate(email: email, isActive: active, fiveHourUsed: five, weeklyUsed: week,
                      weeklyResetsAt: reset.map { Date(timeIntervalSince1970: 1_000_000 + $0) },
                      error: error)
    }

    func testSoonestResetSkipsAccountsAtLimit() {
        // "a" resets first but is at its weekly limit; "c" is at its 5-hour limit.
        let pick = CLI.chooseSoonestReset([
            acct("a@x.com", week: 100, reset: 100),
            acct("c@x.com", five: 100, reset: 200),
            acct("b@x.com", reset: 5000),
        ])
        XCTAssertEqual(pick?.email, "b@x.com")
    }

    func testSoonestResetPicksEarliestWeeklyReset() {
        let pick = CLI.chooseSoonestReset([acct("late@x.com", reset: 9000), acct("early@x.com", reset: 3000)])
        XCTAssertEqual(pick?.email, "early@x.com")
    }

    func testSoonestResetTiePrefersActiveThenEmail() {
        XCTAssertEqual(CLI.chooseSoonestReset([acct("a@x.com"), acct("b@x.com", active: true)])?.email, "b@x.com")
        XCTAssertEqual(CLI.chooseSoonestReset([acct("b@x.com"), acct("a@x.com")])?.email, "a@x.com")
    }

    func testSoonestResetIgnoresErrorsAndUnknownResets() {
        XCTAssertNil(CLI.chooseSoonestReset([acct("e@x.com", error: "boom"), acct("n@x.com", reset: nil)]))
        XCTAssertNil(CLI.chooseSoonestReset([]))
        // No 5-hour limit (nil) still qualifies.
        XCTAssertEqual(CLI.chooseSoonestReset([acct("u@x.com", five: nil)])?.email, "u@x.com")
    }
}
