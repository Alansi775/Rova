import Foundation
import SwiftUI
import CoreLocation
import Combine

/// Orchestrates planning, live polling and ETA computation.
@MainActor
final class JourneyEngine: ObservableObject {

    // Published state ----------------------------------------------------
    @Published private(set) var options: [JourneyOption] = []
    @Published private(set) var live: [UUID: (eta: ETA?, alternatives: [ETA])] = [:]
    @Published private(set) var vehicles: [String: [Vehicle]] = [:]      // line → vehicles
    @Published private(set) var isPlanning = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastRefresh: Date?
    @Published private(set) var liveProblem: String?
    @Published private(set) var requestsLeft: Int = IETTLiveClient.hourlyLimit

    /// When İETT will let us ask again — whether because our own hourly
    /// budget is spent or because İETT's gateway is refusing us.
    @Published private(set) var quotaBlockedUntil: Date?

    /// Why no bus has appeared, when the reason is not "still looking".
    ///
    /// The searching pill was written for a line that is simply quiet. It is
    /// the wrong thing to show when we are not asking at all, and a rider who
    /// waits on a spinner that can never resolve has been misled by the app
    /// rather than by İETT.
    var searchBlockedReason: String? {
        guard let until = quotaBlockedUntil, until > Date() else { return nil }
        let minutes = max(1, Int(until.timeIntervalSinceNow / 60))
        return "İETT is not accepting more requests right now. Live positions "
             + "resume in about \(minutes) min."
    }

    /// Where the positions on screen came from, most recently.
    enum LiveSource: Equatable { case none, backend, direct }
    @Published private(set) var liveSource: LiveSource = .none
    @Published private(set) var backendStatus = "Not configured"

    var backendTint: Color {
        switch liveSource {
        case .backend: return RV.Color.live
        case .direct:  return RV.Color.warn
        case .none:    return RV.Color.scheduled
        }
    }

    /// Apply the user's backend settings. Safe to call repeatedly.
    func applyBackend(_ config: BackendClient.Config?) async {
        await BackendClient.shared.configure(config)
        await LiveSocket.shared.configure(config)
        if config == nil {
            liveSource = .none
            backendStatus = "Off — reading İETT directly"
            await LiveSocket.shared.disconnect()
        } else {
            backendStatus = "Connecting…"
            await installSocketHandler()
        }
    }

