import SwiftUI
import MapKit

struct JourneyMapView: View {
    @EnvironmentObject var engine: JourneyEngine
    @EnvironmentObject var settings: Settings
    @EnvironmentObject var location: LocationService
    @StateObject private var walks = WalkRouteCache()
    private let store = TransitStore.shared
    /// Geometry captured at the moment Start was pressed, so the drawn route
    /// stays put for the whole trip.
    @State private var frozenShapes: [String: [CLLocationCoordinate2D]] = [:]

    /// How much of a newly chosen route has been drawn, 0...1.
    ///
    /// A route that simply appears gives no sense of direction — which end is
    /// the start, and which way the bus runs, have to be worked out from the
    /// pins. Drawing it from the boarding stop outwards answers both before
    /// the rider has finished looking at it.
    ///
    /// It runs once per journey and only on first appearance. A route that
    /// redrew itself on every live update would be a distraction on a moving
    /// bus, and would hide the one motion that matters — the vehicle's.
    @State private var drawProgress: Double = 1
    @State private var drawnJourneyID: UUID?

    /// Offset of the dash pattern on a route with no live bus on it, in
    /// points. Crawling the dashes along the line says "still looking" with
    /// the route itself, so the answer is where the rider is already looking
    /// rather than only in a label at the bottom of the screen.
    ///
    /// It is driven by a timer that exists *only while searching* — an
    /// always-on 15 Hz tick to animate something nobody is waiting for would
    /// cost battery on a phone in a pocket for the whole ride.
    @State private var dashPhase: CGFloat = 0
    @State private var searchTimer: Timer?
    @EnvironmentObject var motion: VehicleAnimator

    @Binding var camera: MapCameraPosition
    /// Reports the visible region so the caller can follow a vehicle without
    /// overriding the zoom the user has chosen.
    var onCameraChange: ((CLLocationCoordinate2D, MKCoordinateSpan) -> Void)? = nil
    /// True while the user is manipulating the map; following pauses then.
    var onInteractionChange: ((Bool) -> Void)? = nil
    var onTapMap: (CLLocationCoordinate2D) -> Void

    private var journey: LiveJourney? { engine.focusedJourney }

