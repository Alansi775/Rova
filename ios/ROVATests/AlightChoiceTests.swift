import XCTest
import CoreLocation
@testable import ROVA

/// Getting off somewhere other than where the planner decided, and leaving a
/// clean engine behind when the trip ends.
@MainActor
final class AlightChoiceTests: XCTestCase {

    private func ridingEngine() -> (JourneyEngine, JourneyLeg)? {
        let engine = JourneyEngine()
        let planner = JourneyPlanner(store: TransitStore.shared)
        let home = DefaultJourney.origin.coordinate
        guard let option = planner.plan(from: home,
                                        to: DefaultJourney.destination.coordinate,
                                        limit: 6)
            .first(where: { !$0.busLegs.isEmpty }),
              let leg = option.busLegs.first, let line = leg.lineCode,
              let board = leg.boardStop else { return nil }
        engine.acceptOptionsForTesting([option], origin: home)
        engine.injectForTesting(vehicles: [
            Vehicle(doorNo: "D-1", lat: board.lat - 0.01, lon: board.lon - 0.01,
                    lineCode: line, patternId: leg.patternId ?? "", lineName: line,
                    direction: "", lastFix: Date(), nearStopCode: nil)
        ], line: line)
        engine.startTrip("D-1")
        return (engine, leg)
    }

    func testTheRiderCanGetOffEarlierOnTheSameBus() throws {
        guard let (engine, leg) = ridingEngine() else { throw XCTSkip("no journey") }
        let stops = engine.tripStops()
        guard stops.count >= 3 else { throw XCTSkip("too few stops") }
        let earlier = stops[stops.count - 2]

        XCTAssertTrue(engine.chooseAlightStop(earlier.code))
        XCTAssertEqual(engine.effectiveAlightStop?.code, earlier.code)
        // The ride itself must not change: same bus, same trip.
        XCTAssertEqual(engine.tripDoorNo, "D-1")
        XCTAssertEqual(engine.onBoardDoorNo, "D-1")
        XCTAssertEqual(engine.tripStops().last?.code, earlier.code,
                       "the list must now end where the rider said")
        _ = leg
    }

    func testAStopBehindYouIsRefused() throws {
        guard let (engine, leg) = ridingEngine() else { throw XCTSkip("no journey") }
        guard let board = leg.boardStop else { throw XCTSkip("no board stop") }
        // Counting down to a stop already behind is not a useful answer.
        XCTAssertFalse(engine.chooseAlightStop(board.code))
        XCTAssertNil(engine.chosenAlightStopCode)
    }

    func testTheStopListSurvivesTheFeedGoingSilent() throws {
        guard let (engine, leg) = ridingEngine() else { throw XCTSkip("no journey") }
        XCTAssertFalse(engine.tripStops().isEmpty)
        // The stops and their order come from the bundle; only the predicted
        // times need a vehicle. Losing the feed must not blank the list on a
        // rider who can see perfectly well where they are.
        engine.injectForTesting(vehicles: [], line: leg.lineCode ?? "")
        XCTAssertFalse(engine.tripStops().isEmpty,
                       "the stop list must not need a network")
    }

    func testEndingATripLeavesNothingBehind() throws {
        guard let (engine, _) = ridingEngine() else { throw XCTSkip("no journey") }
        _ = engine.chooseAlightStop(engine.tripStops().last?.code ?? "")
        engine.endTrip()

        // Everything the finished journey filled must go with it, or the next
        // destination plans into a half-populated engine and shows nothing —
        // which the rider could only clear by force-quitting the app.
        XCTAssertNil(engine.tripDoorNo)
        XCTAssertNil(engine.onBoardDoorNo)
        XCTAssertNil(engine.chosenAlightStopCode)
        XCTAssertNil(engine.lineFilter)
        XCTAssertNil(engine.watchedLineCode)
        XCTAssertTrue(engine.options.isEmpty)
        XCTAssertTrue(engine.busCards.isEmpty)
        XCTAssertTrue(engine.tripStops().isEmpty)
    }
}

/// The Lock Screen bar measures the whole ride, not the gap between stops.
@MainActor
final class JourneyFractionTests: XCTestCase {
    func testTheBarMeasuresTheWholeRide() throws {
        let engine = JourneyEngine()
        let planner = JourneyPlanner(store: TransitStore.shared)
        let home = DefaultJourney.origin.coordinate
        guard let option = planner.plan(from: home,
                                        to: DefaultJourney.destination.coordinate,
                                        limit: 6).first(where: { !$0.busLegs.isEmpty }),
              let leg = option.busLegs.first, let line = leg.lineCode,
              let board = leg.boardStop, let alight = leg.alightStop else {
            throw XCTSkip("no journey")
        }
        engine.acceptOptionsForTesting([option], origin: home)
        engine.injectForTesting(vehicles: [
            Vehicle(doorNo: "D-1", lat: board.lat, lon: board.lon, lineCode: line,
                    patternId: leg.patternId ?? "", lineName: line, direction: "",
                    lastFix: Date(), nearStopCode: nil)
        ], line: line)
        engine.startTrip("D-1")

        engine.locationProvider = { board.coordinate }
        let atStart = try XCTUnwrap(engine.tripProgress?.journeyFraction)
        engine.locationProvider = { alight.coordinate }
        let atEnd = try XCTUnwrap(engine.tripProgress?.journeyFraction)

        // A bar built from the between-stops fraction empties again at every
        // stop, so it never shows the journey getting shorter — which is the
        // only thing it is glanced at for.
        XCTAssertLessThan(atStart, 0.2, "barely started at the boarding stop")
        XCTAssertGreaterThan(atEnd, 0.8, "nearly full at the alighting stop")
        XCTAssertGreaterThan(atEnd, atStart)
    }
}
