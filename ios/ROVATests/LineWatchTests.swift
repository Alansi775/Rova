import XCTest
import CoreLocation
@testable import ROVA

/// Watching a line by name, with no destination.
///
/// Everything here runs against the bundled database, so it asserts on real
/// İETT geometry rather than on a fixture built to agree with the code.
final class LineWatchTests: XCTestCase {

    /// Avcılar, where the Metrobüs platform is a couple of metres away.
    private let avcilar = CLLocationCoordinate2D(latitude: 40.9793, longitude: 28.7215)

    func testTypingALineCodeOffersThatLineFirst() {
        let hits = LineWatch.lines(matching: "34")
        XCTAssertEqual(hits.first?.code, "34",
                       "an exact code must lead; got \(hits.prefix(4).map(\.code))")
        XCTAssertTrue(hits.count > 1, "34 has variants; got \(hits.map(\.code))")
    }

    func testOneCharacterIsEnoughToOfferLines() {
        XCTAssertFalse(LineWatch.lines(matching: "7").isEmpty,
                       "a line code is typed exactly and should match from the first key")
    }

    func testCodesAreMatchedOnPrefixNotSubstring() {
        let hits = LineWatch.lines(matching: "76D").map(\.code)
        XCTAssertEqual(hits.first, "76D")
        XCTAssertFalse(hits.contains { !$0.hasPrefix("76D") },
                       "prefix match only; got \(hits)")
    }

    func testWatchingALineBuildsARideToTheEndOfTheRoute() throws {
        let option = try XCTUnwrap(LineWatch.option(line: "34", from: avcilar),
                                  "the Metrobüs passes Avcılar")
        let bus = try XCTUnwrap(option.busLegs.first)

        XCTAssertEqual(bus.lineCode, "34")
        XCTAssertNotNil(bus.patternId, "the map needs a pattern to draw")

        let board = try XCTUnwrap(bus.boardStop)
        let alight = try XCTUnwrap(bus.alightStop)
        XCTAssertNotEqual(board.code, alight.code,
                          "a ride from a stop to itself is not a ride")

        // The whole line is what the rider asked to see, so the alighting stop
        // is the terminus: the last stop of the pattern, not a guess.
        let stops = TransitStore.shared.patternStops(try XCTUnwrap(bus.patternId))
        XCTAssertEqual(alight.code, stops.last?.stopCode,
                       "the ride must run to the end of the route")

        XCTAssertGreaterThan(bus.seconds, 60, "ride time comes from the timetable")

        // The route drawn has to be a route, not the last hop before a
        // terminus. The nearest stop on a line is as often near the end of a
        // run as the start — at Avcılar the nearest stop on 34 is the one
        // before the last — and boarding there is a two-stop ride on a bus
        // that is about to finish. A rider asking "where is my 34" is asking
        // about the one that takes them somewhere.
        XCTAssertGreaterThanOrEqual(bus.shape.count, stops.count / 4,
                                    "most of the route must still be ahead; got "
                                    + "\(bus.shape.count) of \(stops.count) stops")
        XCTAssertGreaterThan(bus.intermediateStops, 1,
                             "a two-stop hop to the terminus is not what was asked for")
    }

    func testTheBoardingStopIsOnThePatternItNames() throws {
        let option = try XCTUnwrap(LineWatch.option(line: "34", from: avcilar))
        let bus = try XCTUnwrap(option.busLegs.first)
        let pattern = try XCTUnwrap(bus.patternId)
        let board = try XCTUnwrap(bus.boardStop)

        // The failure this guards against is subtle and total: board a stop
        // the vehicles do not call at and the rider watches buses that can
        // never arrive, with nothing on screen admitting it.
        let codes = TransitStore.shared.patternStops(pattern).map(\.stopCode)
        XCTAssertTrue(codes.contains(board.code),
                      "boarding stop \(board.code) is not on pattern \(pattern)")
    }

    func testTheBoardingStopIsTheNearestOneWeCouldHavePicked() throws {
        let option = try XCTUnwrap(LineWatch.option(line: "34", from: avcilar))
        let board = try XCTUnwrap(option.busLegs.first?.boardStop)
        let chosen = Geo.metres(avcilar, board.coordinate)

        // Nothing on any pattern of this line may be nearer than what we chose
        // — among the stops that are actually eligible. Stops near the end of
        // a run are excluded on purpose: see LineWatch.option.
        for pattern in TransitStore.shared.patterns(ofLine: "34") {
            let stops = TransitStore.shared.patternStops(pattern.id)
            let needAhead = max(2, stops.count / 4)
            for (i, ps) in stops.enumerated()
            where stops.count - i - 1 >= needAhead {
                guard let s = TransitStore.shared.stop(ps.stopCode) else { continue }
                XCTAssertGreaterThanOrEqual(
                    Geo.metres(avcilar, s.coordinate), chosen - 1,
                    "\(s.name) is nearer than the stop we chose (\(board.name))")
            }
        }
    }

    func testALineThatDoesNotComePastHereIsRefusedRatherThanFaked() {
        // Far side of the city from the Metrobüs corridor.
        let kadikoy = CLLocationCoordinate2D(latitude: 40.9900, longitude: 29.0270)
        XCTAssertNil(LineWatch.option(line: "34", from: kadikoy),
                     "a line with no stop within walking distance must return "
                     + "nil, not a journey beginning with a walk across Istanbul")
    }

    func testAnUnknownCodeMatchesNothing() {
        XCTAssertTrue(LineWatch.lines(matching: "ZZZQ").isEmpty)
        XCTAssertNil(LineWatch.option(line: "ZZZQ", from: avcilar))
    }
}
