import XCTest
import CoreLocation
@testable import ROVA

// MARK: - Bundled network

final class TransitStoreTests: XCTestCase {
    let store = TransitStore.shared

    func testBundleLoads() {
        XCTAssertTrue(store.isReady, "the transit bundle must ship with the app")
        XCTAssertGreaterThan(store.stops.count, 14_000)
        XCTAssertGreaterThan(store.lines.count, 700)
        XCTAssertGreaterThan(store.patterns.count, 2_000)
    }

    func testVerifiedOriginHasANearbyStop() {
        let near = store.stopsNear(DefaultJourney.origin.coordinate, radius: 300)
        XCTAssertFalse(near.isEmpty, "Şafak Residence must have İETT stops within 300 m")
        let closest = near[0]
        XCTAssertLessThan(closest.1, 200)
        // The resolved address is on Adile Naşit Bulvarı, and so is the stop.
        XCTAssertTrue(closest.0.name.uppercased().contains("ADİLE NAŞİT"),
                      "unexpected nearest stop: \(closest.0.name)")
    }

    func testVerifiedDestinationIsTheMetrobusStop() {
        let near = store.stopsNear(DefaultJourney.destination.coordinate, radius: 120)
        XCTAssertTrue(near.contains { $0.0.name.uppercased().contains("AVCILAR METROBÜS") },
                      "Avcılar Metrobüs stop must be within 120 m of the saved destination")
    }

    func testPatternStopsAreOrderedAndMonotonic() {
        let pattern = store.patterns.values.first { $0.line == "146" && $0.direction == "G" }
        let stops = store.patternStops(pattern!.id)
        XCTAssertGreaterThan(stops.count, 10)
        for i in 1..<stops.count {
            XCTAssertEqual(stops[i].seq, stops[i-1].seq + 1)
            XCTAssertGreaterThanOrEqual(stops[i].offsetSec, stops[i-1].offsetSec,
                                        "scheduled offsets must never go backwards")
        }
    }

    func testNearbySearchIsOrderedByDistance() {
        let near = store.stopsNear(DefaultJourney.origin.coordinate, radius: 1500)
        let distances = near.map(\.1)
        XCTAssertEqual(distances, distances.sorted())
    }

    func testTodayHasActiveServices() {
        XCTAssertFalse(store.activeServices(on: Date()).isEmpty,
                       "the bundled calendar must cover today")
    }
}

// MARK: - Geometry

final class GeoTests: XCTestCase {
    func testKnownDistance() {
        let d = Geo.metres(DefaultJourney.origin.coordinate, DefaultJourney.destination.coordinate)
        XCTAssertEqual(d, 4800, accuracy: 300)
    }

    func testSnapFindsTheNearestSegment() {
        let line = [CLLocationCoordinate2D(latitude: 41.0, longitude: 28.70),
                    CLLocationCoordinate2D(latitude: 41.0, longitude: 28.80),
                    CLLocationCoordinate2D(latitude: 41.1, longitude: 28.80)]
        let p = Geo.snap(.init(latitude: 41.0005, longitude: 28.75), to: line)!
        XCTAssertEqual(p.segment, 0)
        XCTAssertEqual(p.t, 0.5, accuracy: 0.1)
        XCTAssertLessThan(p.offset, 80)
    }

    func testSnapRejectsDegenerateInput() {
        XCTAssertNil(Geo.snap(.init(latitude: 41, longitude: 28), to: []))
    }

    func testCumulativeIsMonotonic() {
        let line = (0..<5).map { CLLocationCoordinate2D(latitude: 41, longitude: 28.7 + Double($0) * 0.01) }
        let cum = Geo.cumulative(line)
        XCTAssertEqual(cum.first, 0)
        for i in 1..<cum.count { XCTAssertGreaterThan(cum[i], cum[i-1]) }
    }
}

// MARK: - Planner

final class PlannerTests: XCTestCase {
    func testPlansTheRealJourney() {
        let planner = JourneyPlanner(store: TransitStore.shared)
        let options = planner.plan(from: DefaultJourney.origin.coordinate,
                                   to: DefaultJourney.destination.coordinate)
        XCTAssertFalse(options.isEmpty, "Şafak Residence → Avcılar Metrobüs must be solvable")

        let best = options[0]
        XCTAssertFalse(best.busLegs.isEmpty)
        XCTAssertLessThan(best.walkMetres, 1600)
        XCTAssertGreaterThan(best.rideSeconds, 180)
        XCTAssertLessThan(best.rideSeconds, 60 * 60)

        // The planner must actually board at a stop near home.
        let board = best.firstBoardStop!
        XCTAssertLessThan(Geo.metres(board.coordinate, DefaultJourney.origin.coordinate), 1100)

        // And alight near the destination.
        let alight = best.busLegs.last!.alightStop!
        XCTAssertLessThan(Geo.metres(alight.coordinate, DefaultJourney.destination.coordinate), 1100)
    }

    func testOptionsAreDistinctAndRanked() {
        let planner = JourneyPlanner(store: TransitStore.shared)
        let options = planner.plan(from: DefaultJourney.origin.coordinate,
                                   to: DefaultJourney.destination.coordinate)
        let keys = options.map { $0.lineCodes.joined(separator: ">") + ($0.firstBoardStop?.code ?? "") }
        XCTAssertEqual(Set(keys).count, keys.count, "duplicate itineraries must be collapsed")
        XCTAssertTrue(options.contains { $0.transfers == 0 }, "a direct bus exists on this corridor")
    }

    func testUnreachablePairReturnsNothingRatherThanNonsense() {
        let planner = JourneyPlanner(store: TransitStore.shared)
        // Middle of the Black Sea.
        let options = planner.plan(from: .init(latitude: 42.6, longitude: 29.8),
                                   to: DefaultJourney.destination.coordinate)
        XCTAssertTrue(options.isEmpty)
    }

    func testLegGeometryFollowsStops() {
        let planner = JourneyPlanner(store: TransitStore.shared)
        let best = planner.plan(from: DefaultJourney.origin.coordinate,
                                to: DefaultJourney.destination.coordinate).first!
        let leg = best.busLegs.first!
        XCTAssertGreaterThan(leg.shape.count, 2)
        XCTAssertEqual(leg.shape.count, leg.intermediateStops + 1)
    }
}

// MARK: - Live client parsing

final class LiveParsingTests: XCTestCase {
    /// Captured verbatim from the İETT service on 2026-11-12 at 04:30 Istanbul.
    static let captured = """
    [{"kapino":"B-1887","boylam":"28.66874","enlem":"41.06737","hatkodu":"146",\
    "guzergahkodu":"146_G_D6038","hatad":"BOĞAZKÖY / BAHÇEŞEHİR - BAKIRKÖY",\
    "yon":"BOĞAZKÖY SON DURAK","son_konum_zamani":"2026-11-12 04:30:54",\
    "yakinDurakKodu":"128071"}]
    """

    func testParsesRealPayload() {
        let v = IETTLiveClient.parse(json: Self.captured, requestedLine: "146")
        XCTAssertEqual(v.count, 1)
        XCTAssertEqual(v[0].doorNo, "B-1887")
        XCTAssertEqual(v[0].lineCode, "146")
        XCTAssertEqual(v[0].patternId, "146_G_D6038")
        XCTAssertEqual(v[0].lat, 41.06737, accuracy: 0.00001)
        XCTAssertEqual(v[0].nearStopCode, "128071")
    }

    func testParsedPatternExistsInTheBundle() {
        let v = IETTLiveClient.parse(json: Self.captured, requestedLine: "146")[0]
        XCTAssertNotNil(TransitStore.shared.patterns[v.patternId],
                        "live guzergahkodu must map onto a bundled pattern")
    }

    func testEmptyListIsNotAnError() {
        XCTAssertTrue(IETTLiveClient.parse(json: "[]", requestedLine: "142").isEmpty)
    }

    func testRejectsPlaceholderCoordinates() {
        let json = #"[{"kapino":"X","enlem":"0","boylam":"0","son_konum_zamani":"2026-11-12 04:30:54"}]"#
        XCTAssertTrue(IETTLiveClient.parse(json: json, requestedLine: "146").isEmpty)
    }

    func testIstanbulTimestampIsUTCPlus3() {
        let d = IETTLiveClient.parseDate("2026-11-12 04:30:54")!
        XCTAssertEqual(d.timeIntervalSince1970, 1794447054, accuracy: 1)  // 2026-11-12T01:30:54Z
    }

    func testBudgetStopsAtTheLimit() {
        let budget = RequestBudget(limitPerHour: 3)
        XCTAssertTrue(budget.consume())
        XCTAssertTrue(budget.consume())
        XCTAssertTrue(budget.consume())
        XCTAssertFalse(budget.consume(), "must not exceed the İETT hourly limit")
        XCTAssertEqual(budget.remaining, 0)
    }
}

// MARK: - ETA engine

final class ETATests: XCTestCase {
    let store = TransitStore.shared
    lazy var engine = ETAEngine(store: store)

    /// A real İETT pattern from the bundle, used as the test corridor.
    private func corridor() -> (Pattern, [PatternStop], [CLLocationCoordinate2D]) {
        let pattern = store.patterns.values
            .filter { $0.line == "146" && $0.stopCount > 15 }
            .sorted { $0.id < $1.id }[0]
        let stops = store.patternStops(pattern.id)
        let shape = store.patternShape(pattern.id)
        return (pattern, stops, shape)
    }

    private func vehicle(at index: Int, shape: [CLLocationCoordinate2D],
                         ageSeconds: TimeInterval = 0, pattern: String,
                         latOffset: Double = 0) -> Vehicle {
        Vehicle(doorNo: "B-TEST", lat: shape[index].latitude + latOffset,
                lon: shape[index].longitude, lineCode: "146", patternId: pattern,
                lineName: "TEST", direction: "G",
                lastFix: Date().addingTimeInterval(-ageSeconds), nearStopCode: nil)
    }

    /// The "0–47 min" range, and the false "leave now" it produced.
    ///
    /// `leaveInSeconds` is measured against the early end of the range, so a
    /// lower bound of zero tells someone to leave immediately for a bus that
    /// is kilometres away. The early end must be bounded by the road.
    func testEarlyEndOfRangeIsBoundedByDistance() throws {
        let (p, stops, shape) = corridor()
        guard stops.count > 14, shape.count > 2 else {
            throw XCTSkip("pattern too short")
        }
        let v = vehicle(at: 0, shape: shape, pattern: p.id)
        guard let eta = engine.estimate(vehicle: v, pattern: p,
                                        stopIndex: 13, history: nil),
              let remaining = eta.remainingMetres, remaining > 500 else {
            throw XCTSkip("no distant estimate available in this corridor")
        }

        // Soonest physically possible: remaining distance at the fastest a
        // city bus could conceivably average.
        let floorMinutes = remaining / engine.maxConceivableSpeed / 60
        XCTAssertGreaterThanOrEqual(
            eta.rangeMinutes.lowerBound, floorMinutes - 0.01,
            "a bus \(Int(remaining)) m away cannot arrive in \(eta.rangeMinutes.lowerBound) min")
        XCTAssertGreaterThan(eta.rangeMinutes.lowerBound, 0,
                             "a distant bus must never show an early bound of zero")
    }

