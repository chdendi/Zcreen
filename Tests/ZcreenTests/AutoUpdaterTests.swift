import AppKit
import Combine
import XCTest
@testable import Zcreen

final class AutoUpdaterTests: XCTestCase {
    func testWakeChecksOnlyWhenDueAndCanCheckAgainTheNextDay() throws {
        let suite = "Zcreen.UpdateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        var date = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let day: TimeInterval = 24 * 3600
        defaults.set(date.timeIntervalSince1970 - day + 60, forKey: "lastUpdateCheck")
        let updater = AutoUpdater(defaults: defaults, session: session, now: { date })

        postWake()
        XCTAssertFalse(updater.isChecking)

        date = date.addingTimeInterval(60)
        waitForCheck(updater) {
            self.postWake()
            self.postWake()
        }
        XCTAssertEqual(defaults.double(forKey: "lastUpdateCheck"), date.timeIntervalSince1970)
        XCTAssertTrue(updater.updateAvailable)
        postWake()
        XCTAssertFalse(updater.isChecking)

        date = date.addingTimeInterval(day)
        waitForCheck(updater) { self.postWake() }
        XCTAssertEqual(defaults.double(forKey: "lastUpdateCheck"), date.timeIntervalSince1970)
    }

    func testManualCheckWorksEvenAfterRecentAutomaticCheck() throws {
        let suite = "Zcreen.UpdateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let date = Date()
        defaults.set(date.timeIntervalSince1970 - 60, forKey: "lastUpdateCheck")
        let updater = AutoUpdater(autoCheckOnLaunch: false, defaults: defaults, session: session, now: { date })

        waitForCheck(updater) { updater.checkForUpdates() }
        XCTAssertEqual(defaults.double(forKey: "lastUpdateCheck"), date.timeIntervalSince1970)
        XCTAssertEqual(updater.latestVersion, "99.0.0")
    }

    private func postWake() {
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
    }

    private func waitForCheck(_ updater: AutoUpdater, start: () -> Void) {
        let done = expectation(description: "Update check completed")
        let subscription = updater.$isChecking.dropFirst().filter { !$0 }.sink { _ in done.fulfill() }
        start()
        XCTAssertTrue(updater.isChecking)
        wait(for: [done], timeout: 2)
        withExtendedLifetime(subscription) {}
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReleaseResponse.self]
        return URLSession(configuration: configuration)
    }
}

private final class ReleaseResponse: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let body = """
        {"tag_name":"v99.0.0","html_url":"https://example.com/release","assets":[]}
        """
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class OfflineResponse: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

extension AutoUpdaterTests {
    func testClockRollbackCannotBypassBackoffAndWakeRetriesBeforeTomorrow() throws {
        let suite = "Zcreen.UpdateTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineResponse.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var date = Date()
        var elapsed = 0.0
        defaults.set(date.timeIntervalSince1970 + 600, forKey: "lastUpdateCheck")
        let updater = AutoUpdater(defaults: defaults, session: session, now: { date }, elapsed: { elapsed })
        waitForCheck(updater) { self.postWake() }
        XCTAssertNotNil(updater.errorMessage)
        XCTAssertNil(defaults.object(forKey: "lastUpdateCheck"))

        for delay in [60, 120, 240, 480, 960, 1920, 3600, 3600] {
            date = date.addingTimeInterval(-600)
            elapsed += Double(delay - 1)
            postWake()
            XCTAssertFalse(updater.isChecking)
            elapsed += 1
            waitForCheck(updater) { self.postWake() }
        }
        waitForCheck(updater) { updater.checkForUpdates() }
    }

    func testUpdateBadgeSurvivesRestartAndClearsAfterInstallation() throws {
        let suite = "Zcreen.UpdateTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let date = Date()
        let initial = AutoUpdater(autoCheckOnLaunch: false, defaults: defaults, session: session,
                                  now: { date }, currentVersion: "1.2.5")
        waitForCheck(initial) { initial.checkForUpdates() }
        let restarted = AutoUpdater(defaults: defaults, session: session,
                                    now: { date.addingTimeInterval(3600) }, currentVersion: "1.2.5")
        postWake()
        XCTAssertFalse(restarted.isChecking)
        XCTAssertTrue(restarted.updateAvailable)
        XCTAssertEqual(restarted.releaseURL?.absoluteString, "https://example.com/release")
        let installed = AutoUpdater(autoCheckOnLaunch: false, defaults: defaults, session: session,
                                    currentVersion: "99.0.0")
        XCTAssertFalse(installed.updateAvailable)
        XCTAssertNil(defaults.object(forKey: "pendingStableUpdate"))
        waitForCheck(installed) { installed.checkForUpdates() }
        XCTAssertTrue(installed.upToDate)
    }

    func testOnlyThreeNumericComponentsAreStableVersions() throws {
        for value in ["1.3.0-beta", "1.x.6", "1.2", "1..2", "1.2.3.", "+1.2.3", "1.2.03", "1.2.3\n",
                      "1.2.3.4", "1.2.9999999999999999999999"] {
            XCTAssertNil(ReleaseVersion(value), value)
        }
        XCTAssertGreaterThan(try XCTUnwrap(ReleaseVersion("1.10.0")), try XCTUnwrap(ReleaseVersion("1.9.9")))
    }
}