    /// Push updates land here. They are merged exactly like polled ones, so a
    /// pushed fix gets the same retention, the same güzergah filter and the
    /// same pinning of the bus being followed — delivery changed, not truth.
    private var socketInstalled = false
    private func installSocketHandler() async {
        guard !socketInstalled else { return }
        socketInstalled = true
        await LiveSocket.shared.onVehicles { [weak self] line, fresh in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.vehicles[line] = Self.merge(
                    existing: self.vehicles[line] ?? [], fresh: fresh,
                    pinned: self.tripDoorNo ?? self.onBoardDoorNo)
                self.lastRefresh = Date()
                self.liveSource = .backend
                self.backendStatus = "Live — pushed from backend"
                self.recompute()
            }
        }
    }

    /// Tell the backend which lines are worth the İETT quota, and keep the
    /// socket subscribed to them.
    private func syncSocketSubscription() {
        let wanted = Set(watchList.prefix(2))
        guard !wanted.isEmpty else { return }
        Task { await LiveSocket.shared.subscribe(to: wanted) }
    }

    nonisolated func applyBackendLater(_ config: BackendClient.Config?) {
        Task { await self.applyBackend(config) }
    }
    @Published var selected: JourneyOption?
    @Published var trackedVehicleDoorNo: String?
    /// The vehicle the user says they are riding. Changes what the whole app
    /// is about: not "when does it get here" but "when do I get off".
    @Published var onBoardDoorNo: String?

    /// Slides vehicle markers between the feed's ~60 s fixes. Observed
    /// directly by the map so a 8 Hz position update does not redraw the sheet.
    let motion = VehicleAnimator()

    private let store = TransitStore.shared
    private lazy var planner = JourneyPlanner(store: store)
    private lazy var eta = ETAEngine(store: store)
    private var histories: [String: VehicleHistory] = [:]
    private var lastFetch: [String: Date] = [:]
    private var ticker: Task<Void, Never>?

    /// Journeys ordered by when they actually get you there, which is the only
    /// ordering that matters: walk + wait (live if known, timetable otherwise)
    /// + ride. A faster bus you have to wait 40 minutes for is not the best
    /// option at 5 a.m.
    /// Where the current plan was made from, so the walk to the boarding stop
    /// can be measured rather than estimated.
    private(set) var plannedOrigin: CLLocationCoordinate2D?

    // MARK: derived state, computed once per change

    /// Why these are memoised, and what happened without it.
    ///
    /// `journeys`, `routeContext`, `busCards` and `tripProgress` are computed
    /// properties that the views read directly from `body`. Each one is real
    /// work: `journeys` walks every option and then *sorts* them by
    /// door-to-door time, so the comparator runs O(n log n) times and does a
    /// departure lookup on each call; `routeContext` rebuilds a pattern's
    /// geometry and its cumulative distances; and both `focusedJourney` and
    /// `mapVehicles` reach through to `journeys` again, so a single read of
    /// the vehicles on the map recomputed every journey several times over.
    ///
    /// SwiftUI evaluates `body` whenever anything it depends on changes, which
    /// during a trip is constantly: a one-second countdown, a fifteen-frame
    /// route animation, every position that arrives. The device recorded what
    /// that cost on 2026-12-01:
    ///
    ///     Event: cpu usage
    ///     CPU:   90 seconds cpu time over 122 seconds (74% cpu average),
    ///            exceeding limit of 50% cpu over 180 seconds
    ///
    /// with every sampled stack inside SwiftUI's update cycle. That is the
    /// "crash" a rider sees after pressing Start: the app does not fall over,
    /// it saturates a core until the system stops it — on the one journey
    /// where the phone is in a pocket and cannot be nursed.
    ///
    /// The cache is keyed on a revision bumped by `objectWillChange`, which
    /// fires *before* any published change lands, so a memo can never outlive
    /// the state it was computed from. These are plain stored properties, not
    /// `@Published` ones: writing them from a getter publishes nothing and
    /// cannot start the update loop that writing `riderIsAboard` here once did.
    private var revision = 0
    private var revisionWatch: AnyCancellable?

    private var journeysMemo: (rev: Int, value: [LiveJourney])?
    private var routeContextMemo: (rev: Int, value: RouteContext?)?
    private var busCardsMemo: (rev: Int, value: [BusCard])?
    /// Keyed on the rider's position as well as the revision.
    ///
    /// Once aboard, progress is driven by the phone's own fix, and that fix
    /// arrives through a closure rather than a published property — so nothing
    /// bumps the revision when the rider moves. Memoised on the revision alone
    /// it froze: the rider travelled and the Lock Screen did not. Rounded to
    /// about a metre, so standing still still costs nothing.
    private var tripProgressMemo: (rev: Int, here: String, value: TripProgress?)?

    init() {
        revisionWatch = objectWillChange.sink { [weak self] _ in
            self?.revision &+= 1
        }
    }

    var journeys: [LiveJourney] {
        if let m = journeysMemo, m.rev == revision { return m.value }
        let value = computeJourneys()
        journeysMemo = (revision, value)
        return value
    }

    private func computeJourneys() -> [LiveJourney] {
        let all = options.map { o -> LiveJourney in
            let l = live[o.id]
            var j = LiveJourney(option: o, nearestETA: l?.eta, alternatives: l?.alternatives ?? [])
            j.subjectDoorNo = countdownSubject[o.id]
            // Measured pedestrian routing for the walk that drives "leave
            // now". Nil until Apple answers; the estimate stands meanwhile,
            // labelled as an estimate.
            if let origin = plannedOrigin,
               let board = o.busLegs.first?.boardStop {
                j.measuredWalk = WalkTimes.shared.walk(from: origin, to: board)
            }
            return j
        }
        return all.sorted { doorToDoor($0) < doorToDoor($1) }
    }

    /// Seconds from now until arrival, or a large sentinel when the option
    /// cannot be served today.
    func doorToDoor(_ j: LiveJourney) -> Int {
        let walkToStop = j.walkToStopSeconds
        let tail = j.option.walkSeconds - walkToStop
        let wait: Int
        if let eta = j.eta {
            wait = max(walkToStop, Int(eta.predictedMinutes * 60))
        } else if let leg = j.option.busLegs.first,
                  let next = cachedDeparture(for: leg) {
            let until = Int(next.timeIntervalSinceNow)
            guard until >= walkToStop - 120 else { return 1 << 24 }
            wait = max(walkToStop, until)
        } else {
            return 1 << 24
        }
        return wait + j.option.rideSeconds + tail
    }

    private var departureCache: [UUID: Date?] = [:]

    private func cachedDeparture(for leg: JourneyLeg) -> Date? {
        if let c = departureCache[leg.id] { return c }
        let d = scheduledDepartures(for: leg, limit: 1).first
        departureCache[leg.id] = d
        return d
    }

    /// Put a journey on the map: it becomes the focused one, its line is
    /// fetched straight away rather than at the next tick, and its buses are
    /// handed to the animator immediately so the map is never briefly empty.
    func select(_ option: JourneyOption) {
        selected = option
        trackedVehicleDoorNo = nil
        refreshMotion()
        guard let line = option.busLegs.first?.lineCode else { return }
        Task { [weak self] in
            guard let self else { return }
            let age = lastFetch[line].map { Date().timeIntervalSince($0) } ?? .infinity
            if age > 25 { await fetch(line: line) }
            recompute()
        }
    }

    /// No destination, no journey — just the map and the buses on it.
    func clearJourney() {
        watchedLineCode = nil
        options = []
        live = [:]
        selected = nil
        trackedVehicleDoorNo = nil
        countdownSubject = [:]
        departureCache = [:]
        refreshMotion()
    }

    /// Back to whatever ROVA thinks is best.
    func clearSelection() {
        selected = nil
        trackedVehicleDoorNo = nil
        refreshMotion()
    }

    var selectedJourney: LiveJourney? {
        guard let s = selected else { return nil }
        return journeys.first { $0.option.id == s.id }
    }

    // MARK: planning

    func plan(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D,
              force: Bool = false) async {
        // Re-planning rebuilds every option, which would drop the journey the
        // user is in the middle of. While a trip is running, only an explicit
        // action may replan — see `planFresh`, which is what choosing a new
        // destination calls.
        if tripDoorNo != nil && !force { return }
        watchedLineCode = nil
        plannedOrigin = from
        isPlanning = true
        let p = planner
        let result = await Task.detached(priority: .userInitiated) {
            p.plan(from: from, to: to, limit: 6)
        }.value
        unfilteredOptions = result
        options = Self.applying(lineFilter, to: result)
        live = [:]
        countdownSubject = [:]
        countdownChanged = []
        departureCache = [:]
        // Re-match the chosen journey by signature, not by id. Ids are fresh
        // on every plan, so comparing them dropped the rider's choice every
        // single time the planner ran and silently sent them back to whichever
        // option the app liked best.
        if let sel = selected {
            selected = result.first { $0.signature == sel.signature }
        }
        isPlanning = false
        await refresh(force: true)
    }

    // MARK: live refresh

    /// The journey currently on screen: the user's choice, else the best one.
    var focusedJourney: LiveJourney? { selectedJourney ?? journeys.first }

    /// Lines worth watching, most important first.
    private var watchList: [String] {
        var seen = Set<String>()
        var out: [String] = []
        // The bus the user tapped to follow comes first.
        //
        // It was missing from this list entirely, and that single omission is
        // why live tracking appeared dead: tapping a bus on the map is how you
        // say "watch this one", but the list was built only from a *planned
        // journey*. With no journey planned there was nothing to subscribe to,
        // so no push ever arrived for the bus on screen, and the only way to
        // see it move was to press refresh — exactly the symptom reported. The
        // socket was working the whole time; we never told it what to watch.
        if let d = trackedVehicleDoorNo, let l = vehicle(doorNo: d)?.lineCode,
           seen.insert(l).inserted {
            out.append(l)
        }
        if let d = onBoardDoorNo, let l = vehicle(doorNo: d)?.lineCode, seen.insert(l).inserted {
            out.append(l)
        }
        if let l = focusedJourney?.option.busLegs.first?.lineCode, seen.insert(l).inserted {
            out.append(l)
        }
        // Every planned option's lines, shortest walk to the boarding stop
        // first.
        //
        // This used to be `journeys.prefix(4)`, and `journeys` is sorted by
        // door-to-door time — which needs a live ETA. A line with no vehicle
        // data therefore sorted last, was cut by the prefix, and so was never
        // fetched; never being fetched, it never got data. A bus that would
        // have reached the rider *first* stayed invisible for exactly as long
        // as it stayed quiet, which is the whole time.
        //
        // Walking distance to the stop is known from the bundle without a
        // single request, so ordering by it cannot be starved that way.
        let byWalk = options.sorted {
            ($0.legs.first(where: { $0.kind == .walk })?.seconds ?? 0)
                < ($1.legs.first(where: { $0.kind == .walk })?.seconds ?? 0)
        }
        for o in byWalk {
            for l in o.lineCodes where seen.insert(l).inserted { out.append(l) }
        }
        // Capped so the poll cannot spread itself so thin that the line the
        // rider is actually watching goes stale. `tick` fetches the single
        // most overdue line each cycle, and `interval(for:)` already gives
        // the focused line a far shorter one.
        return Array(out.prefix(Self.maxWatchedLines))
    }

    /// How many lines may be watched at once.
    ///
    /// Eight covers the planner's six options plus their transfer legs in
    /// practice, and stays inside the İETT budget on the direct path: at the
    /// 600-second unfocused interval that is 48 requests an hour against a
    /// ceiling of 75, leaving the focused line its own cadence. On the
    /// backend path these cost no İETT quota at all, because the backend
    /// ingests once and serves everyone.
    static let maxWatchedLines = 8

    /// Is any vehicle on this line reporting a usable live position?
    ///
    /// Used to decide how a route is drawn. The alignment itself is published
    /// by İETT and true either way — the bus does go that way — but drawing it
    /// in the confident live style while nothing is running says a bus is on
    /// its way when none is. The route is the timetable; a solid line is a
    /// claim about right now.
    func hasLiveVehicle(onLine line: String) -> Bool {
        (vehicles[line] ?? []).contains { $0.fixAge <= ETAEngine.liveFixAgeLimit }
    }

    /// Exposed for tests: feed vehicles in without a network.
    func acceptForTesting(_ v: [Vehicle], for line: String) { accept(v, for: line) }

    /// Exposed for tests: the lines the socket is told to watch.
    var watchedLinesForTesting: [String] { watchList }

    /// Target refresh interval per line.
    ///
    /// Measured on 2026-11-12: İETT publishes a new `son_konum_zamani` for a
    /// moving vehicle every ~60 s (observed gaps 53–67 s). Polling faster than
    /// the source refreshes buys nothing and spends the hourly quota, so the
    /// line being watched is polled at the source cadence and the rest much
    /// more slowly.
    private func interval(for line: String, backgroundPoll: Bool = false) -> TimeInterval {
        let focused = line == focusedJourney?.option.busLegs.first?.lineCode
        // With the socket live, polling is a safety net rather than the means
        // of delivery: updates arrive as the backend ingests them. Keep a slow
        // poll anyway, so a silently half-dead socket cannot freeze the map.
        if socketIsLive { return focused ? 90 : 300 }
        // Reading from our own backend costs no İETT quota, so the watched
        // line can be pulled far more often — which is what keeps the map
        // feeling alive on mobile data.
        if liveSource == .backend { return focused ? 20 : 180 }
        // Reading İETT ourselves is not something to do on a timer at all.
        //
        // The background poll is what got this device blocked: whenever the
        // tunnel died the phone quietly fell through to İETT and kept asking,
        // on its own clock, on top of whatever the backend was spending. A
        // rider who wants a fresh position while the backend is down can press
        // refresh, and that is the only thing that should reach İETT from here.
        if backgroundPoll { return .infinity }
        // Reading İETT ourselves, out of a 15-an-hour emergency allowance.
        // The old 60 s focused poll was 60 requests an hour on its own, which
        // spent the entire budget on steady polling and left nothing for the
        // rider actually asking for something — and, together with the
        // backend's share, put us over İETT's ceiling and got us blocked.
        //
        //     focused 300 s = 12/hour, others 1800 s = 2/hour each.
        //
        // This is slow enough to feel broken, and it should: it is the shape
        // of a degraded app, not of a working one.
        return focused ? 300 : 1800
    }

    func startLiveUpdates() {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollSocketState()
                await self?.tick()
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
    }

    @Published private(set) var socketIsLive = false

    private func pollSocketState() async {
        let s = await LiveSocket.shared.state
        socketIsLive = (s == .live)
        syncSocketSubscription()
    }

    func stopLiveUpdates() {
        ticker?.cancel(); ticker = nil; motion.clear()
        Task { await LiveSocket.shared.disconnect() }
    }

    private func tick() async {
        // Pick the single most overdue line, so we never burst the İETT quota.
        let due = watchList
            .map { ($0, (lastFetch[$0].map { Date().timeIntervalSince($0) } ?? .infinity)
                        / interval(for: $0, backgroundPoll: true)) }
            .filter { $0.1 >= 1 }
            .sorted { $0.1 > $1.1 }
        guard let next = due.first?.0 else { return }
        await fetch(line: next)
        recompute()
    }

    /// True when the planner found nothing because the journey needs more
    /// than one change — which is a different answer from "nowhere near a
    /// bus stop", and deserves a different sentence.
    var plansOneChangeOnly: Bool {
        options.isEmpty && plannedOrigin != nil
    }

    /// ROVA is still looking: a journey is wanted, but no bus on it is
    /// reporting a position yet.
    ///
    /// This state used to be indistinguishable from failure. The rider set a
    /// destination, the screen showed a route and no cards, and nothing said
    /// whether the app was working or had given up — so he sat watching an
    /// empty strip of map. Naming the state is what lets both the route and
    /// the bottom of the screen say "still looking" instead of nothing.
    var isSearchingForBus: Bool {
        guard tripDoorNo == nil else { return false }
        if isPlanning { return true }
        guard plannedOrigin != nil else { return false }
        if options.isEmpty { return false }   // that is "no route", not "searching"
        return busCards.isEmpty
    }

    /// The lines ROVA is waiting on, for a sentence that names them.
    var searchingLines: [String] {
        var seen = Set<String>()
        return options.prefix(4).compactMap { $0.busLegs.first?.lineCode }
            .filter { seen.insert($0).inserted }
    }

    /// One card per bus that can actually take the rider there.
    ///
    /// The map and the planner used to disagree about what counted. A rider
    /// watched a bus pull in that would have got him to Avcılar sooner than
    /// the one on screen — a different line, serving the same destination,
    /// which the app never offered because it ranked whole *journeys* and
    /// showed the best one. From the pavement there is no such thing as a
    /// journey: there are buses, and one of them is coming first.
    ///
    /// So every catchable vehicle across every option is listed, soonest
    /// first, deduplicated by door number. A bus too soon to walk to is kept
    /// rather than hidden, because "that one is leaving without you" is
    /// useful information — `isReachable` says which.
    struct BusCard: Identifiable, Equatable {
        let doorNo: String
        let lineCode: String
        let eta: ETA
        let option: JourneyOption
        /// Seconds needed to reach the boarding stop on foot.
        let walkSeconds: Int
        var id: String { doorNo }

        /// Can the rider still make it to the stop before this one leaves?
        var isReachable: Bool { eta.predictedMinutes * 60 >= Double(walkSeconds) - 60 }
    }

    var busCards: [BusCard] {
        if let m = busCardsMemo, m.rev == revision { return m.value }
        let value = computeBusCards()
        busCardsMemo = (revision, value)
        return value
    }

    private func computeBusCards() -> [BusCard] {
        var seen = Set<String>()
        var out: [BusCard] = []
        for j in journeys {
            for eta in j.allETAs {
                guard let door = eta.vehicleDoorNo, seen.insert(door).inserted else { continue }
                out.append(BusCard(doorNo: door, lineCode: eta.lineCode, eta: eta,
                                   option: j.option, walkSeconds: j.walkToStopSeconds))
            }
        }
        return out.sorted { rank($0) < rank($1) }
    }

    /// Where a card belongs in the list: the bus you should take comes first.
    ///
    /// Sorting on `predictedMinutes` alone put the wrong bus at the front
    /// twice over.
    ///
    /// A **stalled** vehicle's minutes are a floor, not a prediction — the
    /// card shows a dash and its Start is disabled — yet that floor is small,
    /// so it sorted above every bus that was actually coming. And a bus that
    /// passes the stop *before you can walk there* also has small minutes,
    /// though you cannot catch it; the card says "Too soon to reach on foot"
    /// and then sat at the head of the list.
    ///
    /// So the order is: buses you can catch, soonest first; then ones with no
    /// usable estimate; then ones already out of reach. Within each group,
    /// soonest still wins.
    private func rank(_ c: BusCard) -> (Int, Double) {
        let group: Int
        if c.eta.isUnreliable      { group = 1 }
        else if !c.isReachable     { group = 2 }
        else                       { group = 0 }
        return (group, c.eta.predictedMinutes)
    }

    // MARK: manual refresh pacing

    /// How long to wait before a manual refresh can say anything new.
    ///
    /// İETT republishes a moving vehicle's position roughly every 70 seconds.
    /// Pressing the button inside that window cannot return a newer fix, so
    /// offering it is offering a refresh that is guaranteed to report "no
    /// newer position yet" — which teaches the rider the button is broken.
    /// Naming the wait instead says the opposite: the data has a cadence, and
    /// this is where we are in it.
    static let manualRefreshCooldown: TimeInterval = 70

    /// When the refresh button becomes useful again. Nil when it is useful now.
    @Published private(set) var refreshReadyAt: Date?

    /// Follow the bus on a card: it becomes the tracked vehicle, and its
    /// journey becomes the selected one, so the map draws the right route.
    func choose(_ card: BusCard) {
        if selected?.signature != card.option.signature { selected = card.option }
        trackedVehicleDoorNo = card.doorNo
        refreshMotion()
        syncSocketSubscription()
    }

    /// Watch a line the rider named, with no destination at all.
    ///
    /// Typing "76D" is a different question from "take me to Şişli", and it is
    /// the one a rider at a stop they already know actually asks. It builds an
    /// ordinary one-leg journey from their nearest stop on that line to the end
    /// of the route, so the whole line is drawn and the cards carry real ETAs
    /// to where they are standing — no special case anywhere downstream.
    ///
    /// Returns false when no stop on the line is within walking distance. That
    /// is a true answer, not a failure, and the caller says so rather than
    /// leaving the rider watching an empty map.
    @discardableResult
    func watchLine(_ line: String, from origin: CLLocationCoordinate2D) async -> Bool {
        let built = LineWatch.options(line: line, from: origin)
        guard !built.isEmpty else { return false }
        lineFilter = nil
        unfilteredOptions = []
        if tripDoorNo != nil || onBoardDoorNo != nil { endTrip() }
        plannedOrigin = origin
        watchedLineCode = line
        options = built
        selected = built.first
        trackedVehicleDoorNo = nil
        live = [:]
        countdownSubject = [:]
        countdownChanged = []
        departureCache = [:]
        lastFetch = [:]
        await refresh(force: true)
        return true
    }

    /// The line the rider asked to watch by name, if any.
    @Published private(set) var watchedLineCode: String?

    /// Restrict a planned journey to one line the rider named.
    ///
    /// "I am going to İncirli and I know the 76D gets me there" is a real
    /// question, and it is neither of the two the app could already answer.
    /// With a destination set, naming a line does not throw the destination
    /// away: it keeps the journeys that use that line and drops the rest, so
    /// what is drawn is that bus's road to where the rider is going — not the
    /// whole route it happens to run afterwards.
    ///
    /// Returns false when that line does not serve this journey, which is
    /// worth saying out loud: the rider believes it does, and silently showing
    /// them a different bus would let them act on a belief we know is wrong.
    @discardableResult
    func restrictToLine(_ line: String?) -> Bool {
        guard let line else {
            lineFilter = nil
            selected = nil
            recompute()
            return true
        }
        guard unfilteredOptions.contains(where: {
            $0.lineCodes.contains { $0.caseInsensitiveCompare(line) == .orderedSame }
        }) else { return false }
        lineFilter = line
        selected = nil
        recompute()
        return true
    }

    /// Nil unless the rider named a line to narrow a planned journey.
    @Published private(set) var lineFilter: String?

    /// Every option the planner produced, before any line filter.
    private var unfilteredOptions: [JourneyOption] = []

    /// Plan a new journey because the rider asked for one.
    ///
    /// Choosing a new destination ends whatever trip was running. The guard
    /// in `plan` exists to stop the app quietly re-planning *underneath*
    /// someone mid-ride; it was never meant to ignore a deliberate new
    /// search, but that is what it did once trips began surviving a restart.
    ///
    /// The symptom was precise and maddening: arrive somewhere, set a new
    /// destination, and no buses appear for the new route — until the app is
    /// force-quit and reopened, which was the only thing that cleared the
    /// finished trip. The rider found it before the code did.
    ///
    /// What is *not* dropped is the vehicles themselves. A measured position
    /// is a fact about a bus, not about the journey we happened to be
    /// planning when it arrived, and wiping the table here cost the rider
    /// their Metrobüs: the new plan watched eight lines, the forced refresh
    /// fetched three, and the other five were left with no data at all —
    /// erased, then never re-asked. Positions age out on their own against
    /// the staleness limit, which is the honest way for them to disappear.
    /// `lastFetch` still clears, so every line is re-asked immediately.
    func planFresh(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) async {
        if tripDoorNo != nil || onBoardDoorNo != nil { endTrip() }
        // A new destination is a new question; the old line filter was an
        // answer to the previous one.
        lineFilter = nil
        selected = nil
        trackedVehicleDoorNo = nil
        lastFetch = [:]
        await plan(from: from, to: to, force: true)
    }

    /// What the last manual refresh actually achieved.
    ///
    /// Shown next to the button, because a refresh that returns the same fix
    /// is the normal case and must not look like a failure — or, worse, like
    /// a success. İETT publishes a new position for a moving vehicle about
    /// every 60 seconds; pressing the button twice inside that window is
    /// supposed to produce nothing new, and the app should say so rather than
    /// re-render the same numbers and let the rider conclude the bus moved.
    enum RefreshOutcome: Equatable {
        case idle
        case working
        case newer(seconds: Int)     // a genuinely newer fix arrived
        case unchanged              // İETT has nothing newer yet
        case failed(String)
    }

    @Published private(set) var manualRefresh: RefreshOutcome = .idle

    /// Refresh the followed vehicle on demand.
    func refreshTrackedVehicle() async {
        // Never spend a request that cannot come back with anything new.
        if let ready = refreshReadyAt, ready > Date() { return }
        guard let door = trackedVehicleDoorNo ?? tripDoorNo,
              let line = vehicle(doorNo: door)?.lineCode else { return }
        let before = vehicle(doorNo: door)?.lastFix
        refreshReadyAt = nextFixDue(after: before)
        manualRefresh = .working
        await fetch(line: line, force: true)
        recompute()

        guard let after = vehicle(doorNo: door)?.lastFix else {
            manualRefresh = .failed("That bus is no longer reporting a position.")
            return
        }
        // Re-anchor on what we actually hold now. If the fetch brought a
        // newer fix, the next one is due 70s after *it*, not after the press.
        refreshReadyAt = nextFixDue(after: after)
        if let before, after <= before {
            manualRefresh = .unchanged
        } else {
            manualRefresh = .newer(seconds: Int(Date().timeIntervalSince(after)))
        }
    }
    /// When İETT could next plausibly have published, counted from the fix we
    /// hold — not from the moment the rider pressed.
    ///
    /// Anchoring on the press was a quiet insult to the rider: with a fix
    /// sixteen seconds old, İETT was due in fifty-four, and the button said
    /// seventy. It made the app the slowest part of the chain.
    ///
    /// The floor is ours, not İETT's. When a fix is already overdue the next
    /// one could land at any moment, and a button that can be held down is a
    /// button that burns the hourly quota on identical answers.
    private func nextFixDue(after fix: Date?) -> Date {
        let anchor = (fix ?? Date()).addingTimeInterval(Self.manualRefreshCooldown)
        return max(anchor, Date().addingTimeInterval(Self.minimumRequestGap))
    }
    
    /// The shortest gap between two of our own manual requests.
    static let minimumRequestGap: TimeInterval = 8

    func refresh(force: Bool = false) async {
        isRefreshing = true
        defer { isRefreshing = false }
        for line in watchList.prefix(await breadth(force: force)) {
            await fetch(line: line, force: force)
        }
        recompute()
    }

    /// How many lines one refresh may read, decided by who pays for it.
    ///
    /// A forced refresh is always something the rider did — a new destination,
    /// a pull-to-refresh, a return to the app — so it should cover every line
    /// the plan depends on. Against our own backend it can: the backend holds
    /// İETT's quota, and the phone asking it eight times costs nothing.
    ///
    /// Against İETT directly it must not. That budget is 70 requests an hour
    /// for the whole app, and eight per refresh spends it in eight refreshes —
    /// which is an afternoon of ordinary testing. Once it is gone every line
    /// returns `budgetExhausted`, no card can appear, and the screen sits on
    /// "looking for a live bus" for the rest of the hour.
    ///
    /// That is exactly what happened when this was a flat eight: the backend
    /// tunnel had died, every read fell through to İETT, and the hour's budget
    /// was gone long before the rider wondered why no bus had ever appeared.
    private func breadth(force: Bool) async -> Int {
        guard force else { return 1 }
        if await BackendClient.shared.isAvailable { return Self.maxWatchedLines }
        // Reading İETT ourselves, against a 15-an-hour allowance: two lines
        // per forced refresh leaves room for roughly one refresh every ten
        // minutes alongside the background poll.
        return 2
    }

    private func fetch(line: String, force: Bool = false) async {
        // Prefer the ROVA backend: it pays İETT's hourly quota, so the phone
        // can ask it far more often. Anything at all goes wrong — Mac asleep,
        // tunnel down, no data for the line — and we fall straight through to
        // İETT, which is what the app has always done.
        if await BackendClient.shared.isAvailable {
            let watch = line == focusedJourney?.option.busLegs.first?.lineCode
            do {
                let v = try await BackendClient.shared.vehicles(line: line, watch: watch)
                accept(v, for: line)
                liveSource = .backend
                // Count what is usable, not what is stored.
                //
                // This said "Connected — 32 vehicles on 142ES" while every one
                // of those fixes was days old and the screen beside it read
                // "looking for a live bus". Both were true and together they
                // were a lie: the rider was told the data was there and the
                // app was failing to show it, when the data was simply not
                // live. A count of rows is not a count of buses.
                let usable = v.filter { $0.fixAge <= ETAEngine.liveFixAgeLimit }
                backendStatus = usable.isEmpty
                    ? "Connected — but no live position on \(line) "
                      + "(newest \(Fmt.duration(Int(v.map(\.fixAge).min() ?? 0))) old)"
                    : "Connected — \(usable.count) live on \(line)"
                liveProblem = nil
                return
            } catch {
                backendStatus = error.localizedDescription
            }
        } else if await BackendClient.shared.isConfigured {
            backendStatus = "Unreachable — reading İETT directly"
        }

        do {
            let v = try await IETTLiveClient.shared.vehicles(line: line, force: force)
            accept(v, for: line)
            liveSource = .direct
            quotaBlockedUntil = nil
        } catch is CancellationError {
            // This app abandoned the request — a newer search replaced it, or
            // the screen went away. Nothing failed, so nothing is reported and
            // the line is left free to be fetched again immediately.
            return
        } catch {
            // Both refusals mean the same thing to the rider — no bus can
            // appear and nothing they do will change that for a while — so
            // both must say so. Covering only our own budget and not İETT's
            // own rate limit left the honest message unreachable in practice:
            // a live test proved the limit being hit was İETT's, which is the
            // branch that was still falling through to silence.
            if case LiveError.budgetExhausted(let retryAfter) = error {
                quotaBlockedUntil = Date().addingTimeInterval(max(0, retryAfter))
            } else if case LiveError.rateLimited(let retryAfter) = error {
                quotaBlockedUntil = Date().addingTimeInterval(max(0, retryAfter))
                liveProblem = error.localizedDescription
            } else {
                liveProblem = error.localizedDescription
            }
            lastFetch[line] = Date()
        }
        requestsLeft = await IETTLiveClient.shared.remainingRequestsThisHour
    }

    /// Test seam: hand the engine a plan without running the planner.
    func acceptOptionsForTesting(_ o: [JourneyOption],
                                 origin: CLLocationCoordinate2D) {
        plannedOrigin = origin
        unfilteredOptions = o
        options = o
        selected = o.first
    }

    /// Test seam: push known positions in without touching the network.
    func injectForTesting(vehicles v: [Vehicle], line: String) {
        accept(v, for: line)
        recompute()
    }

    private func accept(_ v: [Vehicle], for line: String) {
        vehicles[line] = Self.merge(existing: vehicles[line] ?? [], fresh: v,
                                    pinned: tripDoorNo ?? onBoardDoorNo)
        lastFetch[line] = Date()
        lastRefresh = Date()
        for veh in v { histories[veh.doorNo, default: VehicleHistory()].record(veh) }
    }

    /// İETT occasionally omits a vehicle from a single response and includes
    /// it again in the next one. Replacing the list wholesale made markers
    /// blink out and back; instead a vehicle is kept until its own last fix is
    /// genuinely old, and its true fix age keeps driving its data state, so
    /// nothing is shown as fresher than it is.
    nonisolated static func merge(existing: [Vehicle], fresh: [Vehicle],
                                  keepFor: TimeInterval = 150,
                                  pinned: String? = nil) -> [Vehicle] {
        var byDoor = Dictionary(fresh.map { ($0.doorNo, $0) }, uniquingKeysWith: { a, _ in a })
        for old in existing where byDoor[old.doorNo] == nil {
            // The bus you are riding is never quietly removed. Losing it
            // mid-journey and making you set your location again is not an
            // acceptable answer; if the feed goes quiet ROVA says so and keeps
            // the last known position on screen, labelled with its real age.
            if old.doorNo == pinned || old.fixAge <= keepFor { byDoor[old.doorNo] = old }
        }
        return Array(byDoor.values)
    }

    /// Door numbers already accepted as running the watched route. Keeping them
    /// is what stops a noisy fix from making a bus vanish for one poll: a
    /// vehicle joins at 450 m from the route and only leaves beyond 900 m.
    private var onRouteDoors: Set<String> = []

    func invalidateSchedules() { departureCache = [:] }

    /// The options a line filter leaves, or all of them when there is none.
    ///
    /// Unknown lines are not silently dropped to nothing: `restrictToLine`
    /// refuses a line that serves no option, so by the time this runs the
    /// filter is known to match something.
    private static func applying(_ line: String?,
                                 to all: [JourneyOption]) -> [JourneyOption] {
        guard let line else { return all }
        let kept = all.filter { o in
            o.lineCodes.contains { $0.caseInsensitiveCompare(line) == .orderedSame }
        }
        return kept.isEmpty ? all : kept
    }

    private func recompute() {
        if watchedLineCode == nil {
            let filtered = Self.applying(lineFilter, to: unfilteredOptions)
            if !unfilteredOptions.isEmpty, filtered.count != options.count {
                options = filtered
            }
        }
        departureCache = [:]          // timetable answers age as the clock moves
        var next: [UUID: (ETA?, [ETA])] = [:]
        for o in options {
            guard let leg = o.busLegs.first, let line = leg.lineCode,
                  let board = leg.boardStop else { continue }
            let pool = vehicles[line] ?? []
            guard !pool.isEmpty else { next[o.id] = (nil, []); continue }
            let cands = eta.candidates(vehicles: pool, lineCode: line, boardStop: board,
                                       preferredPattern: leg.patternId, histories: histories)
            next[o.id] = (cands.first?.eta, cands.dropFirst().prefix(4).map(\.eta))
        }
        live = next
        restoreTripIfPossible()
        holdCountdownSubjects()
        refreshMotion()
        announceAlightWarnings()
    }

    /// Which vehicle each journey's countdown is about.
    ///
    /// Kept across refreshes so the headline cannot silently jump from one
    /// bus to another. A subject is released only when its vehicle is no
    /// longer reporting an arrival at all — it has passed the stop, or gone
    /// quiet past the usable age — and the replacement is then the soonest
    /// bus that can still be reached.
    private var countdownSubject: [UUID: String] = [:]

    /// Journeys whose countdown changed to a different vehicle on the last
    /// refresh, so the screen can say the previous one is gone rather than
    /// quietly showing a different number.
    private(set) var countdownChanged: Set<UUID> = []

    private func holdCountdownSubjects() {
        var changed: Set<UUID> = []
        for o in options {
            let pool = ([live[o.id]?.0].compactMap { $0 } + (live[o.id]?.1 ?? []))
            let doors = Set(pool.compactMap(\.vehicleDoorNo))

            if let current = countdownSubject[o.id], doors.contains(current) {
                continue                      // still approaching: keep counting it
            }
            // Gone. Choose the soonest one that can still be reached, and
            // record that the subject moved.
            var j = LiveJourney(option: o, nearestETA: live[o.id]?.0,
                                alternatives: live[o.id]?.1 ?? [])
            if let origin = plannedOrigin, let board = o.busLegs.first?.boardStop {
                j.measuredWalk = WalkTimes.shared.walk(from: origin, to: board)
            }
            let replacement = j.firstCatchable?.vehicleDoorNo ?? j.allETAs.first?.vehicleDoorNo
            if countdownSubject[o.id] != nil, replacement != countdownSubject[o.id] {
                changed.insert(o.id)
            }
            countdownSubject[o.id] = replacement
        }
        countdownChanged = changed
    }

    // MARK: vehicle lookup

    func vehicle(doorNo: String) -> Vehicle? {
        for (_, list) in vehicles { if let v = list.first(where: { $0.doorNo == doorNo }) { return v } }
        return nil
    }

    func history(doorNo: String) -> VehicleHistory? { histories[doorNo] }

    /// Vehicles worth drawing on the map for the current context.
    var mapVehicles: [Vehicle] {
        guard let ctx = routeContext else { return [] }
        let followed = tripDoorNo ?? onBoardDoorNo
        return (vehicles[ctx.line] ?? []).filter { v in
            // Whatever else the filters say, the bus you are on stays.
            if v.doorNo == followed { return true }
            // A vehicle that has not reported for a quarter of an hour is not
            // traffic. İETT keeps listing buses that finished their shift —
            // 112 of them on 34BZ at 02:07, median fix 2.5 hours old — and
            // drawing those fills the map with vehicles that will never move.
            guard v.fixAge <= ETAEngine.liveFixAgeLimit else { return false }
            // The same line runs back the other way along the same road, and
            // those buses snapped onto this route perfectly — which is how a
            // bus that was driving *away* appeared on the map as one coming
            // towards you. A vehicle is only drawn on this route if it says it
            // is running this güzergah.
            guard v.patternId.isEmpty || ctx.servingPatterns.contains(v.patternId) else { return false }
            guard let snap = Geo.snap(v.coordinate, to: ctx.shape) else { return false }
            let limit = onRouteDoors.contains(v.doorNo) ? 900.0 : 450.0
            guard snap.offset < limit else { return false }
            let behind = ctx.boardAlong - snap.along
            return behind > -1500 && behind < 25_000
        }
    }

    struct RouteContext {
        let line: String
        let patternId: String
        let shape: [CLLocationCoordinate2D]
        let boardAlong: Double
        let boardStop: Stop
        /// Every güzergah of this line that calls at the boarding stop and
        /// then the alighting stop, in that order — in other words, every
        /// variant that can actually make this journey.
        let servingPatterns: Set<String>
    }

    /// Geometry of the bus leg currently on screen.
    var routeContext: RouteContext? {
        if let m = routeContextMemo, m.rev == revision { return m.value }
        let value = computeRouteContext()
        routeContextMemo = (revision, value)
        return value
    }

    private func computeRouteContext() -> RouteContext? {
        guard let leg = focusedJourney?.option.busLegs.first,
              let line = leg.lineCode, let board = leg.boardStop,
              let pid = leg.patternId else { return nil }
        let shape = store.patternShape(pid)
        guard shape.count > 2 else { return nil }
        let stops = store.patternStops(pid)
        let boardIdx = stops.firstIndex { $0.stopCode == board.code } ?? 0
        let cum = Geo.cumulative(shape)

        // A line runs several güzergah variants, and the timetable may pick
        // one that nothing is driving right now. Requiring an exact match
        // made every live bus invisible: on 34C the planner chose
        // 34C_D_D9055, which had zero vehicles, while 142 were running other
        // variants of the same line that call at both of these stops.
        //
        // So the test is what the vehicle's own güzergah does, not what it is
        // called: does it stop here, and later there? That is read from the
        // bundle, so it is a fact rather than a guess — and it still excludes
        // the opposite direction, which was the reason for the strict rule in
        // the first place, because a return variant reaches the alighting
        // stop before the boarding one.
        var serving: Set<String> = [pid]
        if let alight = leg.alightStop {
            for p in store.patterns(ofLine: line) {
                let ps = store.patternStops(p.id)
                guard let b = ps.firstIndex(where: { $0.stopCode == board.code }),
                      let a = ps.firstIndex(where: { $0.stopCode == alight.code }),
                      b < a else { continue }
                serving.insert(p.id)
            }
        }

        return RouteContext(line: line, patternId: pid, shape: shape,
                            boardAlong: cum[min(boardIdx, cum.count - 1)],
                            boardStop: board, servingPatterns: serving)
    }

    /// Hands the animator the route and the latest fixes.
    private func refreshMotion() {
        guard let ctx = routeContext else { motion.clear(); return }
        motion.setRoute(ctx.shape, boardAlong: ctx.boardAlong)
        let onScreen = mapVehicles
        onRouteDoors = Set(onScreen.map(\.doorNo))
        guard !onScreen.isEmpty else { motion.clear(); return }
        let speeds = Dictionary(uniqueKeysWithValues:
            onScreen.map { ($0.doorNo, histories[$0.doorNo]?.speedMetresPerSecond) })
        motion.update(vehicles: onScreen, speeds: speeds)
    }

    /// Where a tapped bus is now, and the stop it is coming to. The map cuts
    /// whichever geometry it is drawing between these two points.
    func approachEndpoints(forVehicle door: String)
        -> (CLLocationCoordinate2D, CLLocationCoordinate2D)? {
        guard let ctx = routeContext, let v = vehicle(doorNo: door),
              let snap = Geo.snap(v.coordinate, to: ctx.shape), snap.offset < 900,
              snap.along < ctx.boardAlong else { return nil }
        let here = motion.display(doorNo: door)?.coordinate ?? v.coordinate
        return (here, ctx.boardStop.coordinate)
    }

    /// Where you are now, and where you get off.
    func rideAheadEndpoints() -> (CLLocationCoordinate2D, CLLocationCoordinate2D)? {
        guard let door = onBoardDoorNo, let leg = onBoardLeg,
              let alight = leg.alightStop else { return nil }
        let here = motion.display(doorNo: door)?.coordinate
            ?? vehicle(doorNo: door)?.coordinate
        guard let here else { return nil }
        return (here, alight.coordinate)
    }

    /// The stretch of route a tapped bus still has to cover before it reaches
    /// your boarding stop — "where it is now, and how it gets to me".
    func approachShape(forVehicle door: String) -> [CLLocationCoordinate2D] {
        guard let ctx = routeContext,
              let v = vehicle(doorNo: door),
              let snap = Geo.snap(v.coordinate, to: ctx.shape), snap.offset < 900,
              snap.along < ctx.boardAlong else { return [] }
        let cum = Geo.cumulative(ctx.shape)
        // Start from where the marker is drawn, not the raw fix, so the line
        // begins at the bus you can see.
        let from = motion.display(doorNo: door).flatMap {
            Geo.snap($0.coordinate, to: ctx.shape)?.along
        } ?? snap.along
        return Geo.slice(ctx.shape, cumulative: cum,
                         from: min(from, ctx.boardAlong), to: ctx.boardAlong)
    }

    /// The part of the route that bus then carries you along, board → alight.
    func rideShape() -> [CLLocationCoordinate2D] {
        focusedJourney?.option.busLegs.first?.shape ?? []
    }

    /// Tapping a bus should show the journey that bus actually gives you, so a
    /// tap on a vehicle belonging to another option switches to that option.
    func selectVehicle(_ door: String) {
        if let v = vehicle(doorNo: door),
           focusedJourney?.option.busLegs.first?.lineCode != v.lineCode,
           let owning = journeys.first(where: { $0.option.lineCodes.first == v.lineCode }) {
            select(owning.option)
        }
        trackedVehicleDoorNo = door
        // Resubscribe at once. Waiting for the next tick meant up to ten
        // seconds of a tapped bus sitting still before anything arrived, which
        // reads as "the app is frozen" — and is how a correct socket still
        // feels broken.
        syncSocketSubscription()
    }

    // MARK: the trip

    /// Press Start on a bus and ROVA follows that one vehicle, and nothing
    /// else, until you reach your destination.
    @Published private(set) var tripDoorNo: String?

    enum TripPhase: Equatable {
        case waiting        // the bus has not reached your stop yet
        case riding         // it is past your stop, so you are on it
        case arrived
    }

    private let tripStore = TripPersistence()
    /// A trip read from disk that has not been matched to a plan yet.
    private var pendingRestore: TripPersistence.Saved?

    /// Start is the rider telling us they are on this bus.
    ///
    /// It used to leave `onBoardDoorNo` nil and wait to *observe* boarding
    /// from GPS, and `board()` was called from nowhere at all — so on many
    /// journeys the app never once believed the rider was aboard. Everything
    /// that matters hangs off that belief: the Lock Screen activity, the
    /// spoken warnings, and whose position the progress is measured from. A
    /// rider pressed Start on the bus they were standing in and got silence
    /// the whole way home, while the screen placed them five stops behind.
    ///
    /// Observation was the wrong instrument. It required the rider's fix to
    /// be within 45 m of a route drawn as straight hops between stops, which
    /// a real road is not, and to be past the boarding stop by İETT's reckoning
    /// — a reckoning that can be a minute stale. Pressing Start is not a weak
    /// signal to be confirmed by inference: it is the rider stating where they
    /// are, which is the most reliable thing we will ever have.
    func startTrip(_ door: String) {
        tripDoorNo = door
        trackedVehicleDoorNo = door
        onBoardDoorNo = door
        refreshMotion()
        syncSocketSubscription()
        persistTrip()
        NotificationCenterService.shared.resetTripWarnings()
        SpokenGuidance.shared.resetTrip()
        onTripRunningChanged?(true)
        Haptic.success()
    }

    /// The rider has arrived. Everything goes back to how it was before Start.
    /// The rider has arrived. Everything derived from the finished journey
    /// goes with it.
    ///
    /// It used to clear only the trip itself and leave every cache that had
    /// been filled during it — the options, the live ETAs, which vehicle each
    /// countdown was about, the departure answers, any line the rider had
    /// pinned. Setting a new destination then planned into a half-populated
    /// engine and the screen stayed empty, and the only thing that cleared it
    /// was force-quitting the app. The rider had to do that after every
    /// single journey.
    func endTrip() {
        tripDoorNo = nil
        onBoardDoorNo = nil
        trackedVehicleDoorNo = nil
        selected = nil
        pendingRestore = nil
        options = []
        unfilteredOptions = []
        live = [:]
        countdownSubject = [:]
        countdownChanged = []
        departureCache = [:]
        lastFetch = [:]
        lineFilter = nil
        watchedLineCode = nil
        chosenAlightStopCode = nil
        tripStore.clear()
        NotificationCenterService.shared.resetTripWarnings()
        SpokenGuidance.shared.resetTrip()
        onTripRunningChanged?(false)
        Task { await TripActivityController.shared.end() }
        refreshMotion()
    }

    private func persistTrip() {
        guard let door = tripDoorNo, let sig = focusedJourney?.option.signature else {
            tripStore.clear(); return
        }
        // Keep the original start time across saves, or a trip would look new
        // every time the rider boards or the plan is refreshed, and would
        // never age out.
        let started = tripStore.load()?.startedAt ?? Date()
        tripStore.save(.init(doorNo: door, signature: sig,
                             startedAt: started, onBoard: onBoardDoorNo != nil))
    }

    /// Called once the planner has produced options again, to put a trip that
    /// was already under way back on screen. Matching is by signature, because
    /// a replanned journey is a different object but the same journey.
    private func restoreTripIfPossible() {
        guard tripDoorNo == nil, let saved = pendingRestore ?? tripStore.load() else { return }
        guard let match = options.first(where: { $0.signature == saved.signature }) else {
            // The plan has not caught up yet. Hold it rather than dropping it:
            // the rider is still on the bus whether or not we have replanned.
            pendingRestore = saved
            return
        }
        pendingRestore = nil
        selected = match
        tripDoorNo = saved.doorNo
        trackedVehicleDoorNo = saved.doorNo
        if saved.onBoard { onBoardDoorNo = saved.doorNo }
        onTripRunningChanged?(true)
        refreshMotion()
        syncSocketSubscription()
    }

    func board(_ door: String) {
        onBoardDoorNo = door
        trackedVehicleDoorNo = door
        refreshMotion()
        syncSocketSubscription()
        persistTrip()
    }

    func getOff() {
        onBoardDoorNo = nil
        refreshMotion()
        persistTrip()
    }

    /// The leg after the one being followed, when there is one. İETT's fleet
    /// service returns no vehicles at all for the Metrobüs lines — checked
    /// again on 2026-11-12, lines 34 and 34A both answer with zero positions —
    /// so a journey that continues onto it has a timetable and nothing more.
    /// Saying that is better than a screen that looks broken.
    var legAfterFollowed: (line: String, hasLiveData: Bool, board: String)? {
        guard tripDoorNo != nil || onBoardDoorNo != nil,
              let option = focusedJourney?.option, option.busLegs.count > 1,
              let next = option.busLegs.dropFirst().first,
              let line = next.lineCode else { return nil }
        let reporting = !(vehicles[line] ?? []).isEmpty
        return (line, reporting, next.boardStop?.name ?? "the transfer stop")
    }

    /// Seconds since the followed bus last published a position, when that is
    /// long enough to be worth saying out loud.
    var followedBusSilentFor: TimeInterval? {
        guard let d = tripDoorNo ?? onBoardDoorNo, let v = vehicle(doorNo: d) else { return nil }
        return v.fixAge > 240 ? v.fixAge : nil
    }

    /// Where the followed bus is in the journey. Derived from its own position
    /// against your boarding stop, so it advances by itself — no button to
    /// forget to press.
    var tripPhase: TripPhase {
        guard let door = tripDoorNo, let ctx = routeContext else { return .waiting }
        // Aboard: the rider's own progress decides, not the vehicle's fix.
        //
        // This used to need a vehicle position before it would answer at all,
        // so a bus that stopped reporting froze the phase — and with it the
        // Lock Screen and every spoken warning — on a rider who was still
        // very much moving.
        if onBoardDoorNo == door {
            if let p = tripProgress, p.stopsRemaining <= 0 { return .arrived }
            return .riding
        }
        guard let v = vehicle(doorNo: door),
              let snap = Geo.snap(v.coordinate, to: ctx.shape) else { return .waiting }
        guard let leg = focusedJourney?.option.busLegs.first,
              let alight = leg.alightStop else { return .waiting }
        let stops = store.patternStops(ctx.patternId)
        let cum = Geo.cumulative(ctx.shape)
        if let ai = stops.firstIndex(where: { $0.stopCode == alight.code }),
           ai < cum.count, snap.along >= cum[ai] - 30 { return .arrived }
        // 40 m of slack: a bus sitting at the stop should already read as
        // boarded rather than still approaching.
        return snap.along >= ctx.boardAlong - 40 ? .riding : .waiting
    }

    /// The stops a journey calls at, board → alight, with predicted times from
    /// the best vehicle currently running it. With no vehicle reporting, the
    /// times come from the timetable and are marked as such by the caller.
    func previewStops(for option: JourneyOption) -> [TripStop] {
        guard let leg = option.busLegs.first, let pid = leg.patternId,
              let board = leg.boardStop, let alight = leg.alightStop,
              let pat = store.patterns[pid] else { return [] }
        let ps = store.patternStops(pid)
        guard let bi = ps.firstIndex(where: { $0.stopCode == board.code }),
              let ai = ps.firstIndex(where: { $0.stopCode == alight.code }), ai > bi else { return [] }

        let live = live[option.id]
        let door = (live?.eta ?? live?.alternatives.first)?.vehicleDoorNo
        let v = door.flatMap { vehicle(doorNo: $0) }

        // Timetable baseline: the run time between stops, which exists whether
        // or not a bus is reporting right now.
        let base = Date()
        var out: [TripStop] = []
        var previous: Date?
        for i in bi...ai {
            guard let st = store.stop(ps[i].stopCode) else { continue }
            let when: Date?
            if let v {
                when = eta.estimate(vehicle: v, pattern: pat, stopIndex: i,
                                    history: histories[v.doorNo])
                    .map { base.addingTimeInterval($0.predictedMinutes * 60) }
            } else if let first = cachedDeparture(for: leg) {
                when = first.addingTimeInterval(Double(ps[i].offsetSec - ps[bi].offsetSec))
            } else {
                when = nil
            }
            let gap = (when != nil && previous != nil)
                ? Int(when!.timeIntervalSince(previous!).rounded()) : nil
            if when != nil { previous = when }
            out.append(TripStop(code: st.code, name: st.name, index: i,
                                lat: st.lat, lon: st.lon, eta: when,
                                passed: false, isBoard: i == bi, isAlight: i == ai,
                                secondsFromPrevious: gap))
        }
        return out
    }

    /// The vehicle Start would follow for this journey, if one is reporting.
    func startableVehicle(for option: JourneyOption) -> String? {
        let l = live[option.id]
        return (l?.eta ?? l?.alternatives.first)?.vehicleDoorNo
    }

    /// The stops this bus calls at, from where it is now to where you get off.
    /// Where the rider has said they will get off, overriding the plan.
    ///
    /// The planner picks an alighting stop from distance to the destination,
    /// and on 2026-12-13 it picked one too far: VİFA, when İSTANBUL
    /// BÜYÜKŞEHİR BELEDİYESİ — the stop before — was the one beside the
    /// rider's destination. Nothing in the data makes that choice certainly
    /// right, and the rider standing on the bus always knows better than a
    /// distance comparison does. So they can say, and what they say wins.
    @Published private(set) var chosenAlightStopCode: String?

    /// The stop the trip actually ends at: the rider's choice if they made
    /// one, otherwise the planner's.
    var effectiveAlightStop: Stop? {
        if let code = chosenAlightStopCode, let s = store.stop(code) { return s }
        return focusedJourney?.option.busLegs.first?.alightStop
    }

    /// Get off somewhere else on the same ride.
    ///
    /// The bus does not change and neither does the trip: only where it ends.
    /// Refused for a stop that is not ahead on this pattern, because getting
    /// off behind you is not a thing we can usefully count down to.
    @discardableResult
    func chooseAlightStop(_ code: String) -> Bool {
        guard let ctx = routeContext,
              let leg = focusedJourney?.option.busLegs.first,
              let board = leg.boardStop else { return false }
        let ps = store.patternStops(ctx.patternId)
        guard let bi = ps.firstIndex(where: { $0.stopCode == board.code }),
              let ni = ps.firstIndex(where: { $0.stopCode == code }),
              ni > bi else { return false }
        chosenAlightStopCode = code
        // The warnings are about a different stop now, so the ones already
        // given for the old one must not suppress the new ones.
        NotificationCenterService.shared.resetTripWarnings()
        SpokenGuidance.shared.resetTrip()
        recompute()
        return true
    }

    func tripStops() -> [TripStop] {
        guard let door = tripDoorNo, let ctx = routeContext,
              let leg = focusedJourney?.option.busLegs.first,
              let board = leg.boardStop,
              let alight = effectiveAlightStop,
              let pat = store.patterns[ctx.patternId] else { return [] }
        // No live vehicle is not a reason to have no stop list.
        //
        // This required one, so the whole list vanished the moment the feed
        // went quiet — on a rider who was sitting on the bus and could see
        // perfectly well where they were. The stops and their order come from
        // the bundle; only the predicted times need a vehicle.
        let v = vehicle(doorNo: door)
        let snap = v.flatMap { Geo.snap($0.coordinate, to: ctx.shape) }

        let ps = store.patternStops(ctx.patternId)
        guard let bi = ps.firstIndex(where: { $0.stopCode == board.code }),
              let ai = ps.firstIndex(where: { $0.stopCode == alight.code }),
              ai > bi else { return [] }

        // Show a little of the road already behind the bus, so you can see
        // where it is coming from, then everything up to your stop.
        let vehicleIndex = snap.map { $0.segment + ($0.t >= 0.999 ? 1 : 0) } ?? bi
        let from = max(0, min(vehicleIndex - 1, bi))
        var out: [TripStop] = []
        var previousETA: Date?
        for i in from...ai {
            guard let st = store.stop(ps[i].stopCode) else { continue }
            let predicted = v.flatMap {
                eta.estimate(vehicle: $0, pattern: pat, stopIndex: i,
                             history: histories[door])
            }.map { Date().addingTimeInterval($0.predictedMinutes * 60) }
            let gap = (predicted != nil && previousETA != nil)
                ? Int(predicted!.timeIntervalSince(previousETA!).rounded()) : nil
            if predicted != nil { previousETA = predicted }
            out.append(TripStop(
                code: st.code, name: st.name, index: i,
                lat: st.lat, lon: st.lon,
                eta: predicted,
                passed: i < vehicleIndex,
                isBoard: i == bi, isAlight: i == ai,
                secondsFromPrevious: gap))
        }
        return out
    }

    /// Where the bus is along the ride, right now.
    ///
    /// Nil when there is no trip, or when the latest fix is too old to place
    /// the bus honestly. A progress marker that keeps sliding on a dead fix is
    /// the most convincing lie this app could tell, because it looks exactly
    /// like working live tracking.
    var tripProgress: TripProgress? {
        let here = locationProvider?().map {
            String(format: "%.5f,%.5f", $0.latitude, $0.longitude)
        } ?? "-"
        if let m = tripProgressMemo, m.rev == revision, m.here == here {
            return m.value
        }
        let value = computeTripProgress()
        tripProgressMemo = (revision, here, value)
        return value
    }

    private func computeTripProgress() -> TripProgress? {
        guard let door = tripDoorNo, let ctx = routeContext else { return nil }
        // Aboard, the journey needs neither the vehicle nor a fresh fix for it.
        //
        // This required a live position no older than the staleness limit, and
        // that requirement is what stopped the app working on the one thing it
        // promises. Underground, out of signal, or simply when İETT went quiet,
        // the fix aged out and progress became nil — so the Lock Screen froze
        // and no stop was ever announced, while the rider's own phone knew
        // exactly where they were the whole time.
        //
        // The route is on the device and the position is the phone's. Neither
        // needs a network, so neither may be gated on one.
        let aboardNow = onBoardDoorNo == door
        let v = vehicle(doorNo: door)
        if !aboardNow {
            guard let v, v.fixAge <= ETAEngine.liveFixAgeLimit else { return nil }
        }
        let shape = store.realShape(ctx.patternId) ?? ctx.shape
        let stops = tripStops()
        guard stops.count >= 2 else { return nil }

        // Distance along the route of each stop in the list.
        let cum = Geo.cumulative(shape)
        var positions: [Double] = []
        positions.reserveCapacity(stops.count)
        for st in stops {
            guard let snap = Geo.snap(.init(latitude: st.lat, longitude: st.lon),
                                      to: shape),
                  snap.segment + 1 < cum.count else { return nil }
            positions.append(cum[snap.segment]
                + (cum[snap.segment + 1] - cum[snap.segment]) * snap.t)
        }
        // Positions must increase along the route, or the bus cannot be placed
        // between two of them. Out-of-order stops mean the wrong güzergah.
        guard zip(positions, positions.dropFirst()).allSatisfy({ $0 <= $1 }) else { return nil }

        // Whose position is the journey's position?
        //
        // Until the rider is on the bus, the bus's — that is the thing being
        // waited for. Once they are on it, their own, because it is theirs,
        // it is current, and it does not need the network.
        //
        // This used to depend on the rider tapping "I am on this bus", a
        // control that has since been removed, so it never became true and
        // every trip ran on İETT's fix. That fix can be a minute behind, and
        // on 2026-11-26 it cost a stop: the rider reached their destination
        // while the Lock Screen still read "two stops to go", then jumped
        // straight to "arrived" — both warnings skipped, with nothing said.
        //
        // Boarding is now observed rather than declared: the rider is aboard
        // once their own position is on the route, past the boarding stop.
        // Nothing to press, and nothing to forget to press.
        let riderPoint = locationProvider?()
        let aboard = onBoardDoorNo == door
            || isAboard(riderPoint, shape: shape, cumulative: cum,
                        boardingAt: positions.first ?? 0)
        // Once the rider says they are aboard, their phone is the better
        // instrument and it is not close. İETT's fix is a third party's
        // report of where the bus was; the phone is first-hand, current, and
        // works with no signal at all. On 2026-12-03 the gap was five stops:
        // the rider was at Küçükçekmece while the app, reading İETT, still
        // had them approaching Florya.
        //
        // No tolerance test here. The rider has told us which bus they are
        // on, so a fix that is briefly off the drawn line is GPS error or a
        // route drawn as straight hops between stops — not evidence that they
        // got off. Only a missing fix falls back to the vehicle.
        guard let point = (aboard ? riderPoint : nil) ?? v?.coordinate else { return nil }
        // Never assign a @Published straight from here.
        //
        // This is a computed property, and the map reads it inside its body.
        // A plain `riderIsAboard = aboard` therefore published a change from
        // within a view update: SwiftUI redrew, the redraw read this property
        // again, which published again. The main thread spun until the
        // watchdog killed the app — which is what pressing Start did, every
        // time, with "Publishing changes from within view updates" in the log.
        //
        // Guarded so it only fires on a real change, and hopped to the next
        // main-actor turn so it lands outside the update that is running.
        if riderIsAboard != aboard {
            Task { @MainActor [weak self] in self?.riderIsAboard = aboard }
        }
        return TripProgressCalculator.progress(coordinate: point, shape: shape,
                                               stops: stops, stopPositions: positions)
    }

    /// True while the followed journey is being driven by the rider's own GPS
    /// rather than by İETT's fix for the vehicle.
    @Published private(set) var riderIsAboard = false

    /// Is the rider on the bus?
    ///
    /// Two conditions, both measured. They must be on the route — a position
    /// a hundred metres off it belongs to someone walking a parallel street,
    /// not riding. And they must be past the stop they board at, because
    /// standing at that stop waiting is the one moment this must not call
    /// boarding: the bus is still the thing to watch.
    private func isAboard(_ here: CLLocationCoordinate2D?,
                          shape: [CLLocationCoordinate2D],
                          cumulative cum: [Double],
                          boardingAt: Double) -> Bool {
        guard let here, let snap = Geo.snap(here, to: shape),
              snap.segment + 1 < cum.count else { return false }
        guard snap.offset <= JourneyEngine.onRouteToleranceMetres else { return false }
        let along = cum[snap.segment]
            + (cum[snap.segment + 1] - cum[snap.segment]) * snap.t
        return along >= boardingAt + JourneyEngine.boardedPastStopMetres
    }

    /// How far off the drawn route a rider may be and still count as on it.
    /// Wide enough for GPS in a street of tall buildings, narrow enough to
    /// exclude the pavement of the next road over.
    static let onRouteToleranceMetres: Double = 45

    /// How far past the boarding stop counts as having boarded, rather than
    /// standing at it.
    static let boardedPastStopMetres: Double = 60

    /// Buzz the rider's pocket two stops out, then one stop out.
    ///
    /// Driven by measured progress along the route rather than by a
    /// countdown. A timer says "two minutes" whether or not the bus moved;
    /// standing up at the wrong stop because of a stale estimate is the
    /// failure this project exists to avoid.
    /// A new GPS fix arrived. Drive the trip from it.
    ///
    /// The Lock Screen Activity, the spoken warnings and the progress bar all
    /// hung off `recompute()`, which runs on the network poll. So in the
    /// background, with no poll and no view updates, nothing moved: the rider
    /// had to open the app to make the Activity catch up, which is the exact
    /// opposite of what a Lock Screen Activity is for.
    ///
    /// Progress is measured from the rider's own position now, and this is
    /// where that position arrives — including while the screen is off and
    /// the phone is in a pocket. It costs no network and no quota.
    func riderMoved() {
        guard tripDoorNo != nil else { return }
        // The progress memo is keyed on the position, so reading it here
        // recomputes against the fix that just landed.
        announceAlightWarnings()
    }

    private func announceAlightWarnings() {
        guard tripDoorNo != nil, let p = tripProgress,
              let leg = focusedJourney?.option.busLegs.first,
              let alight = effectiveAlightStop else { return }
        // Only once the rider is actually past their boarding stop: before
        // that, "two stops to go" is about a bus they are not on yet.
        guard tripPhase == .riding else { return }
        updateLiveActivity(progress: p, leg: leg, alight: alight)
        speakAlightWarnings(progress: p, alight: alight)
        NotificationCenterService.shared.updateAlightWarnings(
            stopsRemaining: p.stopsRemaining,
            nextStopName: p.nextStop?.name ?? alight.name,
            alightStopName: alight.name,
            lineCode: leg.lineCode ?? "")
    }

    /// Say the stop out loud, for a rider with headphones in and the phone
    /// in a pocket.
    ///
    /// Driven by the same measured progress as the Lock Screen and the
    /// notification, so the three can never disagree — and so a stale fix
    /// silences all of them together rather than leaving a confident voice
    /// naming a stop nobody is near.
    private func speakAlightWarnings(progress p: TripProgress, alight: Stop) {
        let voice = SpokenGuidance.shared
        switch p.stopsRemaining {
        case 2:
            voice.announce("Two stops to go. You get off at \(alight.name) after next.",
                           id: "ready")
        case 1:
            voice.announce("Get off at the next stop. \(alight.name).", id: "next")
        case 0:
            voice.announce("This is your stop. \(alight.name).", id: "now")
        default:
            break
        }
    }

    /// Keep the Lock Screen in step with the ride.
    private func updateLiveActivity(progress p: TripProgress,
                                    leg: JourneyLeg, alight: Stop) {
        guard let door = tripDoorNo else { return }
        let live = vehicle(doorNo: door).map { $0.fixAge <= ETAEngine.liveFixAgeLimit } ?? false
        let state = TripActivityAttributes.ContentState(
            nextStopName: p.nextStop?.name ?? alight.name,
            previousStopName: p.previousStop?.name ?? "",
            stopsRemaining: p.stopsRemaining,
            arrivalAtAlight: onBoardETA.map { Date().addingTimeInterval($0.predictedMinutes * 60) },
            // The whole ride, not the gap between two stops: a bar that
            // empties again at every stop never shows the journey getting
            // shorter, which is the only thing a rider glancing at a Lock
            // Screen wants from it.
            fraction: p.journeyFraction,
            isLive: live)
        let line = leg.lineCode ?? ""
        let stop = alight.name
        Task {
            let c = TripActivityController.shared
            if await c.isRunning { await c.update(state) }
            else { await c.start(lineCode: line, alightStopName: stop,
                                 doorNo: door, state: state) }
        }
    }

    /// Supplies the rider's own position while aboard. Injected so the engine
    /// stays testable without CoreLocation.
    var locationProvider: (() -> CLLocationCoordinate2D?)?

    /// Called when a trip starts and ends, so location tracking can be raised
    /// for the ride and dropped afterwards. Injected rather than referenced
    /// directly so the engine stays testable without CoreLocation.
    var onTripRunningChanged: ((Bool) -> Void)?

    private var onBoardLeg: JourneyLeg? {
        guard onBoardDoorNo != nil else { return nil }
        return focusedJourney?.option.busLegs.first
    }

    /// When you get off, and how many stops are left — the only two numbers
    /// that matter once you are aboard.
    var onBoardETA: ETA? {
        guard let door = onBoardDoorNo, let v = vehicle(doorNo: door),
              let leg = onBoardLeg, let pid = leg.patternId,
              let alight = leg.alightStop, let pat = store.patterns[pid] else { return nil }
        let stops = store.patternStops(pid)
        guard let idx = stops.firstIndex(where: { $0.stopCode == alight.code }) else { return nil }
        return eta.estimate(vehicle: v, pattern: pat, stopIndex: idx, history: histories[door])
    }

    /// The stretch of route still ahead of the bus you are on.
    var rideAheadShape: [CLLocationCoordinate2D] {
        guard let door = onBoardDoorNo, let ctx = routeContext,
              let leg = onBoardLeg, let alight = leg.alightStop else { return [] }
        let stops = store.patternStops(ctx.patternId)
        guard let idx = stops.firstIndex(where: { $0.stopCode == alight.code }) else { return [] }
        let cum = Geo.cumulative(ctx.shape)
        guard idx < cum.count else { return [] }
        let from = motion.display(doorNo: door).flatMap {
            Geo.snap($0.coordinate, to: ctx.shape)?.along
        } ?? vehicle(doorNo: door).flatMap { Geo.snap($0.coordinate, to: ctx.shape)?.along }
        guard let start = from, start < cum[idx] else { return [] }
        return Geo.slice(ctx.shape, cumulative: cum, from: start, to: cum[idx])
    }

    /// The next stop the given vehicle will call at on the watched route.
    func nextStopName(forVehicle door: String) -> String? {
        guard let ctx = routeContext,
              let v = vehicle(doorNo: door),
              let snap = Geo.snap(v.coordinate, to: ctx.shape) else { return nil }
        let stops = store.patternStops(ctx.patternId)
        let idx = min(snap.segment + 1, stops.count - 1)
        return store.stop(stops[idx].stopCode)?.name
    }

    /// How many stops the vehicle still has before the user's boarding stop.
    func stopsAway(forVehicle door: String) -> Int? {
        guard let j = focusedJourney else { return nil }
        let etas = ([j.nearestETA].compactMap { $0 } + j.alternatives)
        return etas.first { $0.vehicleDoorNo == door }?.stopsAway
    }

    /// The live ETA attached to a specific vehicle, if it has one.
    func eta(forVehicle door: String) -> ETA? {
        guard let j = focusedJourney else { return nil }
        return ([j.nearestETA].compactMap { $0 } + j.alternatives)
            .first { $0.vehicleDoorNo == door }
    }

    // MARK: scheduled fallback

    /// Next scheduled departures for a leg when no vehicle is reporting.
    func scheduledDepartures(for leg: JourneyLeg, limit: Int = 3) -> [Date] {
        guard let pid = leg.patternId, let board = leg.boardStop else { return [] }
        let ps = store.patternStops(pid)
        guard let idx = ps.firstIndex(where: { $0.stopCode == board.code }) else { return [] }
        let offset = ps[idx].offsetSec
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/Istanbul")!
        let now = Date()
        let midnight = cal.startOfDay(for: now)
        let services = store.activeServices(on: now)
        let starts = store.departures(pattern: pid, services: services)
        let nowSec = Int(now.timeIntervalSince(midnight))
        return starts.map { $0 + offset }
            .filter { $0 >= nowSec - 60 }
            .prefix(limit)
            .map { midnight.addingTimeInterval(TimeInterval($0)) }
    }
}
