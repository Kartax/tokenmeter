import XCTest
@testable import TokenMeter

/// Refresh scheduling decisions of `AccountStore`: freshness on popover open, per-Account
/// back-off, no duplicate in-flight refresh. Uses a scripted reader and an injected clock.
@MainActor
final class AccountStoreRefreshTests: XCTestCase {
    private var configDirectory: URL!
    private var reader: ScriptedReader!
    private var clock = date("2026-10-18T12:00:00Z")

    override func setUp() async throws {
        configDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AccountStoreRefreshTests-\(UUID())", isDirectory: true)
        reader = ScriptedReader()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: configDirectory)
    }

    private var config: ConfigStore { ConfigStore(url: configDirectory.appendingPathComponent("config.json")) }

    private func makeStore() -> AccountStore {
        AccountStore(config: config, readerFor: { [reader] _ in reader }, now: { [unowned self] in clock })
    }

    private func addAccount(to store: AccountStore, label: String = "Personal") -> Account {
        let account = Account(kind: .ollama, label: label)
        store.add(account)
        return account
    }

    func testPopoverOpenRefreshesOnlyWhenNewestReadingIsOlderThan60Seconds() async {
        let store = makeStore()
        let account = addAccount(to: store)
        await store.refreshAll(.manual)
        XCTAssertEqual(reader.calls, [account.id])

        clock += 60
        await store.refreshAll(.popoverOpened)
        XCTAssertEqual(reader.calls.count, 1, "a 60 s old Reading is fresh enough")

        clock += 1
        await store.refreshAll(.popoverOpened)
        XCTAssertEqual(reader.calls.count, 2)
        XCTAssertEqual(store.readings[account.id]?.takenAt, clock)
    }

    func testRateLimitedAccountIsSkippedByEveryTriggerUntilItsBackOffEnds() async {
        let store = makeStore()
        let limited = addAccount(to: store, label: "Limited")
        let other = addAccount(to: store, label: "Other")
        reader.respond(to: limited.id, with: .failure(.rateLimited(retryAfter: 300)))
        await store.refreshAll(.scheduled)
        XCTAssertEqual(Set(reader.calls), [limited.id, other.id])

        for (offset, trigger) in [(61.0, RefreshTrigger.popoverOpened), (122, .manual), (183, .scheduled)] {
            clock = date("2026-10-18T12:00:00Z") + offset
            await store.refreshAll(trigger)
            XCTAssertEqual(reader.calls.last, other.id, "\(trigger) refreshes the other Account")
            XCTAssertEqual(reader.calls.filter { $0 == limited.id }.count, 1, "\(trigger) skips the backed-off Account")
        }

        clock = date("2026-10-18T12:05:00Z")
        await store.refreshAll(.manual)
        XCTAssertEqual(reader.calls.filter { $0 == limited.id }.count, 2, "back-off ended")
    }

    func testRateLimitWithoutRetryAfterBacksOffForAMinute() async {
        let store = makeStore()
        let account = addAccount(to: store)
        reader.respond(to: account.id, with: .failure(.rateLimited(retryAfter: nil)))
        await store.refreshAll(.manual)

        clock += 59
        await store.refreshAll(.manual)
        XCTAssertEqual(reader.calls.count, 1)

        clock += 1
        await store.refreshAll(.manual)
        XCTAssertEqual(reader.calls.count, 2)
    }

    func testRefreshAlreadyInFlightIsNotDuplicated() async {
        let store = makeStore()
        let account = addAccount(to: store)
        reader.holdReads = true
        let scheduled = Task { await store.refreshAll(.scheduled) }
        while reader.calls.isEmpty { await Task.yield() }

        await store.refreshAll(.manual)
        await store.refresh(account.id)
        XCTAssertEqual(reader.calls, [account.id])
        XCTAssertTrue(store.isRefreshing)

        reader.releaseReads()
        await scheduled.value
        XCTAssertFalse(store.isRefreshing)
        XCTAssertNotNil(store.readings[account.id])
    }

    func testLastReadingsSurviveARelaunchAsStaleUntilRefreshed() async {
        let first = makeStore()
        let account = addAccount(to: first)
        let gone = addAccount(to: first, label: "Removed later")
        await first.refreshAll(.launch)
        let reading = first.readings[account.id]!
        first.remove(gone.id)

        clock += 3600
        let relaunched = makeStore()
        XCTAssertEqual(relaunched.displayState(of: account), .stale(reading, note: "From last session"))
        XCTAssertNil(relaunched.readings[gone.id])
        XCTAssertEqual(relaunched.lastUpdated, reading.takenAt)

        await relaunched.refreshAll(.launch)
        XCTAssertEqual(relaunched.displayState(of: account),
                       .ok(Reading(accountID: account.id, takenAt: clock, quotas: [], credits: [])))
    }

    // MARK: - Menu bar warnings

    private func assertMenuBar(_ store: AccountStore, shows mode: MenuBarStatus.Mode, for accounts: [Account] = [],
                               file: StaticString = #filePath, line: UInt = #line) {
        let status = store.menuBarStatus
        XCTAssertEqual(status.mode, mode, file: file, line: line)
        XCTAssertEqual(status.accounts.map(\.id), accounts.map(\.id), file: file, line: line)
    }

    private func usage(_ account: Account, percent: Double, main: Bool = true, resetsAt: Date? = nil) -> Reading {
        Reading(accountID: account.id, takenAt: clock, quotas: [
            Quota(window: Window(identity: .session, title: "Session", isMain: main, resetsAt: resetsAt),
                  percentUsed: percent)
        ], credits: [])
    }

    func testMenuBarUsesVisibleConfirmedExhaustionRatherThanRoundedUsageOrNotificationSettings() async {
        let store = makeStore()
        let account = addAccount(to: store)
        store.setNotificationsEnabled(false)
        store.setNotificationThreshold(.off, for: account.id)

        reader.respond(to: account.id, with: .success(usage(account, percent: 99.9)))
        await store.refresh(account.id)
        assertMenuBar(store, shows: .normal)

        reader.respond(to: account.id, with: .success(usage(account, percent: 100, main: false)))
        await store.refresh(account.id)
        assertMenuBar(store, shows: .normal)

        store.setShowAllWindows(true, for: account.id)
        assertMenuBar(store, shows: .limitReached, for: [account])
        store.setShowAllWindows(false, for: account.id)
        assertMenuBar(store, shows: .normal)
    }

    func testMenuBarKeepsLoginWarningAndHintThroughTransientFailuresThenRevealsLimit() async throws {
        let store = makeStore()
        let metered = Account(kind: .ollama, label: "Metered")
        store.add(metered, firstReading: usage(metered, percent: 100))
        let personal = addAccount(to: store, label: "Personal")
        let team = addAccount(to: store, label: "Team")
        assertMenuBar(store, shows: .limitReached, for: [metered])

        reader.respond(to: personal.id, with: .failure(.loginExpired(hint: "Check API key")))
        await store.refresh(personal.id)
        try store.signOut(team.id, hint: "Sign in again")
        assertMenuBar(store, shows: .loginNeedsAttention, for: [personal, team])

        reader.respond(to: personal.id, with: .failure(.unavailable("Timed out")))
        await store.refresh(personal.id)
        reader.respond(to: personal.id, with: .failure(.rateLimited(retryAfter: 30)))
        await store.refresh(personal.id)
        assertMenuBar(store, shows: .loginNeedsAttention, for: [personal, team])
        XCTAssertEqual(store.displayState(of: personal), .loginExpired(hint: "Check API key"))

        store.remove(team.id)
        assertMenuBar(store, shows: .loginNeedsAttention, for: [personal])
        clock += 30
        reader.respond(to: personal.id, with: .success(usage(personal, percent: 5)))
        await store.refresh(personal.id)
        assertMenuBar(store, shows: .limitReached, for: [metered])
        store.remove(metered.id)
        assertMenuBar(store, shows: .normal)
    }

    func testMenuBarRetainsConfirmedLimitsThroughTransientFailureAndExpiresAtResetOrRenewal() async {
        let store = makeStore()
        let timed = addAccount(to: store, label: "Timed quota")
        let credit = addAccount(to: store, label: "Credit")
        let untimed = addAccount(to: store, label: "No reset date")
        let reset = clock + 10
        let renewal = clock + 20
        reader.respond(to: timed.id, with: .success(usage(timed, percent: 105, resetsAt: reset)))
        let optional = CreditBalance(id: "optional", title: "Optional top-up", remaining: 0, allowance: 10,
                                     currency: "USD", renewsAt: nil, isMain: true)
        let blocking = CreditBalance(id: "blocking", title: "Spendable", remaining: 0, allowance: 10,
                                     currency: "USD", renewsAt: renewal, isMain: false, blocksUsage: true)
        reader.respond(to: credit.id, with: .success(Reading(accountID: credit.id, takenAt: clock,
                                                              quotas: [], credits: [optional, blocking])))
        reader.respond(to: untimed.id, with: .success(usage(untimed, percent: 100)))
        await store.refreshAll(.manual)
        assertMenuBar(store, shows: .limitReached, for: [timed, untimed])
        store.setShowAllWindows(true, for: credit.id)
        assertMenuBar(store, shows: .limitReached, for: [timed, credit, untimed])

        reader.respond(to: timed.id, with: .failure(.unavailable("Timed out")))
        await store.refresh(timed.id)
        clock = reset - 1
        assertMenuBar(store, shows: .limitReached, for: [timed, credit, untimed])
        XCTAssertEqual(store.menuBarStatus.expirationDelay, 1)
        clock = reset
        assertMenuBar(store, shows: .limitReached, for: [credit, untimed])
        XCTAssertEqual(store.menuBarStatus.nextExpiration, renewal)
        clock = renewal
        assertMenuBar(store, shows: .limitReached, for: [untimed])
        XCTAssertNil(store.menuBarStatus.nextExpiration)

        reader.respond(to: untimed.id, with: .success(usage(untimed, percent: 0)))
        await store.refresh(untimed.id)
        assertMenuBar(store, shows: .normal)
    }

    func testMenuBarDoesNotWarnFromRestoredReadingEvenIfLaunchRefreshFails() async {
        let first = makeStore()
        let account = Account(kind: .ollama, label: "Cached")
        first.add(account, firstReading: usage(account, percent: 100))
        let signedOut = addAccount(to: first, label: "Signed out")
        reader.respond(to: signedOut.id, with: .failure(.loginExpired(hint: "Sign in again")))
        await first.refresh(signedOut.id)
        assertMenuBar(first, shows: .loginNeedsAttention, for: [signedOut])

        let relaunched = makeStore()
        assertMenuBar(relaunched, shows: .normal)
        reader.respond(to: account.id, with: .failure(.unavailable("Server returned 500")))
        reader.respond(to: signedOut.id, with: .failure(.rateLimited(retryAfter: 30)))
        await relaunched.refreshAll(.launch)
        assertMenuBar(relaunched, shows: .normal)

        reader.respond(to: account.id, with: .success(usage(account, percent: 100)))
        await relaunched.refresh(account.id)
        assertMenuBar(relaunched, shows: .limitReached, for: [account])
    }

    // MARK: - Notifications

    /// Runs `body` while collecting the notifications `AccountStore` posts on `record`.
    private func collecting(_ body: () async -> Void) async -> [OutgoingNotification] {
        let box = NotificationBox()
        let observer = NotificationCenter.default.addObserver(
            forName: .tokenMeterNotification, object: nil, queue: nil) { note in
            if let sent = note.object as? [OutgoingNotification] { box.append(sent) }
        }
        await body()
        NotificationCenter.default.removeObserver(observer)
        return box.sent
    }

    func testACrossingNotifiesOnceAndLaterPollsInThePeriodStaySilent() async {
        let store = makeStore()
        let account = addAccount(to: store, label: "Crossing")
        store.setNotificationThreshold(.p90, for: account.id)
        store.setNotificationsEnabled(true)
        let resetsAt = clock + 5 * 3600

        // First fetch below the threshold: nothing.
        var sent = await collecting {
            reader.respond(to: account.id, with: .success(Reading(
                accountID: account.id, takenAt: clock,
                quotas: [Quota(window: Window(identity: .session, title: "Session", isMain: true,
                               resetsAt: resetsAt), percentUsed: 80)], credits: [])))
            await store.refreshAll(.manual)
        }
        XCTAssertTrue(sent.isEmpty, "80% is below the 90% threshold")

        // A crossing notifies exactly once.
        clock += 120
        sent = await collecting {
            reader.respond(to: account.id, with: .success(Reading(
                accountID: account.id, takenAt: clock,
                quotas: [Quota(window: Window(identity: .session, title: "Session", isMain: true,
                               resetsAt: resetsAt), percentUsed: 93)], credits: [])))
            await store.refreshAll(.manual)
        }
        XCTAssertEqual(sent.count, 1)

        // Later polls in the same reset period produce none.
        clock += 120
        sent = await collecting {
            reader.respond(to: account.id, with: .success(Reading(
                accountID: account.id, takenAt: clock,
                quotas: [Quota(window: Window(identity: .session, title: "Session", isMain: true,
                               resetsAt: resetsAt), percentUsed: 96)], credits: [])))
            await store.refreshAll(.manual)
        }
        XCTAssertTrue(sent.isEmpty, "no repeat within the reset period")

        // After the Window reset a new crossing notifies again.
        clock += 6 * 3600
        sent = await collecting {
            reader.respond(to: account.id, with: .success(Reading(
                accountID: account.id, takenAt: clock,
                quotas: [Quota(window: Window(identity: .session, title: "Session", isMain: true,
                               resetsAt: clock + 5 * 3600), percentUsed: 94)], credits: [])))
            await store.refreshAll(.manual)
        }
        XCTAssertEqual(sent.count, 1, "a new reset period notifies again")
    }
}

