import SwiftUI
import MapKit

struct RootView: View {
    @EnvironmentObject var engine: JourneyEngine
    @EnvironmentObject var settings: Settings
    @EnvironmentObject var location: LocationService
    @EnvironmentObject var motion: VehicleAnimator
    @Environment(\.scenePhase) private var scenePhase
    @State private var camera: MapCameraPosition = .region(
        MKCoordinateRegion(center: .init(latitude: 41.0, longitude: 28.70),
                           span: .init(latitudeDelta: 0.09, longitudeDelta: 0.09)))
    @State private var sheet = true
    /// Set when the card is closed deliberately, so it is not pulled back.
    @State private var sheetClosedOnPurpose = false
    /// Live camera geometry, so the map can follow a bus without resetting
    /// the zoom the user chose.
    @State private var currentCentre: CLLocationCoordinate2D?
    @State private var currentSpan: MKCoordinateSpan?
    @State private var mapIsBeingDragged = false
    @State private var detent: PresentationDetent =
        ProcessInfo.processInfo.arguments.contains("-ROVAExpanded") ? .large : .height(280)
    @State private var editing: EndpointEdit?
    @State private var showSettings = false
    @State private var pendingPin: CLLocationCoordinate2D?
    /// Set when the rider chooses an origin themselves — by searching for one,
    /// dropping a pin, or swapping the ends. It stays set until they ask to
    /// start from their location again.
    @State private var originIsPinned = false
    /// The endpoint being searched for while the journey card is hidden.
    @State private var searchFromMap: EndpointEdit?
    /// Set when a line the rider named does not come past here.
    @State private var lineNotNearby: String?
    @State private var showLinePicker = false
    /// Set when a named line serves no journey to the chosen destination.
    @State private var lineNotServing: String?
    /// The tall panel. It belongs to a trip in progress — the stop list, the
    /// progress bar, End — and to nothing else.
    private var tallSheet: Binding<Bool> {
        Binding(get: { sheet && engine.tripDoorNo != nil },
                set: { if !$0 { sheet = false } })
    }

    enum EndpointEdit: Identifiable { case origin, destination
        var id: Int { self == .origin ? 0 : 1 } }

