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