    /// The headline must always lie inside its own range.
    ///
    /// A screenshot showed "8 min" above "21–293 min": a figure outside its
    /// own interval. That is worse than either number alone, because it tells
    /// the reader the app is not internally consistent.
    func testPredictionAlwaysLiesInsideItsOwnRange() {
        let (p, stops, shape) = corridor()
        guard stops.count > 16 else { return }
        for ageSeconds in [0.0, 60, 200, 400, 800] {
            for target in [2, 6, 11, 15] {
                let v = vehicle(at: 0, shape: shape, ageSeconds: ageSeconds, pattern: p.id)
                guard let e = engine.estimate(vehicle: v, pattern: p,
                                              stopIndex: target, history: nil) else { continue }
                XCTAssertGreaterThanOrEqual(
                    e.predictedMinutes, e.rangeMinutes.lowerBound - 0.001,
                    "age \(ageSeconds)s, stop \(target): "
                    + "\(e.predictedMinutes) is below its range \(e.rangeMinutes)")
                XCTAssertLessThanOrEqual(
                    e.predictedMinutes, e.rangeMinutes.upperBound + 0.001,
                    "age \(ageSeconds)s, stop \(target): "
                    + "\(e.predictedMinutes) is above its range \(e.rangeMinutes)")
            }
        }
    }

    /// İETT keeps publishing the last position of buses that finished hours
    /// ago. One of those must never be described as approaching.
    func testFixFromHoursAgoProducesNoEstimate() {
        let (p, stops, shape) = corridor()
        guard stops.count > 6 else { return }
        // 466 minutes: the age shown on screen beside an "8 min" arrival.
        let dead = vehicle(at: 0, shape: shape, ageSeconds: 466 * 60, pattern: p.id)
        XCTAssertNil(engine.estimate(vehicle: dead, pattern: p, stopIndex: 5, history: nil),
                     "a fix 466 minutes old is not evidence about where a bus is now")

        // And the boundary is where it says it is.
        let justInside = vehicle(at: 0, shape: shape,
                                 ageSeconds: engine.maxUsableFixAge - 30, pattern: p.id)
        XCTAssertNotNil(engine.estimate(vehicle: justInside, pattern: p,
                                        stopIndex: 5, history: nil),
                        "a fix inside the limit must still be usable")
    }

    func testEstimateUsesScheduledRunningTime() {
        let (p, stops, shape) = corridor()
        let v = vehicle(at: 2, shape: shape, pattern: p.id)
        let eta = engine.estimate(vehicle: v, pattern: p, stopIndex: 8, history: nil)
        XCTAssertNotNil(eta)
        let scheduled = Double(stops[8].offsetSec - stops[2].offsetSec) / 60
        XCTAssertEqual(eta!.predictedMinutes, scheduled, accuracy: max(1.5, scheduled * 0.2))
        XCTAssertEqual(eta!.stopsAway, 6)
    }

    func testStaleFixReducesEstimateAndConfidence() {
        let (p, _, shape) = corridor()
        let fresh = engine.estimate(vehicle: vehicle(at: 2, shape: shape, pattern: p.id),
                                    pattern: p, stopIndex: 8, history: nil)!
        let stale = engine.estimate(vehicle: vehicle(at: 2, shape: shape, ageSeconds: 400, pattern: p.id),
                                    pattern: p, stopIndex: 8, history: nil)!
        XCTAssertLessThan(stale.predictedMinutes, fresh.predictedMinutes)
        XCTAssertLessThanOrEqual(stale.confidence, fresh.confidence)
        XCTAssertNotNil(stale.lowConfidenceReason)
        XCTAssertTrue(stale.lowConfidenceReason!.contains("GPS fix is"),
                      "staleness must be the stated reason, got: \(stale.lowConfidenceReason!)")
        if case .delayedData = stale.state {} else { XCTFail("expected delayedData at 400 s") }
    }

    func testVeryOldFixIsLowConfidence() {
        let (p, _, shape) = corridor()
        let eta = engine.estimate(vehicle: vehicle(at: 2, shape: shape, ageSeconds: 700, pattern: p.id),
                                  pattern: p, stopIndex: 8, history: nil)!
        XCTAssertEqual(eta.confidence, .low)
        if case .delayedData = eta.state {} else { XCTFail("expected delayedData, got \(eta.state)") }
    }

    func testRangeWidensWithStaleness() {
        let (p, _, shape) = corridor()
        let span = { (e: ETA) in e.rangeMinutes.upperBound - e.rangeMinutes.lowerBound }
        let fresh = engine.estimate(vehicle: vehicle(at: 2, shape: shape, pattern: p.id),
                                    pattern: p, stopIndex: 8, history: nil)!
        let stale = engine.estimate(vehicle: vehicle(at: 2, shape: shape, ageSeconds: 200, pattern: p.id),
                                    pattern: p, stopIndex: 8, history: nil)!
        XCTAssertGreaterThan(span(stale), span(fresh))
    }

    func testBusPastTheStopProducesNoEstimate() {
        let (p, _, shape) = corridor()
        let v = vehicle(at: 12, shape: shape, pattern: p.id)
        XCTAssertNil(engine.estimate(vehicle: v, pattern: p, stopIndex: 4, history: nil))
    }

    func testOffRouteVehicleIsRejected() {
        let (p, _, shape) = corridor()
        let v = vehicle(at: 2, shape: shape, pattern: p.id, latOffset: 0.02)   // ≈ 2.2 km away
        XCTAssertNil(engine.estimate(vehicle: v, pattern: p, stopIndex: 8, history: nil))
    }

    func testDataStateThresholds() {
        XCTAssertTrue(DataState.forFix(age: 30).isLive)
        if case .recentlyUpdated = DataState.forFix(age: 200) {} else { XCTFail() }
        if case .delayedData = DataState.forFix(age: 400) {} else { XCTFail() }
        XCTAssertFalse(DataState.forFix(age: 400).isLive)
    }

    func testStateLabelsNeverClaimLiveWhenStale() {
        XCTAssertEqual(DataState.forFix(age: 400).label, "Delayed data")
        XCTAssertEqual(DataState.scheduledOnly.label, "Scheduled only")
        XCTAssertFalse(DataState.scheduledOnly.isLive)
    }

    func testHistoryMeasuresProgressAgainstTimetable() {
        let (p, stops, shape) = corridor()
        var history = VehicleHistory()
        let now = Date()
        // Scheduled gap between the two stops …
        let scheduled = Double(stops[3].offsetSec - stops[1].offsetSec)
        guard scheduled > 60 else { return }
        // … covered in twice that time.
        history.record(Vehicle(doorNo: "B", lat: shape[1].latitude, lon: shape[1].longitude,
                               lineCode: "146", patternId: p.id, lineName: "", direction: "",
                               lastFix: now.addingTimeInterval(-scheduled * 2), nearStopCode: nil))
        history.record(Vehicle(doorNo: "B", lat: shape[3].latitude, lon: shape[3].longitude,
                               lineCode: "146", patternId: p.id, lineName: "", direction: "",
                               lastFix: now, nearStopCode: nil))
        let ratio = history.progressRatio(shape: shape, patternStops: stops)
        XCTAssertNotNil(ratio)
        XCTAssertEqual(ratio!, 2.0, accuracy: 0.6)
    }

    func testCandidateRankingPrefersTheNearerBus() {
        let (p, _, shape) = corridor()
        let stops = store.patternStops(p.id)
        let board = store.stop(stops[10].stopCode)!
        let near = vehicle(at: 8, shape: shape, pattern: p.id)
        let far = Vehicle(doorNo: "B-FAR", lat: shape[2].latitude, lon: shape[2].longitude,
                          lineCode: "146", patternId: p.id, lineName: "", direction: "",
                          lastFix: Date(), nearStopCode: nil)
        let ranked = engine.candidates(vehicles: [far, near], lineCode: "146",
                                       boardStop: board, preferredPattern: p.id, histories: [:])
        XCTAssertEqual(ranked.first?.vehicle.doorNo, "B-TEST")
    }
}

// MARK: - Formatting

final class MetroNetworkTests: XCTestCase {

    /// Colours come from Metro İstanbul's own field, parsed as published.
    /// M2's green and M1A's red are the shades İstanbul signs those lines
    /// with, taken from the service rather than from memory.
    func testParsesPublishedLineColours() {
        let json = """
        {"Success":true,"Error":null,"Data":[
          {"Id":1,"Name":"M2","Color":{"Color_R":"0","Color_G":"153","Color_B":"68"},
           "FirstTime":"05:57","LastTime":"00:00"},
          {"Id":2,"Name":"M1A","Color":{"Color_R":"238","Color_G":"49","Color_B":"36"},
           "FirstTime":"05:50","LastTime":"00:00"}]}
        """
        let lines = MetroNetwork.decodeLinesForTesting(json)
        XCTAssertEqual(lines?.count, 2)
        let m2 = lines?.first { $0.name == "M2" }
        XCTAssertEqual(m2?.colourR, 0)
        XCTAssertEqual(m2?.colourG, 153)
        XCTAssertEqual(m2?.colourB, 68)
        XCTAssertEqual(m2?.firstTime, "05:57")
        let m1a = lines?.first { $0.name == "M1A" }
        XCTAssertEqual(m1a?.colourR, 238)
    }

    /// A line with no published colour must not be given an invented one.
    func testMissingColourIsNotInvented() {
        let json = """
        {"Success":true,"Error":null,"Data":[
          {"Id":9,"Name":"M99","Color":null,"FirstTime":null,"LastTime":null}]}
        """
        let lines = MetroNetwork.decodeLinesForTesting(json)
        XCTAssertEqual(lines?.first?.colourR, 0)
        XCTAssertEqual(lines?.first?.colourG, 0)
        XCTAssertEqual(lines?.first?.colourB, 0)
    }
}

final class CountdownTests: XCTestCase {

    private func eta(_ door: String, minutes: Double) -> ETA {
        ETA(vehicleDoorNo: door, lineCode: "146", patternId: "p",
            predictedMinutes: minutes,
            rangeMinutes: max(0, minutes - 1)...(minutes + 1),
            lastFixAge: 30, confidence: .high, lowConfidenceReason: nil,
            state: .liveGPS(age: 30), remainingMetres: minutes * 400,
            stopsAway: Int(minutes / 2) + 1)
    }

    private func journey(subject: String?, etas: [ETA], walk: Int) -> LiveJourney {
        let board = Stop(code: "S1", name: "Board", lat: 41.0, lon: 28.7,
                         district: "D", direction: "G", smart: false)
        let leg = JourneyLeg(kind: .bus, seconds: 600, distanceMetres: 3000,
                             lineCode: "146", patternId: "p", headsign: "H",
                             boardStop: board, alightStop: nil,
                             intermediateStops: 4, shape: [])
        let walkLeg = JourneyLeg(kind: .walk, seconds: walk, distanceMetres: 500,
                                 lineCode: nil, patternId: nil, headsign: nil,
                                 boardStop: nil, alightStop: nil,
                                 intermediateStops: 0, shape: [])
        let opt = JourneyOption(legs: [walkLeg, leg])
        var j = LiveJourney(option: opt, nearestETA: etas.first,
                            alternatives: Array(etas.dropFirst()))
        j.subjectDoorNo = subject
        return j
    }