    var body: some View {
        MapReader { proxy in
            Map(position: $camera, interactionModes: .all) {
                UserAnnotation()

                if let j = journey {
                    routeContent(j)
                }

                // Riding it: the road still ahead of you, ending where you
                // get off. This is the question once you are on board.
                if engine.onBoardDoorNo != nil {
                    let ahead = engine.rideAheadEndpoints().map {
                        Geo.sliceBetween(drawnRouteForFocusedLeg, from: $0.0, to: $0.1)
                    } ?? []
                    if ahead.count >= 2 {
                        MapPolyline(coordinates: ahead)
                            .stroke(RV.Color.live.opacity(0.28),
                                    style: .init(lineWidth: 14, lineCap: .round, lineJoin: .round))
                        MapPolyline(coordinates: ahead)
                            .stroke(RV.Color.live,
                                    style: .init(lineWidth: 6, lineCap: .round, lineJoin: .round))
                    }
                }

                // The bus you tapped: the stretch it still has to cover to
                // reach you, so the route to your destination is one line you
                // can follow with a finger.
                if let door = engine.trackedVehicleDoorNo, engine.onBoardDoorNo == nil {
                    let approach = engine.approachEndpoints(forVehicle: door).map {
                        Geo.sliceBetween(drawnRouteForFocusedLeg, from: $0.0, to: $0.1)
                    } ?? []
                    if approach.count >= 2 {
                        MapPolyline(coordinates: approach)
                            .stroke(RV.Color.live.opacity(0.30),
                                    style: .init(lineWidth: 13, lineCap: .round, lineJoin: .round))
                        MapPolyline(coordinates: approach)
                            .stroke(RV.Color.live,
                                    style: .init(lineWidth: 5, lineCap: .round, lineJoin: .round,
                                                 dash: [14, 9]))
                    }
                }

                ForEach(shownVehicles) { d in
                    Annotation("", coordinate: onBoardCoordinate(d), anchor: .center) {
                        VehicleMarker(display: d,
                                      tracked: d.doorNo == engine.trackedVehicleDoorNo)
                            .onTapGesture {
                                Haptic.select()
                                if engine.trackedVehicleDoorNo == d.doorNo {
                                    engine.trackedVehicleDoorNo = nil
                                } else {
                                    engine.selectVehicle(d.doorNo)
                                }
                            }
                    }
                    .annotationTitles(.hidden)
                }

                if engine.tripDoorNo != nil {
                    ForEach(engine.tripStops()) { st in
                        Annotation("", coordinate: st.coordinate, anchor: .center) {
                            TripStopMarker(stop: st)
                        }
                        .annotationTitles(.hidden)
                    }
                }

                Annotation("", coordinate: settings.home.coordinate, anchor: .bottom) {
                    EndpointMarker(symbol: "house.fill", tint: RV.Color.ink, label: settings.home.name)
                }
                if !settings.destination.name.isEmpty {
                    Annotation("", coordinate: settings.destination.coordinate, anchor: .bottom) {
                        EndpointMarker(symbol: "flag.checkered", tint: RV.Color.accent, label: settings.destination.name)
                    }
                }
            }
            .mapStyle(.standard(pointsOfInterest: .excludingAll, showsTraffic: false))
            .mapControls { MapCompass(); MapScaleView() }
            .onTapGesture { pt in
                if let c = proxy.convert(pt, from: .local) { onTapMap(c) }
            }
            .onMapCameraChange(frequency: .continuous) { ctx in
                onCameraChange?(ctx.region.center, ctx.region.span)
            }
            // While a finger is on the map, nothing moves it but the finger.
            .simultaneousGesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { _ in onInteractionChange?(true) }
                    .onEnded { _ in onInteractionChange?(false) })
        }
        .onChange(of: journey?.option.id) { _, id in
            requestWalks()
            animateRouteIn(id)
        }
        .onChange(of: engine.tripDoorNo) { _, trip in
            guard trip != nil else { frozenShapes = [:]; return }
            var frozen: [String: [CLLocationCoordinate2D]] = [:]
            for leg in journey?.option.busLegs ?? [] {
                guard let pid = leg.patternId else { continue }
                frozen[pid] = store.realShape(pid) ?? leg.shape
            }
            frozenShapes = frozen
        }
        .onAppear {
            requestWalks()
            animateRouteIn(journey?.option.id)
            setSearchAnimation(engine.isSearchingForBus)
        }
        .onChange(of: engine.isSearchingForBus) { _, on in setSearchAnimation(on) }
        .onDisappear { setSearchAnimation(false) }
    }

    /// Start or stop the crawling dash, and nothing in between.
    ///
    /// The timer is created when the search begins and invalidated the moment
    /// a bus reports in, so a phone in a pocket on a forty-minute ride is not
    /// waking fifteen times a second to redraw a line that is no longer
    /// dashed.
    private func setSearchAnimation(_ on: Bool) {
        guard on else {
            searchTimer?.invalidate()
            searchTimer = nil
            dashPhase = 0
            return
        }
        guard searchTimer == nil else { return }
        searchTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15.0,
                                           repeats: true) { _ in
            Task { @MainActor in
                // One dash plus one gap is 19 points; wrapping there keeps the
                // crawl seamless instead of snapping back.
                dashPhase = (dashPhase - 1.4).truncatingRemainder(dividingBy: 19)
            }
        }
    }

    /// Once a trip is running the map is about one bus, so the rest go away.
    ///
    /// And once the rider is on that bus, it is drawn where *they* are.
    ///
    /// They are inside it, so there is only one honest place for the marker,
    /// and İETT's fix is not it: on 2026-12-03 the rider watched their own
    /// blue dot sit five stops ahead of the bus they were sitting in. Two
    /// markers for one vehicle, disagreeing, with the wrong one driving the
    /// warnings.
    private var shownVehicles: [VehicleDisplay] {
        guard let trip = engine.tripDoorNo else { return motion.displays }
        let own = motion.displays.filter { $0.doorNo == trip }
        guard engine.onBoardDoorNo == trip,
              let here = location.current?.coordinate else { return own }
        return own.map { d in
            var moved = d
            moved.coordinate = here
            // The lead is the gap between the marker and the last confirmed
            // fix. There is no gap now: this *is* the confirmed position.
            moved.leadMetres = 0
            return moved
        }
    }

    /// The route İETT publishes for this pattern.
    ///
    /// This used to ask Apple Maps for driving directions between consecutive
    /// stops and stitch them together, because the project believed no
    /// published geometry existed. It does: it is on İstanbul's open data
    /// portal, it covers 2 868 of our 2 876 patterns, and it is now in the
    /// bundled database. The drawn line is the bus's real alignment, resolved
    /// instantly and completely, so it cannot arrive half-built or break in
    /// the middle the way a stitched car route did.
    ///
    /// Timing is untouched: it still comes from the stop sequence and the
    /// schedule. This changes only what is drawn.
    private func busShape(_ leg: JourneyLeg) -> [CLLocationCoordinate2D] {
        guard let pid = leg.patternId, leg.shape.count >= 2 else { return leg.shape }
        if let real = store.realShape(pid) {
            // Only the stretch the rider is actually on. Drawing the whole
            // güzergah put a 34 km line across the map for a four-stop hop,
            // most of it road this journey never touches — and it buried the
            // part that matters among the part that does not.
            // The rider's own choice of where to get off, when they made
            // one. Reading the leg's stop meant tapping an earlier stop
            // changed the countdown and the warnings but left the map still
            // drawing the road past it, which is the app disagreeing with
            // itself on the one screen the rider is looking at.
            if let board = leg.boardStop,
               let alight = engine.effectiveAlightStop ?? leg.alightStop {
                let ride = Geo.sliceBetween(real, from: board.coordinate,
                                            to: alight.coordinate)
                if ride.count >= 2 { return ride }
            }
            return real
        }
        // No published alignment for this pattern (eight of them are İETT
        // free-text notes stored in the code column). Fall back to the stop
        // sequence, which is honest about being a skeleton, rather than to a
        // car route pretending to be a bus.
        if engine.tripDoorNo != nil, let frozen = frozenShapes[pid] { return frozen }
        return leg.shape
    }

    /// The leading part of a route, while it is being drawn in.
    private func revealed(_ shape: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        guard drawProgress < 1, shape.count >= 2 else { return shape }
        let cum = Geo.cumulative(shape)
        guard let total = cum.last, total > 1 else { return shape }
        let to = max(1, total * drawProgress)
        let part = Geo.slice(shape, cumulative: cum, from: 0, to: to)
        return part.count >= 2 ? part : Array(shape.prefix(2))
    }

    /// Draw the route in, once, when a different journey is chosen.
    private func animateRouteIn(_ id: UUID?) {
        guard let id, id != drawnJourneyID else { return }
        drawnJourneyID = id
        drawProgress = 0
        withAnimation(.easeOut(duration: 0.85)) { drawProgress = 1 }
    }

    /// Where the followed bus is now, to the stop the rider boards at.
    ///
    /// Nil once the rider is aboard — at that point the bus is not coming to
    /// them any more, and leaving it drawn would be describing a journey that
    /// has already happened.
    private func approachToBoardingStop() -> [CLLocationCoordinate2D]? {
        guard engine.onBoardDoorNo == nil, engine.riderIsAboard == false,
              let door = engine.trackedVehicleDoorNo ?? engine.tripDoorNo,
              let leg = journey?.option.busLegs.first,
              let pid = leg.patternId, let board = leg.boardStop,
              let here = engine.motion.display(doorNo: door)?.coordinate,
              let shape = store.realShape(pid) else { return nil }
        let run = Geo.sliceBetween(shape, from: here, to: board.coordinate)
        // An empty slice means the bus is already past the stop; nothing to
        // draw, and nothing invented to fill the gap.
        return run.count >= 2 ? run : nil
    }

    /// The ride split at the bus: behind it, and ahead of it.
    private func travelledAndRemaining(_ leg: JourneyLeg)
        -> (travelled: [CLLocationCoordinate2D], remaining: [CLLocationCoordinate2D])? {
        guard let p = engine.tripProgress, let pid = leg.patternId else { return nil }
        let shape = store.realShape(pid) ?? leg.shape
        guard shape.count >= 2 else { return nil }
        let cum = Geo.cumulative(shape)
        guard let total = cum.last, total > 1 else { return nil }
        let here = min(max(0, p.metresAlong), total)
        let travelled = Geo.slice(shape, cumulative: cum, from: 0, to: here)
        let remaining = Geo.slice(shape, cumulative: cum, from: here, to: total)
        guard remaining.count >= 2 else { return nil }
        return (travelled, remaining)
    }

    private var drawnRouteForFocusedLeg: [CLLocationCoordinate2D] {
        guard let leg = journey?.option.busLegs.first else { return [] }
        return busShape(leg)
    }

    /// The bus you are riding is exactly where your phone is. İETT's fix for
    /// it can be a minute old and a few hundred metres behind; your own GPS is
    /// the better truth, and it is yours, so ROVA uses it while you are aboard.
    private func onBoardCoordinate(_ d: VehicleDisplay) -> CLLocationCoordinate2D {
        guard engine.onBoardDoorNo == d.doorNo, let me = location.current else { return d.coordinate }
        return me.coordinate
    }

    @MapContentBuilder
    private func routeContent(_ j: LiveJourney) -> some MapContent {
        ForEach(j.option.legs) { leg in
            if leg.kind == .bus, engine.tripDoorNo != nil,
               let split = travelledAndRemaining(leg) {
                // While a trip is running the route is drawn once, in two
                // colours: what you have already ridden, and what is still
                // ahead. The split point is the bus's measured position on
                // the road, so the boundary moves because the bus moved.
                MapPolyline(coordinates: split.remaining)
                    .stroke(RV.Color.accent.opacity(0.26),
                            style: .init(lineWidth: 12, lineCap: .round, lineJoin: .round))
                MapPolyline(coordinates: split.remaining)
                    .stroke(RV.Color.accent,
                            style: .init(lineWidth: 6, lineCap: .round, lineJoin: .round))
                if split.travelled.count >= 2 {
                    // The part already ridden stays the bus's colour, just
                    // quieter. It used to be grey — all but identical to the
                    // dotted grey of a walking leg, so the two read as the
                    // same thing on a map where telling them apart is the
                    // whole point. Colour means bus; grey means on foot.
                    MapPolyline(coordinates: split.travelled)
                        .stroke(RV.Color.accent.opacity(0.40),
                                style: .init(lineWidth: 6, lineCap: .round, lineJoin: .round))
                }
            } else if leg.kind == .bus {
                let drawn = revealed(busShape(leg))
                // A solid line is a claim that a bus is coming along it. When
                // nothing on the line is reporting a position, the alignment
                // is still true — İETT publishes it, the bus does run that way
                // — but it is the timetable, not an arrival. It is drawn
                // dashed and muted so the map never shows a confident route
                // under the words "No live bus to follow".
                let live = engine.hasLiveVehicle(onLine: leg.lineCode ?? "")
                MapPolyline(coordinates: drawn)
                    .stroke(RV.Color.accent.opacity(live ? 0.28 : 0.10),
                            style: .init(lineWidth: 11, lineCap: .round, lineJoin: .round))
                // Still the bus's colour when nothing is running, only
                // dashed and faded: the dash says "timetable, not an
                // arrival", while the colour keeps it from being mistaken
                // for a walk.
                MapPolyline(coordinates: drawn)
                    .stroke(live ? RV.Color.accent : RV.Color.accent.opacity(0.55),
                            style: .init(lineWidth: live ? 5 : 4, lineCap: .round,
                                         lineJoin: .round,
                                         dash: live ? [] : [10, 9],
                                         // Crawls only while ROVA is actually
                                         // waiting on a position. A route that
                                         // is dashed because the line has
                                         // stopped running for the night is
                                         // still, because nothing is coming.
                                         dashPhase: live ? 0 : dashPhase))
            } else if leg.shape.count >= 2 {
                // Walking: grey, thin, round dots. Deliberately the least
                // like a bus route of anything drawn here.
                MapPolyline(coordinates: walks.path(leg.shape[0], leg.shape[1]) ?? leg.shape)
                    .stroke(RV.Color.inkMuted,
                            style: .init(lineWidth: 4, lineCap: .round, dash: [1, 9]))
            }
        }
        // The stretch the chosen bus still has to cover before it reaches
        // the stop you board at, drawn in the live colour.
        //
        // It answers the question the countdown cannot: not "four minutes",
        // but *where those four minutes are* — which turn it is on, whether
        // it has cleared the junction, how much road is left. A rider
        // watching a bus approach wants the road, not the number.
        if let approach = approachToBoardingStop() {
            MapPolyline(coordinates: approach)
                .stroke(RV.Color.live.opacity(0.30),
                        style: .init(lineWidth: 11, lineCap: .round, lineJoin: .round))
            MapPolyline(coordinates: approach)
                .stroke(RV.Color.live,
                        style: .init(lineWidth: 5, lineCap: .round, lineJoin: .round))
        }

        // You, on the route. Not a bus marker somewhere near the road, but a
        // point on the line itself, between the stop you have left and the
        // one you are coming to.
        if let p = engine.tripProgress {
            Annotation("", coordinate: p.coordinate, anchor: .center) {
                TripProgressDot()
            }
            .annotationTitles(.hidden)
        }
        ForEach(j.option.busLegs) { leg in
            if let b = leg.boardStop {
                Annotation("", coordinate: b.coordinate, anchor: .center) {
                    StopMarker(kind: .board, line: leg.lineCode ?? "")
                }
                .annotationTitles(.hidden)
            }
            if let a = leg.alightStop {
                Annotation("", coordinate: a.coordinate, anchor: .center) {
                    StopMarker(kind: .alight, line: leg.lineCode ?? "")
                }
                .annotationTitles(.hidden)
            }
        }
    }

    private func requestWalks() {
        guard let j = journey else { return }
        for leg in j.option.legs where leg.kind == .walk && leg.shape.count >= 2 {
            walks.request(leg.shape[0], leg.shape[1])
        }
    }
}

