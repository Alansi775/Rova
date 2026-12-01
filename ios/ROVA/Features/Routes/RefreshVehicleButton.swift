import SwiftUI

/// Refresh the bus you are following, by hand.
///
/// İETT publishes a new position for a moving vehicle roughly every minute,
/// so the app polls at that cadence and the socket pushes in between. This
/// button exists anyway, because a rider watching a bus approach wants to be
/// able to ask — and "wait and trust it" is not an answer when the thing on
/// screen has not moved for forty seconds.
///
/// What it must not do is imply it made the bus move. Pressing it twice
/// inside İETT's own update interval is supposed to return the same fix, so
/// that case is stated plainly rather than hidden behind a spinner and a
/// re-render of identical numbers. The alternative — looking successful every
/// time — would teach the rider that a fresh-looking screen means a fresh
/// position, which is the exact habit this project exists to break.
///
/// Better still is not to offer the press at all. Inside the publishing
/// interval a refresh *cannot* return anything new, so the button shows the
/// wait instead: a button that says "14s" is honest about the data having a
/// cadence, where one that answers "no newer position yet" over and over
/// reads as broken.
struct RefreshVehicleButton: View {
    @EnvironmentObject var engine: JourneyEngine

    /// Ticks only while a cooldown is actually running.
    @State private var now = Date()
    private let clock = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Button {
                Haptic.tap()
                Task { await engine.refreshTrackedVehicle() }
            } label: {
                label
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .disabled(isWorking || secondsLeft > 0)
            .accessibilityLabel(secondsLeft > 0
                ? "Refresh available in \(secondsLeft) seconds"
                : "Refresh this bus's position")

            if let note {
                Text(note)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(noteTint)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 108, alignment: .trailing)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: engine.manualRefresh)
        // Only run the clock when there is something to count down. A 1 Hz
        // timer redrawing a card for a whole ride is not free on a phone in
        // a pocket.
        .onReceive(clock) { t in if engine.refreshReadyAt != nil { now = t } }
    }

    @ViewBuilder
    private var label: some View {
        if secondsLeft > 0 {
            // The number replaces the glyph rather than sitting beside it:
            // the control is the same size either way, so the card does not
            // reflow every time a bus is refreshed.
            Text("\(secondsLeft)")
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(RV.Color.inkFaint)
                .contentTransition(.numericText(countsDown: true))
        } else {
            Label("Refresh", systemImage: "arrow.clockwise")
                .labelStyle(.iconOnly)
                .font(.system(size: 14, weight: .semibold))
                .rotationEffect(.degrees(isWorking ? 360 : 0))
                .animation(isWorking
                           ? .linear(duration: 0.9).repeatForever(autoreverses: false)
                           : .default,
                           value: isWorking)
        }
    }

    private var isWorking: Bool { engine.manualRefresh == .working }

    /// Whole seconds until İETT could plausibly have published again.
    private var secondsLeft: Int {
        guard let ready = engine.refreshReadyAt else { return 0 }
        return max(0, Int(ready.timeIntervalSince(now).rounded(.up)))
    }

    private var note: String? {
        if secondsLeft > 0, engine.manualRefresh == .idle {
            return "next fix due in \(secondsLeft)s"
        }
        switch engine.manualRefresh {
        case .idle, .working:            return nil
        case .newer(let seconds):        return "updated · \(seconds)s old"
        // Said in İETT's terms, not ours: nothing is wrong, the source simply
        // has not published again yet.
        case .unchanged:                 return "no newer position yet"
        case .failed(let why):           return why
        }
    }

    private var noteTint: Color {
        switch engine.manualRefresh {
        case .newer:    return RV.Color.live
        case .failed:   return RV.Color.stale
        default:        return RV.Color.inkFaint
        }
    }
}