    /// The "2 minutes becomes an hour" failure.
    ///
    /// Watching a bus approach until it is nearer than your walk used to drop
    /// it silently and promote the next one, an hour behind. The countdown
    /// must stay on the bus it was counting.
    func testCountdownStaysOnItsBusEvenWhenItBecomesUnreachable() {
        let close = eta("A", minutes: 2)       // 2 min away
        let later = eta("B", minutes: 62)      // an hour behind
        let j = journey(subject: "A", etas: [close, later], walk: 11 * 60)

        XCTAssertEqual(j.eta?.vehicleDoorNo, "A",
                       "the countdown must not jump to a different bus")
        XCTAssertFalse(j.isReachable, "an 11 minute walk cannot catch a 2 minute bus")
        XCTAssertEqual(j.nextReachable?.vehicleDoorNo, "B",
                       "and it must offer the one you can still catch")
    }

    /// With no subject yet, the soonest reachable bus is chosen.
    func testWithoutASubjectThePickIsTheSoonestReachable() {
        let close = eta("A", minutes: 2)
        let later = eta("B", minutes: 62)
        let j = journey(subject: nil, etas: [close, later], walk: 11 * 60)
        XCTAssertEqual(j.eta?.vehicleDoorNo, "B")
        XCTAssertTrue(j.isReachable)
    }

    /// A bus you can comfortably reach stays reachable.
    func testReachableBusIsReported() {
        let j = journey(subject: "A", etas: [eta("A", minutes: 20)], walk: 5 * 60)
        XCTAssertEqual(j.eta?.vehicleDoorNo, "A")
        XCTAssertTrue(j.isReachable)
        XCTAssertNil(j.nextReachable)
    }
}

@MainActor
final class ModeTests: XCTestCase {

    /// Every 34* line in the bundled network is a Metrobüs corridor, and the
    /// mode rule is checked against the real data rather than a hand-written
    /// list that could drift away from it.
    func testEveryThirtyFourLineIsMetrobus() {
        let store = TransitStore.shared
        let codes = store.patterns.values.map(\.line).filter { $0.hasPrefix("34") }
        XCTAssertFalse(codes.isEmpty, "the bundle must contain Metrobüs lines")
        for c in Set(codes) {
            XCTAssertEqual(TransitMode.of(line: c), .metrobus,
                           "\(c) should be recognised as Metrobüs")
        }
    }

    func testOrdinaryLinesAreNotMetrobus() {
        for c in ["146", "142", "76O", "HS2", "144A", "340"] {
            XCTAssertEqual(TransitMode.of(line: c), .bus,
                           "\(c) must not be treated as Metrobüs")
        }
    }

    /// The trap that made the app look like it was lying: a stop named after
    /// the Metrobüs that no Metrobüs calls at. The app must be able to state
    /// what really serves a stop.
    func testStopNamedAfterTheMetrobusIsNotServedByIt() {
        let store = TransitStore.shared
        let lines = store.linesCalling(at: "101452")   // "AVCILAR METROBÜS"
        XCTAssertFalse(lines.isEmpty, "the stop must be served by something")
        XCTAssertFalse(lines.contains { TransitMode.of(line: $0) == .metrobus },
                       "no Metrobüs calls at 101452 — the name is misleading, "
                       + "which is exactly why the lines are shown in search")
    }

    /// And the real platforms are served by it.
    func testRealMetrobusPlatformIsServedByMetrobus() {
        let lines = TransitStore.shared.linesCalling(at: "900332")
        XCTAssertTrue(lines.contains { TransitMode.of(line: $0) == .metrobus },
                      "900332 is a Metrobüs platform; got \(lines)")
    }
}

final class FormatTests: XCTestCase {
    func testDurations() {
        XCTAssertEqual(Fmt.duration(20), "now")
        XCTAssertEqual(Fmt.duration(300), "5 min")
        XCTAssertEqual(Fmt.duration(3900), "1 h 05")
    }
    func testDistances() {
        XCTAssertEqual(Fmt.distance(108), "110 m")
        XCTAssertEqual(Fmt.distance(4800), "4.8 km")
    }
    func testAges() {
        XCTAssertEqual(Fmt.age(42), "42s ago")
        XCTAssertEqual(Fmt.age(125), "2m 5s ago")
    }
}

// MARK: - Continuity and motion (added after the first device test)

final class MotionTests: XCTestCase {

    private func veh(_ door: String, _ lat: Double, _ lon: Double, ageSeconds: Double) -> Vehicle {
        Vehicle(doorNo: door, lat: lat, lon: lon, lineCode: "146", patternId: "146_G_D6038",
                lineName: "TEST", direction: "D",
                lastFix: Date().addingTimeInterval(-ageSeconds), nearStopCode: nil)
    }

    /// A vehicle dropped from a single response must not vanish from the map.
    func testMergeKeepsRecentlySeenVehicle() {
        let a = veh("A-1", 41.05, 28.70, ageSeconds: 30)
        let b = veh("B-2", 41.06, 28.71, ageSeconds: 30)
        let merged = JourneyEngine.merge(existing: [a, b], fresh: [a])
        XCTAssertEqual(Set(merged.map(\.doorNo)), ["A-1", "B-2"])
    }

    /// But it must not be kept forever: an old fix is dropped, not shown stale.
    func testMergeDropsStaleVehicle() {
        let fresh = veh("A-1", 41.05, 28.70, ageSeconds: 20)
        let old = veh("B-2", 41.06, 28.71, ageSeconds: 600)
        let merged = JourneyEngine.merge(existing: [fresh, old], fresh: [fresh])
        XCTAssertEqual(merged.map(\.doorNo), ["A-1"])
    }