// MARK: - Markers

/// A bus on the map: where it is, and which way it is pointing.
struct VehicleMarker: View {
    let display: VehicleDisplay
    var tracked: Bool

    private var state: DataState { .forFix(age: display.fixAge) }
    private var moving: Bool { (display.speedKmh ?? 0) > 3 }
    private var mode: TransitMode { .of(line: display.vehicle.lineCode) }

    var body: some View {
        ZStack {
            if tracked {
                Circle().fill(state.tint.opacity(0.16)).frame(width: 52, height: 52)
            }
            // Direction of travel, drawn outside the dot so it reads at a glance.
            Image(systemName: "arrowtriangle.up.fill")
                .font(.system(size: 9, weight: .black))
                .foregroundStyle(state.tint)
                .offset(y: tracked ? -24 : -21)
                .rotationEffect(.degrees(display.bearing), anchor: .center)
                .opacity(moving ? 1 : 0.35)

            // The body carries the *mode*, so a Metrobüs is recognisable at a
            // glance. Freshness is the ring around it — two different facts,
            // two different channels, neither able to be mistaken for the
            // other. Colouring the body by freshness made every vehicle look
            // alike and hid which system you were actually looking at.
            Circle()
                .fill(mode.tint)
                .frame(width: tracked ? 32 : 27, height: tracked ? 32 : 27)
                .overlay(Circle().strokeBorder(state.tint, lineWidth: 3))
                .shadow(color: .black.opacity(0.3), radius: 5, y: 2)
            Image(systemName: moving ? "bus.fill" : "bus")
                .font(.system(size: tracked ? 14 : 12, weight: .bold))
                .foregroundStyle(mode.tint == RV.Color.ink ? RV.Color.onInk : .white)
        }
        .frame(width: 56, height: 56)
        .contentShape(Circle())
        .animation(.easeInOut(duration: 0.25), value: tracked)
        .animation(.easeInOut(duration: 0.6), value: display.bearing)
    }
}