/// Thread-safe value box for NotificationCenter callbacks off the main actor.
final class NotificationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [OutgoingNotification] = []
    var sent: [OutgoingNotification] { lock.withLock { value } }
    func append(_ items: [OutgoingNotification]) { lock.withLock { value += items } }
}

/// Answers each read with the scripted result for the Account (default: a Reading taken
/// `now`) and records which Accounts were read. A gate can hold reads in flight.
final class ScriptedReader: AccountReader, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [UUID] = []
    private var _results: [UUID: Result<Reading, ReadingFailure>] = [:]
    private var _holdReads = false
    private var held: [CheckedContinuation<Void, Never>] = []

    var calls: [UUID] { lock.withLock { _calls } }

    /// While true, reads stay in flight until `releaseReads()`.
    var holdReads: Bool {
        get { lock.withLock { _holdReads } }
        set { lock.withLock { _holdReads = newValue } }
    }

    func releaseReads() {
        let waiting = lock.withLock {
            _holdReads = false
            defer { held = [] }
            return held
        }
        waiting.forEach { $0.resume() }
    }

    func respond(to id: UUID, with result: Result<Reading, ReadingFailure>) {
        lock.withLock { _results[id] = result }
    }

    func read(_ account: Account, session: URLSession, now: Date) async -> Result<Reading, ReadingFailure> {
        await withCheckedContinuation { continuation in
            let hold = lock.withLock {
                _calls.append(account.id)
                if _holdReads { held.append(continuation) }
                return _holdReads
            }
            if !hold { continuation.resume() }
        }
        return lock.withLock {
            _results[account.id]
                ?? .success(Reading(accountID: account.id, takenAt: now, quotas: [], credits: []))
        }
    }

    func deleteSecrets(for account: Account) throws {}
}