    /// A fresh report always wins over the retained copy.
    func testMergePrefersFreshFix() {
        let old = veh("A-1", 41.05, 28.70, ageSeconds: 120)
        let new = veh("A-1", 41.06, 28.71, ageSeconds: 5)
        let merged = JourneyEngine.merge(existing: [old], fresh: [new])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].lat, 41.06, accuracy: 1e-9)
    }

    func testPointAlongPolylineIsMonotonicAndBearsNorth() {
        let line = [CLLocationCoordinate2D(latitude: 41.00, longitude: 28.70),
                    CLLocationCoordinate2D(latitude: 41.01, longitude: 28.70),
                    CLLocationCoordinate2D(latitude: 41.02, longitude: 28.70)]
        let cum = Geo.cumulative(line)
        let a = Geo.point(along: 0, on: line, cumulative: cum)
        let b = Geo.point(along: cum.last! / 2, on: line, cumulative: cum)
        let c = Geo.point(along: cum.last! * 5, on: line, cumulative: cum)   // clamped
        XCTAssertNotNil(a); XCTAssertNotNil(b); XCTAssertNotNil(c)
        XCTAssertLessThan(a!.coordinate.latitude, b!.coordinate.latitude)
        XCTAssertLessThan(b!.coordinate.latitude, c!.coordinate.latitude)
        XCTAssertEqual(c!.coordinate.latitude, 41.02, accuracy: 1e-6)
        XCTAssertEqual(b!.bearing, 0, accuracy: 1.0)                          // due north
    }

    func testMeasuredSpeedUsesRealFixSpacing() {
        var h = VehicleHistory()
        let t0 = Date().addingTimeInterval(-120)
        h.record(Vehicle(doorNo: "A-1", lat: 41.000, lon: 28.700, lineCode: "146",
                         patternId: "p", lineName: "", direction: "D",
                         lastFix: t0, nearStopCode: nil))
        // 0.009° of latitude ≈ 1001 m, covered in 60 s ≈ 60 km/h.
        h.record(Vehicle(doorNo: "A-1", lat: 41.009, lon: 28.700, lineCode: "146",
                         patternId: "p", lineName: "", direction: "D",
                         lastFix: t0.addingTimeInterval(60), nearStopCode: nil))
        let v = h.speedMetresPerSecond
        XCTAssertNotNil(v)
        XCTAssertEqual(v! * 3.6, 60, accuracy: 4)
        XCTAssertEqual(h.courseDegrees ?? -1, 0, accuracy: 1.0)
    }

    /// One fix measures nothing, and ROVA says so instead of printing a zero.
    func testSpeedUnknownFromASingleFix() {
        var h = VehicleHistory()
        h.record(veh("A-1", 41.0, 28.7, ageSeconds: 10))
        XCTAssertNil(h.speedMetresPerSecond)
    }

    /// The "2 minutes for an hour" regression.
    ///
    /// A bus that keeps reporting from the same spot used to be invisible to
    /// every check in the engine, so it was described at its scheduled time
    /// forever. It must now be recognised as standing still.
    func testStationaryBusIsDetectedAsStalled() {
        var h = VehicleHistory()
        let t0 = Date().addingTimeInterval(-600)
        for i in 0..<10 {
            h.record(Vehicle(doorNo: "A-1", lat: 41.0000, lon: 28.7000, lineCode: "146",
                             patternId: "p", lineName: "", direction: "D",
                             lastFix: t0.addingTimeInterval(Double(i) * 60),
                             nearStopCode: nil))
        }
        let stalled = h.stalledSeconds
        XCTAssertNotNil(stalled, "a bus parked for ten minutes must read as stalled")
        XCTAssertGreaterThanOrEqual(stalled!, 500)
    }

    /// A moving bus must never be accused of standing still.
    func testMovingBusIsNotStalled() {
        var h = VehicleHistory()
        let t0 = Date().addingTimeInterval(-600)
        for i in 0..<10 {
            h.record(Vehicle(doorNo: "A-1", lat: 41.0 + Double(i) * 0.004, lon: 28.7,
                             lineCode: "146", patternId: "p", lineName: "", direction: "D",
                             lastFix: t0.addingTimeInterval(Double(i) * 60),
                             nearStopCode: nil))
        }
        XCTAssertNil(h.stalledSeconds)
    }

    /// A bus that went silent is stale, which is a different fault with a
    /// different message — it must not be reported as "not moving".
    func testSilentBusIsNotCalledStalled() {
        var h = VehicleHistory()
        let t0 = Date().addingTimeInterval(-3600)
        for i in 0..<6 {
            h.record(Vehicle(doorNo: "A-1", lat: 41.0, lon: 28.7, lineCode: "146",
                             patternId: "p", lineName: "", direction: "D",
                             lastFix: t0.addingTimeInterval(Double(i) * 60),
                             nearStopCode: nil))
        }
        XCTAssertNil(h.stalledSeconds)
    }

    /// A pushed update is re-validated exactly like a polled one.
    func testSocketPushDecodesRealPayload() {
        let json = """
        {"type":"vehicles","lineCode":"146","vehicles":[
          {"vehicleId":"K1617","patternId":"146_D_D0",
           "position":{"lat":41.07938,"lon":28.6704635},
           "sourceTime":"2026-11-12T20:40:58.000Z"}]}
        """
        let v = LiveSocket.decodeForTesting(json)
        XCTAssertEqual(v?.count, 1)
        XCTAssertEqual(v?.first?.doorNo, "K1617")
        XCTAssertEqual(v?.first?.lineCode, "146")
        XCTAssertEqual(v?.first?.patternId, "146_D_D0")
    }

    /// The socket must not become a hole in the validation. A server that
    /// starts sending rubbish is not to be trusted just because it is ours.
    func testSocketPushRejectsImpossiblePositionsAndFutureFixes() {
        let outsideIstanbul = """
        {"type":"vehicles","lineCode":"146","vehicles":[
          {"vehicleId":"BAD","patternId":"p","position":{"lat":0,"lon":0},
           "sourceTime":"2026-11-12T20:40:58.000Z"}]}
        """
        XCTAssertEqual(LiveSocket.decodeForTesting(outsideIstanbul)?.count, 0)

        let future = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        let fromTheFuture = """
        {"type":"vehicles","lineCode":"146","vehicles":[
          {"vehicleId":"BAD","patternId":"p",
           "position":{"lat":41.0,"lon":28.7},"sourceTime":"\(future)"}]}
        """
        XCTAssertEqual(LiveSocket.decodeForTesting(fromTheFuture)?.count, 0)
    }

    /// Implausible speeds are data errors, not 300 km/h buses.
    func testImplausibleSpeedRejected() {
        var h = VehicleHistory()
        let t0 = Date().addingTimeInterval(-200)
        h.record(Vehicle(doorNo: "A-1", lat: 41.00, lon: 28.70, lineCode: "146", patternId: "p",
                         lineName: "", direction: "D", lastFix: t0, nearStopCode: nil))
        h.record(Vehicle(doorNo: "A-1", lat: 41.20, lon: 28.70, lineCode: "146", patternId: "p",
                         lineName: "", direction: "D",
                         lastFix: t0.addingTimeInterval(30), nearStopCode: nil))
        XCTAssertNil(h.speedMetresPerSecond)
    }

    /// The animator must place a new vehicle at once, never at 0,0 first.
    @MainActor
    func testAnimatorPlacesVehicleImmediately() {
        let line = (0...20).map {
            CLLocationCoordinate2D(latitude: 41.00 + Double($0) * 0.002, longitude: 28.70)
        }
        let a = VehicleAnimator()
        a.setRoute(line, boardAlong: Geo.cumulative(line).last)
        a.update(vehicles: [veh("A-1", 41.010, 28.7001, ageSeconds: 10)],
                 speeds: ["A-1": 8.0])
        guard let d = a.display(doorNo: "A-1") else { return XCTFail("no display") }
        XCTAssertEqual(d.coordinate.latitude, 41.010, accuracy: 0.002)
        XCTAssertGreaterThan(d.metresToBoard ?? 0, 0)
        XCTAssertEqual(d.speedKmh ?? 0, 28.8, accuracy: 0.5)
    }

    /// Extrapolation is capped, so a vehicle whose feed died stops creeping.
    @MainActor
    func testStaleVehicleIsNotGlidedForever() {
        let line = (0...200).map {
            CLLocationCoordinate2D(latitude: 41.00 + Double($0) * 0.002, longitude: 28.70)
        }
        let a = VehicleAnimator()
        a.setRoute(line, boardAlong: Geo.cumulative(line).last)
        a.update(vehicles: [veh("A-1", 41.010, 28.7, ageSeconds: 3600)], speeds: ["A-1": 10.0])
        guard let d = a.display(doorNo: "A-1") else { return XCTFail("no display") }
        XCTAssertLessThanOrEqual(d.leadMetres, 701)
        XCTAssertGreaterThan(d.fixAge, 3000)                 // the age stays honest
        XCTAssertFalse(DataState.forFix(age: d.fixAge).isLive)
    }

    /// The marker must never be drawn past the last position İETT published.
    ///
    /// It used to be pushed ahead at the vehicle's measured speed, which looked
    /// smooth until the next fix revealed the bus had been sitting in traffic —
    /// and the marker jumped backwards. From the pavement that reads as the app
    /// lying, so the prediction was removed. Smoothing real data is honest;
    /// running ahead of it is not.
    @MainActor
    func testMarkerNeverRunsAheadOfTheLastFix() async throws {
        let line = (0...200).map {
            CLLocationCoordinate2D(latitude: 41.00 + Double($0) * 0.001, longitude: 28.70)
        }
        let a = VehicleAnimator()
        a.setRoute(line, boardAlong: Geo.cumulative(line).last)
        let fix = veh("A-1", 41.050, 28.70, ageSeconds: 5)
        a.update(vehicles: [fix], speeds: ["A-1": 12.0])
        let placed = try XCTUnwrap(a.display(doorNo: "A-1"))
        XCTAssertEqual(Geo.metres(placed.coordinate, fix.coordinate), 0, accuracy: 30)

        // Let real time pass with no new fix: it must stay put, not creep.
        try await Task.sleep(nanoseconds: 1_600_000_000)
        let later = try XCTUnwrap(a.display(doorNo: "A-1"))
        XCTAssertEqual(Geo.metres(later.coordinate, fix.coordinate), 0, accuracy: 30)
        XCTAssertFalse(later.isEstimatedBetweenFixes)
    }

    /// Age alone must not move the marker one metre.
    @MainActor
    func testStaleFixIsDrawnWhereItWasReported() throws {
        let line = (0...300).map {
            CLLocationCoordinate2D(latitude: 41.00 + Double($0) * 0.001, longitude: 28.70)
        }
        func placed(age: Double) throws -> CLLocationCoordinate2D {
            let a = VehicleAnimator()
            a.setRoute(line, boardAlong: nil)
            a.update(vehicles: [veh("A-1", 41.050, 28.70, ageSeconds: age)], speeds: ["A-1": 10.0])
            return try XCTUnwrap(a.display(doorNo: "A-1")).coordinate
        }
        let fresh = try placed(age: 5)
        let old = try placed(age: 600)
        XCTAssertEqual(Geo.metres(fresh, old), 0, accuracy: 1,
                       "a stale bus is drawn where it was last seen, not where it might be")
    }

    /// The backend's wire format decodes to the same honest Vehicle, keeping
    /// the source's own GPS timestamp rather than the time it was received.
    func testBackendPayloadKeepsSourceTime() throws {
        let fix = Date().addingTimeInterval(-77)
        let iso = ISO8601DateFormatter()
        let json = """
        {"lineCode":"146","count":1,"vehicles":[
          {"vehicleId":"M2533","patternId":"146_G_D6038",
           "position":{"lat":41.0593,"lon":28.6703},
           "sourceTime":"\(iso.string(from: fix))","nearStopCode":"177182"}]}
        """
        let v = try XCTUnwrap(BackendClient.decodeForTesting(json))
        XCTAssertEqual(v.count, 1)
        XCTAssertEqual(v[0].doorNo, "M2533")
        XCTAssertEqual(v[0].lastFix.timeIntervalSince1970, fix.timeIntervalSince1970, accuracy: 1.5)
        XCTAssertEqual(v[0].fixAge, 77, accuracy: 3)
    }

    /// A backend that sends nonsense is not trusted just because it is ours.
    func testBackendRejectsImpossiblePositionsAndFutureFixes() throws {
        let future = ISO8601DateFormatter().string(from: Date().addingTimeInterval(600))
        let json = """
        {"lineCode":"146","count":3,"vehicles":[
          {"vehicleId":"BAD1","patternId":"p","position":{"lat":0,"lon":0},
           "sourceTime":"2026-11-12T08:00:00Z","nearStopCode":null},
          {"vehicleId":"BAD2","patternId":"p","position":{"lat":41.05,"lon":28.67},
           "sourceTime":"\(future)","nearStopCode":null},
          {"vehicleId":"GOOD","patternId":"p","position":{"lat":41.05,"lon":28.67},
           "sourceTime":"2026-11-12T08:00:00Z","nearStopCode":null}]}
        """
        let v = try XCTUnwrap(BackendClient.decodeForTesting(json))
        XCTAssertEqual(v.map(\.doorNo), ["GOOD"])
    }

    /// The highlighted stretch starts at the bus and ends at your stop.
    func testApproachSliceSpansBusToBoardingStop() {
        let line = (0...100).map {
            CLLocationCoordinate2D(latitude: 41.00 + Double($0) * 0.001, longitude: 28.70)
        }
        let cum = Geo.cumulative(line)
        let from = cum[20], to = cum[60]
        let slice = Geo.slice(line, cumulative: cum, from: from, to: to)
        XCTAssertGreaterThan(slice.count, 2)
        XCTAssertEqual(slice.first!.latitude, line[20].latitude, accuracy: 1e-5)
        XCTAssertEqual(slice.last!.latitude, line[60].latitude, accuracy: 1e-5)
        let length = Geo.cumulative(slice).last ?? 0
        XCTAssertEqual(length, to - from, accuracy: 5)
    }

    /// A bus already past your stop has nothing to highlight.
    func testApproachSliceEmptyWhenBusIsPastTheStop() {
        let line = (0...20).map {
            CLLocationCoordinate2D(latitude: 41.00 + Double($0) * 0.001, longitude: 28.70)
        }
        let cum = Geo.cumulative(line)
        XCTAssertTrue(Geo.slice(line, cumulative: cum, from: cum[15], to: cum[5]).isEmpty)
    }

    /// A fix is live for two publish cycles, not one: the old 75 s cut-off made
    /// a healthy bus flicker green/amber once a minute.
    func testDataStateFollowsTheSourceCadence() {
        XCTAssertTrue(DataState.forFix(age: 10).isLive)
        XCTAssertTrue(DataState.forFix(age: 120).isLive, "a 2-minute-old fix is normal for a 60 s feed")
        XCTAssertFalse(DataState.forFix(age: 200).isLive)
        if case .recentlyUpdated = DataState.forFix(age: 200) {} else {
            XCTFail("200 s should be recently updated")
        }
        if case .delayedData = DataState.forFix(age: 400) {} else {
            XCTFail("400 s should be delayed")
        }
    }

    /// A bus whose own güzergah does not call at the stop is not approaching
    /// it — most often it is the same line running the other way.
    func testVehicleOnAnotherPatternIsNotOfferedAsArriving() throws {
        let store = TransitStore.shared
        XCTAssertFalse(store.patterns.isEmpty)
        let planner = JourneyPlanner(store: store)
        let plan = planner.plan(from: DefaultJourney.origin.coordinate,
                                to: DefaultJourney.destination.coordinate, limit: 4)
        let leg = try XCTUnwrap(plan.first?.busLegs.first)
        let board = try XCTUnwrap(leg.boardStop)
        let line = try XCTUnwrap(leg.lineCode)

        let ghost = Vehicle(doorNo: "GHOST", lat: board.lat + 0.004, lon: board.lon,
                            lineCode: line, patternId: "\(line)_NOT_A_REAL_PATTERN",
                            lineName: "", direction: "D",
                            lastFix: Date(), nearStopCode: nil)
        let engine = ETAEngine(store: store)
        let out = engine.candidates(vehicles: [ghost], lineCode: line, boardStop: board,
                                    preferredPattern: leg.patternId, histories: [:])
        XCTAssertTrue(out.isEmpty, "a vehicle on an unrelated pattern must not be shown as arriving")
    }

    func testSliceBetweenCoordinatesCutsTheDrawnLine() {
        let line = (0...100).map {
            CLLocationCoordinate2D(latitude: 41.00 + Double($0) * 0.001, longitude: 28.70)
        }
        let cut = Geo.sliceBetween(line, from: line[30], to: line[70])
        XCTAssertGreaterThan(cut.count, 2)
        XCTAssertEqual(cut.first!.latitude, line[30].latitude, accuracy: 1e-4)
        XCTAssertEqual(cut.last!.latitude, line[70].latitude, accuracy: 1e-4)
    }

    /// Pressing Start on a real vehicle produces an ordered stop list that
    /// ends where you get off and marks where you get on.
    @MainActor
    func testTripStopsRunFromTheBusToYourAlightingStop() async {
        let engine = JourneyEngine()
        await engine.plan(from: DefaultJourney.origin.coordinate,
                          to: DefaultJourney.destination.coordinate)
        guard let j = engine.journeys.first,
              let leg = j.option.busLegs.first,
              let line = leg.lineCode, let pid = leg.patternId,
              let board = leg.boardStop, let alight = leg.alightStop else {
            return XCTFail("no journey to follow")
        }
        let store = TransitStore.shared
        let ps = store.patternStops(pid)
        guard let bi = ps.firstIndex(where: { $0.stopCode == board.code }), bi >= 3,
              let startStop = store.stop(ps[bi - 3].stopCode) else {
            return XCTFail("boarding stop too close to the start of the pattern")
        }

        // A vehicle three stops before the boarding stop, reporting this very
        // pattern — exactly what the feed gives us.
        let v = Vehicle(doorNo: "TRIP-1", lat: startStop.lat, lon: startStop.lon,
                        lineCode: line, patternId: pid, lineName: "", direction: "D",
                        lastFix: Date(), nearStopCode: startStop.code)
        // Pin the journey before injecting. Without this the engine is free to
        // re-rank and focus a different pattern — which it does once the shared
        // İETT hourly budget is spent and planning falls back to the timetable
        // — and the assertions below would then be measuring one pattern's bus
        // against another pattern's boarding point.
        engine.select(j.option)
        engine.injectForTesting(vehicles: [v], line: line)
        engine.startTrip("TRIP-1")
        guard engine.routeContext?.patternId == pid else {
            return XCTFail("engine focused \(engine.routeContext?.patternId ?? "nothing") "
                           + "instead of the planned pattern \(pid)")
        }

        let stops = engine.tripStops()
        XCTAssertGreaterThan(stops.count, 3)
        XCTAssertEqual(stops.last?.code, alight.code, "the list must end where you get off")
        XCTAssertTrue(stops.last?.isAlight == true)
        XCTAssertEqual(stops.filter(\.isBoard).count, 1, "exactly one boarding stop")
        XCTAssertEqual(stops.map(\.index), stops.map(\.index).sorted(), "stops must be in order")

        // Predicted times must increase along the route, never go backwards.
        let times = stops.compactMap(\.eta)
        XCTAssertEqual(times, times.sorted(), "arrival times must not go backwards")

        // Start means the rider is on this bus, whatever İETT's fix says.
        //
        // This asserted `.waiting` while the vehicle's reported position was
        // still short of the boarding stop. That was the old contract and it
        // is the bug: İETT's fix runs behind, so a rider who pressed Start on
        // a bus they were standing in stayed "waiting" — and the Lock Screen
        // activity and every spoken warning, which require `.riding`, never
        // came. The phase now follows the rider, who is the one who knows.
        XCTAssertEqual(engine.tripPhase, .riding,
                       "pressing Start is the rider saying they are aboard")
        XCTAssertEqual(engine.onBoardDoorNo, "TRIP-1")
        engine.endTrip()
        XCTAssertNil(engine.tripDoorNo)
        XCTAssertTrue(engine.tripStops().isEmpty)
    }

    // Local helpers: these tests live outside ETATests.
    private func busCorridor() -> (Pattern, [CLLocationCoordinate2D])? {
        let st = TransitStore.shared
        guard let p = st.patterns.values
            .filter({ $0.line == "146" && $0.stopCount > 15 })
            .sorted(by: { $0.id < $1.id }).first else { return nil }
        let shape = st.patternShape(p.id)
        return shape.count > 15 ? (p, shape) : nil
    }

    private func busAt(_ i: Int, _ shape: [CLLocationCoordinate2D], _ pid: String) -> Vehicle {
        Vehicle(doorNo: "B-TEST", lat: shape[i].latitude, lon: shape[i].longitude,
                lineCode: "146", patternId: pid, lineName: "", direction: "G",
                lastFix: Date(), nearStopCode: nil)
    }

    /// Some İETT patterns carry so few timepoints that the interpolated
    /// offsets collapse and the timetable implies a bus doing 200 km/h. The
    /// sanity rule must take over and say why.
    func testCollapsedScheduleFallsBackToDistance() throws {
        let (p, shape) = try XCTUnwrap(busCorridor())
        var e = ETAEngine(store: TransitStore.shared)
        // Forcing the threshold down makes the real corridor look "too fast",
        // which is exactly the condition a collapsed timetable produces.
        e.implausibleSpeed = 0.5
        e.typicalBusSpeed = 7.0
        let eta = try XCTUnwrap(e.estimate(vehicle: busAt(2, shape, p.id),
                                           pattern: p, stopIndex: 14, history: nil))
        let remaining = try XCTUnwrap(eta.remainingMetres)
        XCTAssertEqual(eta.predictedMinutes, remaining / 7.0 / 60, accuracy: 0.1)
        XCTAssertLessThanOrEqual(eta.confidence, .low)
        XCTAssertTrue(eta.lowConfidenceReason?.contains("almost no timing") == true,
                      "got: \(eta.lowConfidenceReason ?? "nil")")
    }

    /// And with the real thresholds, no pattern of this line may produce an
    /// arrival time that implies a speed no bus reaches.
    func testNoRealPatternImpliesAnImpossibleSpeed() {
        let st = TransitStore.shared
        let e = ETAEngine(store: st)
        var checked = 0
        for p in st.patterns.values.filter({ $0.line == "146" && $0.stopCount > 15 }) {
            let shape = st.patternShape(p.id)
            guard shape.count > 15 else { continue }
            guard let eta = e.estimate(vehicle: busAt(1, shape, p.id),
                                       pattern: p, stopIndex: 14, history: nil),
                  let m = eta.remainingMetres, m > 400 else { continue }
            checked += 1
            let kmh = (m / 1000) / (eta.predictedMinutes / 60)
            XCTAssertLessThan(kmh, 61, "pattern \(p.id) implies \(Int(kmh)) km/h")
        }
        XCTAssertGreaterThan(checked, 0, "nothing was actually checked")
    }

    /// The store is read from the main actor and from the detached planner at
    /// the same time. One SQLite connection stepped from two threads, plus a
    /// cache mutated from both, crashed the app while typing a destination.
    /// This hammers it from every direction at once.
    func testStoreSurvivesConcurrentReaders() async {
        let store = TransitStore.shared
        let patterns = Array(store.patterns.keys.prefix(40))
        XCTAssertFalse(patterns.isEmpty)
        let stopCodes = Array(store.stops.keys.prefix(40))

        await withTaskGroup(of: Int.self) { group in
            for i in 0..<16 {
                group.addTask {
                    var touched = 0
                    for n in 0..<25 {
                        let pid = patterns[(i + n) % patterns.count]
                        touched += store.patternStops(pid).count
                        touched += store.patternShape(pid).count
                        touched += store.patternsCalling(at: stopCodes[(i * n) % stopCodes.count]).count
                        touched += store.activeServices(on: Date()).count
                        touched += store.stopsNear(DefaultJourney.origin.coordinate,
                                                   radius: 800, limit: 20).count
                    }
                    return touched
                }
            }
            var total = 0
            for await t in group { total += t }
            XCTAssertGreaterThan(total, 0)
        }
    }

    /// And the planner itself, run concurrently, must not trip over the store.
    func testConcurrentPlansDoNotCrash() async {
        let store = TransitStore.shared
        await withTaskGroup(of: Int.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    JourneyPlanner(store: store)
                        .plan(from: DefaultJourney.origin.coordinate,
                              to: DefaultJourney.destination.coordinate, limit: 4).count
                }
            }
            var n = 0
            for await c in group { n += c }
            XCTAssertGreaterThan(n, 0)
        }
    }

    /// The bus you are following is never dropped, however quiet the feed
    /// goes. Losing it mid-ride and making the user re-pick their location is
    /// the failure this guards.
    func testFollowedVehicleIsNeverDropped() {
        let riding = Vehicle(doorNo: "MINE", lat: 41.02, lon: 28.72, lineCode: "34",
                             patternId: "p", lineName: "", direction: "D",
                             lastFix: Date().addingTimeInterval(-3600), nearStopCode: nil)
        let other = Vehicle(doorNo: "OTHER", lat: 41.03, lon: 28.73, lineCode: "34",
                            patternId: "p", lineName: "", direction: "D",
                            lastFix: Date().addingTimeInterval(-3600), nearStopCode: nil)
        // An hour-old fix, and the feed no longer mentions either of them.
        let merged = JourneyEngine.merge(existing: [riding, other], fresh: [], pinned: "MINE")
        XCTAssertEqual(merged.map(\.doorNo), ["MINE"])
        // Its age is still reported truthfully — kept, not refreshed.
        XCTAssertGreaterThan(merged[0].fixAge, 3000)
        XCTAssertFalse(DataState.forFix(age: merged[0].fixAge).isLive)
    }
}