/// A stop on the bus you are following: named when it still matters, a dot
/// once it is behind you.
struct TripStopMarker: View {
    let stop: TripStop
    private var tint: Color {
        stop.isAlight ? RV.Color.live : (stop.isBoard ? RV.Color.accent : RV.Color.inkMuted)
    }
    var body: some View {
        VStack(spacing: 2) {
            ZStack {
                Circle().fill(RV.Color.canvas).frame(width: stop.passed ? 8 : 13,
                                                     height: stop.passed ? 8 : 13)
                Circle().strokeBorder(stop.passed ? RV.Color.inkFaint : tint,
                                      lineWidth: stop.passed ? 2 : 3.5)
                    .frame(width: stop.passed ? 8 : 13, height: stop.passed ? 8 : 13)
            }
            if !stop.passed && (stop.isBoard || stop.isAlight) {
                Text(stop.name)
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(RV.Color.canvas.opacity(0.9), in: Capsule())
                    .fixedSize()
            }
        }
        .opacity(stop.passed ? 0.55 : 1)
    }
}

struct StopMarker: View {
    enum Kind { case board, alight }
    let kind: Kind
    let line: String
    var body: some View {
        ZStack {
            Circle().fill(RV.Color.canvas).frame(width: 18, height: 18)
            Circle().strokeBorder(kind == .board ? RV.Color.accent : RV.Color.ink, lineWidth: 4)
                .frame(width: 18, height: 18)
        }
        .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
    }
}

struct EndpointMarker: View {
    let symbol: String
    let tint: Color
    let label: String
    var body: some View {
        VStack(spacing: 3) {
            ZStack {
                Circle().fill(RV.Color.canvas)
                    .frame(width: 30, height: 30)
                    .shadow(color: .black.opacity(0.25), radius: 5, y: 2)
                Image(systemName: symbol).font(.system(size: 13, weight: .bold))
                    .foregroundStyle(tint)
            }
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(RV.Color.canvas.opacity(0.88), in: Capsule())
                .fixedSize()
        }
    }
}
