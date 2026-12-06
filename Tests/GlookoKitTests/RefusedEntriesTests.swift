import XCTest
@testable import GlookoKit

final class RefusedEntriesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let due = ["bolus-1", "bolus-2", "basal-1", "bolus-3"]

    private func batch(_ held: RefusedEntries, limit: Int = 100, at date: Date) -> [String] {
        held.nextBatch(due, limit: limit, now: date, id: { $0 }, kind: { $0.prefix(5) })
    }

    func testABatchIsOneKindAndRefusedEntriesGoBehindTheRest() {
        var held = RefusedEntries()
        XCTAssertEqual(batch(held, at: now), ["bolus-1", "bolus-2", "bolus-3"])
        XCTAssertEqual(batch(held, limit: 2, at: now), ["bolus-1", "bolus-2"])
        held.hold("bolus-1", now: now); held.hold("bolus-2", now: now)
        XCTAssertEqual(batch(held, at: now), ["basal-1"])
        // Ready again an hour later, but still behind everything not yet refused.
        let later = now.addingTimeInterval(RefusedEntries.wait)
        XCTAssertEqual(batch(held, at: later), ["basal-1"])
        held.hold("basal-1", now: later); held.hold("bolus-3", now: later)
        XCTAssertEqual(batch(held, at: later), ["bolus-1", "bolus-2"])
    }

    func testAShortFirstWaitBecomesTheFullWaitIfRefusedAgain() {
        var held = RefusedEntries()
        held.hold("bolus-1", first: 30, now: now)
        XCTAssertTrue(held.isReady("bolus-1", now: now.addingTimeInterval(30)))
        held.hold("bolus-1", first: 30, now: now.addingTimeInterval(30))
        XCTAssertFalse(held.isReady("bolus-1", now: now.addingTimeInterval(60)))
        XCTAssertTrue(held.isReady("bolus-1", now: now.addingTimeInterval(30 + RefusedEntries.wait)))
    }

    func testSendNowReadiesRefusedEntriesAndReleaseForgetsOne() {
        var held = RefusedEntries()
        due.forEach { held.hold($0, now: now) }
        XCTAssertEqual(batch(held, at: now), [])
        XCTAssertEqual(held.wait(for: due, now: now), RefusedEntries.wait)
        held.retryNow()
        XCTAssertNil(held.wait(for: due, now: now))
        XCTAssertEqual(batch(held, at: now), ["bolus-1", "bolus-2", "bolus-3"])
        held.release("basal-1")
        XCTAssertEqual(batch(held, at: now), ["basal-1"])
    }
}

final class AppHostTests: XCTestCase {
    private func client(_ handler: @escaping (URLRequest) -> Int) -> GlookoClient {
        AppHostProtocol.configure(handler)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [AppHostProtocol.self]
        return GlookoClient(region: .init(signInHosts: ["data.glooko.test"], dataHost: "data.glooko.test", appHost: "app.glooko.test"),
                            sessionCookie: "invented=1", configuration: config)
    }

    func testEveryRegionHasItsAppHost() {
        XCTAssertEqual(GlookoRegion.allCases.map(\.servers.appHost),
                       ["us.patient-api.glooko.com", "ca.patient-api.glooko.com", "eu.patient-api.glooko.com", "de-fr.patient-api.glooko.com"])
    }

    func testOnlyAServerErrorIsTriedOnTheAppHostAndOnlySuccessReplacesTheAnswer() async throws {
        for (data, app, expected, hosts) in [(204, 204, 204, ["data"]), (422, 204, 422, ["data"]), (421, 204, 421, ["data"]),
                                             (500, 204, 204, ["data", "app"]), (500, 421, 500, ["data", "app"]),
                                             (503, 500, 503, ["data", "app"])] {
            let c = client { $0.url?.host == "data.glooko.test" ? data : app }
            let result = try await c.put(resource: "insulins", records: [["guid": "a"]])
            XCTAssertEqual(result.status, expected)
            XCTAssertEqual(AppHostProtocol.hosts, hosts.map { "\($0).glooko.test" })
        }
    }
}

private final class AppHostProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var handler: ((URLRequest) -> Int)?
    private static var asked: [String] = []
    static var hosts: [String] { lock.lock(); defer { lock.unlock() }; return asked }
    static func configure(_ next: @escaping (URLRequest) -> Int) { lock.lock(); defer { lock.unlock() }; handler = next; asked = [] }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let handler = Self.handler!; Self.asked.append(request.url?.host ?? ""); Self.lock.unlock()
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: handler(request), httpVersion: nil, headerFields: [:])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class HeldGUIDsTests: XCTestCase {
    /// A write made after the full read must be seen however much later the check comes, so every follow-up read
    /// starts from before the full read.
    func testEveryFollowUpReadStartsBeforeTheFullRead() async throws {
        HeldProtocol.reset()
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [HeldProtocol.self]
        let client = GlookoClient(region: .init(signInHosts: ["data.glooko.test"], dataHost: "data.glooko.test"),
                                  sessionCookie: "invented=1", configuration: config)
        var known: GlookoClient.HeldGUIDs?
        let started = Date()
        let first = await client.holds("insulins", guid: "later", known: &known)
        try await Task.sleep(nanoseconds: 20_000_000)
        HeldProtocol.store("later")
        let second = await client.holds("insulins", guid: "LATER", known: &known)
        XCTAssertEqual(first, false)
        XCTAssertEqual(second, true)
        let cursors = HeldProtocol.cursors
        XCTAssertEqual(cursors.count, 3)
        XCTAssertEqual(cursors[1], cursors[2])
        let parser = ISO8601DateFormatter(); parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        XCTAssertLessThan(try XCTUnwrap(parser.date(from: cursors[1])), started)
    }
}

private final class HeldProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var stored: [String] = []
    private static var asked: [String] = []
    static var cursors: [String] { lock.lock(); defer { lock.unlock() }; return asked }
    static func reset() { lock.lock(); defer { lock.unlock() }; stored = []; asked = [] }
    static func store(_ guid: String) { lock.lock(); defer { lock.unlock() }; stored.append(guid) }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let since = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "lastUpdatedAt" }?.value
        Self.lock.lock(); Self.asked.append(since ?? ""); let rows = Self.stored.map { ["guid": $0] }; Self.lock.unlock()
        let body = try! JSONSerialization.data(withJSONObject: ["insulins": rows, "lastPage": true, "lastUpdatedAt": "x", "lastGuid": "y"])
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