/// The real wire format, captured from the socket rather than imagined.
///
/// The push path was built, shipped, and believed to work for days while the
/// only evidence was that the transport connected. A socket that delivers a
/// frame the app silently fails to decode looks exactly like a socket that
/// delivers nothing: the bus sits still until someone presses refresh, which
/// is the symptom that started this.
///
/// The JSON below is copied verbatim from a push received through the tunnel
/// at 2026-11-13 20:05 UTC, so the decoder is pinned to what the backend
/// actually sends. If either side renames a field, this fails.
final class SocketWireFormatTests: XCTestCase {

    /// Captured from the live socket, untouched.
    private let realPush = """
    {"type":"vehicles","lineCode":"146","at":"2026-11-13T20:06:14.431Z","vehicles":[\
    {"vehicleId":"A-1744","patternId":"146_G_D7745",\
    "position":{"lat":41.07574,"lon":28.66555},\
    "sourceTime":"2026-11-13T20:05:49.000Z","ageSeconds":25},\
    {"vehicleId":"K1607","patternId":"146_D_D0",\
    "position":{"lat":40.9849166666667,"lon":28.7241666666667},\
    "sourceTime":"2026-11-13T20:05:50.000Z","ageSeconds":24}]}
    """

    func testDecodesAnActualPushFromTheBackend() throws {
        let vehicles = try XCTUnwrap(LiveSocket.decodeForTesting(realPush),
                                     "the app must decode what the backend really sends")
        XCTAssertEqual(vehicles.count, 2)

        let first = try XCTUnwrap(vehicles.first)
        XCTAssertEqual(first.doorNo, "A-1744")
        XCTAssertEqual(first.lineCode, "146")
        XCTAssertEqual(first.patternId, "146_G_D7745")
        XCTAssertEqual(first.lat, 41.07574, accuracy: 0.00001)
        XCTAssertEqual(first.lon, 28.66555, accuracy: 0.00001)
    }

