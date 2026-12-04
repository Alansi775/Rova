import XCTest
import CoreLocation
@testable import ROVA

/// Once Start is pressed, the rider's phone is the instrument.
///
/// Written after a return journey on 2026-12-03 where the app placed the rider
/// five stops behind where they were, never raised the Lock Screen activity,
/// and announced nothing at all. Every one of those followed from the same
/// belief: that the app should wait to *observe* boarding from İETT's fix
/// rather than take the rider at their word.
@MainActor
final class AboardTrackingTests: XCTestCase {

    private func engineOnARide() -> (JourneyEngine, JourneyLeg)? {
        let engine = JourneyEngine()
        let planner = JourneyPlanner(store: TransitStore.shared)
        let home = DefaultJourney.origin.coordinate
        let away = DefaultJourney.destination.coordinate
        guard let option = planner.plan(from: home, to: away, limit: 3)
            .first(where: { $0.busLegs.count == 1 }),
              let leg = option.busLegs.first,
              let line = leg.lineCode, let board = leg.boardStop else { return nil }

        engine.acceptOptionsForTesting([option], origin: home)
        // A vehicle still well short of the boarding stop, as İETT would
        // report it while the rider is already sitting on the bus.
        let behind = Vehicle(doorNo: "D-1", lat: board.lat - 0.02, lon: board.lon - 0.02,
                             lineCode: line, patternId: leg.patternId ?? "",
                             lineName: line, direction: "",
                             lastFix: Date(), nearStopCode: nil)
        engine.injectForTesting(vehicles: [behind], line: line)
        return (engine, leg)
    }

    func testStartMeansAboardWhateverTheFleetFeedSays() throws {
        guard let (engine, _) = engineOnARide() else { throw XCTSkip("no single-leg journey") }
        engine.startTrip("D-1")
        XCTAssertEqual(engine.onBoardDoorNo, "D-1",
                       "Start is the rider saying they are on this bus")
        XCTAssertEqual(engine.tripPhase, .riding,
                       "the vehicle's fix is behind; the rider is not")
    }

    func testProgressSurvivesTheFeedGoingSilent() throws {
        guard let (engine, leg) = engineOnARide() else { throw XCTSkip("no single-leg journey") }
        guard let board = leg.boardStop else { throw XCTSkip("no boarding stop") }
        engine.startTrip("D-1")
        engine.locationProvider = { board.coordinate }

        // No usable position for the bus at all: out of signal, or İETT quiet.
        // The route is on the device and the position is the phone's, so
        // neither may be gated on a network.
        engine.injectForTesting(vehicles: [], line: leg.lineCode ?? "")
        XCTAssertNotNil(engine.tripProgress,
                        "a rider with no signal still knows where they are")
        XCTAssertEqual(engine.tripPhase, .riding)
    }

    func testProgressFollowsTheRiderNotTheVehicle() throws {
        guard let (engine, leg) = engineOnARide() else { throw XCTSkip("no single-leg journey") }
        guard let board = leg.boardStop, let alight = leg.alightStop else {
            throw XCTSkip("no stops")
        }
        engine.startTrip("D-1")

        engine.locationProvider = { board.coordinate }
        let atStart = engine.tripProgress?.stopsRemaining

        // The rider has moved most of the way; the vehicle's fix has not.
        engine.locationProvider = { alight.coordinate }
        let nearEnd = engine.tripProgress?.stopsRemaining

        let a = try XCTUnwrap(atStart), b = try XCTUnwrap(nearEnd)
        XCTAssertLessThan(b, a,
                          "moving along the route must reduce the stops left; "
                          + "got \(a) then \(b)")
    }
}