    var body: some View {
        ZStack(alignment: .top) {
            JourneyMapView(camera: $camera,
                           onCameraChange: { c, span in
                               currentCentre = c; currentSpan = span
                           },
                           onInteractionChange: { mapIsBeingDragged = $0 }) { coord in
                // A tap while a bus is open just closes it — dropping a pin is
                // the second tap, never a surprise.
                if engine.trackedVehicleDoorNo != nil {
                    engine.trackedVehicleDoorNo = nil
                } else {
                    pendingPin = coord
                }
                Haptic.tap()
            }
            .ignoresSafeArea()

            VStack(spacing: RV.Space.m) {
                TopBar(origin: settings.home.name,
                       destination: settings.destination.name,
                       onEditOrigin: { beginSearch(.origin) },
                       onEditDestination: { beginSearch(.destination) },
                       onSwap: swap,
                       onSettings: { showSettings = true },
                       line: engine.lineFilter ?? engine.watchedLineCode,
                       onEditLine: { showLinePicker = true })

                // The vehicle card used to appear up here, above the map,
                // while the journey card sat below it: two separate panels
                // for one bus, with the map squeezed between them. Everything
                // about a bus now belongs to the one card at the bottom, and
                // the top of the screen is search and map only.
            }
            .padding(.horizontal, RV.Space.l)
            .animation(.spring(response: 0.38, dampingFraction: 0.86),
                       value: engine.trackedVehicleDoorNo)
            .sheet(isPresented: settingsFromMap) {
                SettingsView().environmentObject(engine)
            }

            VStack {
                Spacer()
                HStack {
                    Spacer()
                    MapButtons(onRecenter: recenterOnUser, onFrame: frameJourney)
                        .padding(.trailing, RV.Space.l)
                        .padding(.bottom, detentHeight + 16)
                }
            }
            .ignoresSafeArea(.keyboard)
        }
        // One sheet, and only one, is presented from this view. Search and
        // settings are presented *by* the journey sheet instead: two `.sheet`
        // modifiers on the same view fight each other, which is what made the
        // journey card disappear for good after a search.
        .alert("Line \(lineNotNearby ?? "") does not come past here",
               isPresented: Binding(get: { lineNotNearby != nil },
                                    set: { if !$0 { lineNotNearby = nil } })) {
            Button("OK", role: .cancel) { lineNotNearby = nil }
        } message: {
            Text("No stop on that line is within a kilometre of you. Search "
                 + "for where you are going instead, and ROVA will work out "
                 + "which buses get you there.")
        }
        .sheet(isPresented: $showLinePicker) {
            LinePicker(destination: settings.destination.name,
                       current: engine.lineFilter ?? engine.watchedLineCode,
                       onPick: { chooseLine($0) },
                       onClear: { clearLine() })
        }
        .alert("\(lineNotServing ?? "") does not go to \(settings.destination.name)",
               isPresented: Binding(get: { lineNotServing != nil },
                                    set: { if !$0 { lineNotServing = nil } })) {
            Button("OK", role: .cancel) { lineNotServing = nil }
        } message: {
            Text("No journey ROVA found uses that line. It is left as it was "
                 + "rather than showing you a different bus, because you asked "
                 + "for that one.")
        }
        .sheet(item: $searchFromMap) { which in
            SearchView(title: which == .origin ? "Starting point" : "Destination",
                       onPick: { place in placeChosenFromMap(which, place) },
                       onPickLine: { line in watchLine(line) })
            .environmentObject(location)
        }
        // Before a trip starts, the buses float over the map rather than
        // living inside a panel. A rider choosing between buses is reading
        // the map at the same time — which road the bus is on, how far round
        // the corner it is — and a sheet tall enough to hold a card covered
        // exactly the part they were looking at. Cards, with the map showing
        // between and below them.
        .safeAreaInset(edge: .bottom) { floatingCards }
        .animation(.spring(response: 0.4, dampingFraction: 0.88),
                   value: engine.tripDoorNo)
        .animation(.spring(response: 0.4, dampingFraction: 0.88),
                   value: engine.isSearchingForBus)
        .sheet(isPresented: tallSheet) {
            JourneySheet(detent: $detent, onFrame: frameJourney,
                         editing: $editing, showSettings: $showSettings,
                         onPlaceChosen: { which, place in
                             if which == .origin { settings.home = place; originIsPinned = true }
                             else { settings.destination = place }
                             Haptic.success()
                             replan()
                         },
                         onClose: {
                             // Closing the card means "I am not going
                             // anywhere" — so the destination goes with it.
                             // Leaving it set meant the journey, its route and
                             // its countdown all survived the dismissal and
                             // came straight back, which is not what closing
                             // something means.
                             settings.destination = Place(name: "", subtitle: "",
                                                          lat: 0, lon: 0)
                             engine.clearJourney()
                             originIsPinned = false
                             sheetClosedOnPurpose = true
                             sheet = false
                             // Closing the card means "show me what is around
                             // me". The camera used to stay wherever the last
                             // journey had framed it — which, with the
                             // journey's own points gone, meant a view of
                             // most of the Marmara region and no sense of
                             // where the rider was standing.
                             showMyArea()
                         })
                .environmentObject(engine)
                .environmentObject(settings)
                .environmentObject(motion)
                // Three heights, not four. Every extra detent is another
                // place a drag can catch, and 260pt and .medium sat close
                // enough together that the sheet snapped between them while
                // the finger was still moving.
                .presentationDetents([.height(130), .height(280), .large], selection: $detent)
                // A drag anywhere on the card resizes it, instead of being
                // swallowed by the scroll view inside. That is what made it
                // hard to pull up and hard to put back down: the gesture was
                // scrolling content that had nowhere to scroll.
                .presentationContentInteraction(.resizes)
                // Must name a detent this sheet actually has. It still said
                // `.medium` after the detents changed to 130/280/large, and a
                // threshold the sheet never reaches disables background
                // interaction altogether — which is why the map went dead
                // under the card.
                .presentationBackgroundInteraction(.enabled(upThrough: .height(280)))
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(28)
                .interactiveDismissDisabled()
        }
        // Belt and braces: if the card is ever dismissed by anything at all,
        // it comes straight back. It is the app, not an optional extra.
        // The card comes back if something dismissed it by accident, but not
        // when it was closed on purpose: sometimes you only want the map.
        .onChange(of: sheet) { _, shown in
            if !shown && !sheetClosedOnPurpose {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    sheet = true
                }
            }
        }
        // The pin chooser is drawn on the map, not presented.
        //
        // It used to be a confirmationDialog on this same view. Presenting it
        // dismissed the journey sheet, the auto-restore then brought the
        // sheet back 350 ms later, and the dialog vanished with it — which is
        // why the two buttons flashed for under a second and the card below
        // jumped away and returned. Two presentations from one view fight;
        // this one does not need to be a presentation at all.
        .overlay(alignment: .center) { pinChooser }
        // Closing the card must never be a one-way door.
        .overlay(alignment: .bottom) {
            if !sheet {
                Button {
                    Haptic.tap()
                    sheetClosedOnPurpose = false
                    sheet = true
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 11, weight: .bold))
                        Text(engine.journeys.isEmpty ? "Plan a journey" : "Show journey")
                            .font(.rvCallout)
                    }
                    .foregroundStyle(RV.Color.ink)
                }
                // The system style, like every other control here: it reacts
                // to a press and grows under a long one. `.glassEffect` on a
                // plain button only paints the material — it is the look
                // without the behaviour, which is what made these feel dead.
                .buttonStyle(.glass)
                .controlSize(.large)
                .padding(.bottom, RV.Space.xl)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .task {
            if !ProcessInfo.processInfo.arguments.contains("-ROVAUITest") {
                location.request()
                NotificationCenterService.shared.requestAuthorization()
            }
            engine.locationProvider = { location.current?.coordinate }
            // Straight from Core Location to the engine, not through a view.
            // In the background no `body` runs, so an `onChange` on the
            // published position never fires — which is why the Lock Screen
            // only moved when the app was opened.
            location.onFix = { [weak engine] _ in engine?.riderMoved() }
            // Raise location tracking for the duration of a ride, so the app
            // keeps computing progress while the rider is in another app —
            // which is the normal case on a bus, not the exception.
            engine.onTripRunningChanged = { running in
                if running { location.beginBackgroundTracking() }
                else { location.endBackgroundTracking() }
            }
            await engine.applyBackend(settings.effectiveBackend)
            adoptCurrentLocation()
            replan()
            engine.startLiveUpdates()
            frameJourney()
            // Development inspection only: opens the first bus card so the map
            // UI can be screenshotted without a tap. Never set in a real run.
            if ProcessInfo.processInfo.arguments.contains("-ROVASelectFirstVehicle") {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                engine.trackedVehicleDoorNo = motion.displays.first?.doorNo
                if ProcessInfo.processInfo.arguments.contains("-ROVAStartTrip"),
                   let d = motion.displays.first?.doorNo {
                    engine.startTrip(d)
                }
            }
        }
        .onDisappear { engine.stopLiveUpdates() }
        .task { MetroNetwork.shared.load() }
        .onChange(of: engine.selected?.id) { _, _ in frameJourney() }
        .onChange(of: motion.displays) { _, _ in followTrackedVehicle() }
        // Tap a bus — in the list below or on the map — and the map goes to
        // it. Selecting a vehicle used to change only which callout was
        // shown, so choosing a bus you could not already see told you
        // nothing about where it was.
        .onChange(of: engine.trackedVehicleDoorNo) { _, door in
            guard let door else { return }
            frameVehicle(door)
        }
        .onChange(of: location.current?.coordinate.latitude) { _, _ in adoptCurrentLocation() }
        .onChange(of: settings.backendURL) { _, _ in engine.applyBackendLater(settings.effectiveBackend) }
        .onChange(of: settings.backendToken) { _, _ in engine.applyBackendLater(settings.effectiveBackend) }
        .onChange(of: settings.useBackend) { _, _ in engine.applyBackendLater(settings.effectiveBackend) }
        .onChange(of: engine.selectedJourney?.eta?.predictedMinutes) { _, _ in
            if let j = engine.focusedJourney {
                NotificationCenterService.shared.schedule(
                    for: j, leadMinutes: settings.notifyBeforeMinutes)
            }
        }
        // Coming back to the app is a request for current data. Without this
        // the poll stayed frozen from the moment it was backgrounded, fixes
        // aged past the fifteen-minute limit, and the buses vanished until
        // the rider searched again by hand.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await engine.refresh(force: true) }
        }
    }

    /// The rider named a line instead of a place.
    ///
    /// No destination is set and none is invented: the map shows the line's
    /// whole route and the buses running it, which is what was asked for. If
    /// nothing on that line comes within walking distance we say so, because
    /// an empty map is indistinguishable from a broken one.
    /// Naming a line means two different things, and which one depends on
    /// whether the rider has said where they are going.
    private func chooseLine(_ line: BusLine) {
        if settings.destination.name.isEmpty {
            watchLine(line)
        } else if !engine.restrictToLine(line.code) {
            lineNotServing = line.code
        }
    }

    private func clearLine() {
        engine.restrictToLine(nil)
        if engine.watchedLineCode != nil {
            engine.clearJourney()
            replan()
        }
        frameJourney()
    }

    private func watchLine(_ line: BusLine) {
        guard let here = location.current?.coordinate
                ?? engine.plannedOrigin else { return }
        Task {
            let found = await engine.watchLine(line.code, from: here)
            if found { frameJourney() }
            else { lineNotNearby = line.code }
        }
    }

    private var detentHeight: CGFloat {
        switch detent {
        case .height(130): return 130
        case .height(280): return 260
        default: return 260
        }
    }

    /// The journey starts where you are standing. ROVA only moves the start
    /// point when you have actually moved somewhere else — more than 150 m —
    /// so it never quietly re-plans under you while you wait at a stop.
    private func adoptCurrentLocation() {
        // Once you have said where you are starting from, that is where you
        // are starting from. This used to keep moving the origin to wherever
        // the phone happened to be, so a journey planned at home was quietly
        // replanned from the bus stop, and again from further down the road —
        // the map resetting under the rider every minute or two. Walking
        // towards your stop is not a change of plan.
        guard !originIsPinned else { return }
        guard settings.followMyLocation, engine.tripDoorNo == nil,
              let here = location.current?.coordinate else { return }
        if Geo.metres(here, settings.home.coordinate) < 150 { return }
        Task {
            let n = await Reverse.describe(here)
            guard settings.followMyLocation, engine.tripDoorNo == nil else { return }
            settings.home = Place(name: n.0 == "Dropped pin" ? "My location" : n.0,
                                  subtitle: n.1, lat: here.latitude, lon: here.longitude)
            replan()
        }
    }
    /// Settings while no trip is running. The journey sheet owns this flag
    /// during a trip; two presenters for one Bool means two sheets or none.
    private var settingsFromMap: Binding<Bool> {
        Binding(get: { showSettings && engine.tripDoorNo == nil },
                set: { showSettings = $0 })
    }

    /// Open the place search.
    ///
    /// With the card showing, the card presents it, because two `.sheet`
    /// modifiers on one view fight each other. With the card hidden there is
    /// no card to present from, so this view does it instead — and the two
    /// cases never overlap, because the card being hidden is exactly when
    /// this path is used.
    ///
    /// The card does *not* come back on the first pick. Setting only where
    /// you are leaving from is not a journey, and a card appearing with half
    /// an answer in it was worse than no card: it showed routes from the new
    /// origin to a destination the rider had already cleared.
    private func beginSearch(_ which: EndpointEdit) {
        // `editing` is presented by JourneySheet, which now exists only
        // during a trip. Routing a search through it the rest of the time
        // set a flag nothing was listening to, so the field did not respond.
        if engine.tripDoorNo != nil { editing = which } else { searchFromMap = which }
    }

    /// A place was chosen while the card was hidden.
    private func placeChosenFromMap(_ which: EndpointEdit, _ place: Place) {
        if which == .origin { settings.home = place; originIsPinned = true }
        else { settings.destination = place }
        searchFromMap = nil
        Haptic.success()
        // Both ends, or nothing. One without the other is not a journey.
        guard hasBothEnds else { return }
        replan()
        sheetClosedOnPurpose = false
        sheet = true
    }

    /// True once there is somewhere to leave from and somewhere to go.
    private var hasBothEnds: Bool {
        !settings.home.name.isEmpty && !settings.destination.name.isEmpty
    }

    private func replan() {
        // Nothing to plan without both ends. Planning to a cleared
        // destination means planning a journey to the Gulf of Guinea, which
        // is where latitude 0, longitude 0 is.
        guard hasBothEnds else { engine.clearJourney(); return }
        // A replan here is always the result of the rider choosing an end
        // point, swapping the ends, or dropping a pin — never the app doing
        // it on its own. So it is a fresh plan: it ends a finished trip and
        // drops the previous route's vehicles, rather than being silently
        // refused because a trip from an hour ago is still on record.
        Task {
            await engine.planFresh(from: settings.home.coordinate,
                                   to: settings.destination.coordinate)
        }
    }

    private func swap() {
        let a = settings.home
        settings.home = settings.destination
        settings.destination = a
        originIsPinned = true
        Haptic.tap()
        replan()
    }

    private func setPin(asOrigin: Bool) {
        guard let c = pendingPin else { return }
        pendingPin = nil
        Task {
            let name = await Reverse.describe(c)
            let p = Place(name: name.0, subtitle: name.1, lat: c.latitude, lon: c.longitude)
            if asOrigin { settings.home = p; originIsPinned = true }
            else { settings.destination = p }
            Haptic.success()
            replan()
        }
    }

    /// The bus cards, floating over the map.
    @ViewBuilder
    private var floatingCards: some View {
        if sheet, engine.tripDoorNo == nil, engine.isSearchingForBus {
            // Say so, rather than leaving the strip blank. An empty bottom of
            // the screen reads as "nothing found"; this reads as "working".
            SearchingForBusPill(lines: engine.searchingLines,
                                blockedReason: engine.searchBlockedReason)
                .padding(.bottom, RV.Space.m)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if sheet, engine.tripDoorNo == nil, !engine.busCards.isEmpty {
            BusCarousel(now: Date()) { card in
                engine.choose(card)
                engine.startTrip(card.doorNo)
                detent = .height(280)
                frameJourney()
            }
            .padding(.bottom, RV.Space.m)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// Frame the few streets around the rider, close enough to pick out
    /// individual buses passing.
    private func showMyArea() {
        guard let here = location.current?.coordinate ?? currentCentre else { return }
        withAnimation(.easeInOut(duration: 0.6)) {
            camera = .region(MKCoordinateRegion(
                center: here,
                span: MKCoordinateSpan(latitudeDelta: 0.012, longitudeDelta: 0.012)))
        }
    }

    private func recenterOnUser() {
        Haptic.tap()
        // Asking to be re-centred is asking to start from here again.
        originIsPinned = false
        adoptCurrentLocation()
        guard let l = location.current else { location.request(); return }
        withAnimation(.easeInOut(duration: 0.6)) {
            camera = .region(MKCoordinateRegion(center: l.coordinate,
                                                span: .init(latitudeDelta: 0.008, longitudeDelta: 0.008)))
        }
    }

    /// Centre on one vehicle, close enough to read the street it is on.
    ///
    /// The boarding stop is included when it is nearby, because "where is the
    /// bus" and "where am I getting on" are the same question while waiting.
    /// It is dropped when it is far, rather than zooming out until the bus is
    /// a dot — the point of tapping a bus is to see the bus.
    /// Put the chosen bus in the middle of the screen.
    ///
    /// It used to frame the bus *and* the boarding stop, which pushed the bus
    /// off to one side and zoomed out until it was a dot. The point of
    /// tapping a bus is to look at the bus.
    private func frameVehicle(_ door: String, animated: Bool = true) {
        guard let d = motion.display(doorNo: door) else { return }
        let span = currentSpan ?? MKCoordinateSpan(latitudeDelta: 0.006, longitudeDelta: 0.006)
        let r = MKCoordinateRegion(center: d.coordinate, span: span)
        if animated {
            withAnimation(.easeInOut(duration: 0.55)) { camera = .region(r) }
        } else {
            camera = .region(r)
        }
    }

    /// Keep a tracked bus centred as it moves, without fighting the user.
    ///
    /// Recentring is skipped while the map is being dragged, and only happens
    /// once the marker has drifted meaningfully from the middle — otherwise
    /// the map twitches on every animation frame.
    private func followTrackedVehicle() {
        guard let door = engine.trackedVehicleDoorNo, !mapIsBeingDragged,
              let d = motion.display(doorNo: door),
              let centre = currentCentre, let span = currentSpan else { return }
        // A tenth of the visible height is enough drift to re-centre on.
        let slack = span.latitudeDelta * 0.18
        if abs(d.coordinate.latitude - centre.latitude) > slack
            || abs(d.coordinate.longitude - centre.longitude) > span.longitudeDelta * 0.18 {
            withAnimation(.easeInOut(duration: 0.8)) {
                camera = .region(MKCoordinateRegion(center: d.coordinate, span: span))
            }
        }
    }

    /// The map-tap chooser, drawn in place.
    @ViewBuilder
    private var pinChooser: some View {
        if pendingPin != nil {
            VStack(spacing: RV.Space.s) {
                Text("Use this point as").rvOverlineStyle()
                Button("Starting point") { setPin(asOrigin: true) }
                    .buttonStyle(.glassProminent)
        // The fill of a prominent glass button is the current tint, and this
        // app's accent is Color.primary — white in dark mode. The label was
        // white too, so the button read as an empty white slab. Tint and
        // label are stated as a contrasting pair instead of inherited.
        .tint(RV.Color.ink)
        .foregroundStyle(RV.Color.onInk)
                Button("Destination") { setPin(asOrigin: false) }
                    .buttonStyle(.glass)
                Button("Cancel") { pendingPin = nil }
                    .font(.rvCallout).foregroundStyle(RV.Color.inkMuted)
                    .padding(.top, 2)
            }
            .padding(RV.Space.l)
            .frame(maxWidth: 280)
            .glassEffect(.regular, in: .rect(cornerRadius: RV.Radius.l, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 20, y: 8)
            .transition(.scale(scale: 0.94).combined(with: .opacity))
        }
    }

    private func frameJourney() {
        // Only ends that exist. An unset place is lat 0, lon 0 — the Gulf of
        // Guinea — and including it stretched the frame from Istanbul to the
        // equator, which is why a fresh launch showed the whole world.
        var pts: [CLLocationCoordinate2D] = [settings.home, settings.destination]
            .filter{ !$0.name.isEmpty }
            .map(\.coordinate)
        if let j = engine.focusedJourney {
            pts += j.option.legs.flatMap(\.shape)
            pts += engine.mapVehicles.map(\.coordinate)
        }
        guard let r = region(fitting: pts) else { showMyArea(); return }
        withAnimation(.easeInOut(duration: 0.65)) { camera = .region(r) }
    }

    private func region(fitting pts: [CLLocationCoordinate2D]) -> MKCoordinateRegion? {
        guard !pts.isEmpty else { return nil }
        let lats = pts.map(\.latitude), lons = pts.map(\.longitude)
        let minLat = lats.min()!, maxLat = lats.max()!
        let minLon = lons.min()!, maxLon = lons.max()!
        return MKCoordinateRegion(
            center: .init(latitude: (minLat + maxLat)/2, longitude: (minLon + maxLon)/2),
            span: .init(latitudeDelta: max(0.006, (maxLat - minLat) * 2.1),
                        longitudeDelta: max(0.006, (maxLon - minLon) * 1.35)))
    }
}

// MARK: - Top bar

struct TopBar: View {
    let origin: String
    let destination: String
    var onEditOrigin: () -> Void
    var onEditDestination: () -> Void
    var onSwap: () -> Void
    var onSettings: () -> Void
    /// What the rider has pinned to one line, if anything.
    var line: String?
    var onEditLine: () -> Void

    var body: some View {
        // Everything in the bar shares one piece of glass, so the four
        // controls lens each other's edges instead of each carrying its own
        // slab of material.
        GlassEffectContainer(spacing: RV.Space.s) {
            barContent
        }
    }

    private var barContent: some View {
        HStack(spacing: RV.Space.s) {
            VStack(spacing: RV.Space.s) {
                row(dot: AnyView(Circle().strokeBorder(RV.Color.inkMuted, lineWidth: 2.5).frame(width: 10, height: 10)),
                    text: origin, action: onEditOrigin)
                row(dot: AnyView(RoundedRectangle(cornerRadius: 2).fill(RV.Color.accent).frame(width: 10, height: 10)),
                    text: destination.isEmpty ? "Where to?" : destination,
                    muted: destination.isEmpty,
                    action: onEditDestination)
                // A line is not a place, so it gets its own field rather than
                // competing with one. It also has to be nameable *while* a
                // destination is set, which one shared box cannot express.
                row(dot: AnyView(Image(systemName: "bus.fill")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(line == nil ? RV.Color.inkMuted
                                                                 : RV.Color.accent)
                                    .frame(width: 10, height: 10)),
                    text: line ?? "Bus number",
                    muted: line == nil,
                    icon: line == nil ? "magnifyingglass" : "xmark.circle.fill",
                    action: onEditLine)
            }

            VStack(spacing: RV.Space.s) {
                circleButton("arrow.up.arrow.down", "Swap origin and destination", onSwap)
                circleButton("slider.horizontal.3", "Settings", onSettings)
            }
        }
    }

    private func circleButton(_ icon: String, _ label: String,
                              _ action: @escaping () -> Void) -> some View {
        Button(action: { Haptic.tap(); action() }) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 20, height: 20)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .accessibilityLabel(label)
    }

    private func row(dot: AnyView, text: String, muted: Bool = false,
                     icon: String = "magnifyingglass",
                     action: @escaping () -> Void) -> some View {
        Button(action: { Haptic.tap(); action() }) {
            HStack(spacing: RV.Space.m) {
                dot.frame(width: 10)
                Text(text).font(.rvHeadline)
                    .opacity(muted ? 0.45 : 1)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                // Says, without a word of instruction, that this is a field
                // you can type a place into.
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .opacity(0.45)
            }
        }
        // The same material and the same behaviour as every other control:
        // it answers a press and grows under a long one. It was a plain
        // button with glass painted behind the whole bar, so the two fields
        // looked like a surface rather than two things you can tap.
        .buttonStyle(.glass)
        .controlSize(.large)
        .tint(RV.Color.ink)
        .foregroundStyle(RV.Color.ink)
    }
}

struct MapButtons: View {
    var onRecenter: () -> Void
    var onFrame: () -> Void
    var body: some View {
        // A GlassEffectContainer lets the two buttons share one piece of
        // glass and lens each other's edges, which is what the system does
        // for grouped controls. Drawing one rounded rectangle behind two
        // plain buttons only imitated that.
        GlassEffectContainer(spacing: 6) {
            VStack(spacing: 6) {
                button("location.fill", onRecenter)
                button("arrow.down.left.and.arrow.up.right", onFrame)
            }
        }
    }
    private func button(_ s: String, _ a: @escaping () -> Void) -> some View {
        Button { Haptic.tap(); a() } label: {
            Image(systemName: s)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .controlSize(.large)
    }
}

enum Reverse {
    static func describe(_ c: CLLocationCoordinate2D) async -> (String, String) {
        let g = CLGeocoder()
        guard let p = try? await g.reverseGeocodeLocation(
            CLLocation(latitude: c.latitude, longitude: c.longitude)).first else {
            return ("Dropped pin", String(format: "%.5f, %.5f", c.latitude, c.longitude))
        }
        let name = p.name ?? p.thoroughfare ?? "Dropped pin"
        let sub = [p.subLocality, p.locality].compactMap { $0 }.joined(separator: ", ")
        return (name, sub.isEmpty ? "Istanbul" : sub)
    }
}