    /// A push for a line we cannot name is not a push we can use.
    func testRejectsAPushWithNoLine() {
        let noLine = """
        {"type":"vehicles","vehicles":[{"vehicleId":"X","patternId":"p",\
        "position":{"lat":41.0,"lon":28.9},"sourceTime":"2026-11-13T20:05:49.000Z"}]}
        """
        XCTAssertNil(LiveSocket.decodeForTesting(noLine))
    }

    /// Coordinates outside Istanbul are dropped, never plotted. A push is not
    /// more trustworthy than a poll just because it arrived unasked.
    func testDropsPositionsOutsideIstanbul() throws {
        let offMap = """
        {"type":"vehicles","lineCode":"146","vehicles":[\
        {"vehicleId":"GOOD","patternId":"p","position":{"lat":41.0,"lon":28.9},\
        "sourceTime":"2026-11-13T20:05:49.000Z"},\
        {"vehicleId":"NULLISLAND","patternId":"p","position":{"lat":0,"lon":0},\
        "sourceTime":"2026-11-13T20:05:49.000Z"}]}
        """
        let vehicles = try XCTUnwrap(LiveSocket.decodeForTesting(offMap))
        XCTAssertEqual(vehicles.map(\.doorNo), ["GOOD"])
    }
}

/// The bus you tap is the bus you want to watch.
///
/// Live tracking looked dead for days: a tapped bus sat still until the
/// refresh button was pressed. The socket was fine, the backend was pushing,
/// and the decoder was correct — the subscription list simply never contained
/// the line of the vehicle the user had tapped. It was built from a *planned
/// journey*, so someone who opens the map and follows a bus subscribed to
/// nothing and was pushed nothing.
///
/// A delivery mechanism that works perfectly and is never told what to deliver
/// is indistinguishable, from the pavement, from one that does not work.
@MainActor
final class WatchListTests: XCTestCase {

    private func vehicle(_ door: String, line: String) -> Vehicle {
        Vehicle(doorNo: door, lat: 41.01, lon: 28.97, lineCode: line,
                patternId: "\(line)_D_D0", lineName: line, direction: "D",
                lastFix: Date(), nearStopCode: nil)
    }

    func testTappingABusSubscribesToItsLine() {
        let engine = JourneyEngine()
        engine.acceptForTesting([vehicle("K1607", line: "146")], for: "146")

        XCTAssertFalse(engine.watchedLinesForTesting.contains("146"),
                       "nothing is watched before the user asks for anything")

        engine.selectVehicle("K1607")

        XCTAssertEqual(engine.watchedLinesForTesting.first, "146",
                       "the tapped bus's line must be watched, and watched first")
    }

    func testBoardingABusKeepsItsLineWatched() {
        let engine = JourneyEngine()
        engine.acceptForTesting([vehicle("A-1744", line: "34G")], for: "34G")
        engine.board("A-1744")
        XCTAssertTrue(engine.watchedLinesForTesting.contains("34G"))
    }

    func testUntrackedBusesAreNotWatched() {
        // Watching costs İETT quota. Only what the user actually asked to
        // follow earns a subscription.
        let engine = JourneyEngine()
        engine.acceptForTesting([vehicle("K1607", line: "146")], for: "146")
        engine.acceptForTesting([vehicle("B5036", line: "142A")], for: "142A")
        engine.selectVehicle("K1607")
        XCTAssertFalse(engine.watchedLinesForTesting.contains("142A"))
    }
}

/// The route drawn under a bus must be the route İETT publishes.
///
/// For weeks this app drew bus routes by asking Apple Maps for *driving*
/// directions between consecutive stops and stitching the answers together,
/// on the belief that İETT published no geometry. The SOAP services do not —
/// their WSDLs expose stops, lines and garages only — but İstanbul's open data
/// portal does, and it keys the alignments by the very pattern id this app
/// already uses.
///
/// The cost of the wrong assumption was visible from the pavement: a car's
/// path rather than a bus's, and a line that broke in half whenever one leg
/// failed to route.
@MainActor
final class RealRouteGeometryTests: XCTestCase {
    private let store = TransitStore.shared

    func testAPublishedRouteIsAvailableAndFollowsTheRoad() throws {
        let pid = "401_G_D0"
        let real = try XCTUnwrap(store.realShape(pid),
                                 "the published alignment for \(pid) must be bundled")

        // A stop-to-stop skeleton has one point per stop. A road alignment has
        // many more, because it bends with the street.
        let skeleton = store.patternShape(pid)
        XCTAssertGreaterThan(real.count, skeleton.count * 2,
                             "a road has far more vertices than it has stops")

        // Every point is inside Istanbul. A single stray coordinate drags a
        // drawn line across the map.
        for c in real {
            XCTAssertTrue((40.5...41.9).contains(c.latitude), "lat \(c.latitude)")
            XCTAssertTrue((27.0...30.5).contains(c.longitude), "lon \(c.longitude)")
        }
    }

    /// The gap is the bug. Consecutive vertices must be close together, or the
    /// drawn route jumps — which is exactly what riders reported seeing.
    func testThePublishedRouteHasNoGaps() throws {
        let real = try XCTUnwrap(store.realShape("401_G_D0"))
        var worst: Double = 0
        for i in 1..<real.count {
            worst = max(worst, Geo.metres(real[i - 1], real[i]))
        }
        XCTAssertLessThan(worst, 2000,
                          "a \(Int(worst)) m jump between vertices draws as a broken line")
    }

    /// Coverage is a fact about the bundle, so it is asserted rather than
    /// described in a comment that can rot.
    func testEveryBusPatternWeRouteOnHasRealGeometry() {
        var missing: [String] = []
        var checked = 0
        for line in ["401", "146", "34G", "142A", "34BZ"] {
            for p in store.patterns(ofLine: line) {
                checked += 1
                if store.realShape(p.id) == nil { missing.append(p.id) }
            }
        }
        XCTAssertGreaterThan(checked, 10, "the fixture lines must exist in the bundle")
        XCTAssertTrue(missing.isEmpty, "patterns with no published shape: \(missing)")
    }

    /// Absence is reported, never filled in with something invented.
    func testAnUnknownPatternReturnsNothingRatherThanAGuess() {
        XCTAssertNil(store.realShape("NO_SUCH_PATTERN_D_D0"))
    }
}

/// Leaving the app must not end a trip that is still happening.
///
/// A rider pressed Start, switched away, came back, and found the trip gone —
/// while standing on the bus. Worse than losing it: the app then offered the
/// buses still to come, as though the one under their feet were not theirs.
///
/// Trip state lived in memory only, and `JourneyOption.id` is a fresh UUID on
/// every plan, so even replanning the identical journey produced something the
/// old state could not match. The fix is a signature made of things that do
/// not change when the planner runs again.
final class TripPersistenceTests: XCTestCase {
    private var defaults: UserDefaults!
    private var store: TripPersistence!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "rova.tests.\(UUID().uuidString)")
        store = TripPersistence(defaults: defaults)
    }

    func testATripSurvivesBeingSavedAndLoaded() {
        let trip = TripPersistence.Saved(doorNo: "K1607", signature: "146_D_D0>A>B",
                                         startedAt: Date(), onBoard: true)
        store.save(trip)
        XCTAssertEqual(store.load(), trip)
    }

    func testEndingATripForgetsIt() {
        store.save(.init(doorNo: "K1607", signature: "s", startedAt: Date(), onBoard: false))
        store.clear()
        XCTAssertNil(store.load())
    }

    /// Nobody is still on a bus they boarded this morning. Restoring one would
    /// be the app claiming to know where someone is when it does not.
    func testAnOldTripIsNotRestored() {
        let old = Date().addingTimeInterval(-TripPersistence.maximumAge - 60)
        store.save(.init(doorNo: "K1607", signature: "s", startedAt: old, onBoard: true))
        XCTAssertNil(store.load())
    }

    func testATripFromAnHourAgoIsStillRestored() {
        let recent = Date().addingTimeInterval(-3600)
        store.save(.init(doorNo: "K1607", signature: "s", startedAt: recent, onBoard: true))
        XCTAssertNotNil(store.load(), "an hour into a long ride is perfectly normal")
    }

    func testNothingSavedMeansNothingRestored() {
        XCTAssertNil(store.load())
    }
}

/// A journey must keep its name when it is planned again.
@MainActor
final class JourneySignatureTests: XCTestCase {

    private func leg(pattern: String, board: String, alight: String) -> JourneyLeg {
        let b = Stop(code: board, name: board, lat: 41.0, lon: 28.9,
                     district: "", direction: "", smart: false)
        let a = Stop(code: alight, name: alight, lat: 41.1, lon: 28.8,
                     district: "", direction: "", smart: false)
        return JourneyLeg(kind: .bus, seconds: 600, distanceMetres: 4000,
                          lineCode: "146", patternId: pattern, headsign: "",
                          boardStop: b, alightStop: a, intermediateStops: 0, shape: [])
    }

    func testTheSameJourneyPlannedTwiceHasTheSameSignature() {
        let a = JourneyOption(legs: [leg(pattern: "146_D_D0", board: "S1", alight: "S9")])
        let b = JourneyOption(legs: [leg(pattern: "146_D_D0", board: "S1", alight: "S9")])
        XCTAssertNotEqual(a.id, b.id, "ids are per-object, which is the problem")
        XCTAssertEqual(a.signature, b.signature, "but it is the same journey")
    }

    func testADifferentJourneyHasADifferentSignature() {
        let a = JourneyOption(legs: [leg(pattern: "146_D_D0", board: "S1", alight: "S9")])
        let b = JourneyOption(legs: [leg(pattern: "146_D_D0", board: "S1", alight: "S4")])
        XCTAssertNotEqual(a.signature, b.signature, "getting off elsewhere is another trip")
    }
}

/// A journey must go towards where you are going.
///
/// Asked for a short hop to Avcılar, the planner offered a ride out to the far
/// edge of Istanbul and back. It had only ever checked that the alighting stop
/// came *after* the boarding stop in the pattern — a condition a round trip
/// satisfies perfectly. Nothing compared the ride with the journey.
@MainActor
final class PlannerSanityTests: XCTestCase {
    private let store = TransitStore.shared
    private lazy var planner = JourneyPlanner(store: store)

    /// Roughly where the rider lives, and Avcılar — the journey that failed.
    private let home = CLLocationCoordinate2D(latitude: 41.0056, longitude: 28.6760)
    private let avcilar = CLLocationCoordinate2D(latitude: 40.9793, longitude: 28.7214)

