import Foundation
import CoreLocation

/// "Show me line 76D" — the whole route, and the buses on it coming to me.
///
/// This is the other half of how people actually use a bus. The planner answers
/// "how do I get to Şişli", which is the right question when you are going
/// somewhere new. Standing at a stop you already know, the question is simply
/// *where is my bus*, and until now the app had no way to be asked it: a rider
/// who knew their line still had to invent a destination to see it.
///
/// Nothing here is a new kind of journey. It builds an ordinary `JourneyOption`
/// with one bus leg — board at the rider's nearest stop on the line, ride to the
/// end of the route — so every part of the app downstream works unchanged: the
/// map draws the pattern, the vehicle filter keeps the buses actually running
/// it, and the cards get real ETAs to the stop the rider is standing at. The
/// alighting stop is the terminus rather than a guess at where they are going,
/// because the rider has not said, and the route drawn is then the whole line,
/// which is what they asked to see.
enum LineWatch {

    /// How far we will look for a stop on this line before saying the rider is
    /// not near it. Beyond about a kilometre, "your bus" is a bus you would
    /// have to walk to first, and the walk is the journey — which is the
    /// planner's question, not this one.
    static let maxWalkToLine: Double = 1200

    /// Build a watch for `line` from where the rider is — one per direction.
    ///
    /// Both directions, because we cannot know which one the rider wants and
    /// picking for them fails silently. A line runs out and back along the
    /// same road: choosing the single nearest stop picks one direction by an
    /// accident of which kerb is closer, and if every bus currently running
    /// happens to be on the other variant the rider gets an empty screen that
    /// says "looking for a live bus" while the app holds thirty-two positions
    /// for the line they named. Offering both lets the cards fill from
    /// whichever direction actually has buses coming.
    ///
    /// Empty when no stop on the line is within walking distance, which is a
    /// real answer and not a failure: the line exists, it just does not come
    /// past here.
    static func options(line: String,
                        from origin: CLLocationCoordinate2D,
                        store: TransitStore = .shared) -> [JourneyOption] {
        // "D" is gidiş and "G" is dönüş; anything else is kept under its own
        // key rather than being forced into one of the two.
        var byDirection: [String: JourneyOption] = [:]
        for p in store.patterns(ofLine: line) where byDirection[p.direction] == nil {
            if let o = option(line: line, from: origin,
                              directions: [p.direction], store: store) {
                byDirection[p.direction] = o
            }
        }
        // Nearest boarding stop first: that is the bus the rider is most
        // likely to mean, and the map frames the first option.
        return byDirection.values.sorted {
            let a = $0.busLegs.first?.boardStop?.coordinate
            let b = $1.busLegs.first?.boardStop?.coordinate
            return Geo.metres(origin, a ?? origin) < Geo.metres(origin, b ?? origin)
        }
    }

    /// Build a watch for `line` from where the rider is.
    ///
    /// Returns nil when no stop on the line is within walking distance.
    static func option(line: String,
                       from origin: CLLocationCoordinate2D,
                       directions: Set<String>? = nil,
                       store: TransitStore = .shared) -> JourneyOption? {
        var patterns = store.patterns(ofLine: line)
        if let directions { patterns = patterns.filter { directions.contains($0.direction) } }
        guard !patterns.isEmpty else { return nil }

        // The best pattern is the one that comes nearest the rider, and the
        // boarding stop is the nearest stop *on that pattern* — not simply the
        // nearest stop with this line's name on it. A line's variants can run
        // different roads, and boarding a stop the vehicles do not call at is
        // how a rider ends up watching buses that will never arrive.
        var best: (pattern: Pattern, stops: [PatternStop], index: Int,
                   stop: Stop, metres: Double)?

        for pattern in patterns {
            let stops = store.patternStops(pattern.id)
            // Most of the route has to still be ahead of the boarding stop.
            //
            // A line runs both ways down the same road, so the nearest stop
            // bearing its name is as likely to be near the *end* of a run as
            // the start. At Avcılar the nearest stop on 34 is the one before
            // the terminus: boarding there is a two-stop ride on a bus that is
            // about to finish, which is a correct answer to "the nearest stop"
            // and a useless answer to "where is my 34". The rider wants the
            // bus that takes them somewhere.
            //
            // A quarter of the stops is the threshold, not a fixed count,
            // because lines differ: a quarter of a 60-stop Metrobüs run and a
            // quarter of a 12-stop feeder are both "this bus is still going".
            let needAhead = max(2, stops.count / 4)
            for (i, ps) in stops.enumerated() where stops.count - i - 1 >= needAhead {
                guard let stop = store.stop(ps.stopCode) else { continue }
                let d = Geo.metres(origin, stop.coordinate)
                guard d <= maxWalkToLine else { continue }
                if best == nil || d < best!.metres {
                    best = (pattern, stops, i, stop, d)
                }
            }
        }

        guard let b = best, let last = b.stops.last,
              let terminus = store.stop(last.stopCode) else { return nil }

        let shape = store.patternStops(b.pattern.id).compactMap {
            store.stop($0.stopCode)?.coordinate
        }
        guard shape.count > 1 else { return nil }

        // Scheduled ride time from the boarding stop to the end of the line,
        // taken from the stored offsets. This is the timetable's own figure,
        // not an estimate of ours.
        let ride = max(60, last.offsetSec - b.stops[b.index].offsetSec)

        let walk = JourneyLeg.walk(
            seconds: Int((b.metres * 1.32 / 1.30).rounded()),
            metres: b.metres,
            shape: [origin, b.stop.coordinate])

        let bus = JourneyLeg(
            kind: .bus,
            seconds: ride,
            distanceMetres: Geo.cumulative(Array(shape[b.index...])).last ?? 0,
            lineCode: line,
            patternId: b.pattern.id,
            headsign: b.pattern.headsign,
            boardStop: b.stop,
            alightStop: terminus,
            intermediateStops: max(0, b.stops.count - b.index - 2),
            shape: Array(shape[b.index...]))

        return JourneyOption(legs: [walk, bus])
    }

    /// Lines matching what the rider typed, for the search list.
    ///
    /// Matched on the code alone, and on a prefix, because a line code is
    /// something people know exactly and type exactly: "76" should offer 76,
    /// 76D and 76V, and should not bury them under every stop whose name
    /// happens to contain a seven.
    static func lines(matching query: String,
                      store: TransitStore = .shared) -> [BusLine] {
        let q = query.trimmingCharacters(in: .whitespaces).uppercased()
        guard q.count >= 1 else { return [] }
        return store.lines.values
            .filter { $0.code.uppercased().hasPrefix(q) }
            .sorted {
                // Exact first, then shortest, so "76D" leads with 76D.
                if ($0.code.uppercased() == q) != ($1.code.uppercased() == q) {
                    return $0.code.uppercased() == q
                }
                if $0.code.count != $1.code.count { return $0.code.count < $1.code.count }
                return $0.code < $1.code
            }
    }
}
