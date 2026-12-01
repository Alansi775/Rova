import SwiftUI

/// "Still looking" — said out loud, where the cards would be.
///
/// Setting a destination used to produce a route on the map and an empty
/// strip of screen beneath it. Nothing distinguished *working on it* from
/// *found nothing*, so a rider waiting at a stop had no way to tell whether
/// to keep waiting or give up and walk. That is the worst thing a transit
/// app can be silent about.
///
/// It names the lines it is waiting on, because "looking for a bus" is vague
/// and "no 142A is reporting a position yet" is a fact the rider can act on:
/// it says the app is working *and* that the line is quiet, which together
/// mean the next bus is not close.
struct SearchingForBusPill: View {
    let lines: [String]

    /// Set when the app is not actually looking — the hourly request limit is
    /// spent. Shown instead of the search, because an animation that cannot
    /// resolve is a promise the app is in no position to make.
    var blockedReason: String? = nil

    /// Drives the three dots. A determinate spinner would be a lie — we do
    /// not know how long İETT will take to publish a position.
    @State private var phase = 0

    private let tick = Timer.publish(every: 0.45, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: RV.Space.m) {
            Image(systemName: blockedReason == nil
                  ? "dot.radiowaves.left.and.right"
                  : "hourglass")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(RV.Color.inkMuted)
                .symbolEffect(.variableColor.iterative, options: .repeating,
                              isActive: blockedReason == nil)

            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.rvCallout)
                    .foregroundStyle(RV.Color.ink)
                Text(detail)
                    .font(.rvCaption)
                    .foregroundStyle(RV.Color.inkMuted)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, RV.Space.l)
        .padding(.vertical, RV.Space.m)
        .background(RV.Color.cardFill,
                    in: RoundedRectangle(cornerRadius: RV.Radius.m, style: .continuous))
        .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
        .padding(.horizontal, RV.Space.l)
        .onReceive(tick) { _ in
            guard blockedReason == nil else { return }
            phase = (phase + 1) % 4
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(headline). \(detail)")
    }

    private var headline: String {
        if blockedReason != nil { return "Waiting on İETT" }
        return "Looking for a live bus" + String(repeating: ".", count: phase)
    }

    private var detail: String {
        if let blockedReason { return blockedReason }
        guard !lines.isEmpty else {
            return "The route is drawn from the timetable until a bus reports in."
        }
        let named = ListFormatter.localizedString(byJoining: lines)
        return lines.count == 1
            ? "No \(named) is reporting a position yet."
            : "Nothing on \(named) is reporting a position yet."
    }
}