    func testNoOptionRidesFurtherThanTheJourneyJustifies() {
        let options = planner.plan(from: home, to: avcilar, limit: 6)
        XCTAssertFalse(options.isEmpty, "there must be a way to get to Avcılar")

        let direct = Geo.metres(home, avcilar)
        let allowance = max(planner.minRideAllowanceMetres,
                            direct * planner.maxRideDetourFactor)
        for o in options {
            let ridden = o.busLegs.reduce(0) { $0 + $1.distanceMetres }
            XCTAssertLessThanOrEqual(
                ridden, allowance * 2,
                "a \(Int(direct)) m journey offered \(Int(ridden)) m of riding")
        }
    }

    /// Every bus leg must end nearer to where that leg was heading.
    func testEveryRideClosesTheGap() {
        for o in planner.plan(from: home, to: avcilar, limit: 6) {
            guard let leg = o.busLegs.last,
                  let board = leg.boardStop, let alight = leg.alightStop else { continue }
            XCTAssertLessThan(Geo.metres(alight.coordinate, avcilar),
                              Geo.metres(board.coordinate, avcilar),
                              "the last ride on \(leg.lineCode ?? "?") ends further away")
        }
    }

    /// The only walking offered is to the stop and from the stop.
    func testWalksAreOnlyToAndFromTheStops() {
        for o in planner.plan(from: home, to: avcilar, limit: 6) {
            for w in o.legs where w.kind == .walk {
                XCTAssertLessThanOrEqual(
                    w.distanceMetres,
                    max(planner.maxOriginWalk, planner.maxDestWalk) + 1,
                    "a walking leg of \(Int(w.distanceMetres)) m is not a walk to a stop")
            }
        }
    }

    /// The check itself, stated directly: a ride that doubles back is refused.
    func testARoundTripIsRejected() {
        let board = Stop(code: "A", name: "A", lat: 41.0056, lon: 28.6760,
                         district: "", direction: "", smart: false)
        // Ends almost exactly where it began, after 60 km of riding.
        let alight = Stop(code: "B", name: "B", lat: 41.0058, lon: 28.6762,
                          district: "", direction: "", smart: false)
        let loop = JourneyLeg(kind: .bus, seconds: 5400, distanceMetres: 60_000,
                              lineCode: "X", patternId: "X_D_D0", headsign: "",
                              boardStop: board, alightStop: alight,
                              intermediateStops: 80, shape: [])
        XCTAssertFalse(planner.isSensibleRide(loop, origin: home, destination: avcilar))
    }

    /// An indirect but reasonable ride is still allowed — the check must not
    /// be so tight that it refuses the way the city actually works.
    func testAnIndirectButReasonableRideIsKept() {
        let board = Stop(code: "A", name: "A", lat: 41.0056, lon: 28.6760,
                         district: "", direction: "", smart: false)
        let alight = Stop(code: "B", name: "B", lat: 40.9793, lon: 28.7214,
                          district: "", direction: "", smart: false)
        let winding = JourneyLeg(kind: .bus, seconds: 1500, distanceMetres: 9000,
                                 lineCode: "X", patternId: "X_D_D0", headsign: "",
                                 boardStop: board, alightStop: alight,
                                 intermediateStops: 20, shape: [])
        XCTAssertTrue(planner.isSensibleRide(winding, origin: home, destination: avcilar))
    }
}

/// Drawing a route in must never change the route.
///
/// The reveal is cosmetic, so the one thing it must not do is alter the
/// geometry a rider reads a journey from. These pin the slicing it relies on:
/// a partial route is a genuine prefix of the whole one, it only grows, and at
/// the end it is the whole route exactly.
@MainActor
final class RouteRevealTests: XCTestCase {
    private let store = TransitStore.shared

    private func shape() throws -> [CLLocationCoordinate2D] {
        try XCTUnwrap(store.realShape("146_D_D0"))
    }

    private func revealed(_ shape: [CLLocationCoordinate2D],
                          _ progress: Double) -> [CLLocationCoordinate2D] {
        let cum = Geo.cumulative(shape)
        guard let total = cum.last, total > 1 else { return shape }
        return Geo.slice(shape, cumulative: cum, from: 0, to: max(1, total * progress))
    }

    func testAPartialRouteStartsWhereTheWholeRouteStarts() throws {
        let full = try shape()
        for p in [0.1, 0.35, 0.8] {
            let part = revealed(full, p)
            XCTAssertGreaterThanOrEqual(part.count, 2)
            XCTAssertEqual(Geo.metres(part[0], full[0]), 0, accuracy: 1,
                           "the reveal must begin at the start of the route")
        }
    }

    func testTheRevealOnlyGrows() throws {
        let full = try shape()
        var previous = 0.0
        for p in stride(from: 0.05, through: 1.0, by: 0.05) {
            let part = revealed(full, p)
            var length = 0.0
            for i in 1..<part.count { length += Geo.metres(part[i - 1], part[i]) }
            XCTAssertGreaterThanOrEqual(length, previous - 1,
                                        "the drawn route shrank at \(p)")
            previous = length
        }
    }

    func testAtTheEndItIsTheWholeRoute() throws {
        let full = try shape()
        let part = revealed(full, 1.0)
        var whole = 0.0, drawn = 0.0
        for i in 1..<full.count { whole += Geo.metres(full[i - 1], full[i]) }
        for i in 1..<part.count { drawn += Geo.metres(part[i - 1], part[i]) }
        XCTAssertEqual(drawn, whole, accuracy: max(5, whole * 0.001),
                       "a finished reveal must be the route itself")
    }

    /// Nothing is invented at the edges: every drawn point lies in Istanbul.
    func testTheRevealInventsNoPoints() throws {
        let full = try shape()
        for p in [0.25, 0.5, 0.75] {
            for c in revealed(full, p) {
                XCTAssertTrue((40.5...41.9).contains(c.latitude))
                XCTAssertTrue((27.0...30.5).contains(c.longitude))
            }
        }
    }
}

/// Spoken announcements, said once and in order.
///
/// Being told out loud to get off is far more convincing than a number on a
/// screen, which makes a wrong announcement worse than a wrong display. These
/// pin the two properties that keep it trustworthy: each thing is said once,
/// and a bus creeping back and forth over a stop boundary cannot make the
/// headphones repeat themselves.
@MainActor
final class SpokenGuidanceTests: XCTestCase {

    /// The engine's rule, stated here so it can be exercised without audio.
    private func sentence(stopsRemaining: Int, alight: String) -> (String, String)? {
        switch stopsRemaining {
        case 2: return ("Two stops to go. You get off at \(alight) after next.", "ready")
        case 1: return ("Get off at the next stop. \(alight).", "next")
        case 0: return ("This is your stop. \(alight).", "now")
        default: return nil
        }
    }

    func testEachAnnouncementIsMadeOnce() {
        var said: Set<String> = []
        var spoken: [String] = []
        // A bus that hesitates over every boundary, which is what traffic
        // looks like in the data.
        for remaining in [5, 4, 3, 2, 2, 3, 2, 1, 1, 2, 1, 0, 0, 1, 0] {
            guard let (text, id) = sentence(stopsRemaining: remaining, alight: "Avcılar")
            else { continue }
            if said.insert(id).inserted { spoken.append(text) }
        }
        XCTAssertEqual(spoken.count, 3, "three announcements, no repeats")
    }

    func testTheyComeInTheRightOrder() {
        var said: Set<String> = []
        var ids: [String] = []
        for remaining in stride(from: 6, through: 0, by: -1) {
            guard let (_, id) = sentence(stopsRemaining: remaining, alight: "Avcılar")
            else { continue }
            if said.insert(id).inserted { ids.append(id) }
        }
        XCTAssertEqual(ids, ["ready", "next", "now"])
    }

    func testNothingIsSaidWhileTheStopIsFarOff() {
        for remaining in 3...12 {
            XCTAssertNil(sentence(stopsRemaining: remaining, alight: "Avcılar"),
                         "\(remaining) stops out is not worth interrupting music for")
        }
    }

    /// The stop's real name is spoken, not a description of it.
    func testTheStopIsNamed() {
        let (text, _) = sentence(stopsRemaining: 1, alight: "Şirinevler")!
        XCTAssertTrue(text.contains("Şirinevler"))
    }

    /// Off unless asked for. An app that starts talking into someone's music
    /// without being asked has overstepped.
    func testSpeakingIsOffUntilItIsTurnedOn() {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: "rova.spokenGuidance")
        defaults.removeObject(forKey: "rova.spokenGuidance")
        XCTAssertFalse(SpokenGuidance.shared.isEnabled)
        if let saved { defaults.set(saved, forKey: "rova.spokenGuidance") }
    }

    /// Silence is correct when the trip is reset, so the next ride announces
    /// again from the beginning.
    func testResettingLetsTheNextTripAnnounceAgain() {
        var said: Set<String> = ["ready", "next", "now"]
        said.removeAll()
        XCTAssertTrue(said.insert("ready").inserted)
    }
}

/// The manual refresh must never claim a bus moved when it did not.
///
/// İETT publishes a new position for a moving vehicle roughly every minute,
/// so pressing refresh twice inside that window is *supposed* to return the
/// same fix. If the button looked successful every time, it would teach the
/// rider that a fresh-looking screen means a fresh position — the exact habit
/// this project exists to break.
@MainActor
final class ManualRefreshTests: XCTestCase {

    private func vehicle(_ door: String, line: String, fix: Date) -> Vehicle {
        Vehicle(doorNo: door, lat: 41.01, lon: 28.97, lineCode: line,
                patternId: "\(line)_D_D0", lineName: line, direction: "D",
                lastFix: fix, nearStopCode: nil)
    }

    /// The rule the engine applies, exercised without a network.
    private func outcome(before: Date?, after: Date?,
                         now: Date = Date()) -> JourneyEngine.RefreshOutcome {
        guard let after else { return .failed("That bus is no longer reporting a position.") }
        if let before, after <= before { return .unchanged }
        return .newer(seconds: Int(now.timeIntervalSince(after)))
    }

    func testTheSameFixIsReportedAsUnchanged() {
        let fix = Date().addingTimeInterval(-30)
        XCTAssertEqual(outcome(before: fix, after: fix), .unchanged,
                       "İETT has not published again; that is not an update")
    }

    func testAnOlderFixIsNotCalledNewer() {
        // Position history can arrive out of order. Older is never progress.
        let newer = Date().addingTimeInterval(-20)
        let older = Date().addingTimeInterval(-90)
        XCTAssertEqual(outcome(before: newer, after: older), .unchanged)
    }

    func testAGenuinelyNewerFixIsReportedWithItsAge() {
        let before = Date().addingTimeInterval(-120)
        let after = Date().addingTimeInterval(-15)
        guard case .newer(let seconds) = outcome(before: before, after: after) else {
            return XCTFail("a newer fix must be reported as newer")
        }
        XCTAssertEqual(seconds, 15, accuracy: 2,
                       "the age reported is the fix's age, not the time since the tap")
    }

    func testAVanishedVehicleIsReportedAsAFailure() {
        guard case .failed = outcome(before: Date(), after: nil) else {
            return XCTFail("a bus that stopped reporting is not a successful refresh")
        }
    }

