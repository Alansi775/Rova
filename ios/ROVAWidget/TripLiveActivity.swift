import SwiftUI
import WidgetKit
import ActivityKit

/// The trip, on the Lock Screen and in the Dynamic Island.
///
/// Built for someone holding a phone on a moving bus: the two things that
/// matter are how many stops are left and where to get off, so those are the
/// largest things on it. Nothing animates on a timer — every value comes from
/// a measured update the app pushed, so a still Lock Screen means a still bus,
/// not a sleeping app.
struct TripLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TripActivityAttributes.self) { context in
            lockScreen(context)
                .padding(16)
                .activityBackgroundTint(Color.black.opacity(0.55))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.attributes.lineCode)
                            .font(.system(size: 17, weight: .heavy, design: .rounded))
                        Text(context.state.isLive ? "live" : "no signal")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if let at = context.state.arrivalAtAlight, context.state.isLive {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(at, style: .timer)
                                .font(.system(size: 17, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .multilineTextAlignment(.trailing)
                            Text("to \(context.attributes.alightStopName)")
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(context.state.headline)
                            .font(.system(size: 15, weight: .semibold))
                        if context.state.isLive {
                            Text("Next: \(context.state.nextStopName)")
                                .font(.system(size: 12)).foregroundStyle(.secondary)
                                .lineLimit(1)
                            ProgressView(value: min(1, max(0, context.state.fraction)))
                                .tint(.white)
                        }
                    }
                }
            } compactLeading: {
                Text(context.attributes.lineCode)
                    .font(.system(size: 13, weight: .heavy, design: .rounded))
            } compactTrailing: {
                Text(context.state.isLive ? "\(context.state.stopsRemaining)" : "–")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .monospacedDigit()
            } minimal: {
                Text(context.state.isLive ? "\(context.state.stopsRemaining)" : "–")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
        }
    }

    @ViewBuilder
    private func lockScreen(_ context: ActivityViewContext<TripActivityAttributes>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(context.attributes.lineCode)
                    .font(.system(size: 15, weight: .heavy, design: .rounded))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.white.opacity(0.18), in: .capsule)
                Spacer(minLength: 0)
                if context.state.isLive, let at = context.state.arrivalAtAlight {
                    Text(at, style: .timer)
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .frame(maxWidth: 70, alignment: .trailing)
                }
            }

            Text(context.state.headline)
                .font(.system(size: 26, weight: .bold))
                .lineLimit(1).minimumScaleFactor(0.7)

            if context.state.isLive {
                Text("off at \(context.attributes.alightStopName)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                BetweenStops(previous: context.state.previousStopName,
                             next: context.state.nextStopName,
                             fraction: context.state.fraction)
            } else {
                // Said plainly rather than shown as a frozen countdown. A
                // number that stopped updating looks exactly like a number
                // that is correct.
                Text("No GPS update from \(context.attributes.vehicleDoorNo) recently.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Where the rider is between two stops, and which way they are going.
///
/// A bare `ProgressView` says how full something is, which is not the
/// question. The rider wants to know *which gap they are in* and *which way
/// they are pointing* — the same thing the stops list in the app answers with
/// "You are here / Next: …". A plain bar left them working it out, and when
/// they walked back from a stop it had no way to show them going backwards.
///
/// The marker is an arrow, so direction is stated rather than implied, and it
/// sits at the measured fraction: when the rider moves back along the route,
/// it moves back too.
struct BetweenStops: View {
    let previous: String
    let next: String
    let fraction: Double

    private var clamped: Double { min(1, max(0, fraction)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.22)).frame(height: 4)
                    Capsule().fill(.white).frame(width: max(2, w * clamped), height: 4)
                    Image(systemName: "arrowtriangle.right.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.white)
                        // Kept inside the track at both ends, so the arrow is
                        // never half off the edge at 0 or 1.
                        .offset(x: min(w - 9, max(0, w * clamped - 4.5)))
                }
                .frame(height: 12)
            }
            .frame(height: 12)

            HStack(spacing: 6) {
                Text(previous.isEmpty ? "—" : previous)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                Text(next)
                    .lineLimit(1).truncationMode(.head)
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
        }
    }
}

@main
struct ROVAWidgetBundle: WidgetBundle {
    var body: some Widget { TripLiveActivity() }
}
