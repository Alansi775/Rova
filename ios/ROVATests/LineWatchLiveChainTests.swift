import XCTest
import CoreLocation
@testable import ROVA

/// The whole line-watch chain, against a fleet that was really on the road.
///
/// Captured from the live backend on 2026-12-03: 32 vehicles on 76D, with the
/// güzergah each one reported. A rider standing at Avcılar İgdaş saw "looking
/// for a live bus" while the app's own status line said it held 32 of them, so
/// the failure is somewhere between holding a position and showing a card —
/// which is exactly the span no unit test covered.
@MainActor
final class LineWatchLiveChainTests: XCTestCase {

    private let avcilarIgdas = CLLocationCoordinate2D(latitude: 40.997766,
                                                      longitude: 28.713957)

    private let liveFleet: [(String,String,Double,Double,Double)] = [
    ("D-129","76D_G_D0",41.026168,28.6846256666667,151),
    ("D-115","76D_D_D7691",41.01158,28.69883,152),
    ("D-112","76D_D_D7691",41.0397043333333,28.9887953333333,152),
    ("D-061","76D_G_D0",41.0623765,28.6833006666667,152),
    ("D-111","76D_D_D0",40.99207,28.84455,152),
    ("D-125","76D_G_D0",41.03562,28.97701,153),
    ("D-110","76D_D_D0",40.9776095,28.7388953333333,153),
    ("D-117","76D_D_D0",40.99905,28.87601,154),
    ("D-127","76D_G_D0",40.9921496666667,28.8539988333333,154),
    ("D-118","76D_D_D0",41.0137173333333,28.9365041666667,154),
    ("D-113","76D_G_D7690",40.99849,28.8759,155),
    ("D-126","76D_G_D0",40.9840125,28.762543,155),
    ("D-119","76D_D_D0",41.0233715,28.963271,155),
    ("D-128","76D_G_D0",40.99889,28.71315,155),
    ("D-108","76D_D_D0",41.0127043333333,28.6964055,155),
    ("D-109","76D_D_D0",40.97983,28.73285,157),
    ("D-121","76D_D_D0",41.0399195,28.9888805,157),
    ("D-106","76D_D_D0",41.05757,28.67279,157),
    ("D-130","76D_G_D0",41.0570486666667,28.6719188333333,158),
    ("D-123","76D_G_D0",41.0010893333333,28.8844625,158),
    ("D-100","76D_G_D0",41.0623185,28.6834058333333,158),
    ("D-124","76D_G_D0",41.022565,28.961844,161),
    ("D-120","76D_D_D0",41.0403113333333,28.9865715,199),
    ("D-107","76D_D_D0",41.03286,28.6811093333333,218),
    ("D-122","76D_G_D0",41.0189911666667,28.6885431666667,1289497),
    ("D-116","76D_G_D0",41.01071,28.94386,1289498),
    ("D-114","76D_G_D0",41.01233,28.95345,1289498),
    ("D-104","76D_D_D0",41.06293,28.67914,1289499),
    ("D-105","76D_D_D0",41.0493095,28.6734961666667,1289500),
    ("D-102","76D_D_D0",41.05859,28.67269,1290815),
    ("D-103","76D_D_D0",41.0578801666667,28.6722806666667,1290818),
    ("D-101","76D_G_D0",41.01188,28.9534,1299754),
]

    private func fleet() -> [Vehicle] {
        liveFleet.map { id, pattern, lat, lon, age in
            Vehicle(doorNo: id, lat: lat, lon: lon, lineCode: "76D",
                    patternId: pattern, lineName: "76D", direction: "",
                    lastFix: Date().addingTimeInterval(-age), nearStopCode: nil)
        }
    }

    func testWatchingALineWithRealVehiclesProducesCards() async throws {
        let engine = JourneyEngine()
        let found = await engine.watchLine("76D", from: avcilarIgdas)
        XCTAssertTrue(found, "76D calls at Avcılar İgdaş")

        engine.injectForTesting(vehicles: fleet(), line: "76D")

        XCTAssertFalse(engine.busCards.isEmpty,
                       "32 vehicles on the line and no card: "
                       + "searching=\(engine.isSearchingForBus) "
                       + "options=\(engine.options.count) "
                       + "etas=\(engine.journeys.first?.allETAs.count ?? -1)")
        XCTAssertFalse(engine.isSearchingForBus,
                       "the pill must not claim to be looking once cards exist")
    }

    func testTheWatchedLinesBusesReachTheMap() async throws {
        let engine = JourneyEngine()
        _ = await engine.watchLine("76D", from: avcilarIgdas)
        engine.injectForTesting(vehicles: fleet(), line: "76D")

        XCTAssertFalse(engine.mapVehicles.isEmpty,
                       "the rider watched an empty map while 32 buses were "
                       + "running the line they asked for")
    }

    func testBothDirectionsAreOffered() async throws {
        let engine = JourneyEngine()
        _ = await engine.watchLine("76D", from: avcilarIgdas)
        let dirs = Set(engine.options.compactMap { o -> String? in
            guard let pid = o.busLegs.first?.patternId else { return nil }
            return TransitStore.shared.patterns[pid]?.direction
        })
        // Picking one direction by whichever kerb is nearer is how a rider
        // ends up watching an empty screen while every running bus is on the
        // other variant.
        XCTAssertEqual(dirs.count, 2,
                       "both directions must be offered; got \(dirs)")
    }

    func testNamingALineWithADestinationKeepsOnlyThatLine() async throws {
        let engine = JourneyEngine()
        // Avcılar to İncirli — the journey from the rider's own screenshot.
        await engine.plan(from: avcilarIgdas,
                          to: CLLocationCoordinate2D(latitude: 40.9997,
                                                     longitude: 28.8669))
        guard !engine.options.isEmpty else {
            throw XCTSkip("the planner found no journey for this pair")
        }
        let someLine = try XCTUnwrap(engine.options.first?.lineCodes.first)

        XCTAssertTrue(engine.restrictToLine(someLine))
        XCTAssertEqual(engine.lineFilter, someLine)
        XCTAssertFalse(engine.options.isEmpty, "filtering must not empty the screen")
        for o in engine.options {
            XCTAssertTrue(o.lineCodes.contains(someLine),
                          "\(o.lineCodes) survived a filter for \(someLine)")
        }
    }

    func testALineThatServesNoJourneyIsRefusedNotSubstituted() async throws {
        let engine = JourneyEngine()
        await engine.plan(from: avcilarIgdas,
                          to: CLLocationCoordinate2D(latitude: 40.9997,
                                                     longitude: 28.8669))
        guard !engine.options.isEmpty else { throw XCTSkip("no journey") }
        let before = engine.options.count

        // The rider believes this line gets them there. Quietly showing them
        // a different bus would let them act on a belief we know is wrong.
        XCTAssertFalse(engine.restrictToLine("ZZZQ"))
        XCTAssertNil(engine.lineFilter)
        XCTAssertEqual(engine.options.count, before)
    }
}
