import SwiftUI

/// The first-run overview of Stack's five places. Dismissal is remembered per account on this device.
enum StackTour {
    static let storageKey = "stack.tour.dismissed"

    static func isDismissed(_ userID: String, in stored: String) -> Bool {
        stored.split(separator: ",").contains { $0 == userID }
    }

    static func dismissing(_ userID: String, in stored: String) -> String {
        guard !userID.isEmpty, !isDismissed(userID, in: stored) else { return stored }
        return stored.isEmpty ? userID : stored + "," + userID
    }

    static let steps: [(symbol: String, title: String, detail: String)] = [
        ("briefcase", "Jobs", "Find roles that match your profile and save the ones you like"),
        ("tray.full", "Applications", "Track every saved role from applied to offer"),
        ("doc.text", "Resume", "Upload your resume and tailor it for a specific role"),
        ("graduationcap", "Prep", "Practice interview questions and get scored feedback"),
        ("sparkles", "Agent help", "Open a saved role in Applications and use Help with this job; you review everything first"),
    ]
}

@MainActor
struct HowStackWorksView: View {
    var onDone: () -> Void

    var body: some View {
        SheetPage(title: "How Stack works", onClose: onDone) {
            VStack(alignment: .leading, spacing: Spacing.stack) {
                Card(spacing: 0) {
                    ForEach(Array(StackTour.steps.enumerated()), id: \.offset) { index, step in
                        HStack(alignment: .top, spacing: 14) {
                            Image(systemName: step.symbol)
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(Brand.accent)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(step.title).font(Typeface.option).foregroundStyle(Palette.text)
                                Text(step.detail).font(Typeface.caption).foregroundStyle(Palette.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(alignment: .bottom) {
                            if index < StackTour.steps.count - 1 { Divider() }
                        }
                        .accessibilityElement(children: .combine)
                        .reveal(index)
                    }
                }
                StackButton(label: "Get started", action: onDone)
            }
        }
        .presentationDetents([.large])
    }
}