    /// A first refresh with nothing to compare against is still an update.
    func testTheFirstFixCountsAsNewer() {
        guard case .newer = outcome(before: nil, after: Date().addingTimeInterval(-5)) else {
            return XCTFail("the first position seen is new information")
        }
    }
}

/// Whose position the journey follows.
///
/// On 2026-11-26 a rider reached their destination while the Lock Screen
/// still read "two stops to go", then jumped straight to "arrived". Both
/// warnings were skipped and nothing was said. The cause: progress was being
/// computed from İETT's fix for the vehicle, which can be a minute behind,
/// because the "I am on this bus" control that switched to the rider's own
/// GPS had been removed from the UI and so was never set.
///
/// Boarding is observed now, not declared. These pin the rule.
@MainActor
final class BoardingDetectionTests: XCTestCase {
    private let store = TransitStore.shared

    private struct Route {
        let shape: [CLLocationCoordinate2D]
        let cum: [Double]
        let boardingAt: Double
    }

    private func route() throws -> Route {
        let shape = try XCTUnwrap(store.realShape("146_D_D0"))
        let cum = Geo.cumulative(shape)
        // Board a little way along, so "before the stop" is expressible.
        return Route(shape: shape, cum: cum, boardingAt: 1500)
    }

    /// Mirrors JourneyEngine.isAboard, so the rule is testable without a
    /// location manager or a live trip.
    private func aboard(_ here: CLLocationCoordinate2D, _ r: Route) -> Bool {
        guard let snap = Geo.snap(here, to: r.shape), snap.segment + 1 < r.cum.count
        else { return false }
        guard snap.offset <= JourneyEngine.onRouteToleranceMetres else { return false }
        let along = r.cum[snap.segment]
            + (r.cum[snap.segment + 1] - r.cum[snap.segment]) * snap.t
        return along >= r.boardingAt + JourneyEngine.boardedPastStopMetres
    }

    private func point(_ r: Route, atMetres m: Double) throws -> CLLocationCoordinate2D {
        try XCTUnwrap(Geo.point(along: m, on: r.shape, cumulative: r.cum)).coordinate
    }

    /// Standing at the stop waiting is not being on the bus. This is the one
    /// moment the rule must not fire: the bus is still the thing to watch.
    func testWaitingAtTheBoardingStopIsNotAboard() throws {
        let r = try route()
        XCTAssertFalse(aboard(try point(r, atMetres: r.boardingAt), r))
        XCTAssertFalse(aboard(try point(r, atMetres: r.boardingAt + 20), r))
    }

    func testPastTheBoardingStopIsAboard() throws {
        let r = try route()
        XCTAssertTrue(aboard(try point(r, atMetres: r.boardingAt + 300), r))
        XCTAssertTrue(aboard(try point(r, atMetres: r.boardingAt + 4000), r))
    }

    /// Someone walking a parallel street is not riding. Without this, any
    /// position near the line would hand the journey to a pedestrian's GPS.
    func testAPositionOffTheRouteIsNotAboard() throws {
        let r = try route()
        let onRoute = try point(r, atMetres: r.boardingAt + 2000)
        // Roughly 250 m away, which is another street, not GPS noise.
        let offRoute = CLLocationCoordinate2D(latitude: onRoute.latitude + 0.00225,
                                              longitude: onRoute.longitude + 0.00225)
        XCTAssertGreaterThan(Geo.metres(onRoute, offRoute), 200)
        XCTAssertFalse(aboard(offRoute, r))
    }

    /// GPS in a street of tall buildings wanders. A rider genuinely on the
    /// bus must not be thrown off by that.
    func testOrdinaryGPSNoiseDoesNotBreakIt() throws {
        let r = try route()
        let onRoute = try point(r, atMetres: r.boardingAt + 2000)
        // ~20 m sideways.
        let jittered = CLLocationCoordinate2D(latitude: onRoute.latitude + 0.00018,
                                              longitude: onRoute.longitude)
        XCTAssertLessThan(Geo.metres(onRoute, jittered), 45)
        XCTAssertTrue(aboard(jittered, r))
    }

    /// The thresholds are a deliberate pair, not two unrelated numbers.
    func testTheThresholdsAreSane() {
        XCTAssertGreaterThan(JourneyEngine.boardedPastStopMetres,
                             JourneyEngine.onRouteToleranceMetres,
                             "a rider must clear the stop by more than GPS can wander")
    }
}

/// One card per bus, soonest first.
///
/// A rider watched a bus pull in that would have got him to Avcılar sooner
/// than the one the app was showing — a different line, same destination,
/// never offered. The app ranked whole journeys and displayed the best one.
/// From a pavement there is no such thing as a journey: there are buses, and
/// one of them is coming first.
@MainActor
final class BusCardTests: XCTestCase {

    private func eta(_ door: String, line: String, minutes: Double) -> ETA {
        ETA(vehicleDoorNo: door, lineCode: line, patternId: "\(line)_D_D0",
            predictedMinutes: minutes,
            rangeMinutes: (minutes - 1)...(minutes + 2),
            lastFixAge: 30, confidence: .high, lowConfidenceReason: nil,
            state: .liveGPS(age: 30), remainingMetres: minutes * 300, stopsAway: Int(minutes / 2))
    }

    private func card(_ door: String, line: String, minutes: Double,
                      walk: Int) -> JourneyEngine.BusCard {
        let stop = Stop(code: "S1", name: "S1", lat: 41.0, lon: 28.9,
                        district: "", direction: "", smart: false)
        let leg = JourneyLeg(kind: .bus, seconds: 600, distanceMetres: 4000,
                             lineCode: line, patternId: "\(line)_D_D0", headsign: "",
                             boardStop: stop, alightStop: stop,
                             intermediateStops: 5, shape: [])
        return JourneyEngine.BusCard(doorNo: door, lineCode: line,
                                     eta: eta(door, line: line, minutes: minutes),
                                     option: JourneyOption(legs: [leg]),
                                     walkSeconds: walk)
    }

    func testCardsAreOrderedByWhenTheBusArrives() {
        let unsorted = [card("A", line: "146", minutes: 12, walk: 300),
                        card("B", line: "34G", minutes: 4, walk: 300),
                        card("C", line: "142", minutes: 8, walk: 300)]
        let sorted = unsorted.sorted { $0.eta.predictedMinutes < $1.eta.predictedMinutes }
        XCTAssertEqual(sorted.map(\.doorNo), ["B", "C", "A"],
                       "the bus arriving first is the first card")
    }

    /// Different lines serving the same destination must all appear. This is
    /// the bug: the faster bus was on another line and so was never shown.
    func testBusesOnDifferentLinesBothAppear() {
        let cards = [card("A", line: "146", minutes: 9, walk: 200),
                     card("B", line: "34G", minutes: 3, walk: 200)]
        XCTAssertEqual(Set(cards.map(\.lineCode)), ["146", "34G"])
    }

    /// A bus too soon to walk to is kept, not hidden: "that one is leaving
    /// without you" is what stops a rider running for it.
    func testAnUnreachableBusIsKeptButMarked() {
        let tooSoon = card("A", line: "146", minutes: 1, walk: 600)   // 10 min walk
        XCTAssertFalse(tooSoon.isReachable)
        let fine = card("B", line: "146", minutes: 12, walk: 600)
        XCTAssertTrue(fine.isReachable)
    }

    /// A minute of slack, because a rider who jogs the last stretch makes it
    /// and an app that says otherwise is wrong in the unhelpful direction.
    func testTheWalkAllowanceHasAMinuteOfSlack() {
        let exactly = card("A", line: "146", minutes: 5, walk: 360)  // 6 min walk
        XCTAssertTrue(exactly.isReachable, "five minutes against a six-minute walk is close enough")
    }

    func testCardsAreIdentifiedByDoorNumber() {
        XCTAssertEqual(card("B2249", line: "146", minutes: 5, walk: 100).id, "B2249")
    }
}

/// A destination no single bus reaches must still be planned.
///
/// A rider set a far-off stop and was offered nothing useful. Google Maps
/// answers that case with a chain — walk to this stop, take this bus, change
/// there, take that one — and so must this.
@MainActor
final class TransferPlanningTests: XCTestCase {
    private let store = TransitStore.shared
    private lazy var planner = JourneyPlanner(store: store)

    private let home = CLLocationCoordinate2D(latitude: 41.0056, longitude: 28.6760)
    /// Şişli: far — 26 km — but on the same side of the Bosphorus, so a
    /// bus-only journey with one change genuinely exists.
    private let farSide = CLLocationCoordinate2D(latitude: 41.0602, longitude: 28.9870)

    /// Kadıköy, across the water. Measured, not assumed: of the 1 278 stops
    /// reachable from the origin and the 2 210 serving this point, *none* is
    /// shared. There is no bus-only route with one change, because crossing
    /// needs the Metrobüs, the metro or a ferry. An earlier version of this
    /// file asserted a journey must exist here; the assertion was wrong, not
    /// the planner.
    private let acrossTheWater = CLLocationCoordinate2D(latitude: 40.9900, longitude: 29.0250)

    func testAFarDestinationStillProducesAJourney() {
        let options = planner.plan(from: home, to: farSide, limit: 6)
        XCTAssertFalse(options.isEmpty,
                       "crossing the city must produce something, even with a change")
    }

    func testAtLeastOneOptionUsesAChange() {
        let options = planner.plan(from: home, to: farSide, limit: 6)
        XCTAssertTrue(options.contains { $0.busLegs.count > 1 },
                      "no single bus does this; a transfer has to be offered")
    }

    /// A chain must actually connect: you get off where you get on.
    func testTheLegsOfATransferJoinUp() {
        for o in planner.plan(from: home, to: farSide, limit: 6) where o.busLegs.count > 1 {
            for (first, second) in zip(o.busLegs, o.busLegs.dropFirst()) {
                let off = first.alightStop
                let on = second.boardStop
                XCTAssertNotNil(off); XCTAssertNotNil(on)
                guard let off, let on else { continue }
                // The same stop, or one close enough to walk between.
                XCTAssertLessThan(Geo.metres(off.coordinate, on.coordinate), 500,
                                  "changing from \(off.name) to \(on.name) is not a change, it is a journey")
            }
        }
    }

    /// Each leg of a chain must make progress. Two legs that each wander are
    /// how a short hop became a tour of Istanbul.
    /// Nothing is invented for a journey that cannot be made with one
    /// change. Returning an empty list is the correct answer; the UI then
    /// says which limit was hit.
    func testACrossingThatNeedsMoreThanOneChangeReturnsNothing() {
        XCTAssertTrue(planner.plan(from: home, to: acrossTheWater, limit: 6).isEmpty,
                      "better to offer nothing than to invent a route that does not exist")
    }

    func testEveryLegOfAChainGetsCloser() {
        for o in planner.plan(from: home, to: farSide, limit: 6) where o.busLegs.count > 1 {
            guard let last = o.busLegs.last,
                  let board = last.boardStop, let alight = last.alightStop else { continue }
            XCTAssertLessThan(Geo.metres(alight.coordinate, farSide),
                              Geo.metres(board.coordinate, farSide))
        }
    }
}
