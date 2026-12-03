import SwiftUI
import MapKit

struct SearchView: View {
    let title: String
    var onPick: (Place) -> Void
    /// Typing a line code is a different request from naming a place: it asks
    /// to watch that line, not to travel to it. Nil where the screen has no
    /// way to honour it, and the Lines section is then not offered at all
    /// rather than shown and dead.
    var onPickLine: ((BusLine) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var location: LocationService
    @StateObject private var model = SearchModel()
    @StateObject private var recents = RecentPlaces.shared
    @FocusState private var focused: Bool

    /// One way in and out, so every chosen place is remembered exactly once.
    private func choose(_ place: Place) {
        recents.remember(place)
        onPick(place)
    }

    var body: some View {
        NavigationStack {
            List {
                if model.query.isEmpty {
                    Section {
                        quick("Use my current location", "location.fill") {
                            guard let l = location.current else { return }
                            Task {
                                let n = await Reverse.describe(l.coordinate)
                                choose(Place(name: n.0, subtitle: n.1,
                                             lat: l.coordinate.latitude,
                                             lon: l.coordinate.longitude))
                            }
                        }
                        quick(DefaultJourney.origin.name, "house.fill") { choose(DefaultJourney.origin) }
                        quick(DefaultJourney.destination.name, "flag.checkered") { choose(DefaultJourney.destination) }
                    }
                    if !recents.places.isEmpty {
                        Section("Recent") {
                            ForEach(recents.places, id: \.self) { p in
                                Button { choose(p) } label: {
                                    row(p.name, p.subtitle, "clock.arrow.circlepath")
                                }
                                // Swipe to forget one, because a recents list
                                // you cannot prune becomes a list of places
                                // you went once and never want again.
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        withAnimation { recents.remove(p) }
                                    } label: { Label("Remove", systemImage: "trash") }
                                    // Stated, not inherited: the app's tint is
                                    // Color.primary, which is white in dark
                                    // mode, so the swipe action painted a white
                                    // trash icon on a white background.
                                    .tint(.red)
                                }
                            }
                            Button("Clear recent places") {
                                withAnimation { recents.removeAll() }
                            }
                            .font(.rvCaption)
                            .foregroundStyle(RV.Color.inkMuted)
                        }
                    }
                    Section("Nearby stops") {
                        ForEach(model.nearbyStops, id: \.0.code) { stop, d in
                            Button {
                                choose(Place(name: stop.name,
                                             subtitle: "\(stop.district) · İETT stop",
                                             lat: stop.lat, lon: stop.lon))
                            } label: {
                                stopRow(stop, d)
                            }
                        }
                    }
                } else {
                    // Lines first. Someone who typed "76D" typed a line code,
                    // and burying it under every stop whose name contains a
                    // seven answers a question they did not ask.
                    if let onPickLine, !model.lines.isEmpty {
                        Section("Lines") {
                            ForEach(model.lines) { line in
                                Button {
                                    onPickLine(line)
                                    dismiss()
                                } label: { lineRow(line) }
                            }
                        }
                    }
                    ForEach(model.results) { r in
                        Button { choose(r.place) } label: {
                            row(r.title, r.subtitle, "mappin.and.ellipse")
                        }
                    }
                    if model.results.isEmpty, model.lines.isEmpty, !model.searching {
                        Text("No places or lines found")
                            .foregroundStyle(RV.Color.inkMuted)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $model.query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Place, address, or line number")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task { model.loadNearby(location.current?.coordinate) }
        }
    }

    private func quick(_ t: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { row(t, "", icon) }
    }

    /// A line, named by where it runs rather than only by its code.
    ///
    /// The headsigns of its two directions say more than any distance would:
    /// a rider recognises their bus by where it is going, and "76D" alone is
    /// just the thing they already typed.
    @ViewBuilder
    private func lineRow(_ line: BusLine) -> some View {
        let heads = TransitStore.shared.patterns(ofLine: line.code)
            .map(\.headsign).filter { !$0.isEmpty }
        HStack(spacing: RV.Space.m) {
            LineBadge(code: line.code, compact: true)
                .frame(minWidth: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(line.name.isEmpty ? line.code : line.name)
                    .font(.rvBody).foregroundStyle(RV.Color.ink).lineLimit(1)
                if let first = heads.first {
                    Text(heads.count > 1 ? "\(first) ⇄ \(heads[1])" : first)
                        .font(.rvCaption).foregroundStyle(RV.Color.inkMuted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(RV.Color.inkFaint)
        }
    }

    /// A stop, with the lines that actually call there.
    ///
    /// A stop's name is not a reliable guide to what serves it: "AVCILAR
    /// METROBÜS" is an ordinary bus stop named after the Metrobüs station and
    /// no Metrobüs calls there at all. Choosing it expecting a Metrobüs makes
    /// the app look like it is lying when it is the name that misleads. The
    /// badges say what is true before the choice is made.
    @ViewBuilder
    private func stopRow(_ stop: Stop, _ d: Double) -> some View {
        let lines = TransitStore.shared.linesCalling(at: stop.code)
        HStack(spacing: RV.Space.m) {
            Image(systemName: "signpost.right.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(RV.Color.accent).frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(stop.name).font(.rvBody).foregroundStyle(RV.Color.ink).lineLimit(1)
                Text("\(stop.district) · \(Fmt.distance(d))")
                    .font(.rvCaption).foregroundStyle(RV.Color.inkMuted).lineLimit(1)
                if lines.isEmpty {
                    Text("no scheduled line calls here")
                        .font(.rvCaption).foregroundStyle(RV.Color.inkFaint)
                } else {
                    HStack(spacing: 4) {
                        ForEach(lines.prefix(5), id: \.self) { LineBadge(code: $0, compact: true) }
                        if lines.count > 5 {
                            Text("+\(lines.count - 5)")
                                .font(.rvCaption).foregroundStyle(RV.Color.inkMuted)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func row(_ t: String, _ s: String, _ icon: String) -> some View {
        HStack(spacing: RV.Space.m) {
            Image(systemName: icon).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(RV.Color.accent).frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(t).font(.rvBody).foregroundStyle(RV.Color.ink).lineLimit(1)
                if !s.isEmpty {
                    Text(s).font(.rvCaption).foregroundStyle(RV.Color.inkMuted).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

@MainActor
final class SearchModel: ObservableObject {
    struct Result: Identifiable, Hashable {
        let id = UUID()
        let title: String
        let subtitle: String
        let place: Place
    }

    @Published var query = "" { didSet { schedule() } }
    @Published private(set) var results: [Result] = []
    @Published private(set) var lines: [BusLine] = []
    @Published private(set) var nearbyStops: [(Stop, Double)] = []
    @Published private(set) var searching = false

    private var task: Task<Void, Never>?
    private let region = MKCoordinateRegion(
        center: .init(latitude: 41.03, longitude: 28.80),
        span: .init(latitudeDelta: 1.1, longitudeDelta: 1.6))

    func loadNearby(_ c: CLLocationCoordinate2D?) {
        let centre = c ?? Settings.shared.home.coordinate
        nearbyStops = TransitStore.shared.stopsNear(centre, radius: 900, limit: 12)
    }

    private func schedule() {
        task?.cancel()
        let q = query.trimmingCharacters(in: .whitespaces)
        // Lines resolve from the bundled database with no network and no
        // debounce, so they appear on the first character typed — which is
        // the whole point of knowing your line's number.
        lines = Array(LineWatch.lines(matching: q).prefix(6))
        guard q.count >= 2 else { results = []; searching = false; return }
        searching = true
        task = Task { [region] in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled else { return }

            // Local İETT stops first — they are what the planner can actually use.
            let folded = q.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "tr"))
            var out: [Result] = TransitStore.shared.stops.values
                .filter { $0.name.folding(options: [.diacriticInsensitive, .caseInsensitive],
                                          locale: Locale(identifier: "tr")).contains(folded) }
                .sorted { $0.name.count < $1.name.count }
                .prefix(5)
                .map { Result(title: $0.name, subtitle: "\($0.district) · İETT stop",
                              place: Place(name: $0.name, subtitle: "\($0.district) · İETT stop",
                                           lat: $0.lat, lon: $0.lon)) }

            let req = MKLocalSearch.Request()
            req.naturalLanguageQuery = q
            req.region = region
            if let resp = try? await MKLocalSearch(request: req).start() {
                for item in resp.mapItems.prefix(10) {
                    let c = item.placemark.coordinate
                    let sub = item.placemark.title ?? ""
                    out.append(Result(title: item.name ?? q, subtitle: sub,
                                      place: Place(name: item.name ?? q, subtitle: sub,
                                                   lat: c.latitude, lon: c.longitude)))
                }
            }
            guard !Task.isCancelled else { return }
            self.results = out
            self.searching = false
        }
    }
}
