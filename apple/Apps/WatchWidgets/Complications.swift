import SwiftUI
import WidgetKit

struct JottoComplication: Widget {
    private var hint: LocalizedStringKey {
        WatchFace.sharesState ? "Tap to record. Shows the recording while it runs." : "Tap to record."
    }

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WatchFace.kind, provider: FaceProvider()) { entry in
            FaceView(entry: entry)
                .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("Linson Audio")
        .description(hint)
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}

struct FaceEntry: TimelineEntry {
    let date: Date
    let state: WatchFace.State
}

struct FaceProvider: TimelineProvider {
    func placeholder(in context: Context) -> FaceEntry { FaceEntry(date: .now, state: .init(todayCount: 2, todaySeconds: 1500)) }

    func getSnapshot(in context: Context, completion: @escaping (FaceEntry) -> Void) {
        completion(FaceEntry(date: .now, state: context.isPreview ? .init(todayCount: 2, todaySeconds: 1500) : WatchFace.load()))
    }

    /// The app reloads the timeline when a recording starts or stops; a
    /// refresh after midnight resets "today".
    func getTimeline(in context: Context, completion: @escaping (Timeline<FaceEntry>) -> Void) {
        let midnight = Calendar.current.startOfDay(for: .now).addingTimeInterval(86_400 + 60)
        completion(Timeline(entries: [FaceEntry(date: .now, state: WatchFace.load())], policy: .after(midnight)))
    }
}

private let recordingRed = Color("RecordingRed")

struct FaceView: View {
    @Environment(\.widgetFamily) private var family
    let entry: FaceEntry

    private var since: Date? { entry.state.recordingSince }

    var body: some View {
        switch family {
        case .accessoryCircular: circular
        case .accessoryCorner: corner
        case .accessoryRectangular: rectangular
        default: inline
        }
    }

    private var emblem: some View {
        Image("LinsonMark")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .foregroundStyle(Color.white)
            .widgetAccentable()
    }

    private var circular: some View {
        ZStack {
            AccessoryWidgetBackground()
            if since == nil {
                emblem.padding(7)
            } else {
                Circle().fill(recordingRed).padding(16).widgetAccentable()
                Circle().stroke(recordingRed, lineWidth: 2).padding(9).widgetAccentable()
            }
        }
        .accessibilityLabel(since == nil ? Text("Record with jotto") : Text("jotto is recording"))
    }

    private var corner: some View {
        Group {
            if since == nil { emblem.padding(3) }
            else { Circle().fill(recordingRed).padding(6).widgetAccentable() }
        }
            .widgetLabel {
                if let since {
                    Text(since, style: .timer).monospacedDigit()
                } else {
                    Text("Linson Audio")
                }
            }
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let since {
                HStack(spacing: 5) {
                    Circle().fill(recordingRed).frame(width: 7, height: 7).widgetAccentable()
                    Text("Recording").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white).widgetAccentable()
                    Spacer(minLength: 4)
                    Text(since, style: .timer).font(.system(size: 15, weight: .medium).monospacedDigit())
                        .multilineTextAlignment(.trailing)
                }
                LevelLine().frame(height: 14)
            } else {
                HStack(spacing: 6) {
                    emblem.frame(width: 18, height: 18).accessibilityHidden(true)
                    Text("Tap to record").font(.system(size: 15, weight: .semibold))
                }
                if WatchFace.sharesState {
                    today
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var today: Text {
        let count = entry.state.todayCount
        guard count > 0 else { return Text("Nothing yet today") }
        let minutes = Int(entry.state.todaySeconds / 60)
        let length = minutes < 60 ? Text("\(minutes) min") : Text("\(minutes / 60) h \(minutes % 60) min")
        return Text("\(count) today · \(length)")
    }

    private var inline: some View {
        if let since {
            Text("● Recording \(Text(since, style: .timer))")
        } else if WatchFace.sharesState {
            Text("Linson Audio · \(today)")
        } else {
            Text("Linson Audio")
        }
    }
}

/// The recording's level bars, drawn still: a face can't move them.
private struct LevelLine: View {
    private static let heights: [CGFloat] = [0.3, 0.5, 0.35, 0.7, 0.45, 0.9, 0.4, 0.6, 0.3, 0.8, 0.5, 0.65, 0.35,
                                             0.55, 0.9, 0.4, 0.7, 0.3, 0.6, 0.45, 0.8, 0.5, 0.35, 1]
    var body: some View {
        GeometryReader { geo in
            HStack(alignment: .center, spacing: 0) {
                ForEach(Array(Self.heights.enumerated()), id: \.offset) { i, h in
                    Capsule()
                        .fill(i == Self.heights.count - 1 ? recordingRed : Color.white.opacity(0.3 + 0.6 * Double(i) / 24))
                        .frame(width: 2, height: max(2, h * geo.size.height))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .accessibilityHidden(true)
    }
}
