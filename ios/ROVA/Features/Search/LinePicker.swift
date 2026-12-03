import SwiftUI

/// A field for a bus number, kept apart from the search for a place.
///
/// These are two different questions and they were sharing one box. A rider
/// who already knows their line should not have to decide whether "76D" is a
/// destination, and — the case that made this necessary — should be able to
/// name a line *while* a destination is set, which a single field cannot
/// express at all.
///
/// What naming a line means depends on whether there is a destination:
///
/// * No destination — the whole route is drawn and the nearest buses on it
///   are shown, because the rider has not said where they are going.
/// * Destination set — the journeys that use that line are kept and the rest
///   dropped, so what is drawn is that bus's road to where the rider is
///   actually going, and not the rest of the route it runs afterwards.
struct LinePicker: View {
    /// Shown so the sheet can say what choosing will do, rather than leaving
    /// the rider to discover it afterwards.
    let destination: String
    let current: String?
    var onPick: (BusLine) -> Void
    var onClear: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var focused: Bool

    private var matches: [BusLine] {
        Array(LineWatch.lines(matching: query).prefix(40))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(explanation)
                        .font(.rvCaption)
                        .foregroundStyle(RV.Color.inkMuted)
                }
                if let current {
                    Section {
                        Button {
                            onClear()
                            dismiss()
                        } label: {
                            HStack(spacing: RV.Space.m) {
                                Image(systemName: "xmark.circle")
                                    .foregroundStyle(RV.Color.inkMuted)
                                    .frame(width: 22)
                                Text("Stop following \(current)")
                                    .font(.rvBody).foregroundStyle(RV.Color.ink)
                            }
                        }
                    }
                }
                Section(query.isEmpty ? "All lines" : "Matching") {
                    ForEach(matches) { line in
                        Button {
                            onPick(line)
                            dismiss()
                        } label: { row(line) }
                    }
                    if matches.isEmpty {
                        Text("No line with that number")
                            .foregroundStyle(RV.Color.inkMuted)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Bus number")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query,
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "76D, 34, 142…")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private var explanation: String {
        destination.isEmpty
            ? "No destination set, so ROVA will draw the whole route and show "
              + "the nearest buses running it."
            : "ROVA will keep only the buses on that line that get you to "
              + "\(destination), and draw their road to it."
    }

    @ViewBuilder
    private func row(_ line: BusLine) -> some View {
        let heads = TransitStore.shared.patterns(ofLine: line.code)
            .map(\.headsign).filter { !$0.isEmpty }
        HStack(spacing: RV.Space.m) {
            LineBadge(code: line.code, compact: true).frame(minWidth: 22)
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
            if current?.caseInsensitiveCompare(line.code) == .orderedSame {
                Image(systemName: "checkmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(RV.Color.accent)
            }
        }
    }
}
