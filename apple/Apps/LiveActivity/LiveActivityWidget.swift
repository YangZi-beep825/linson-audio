import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct JottoLiveActivities: WidgetBundle {
    var body: some Widget { RecordingLiveActivity() }
}

private let recordingRed = Color(red: 1, green: 100 / 255, blue: 115 / 255)
private let highlight = Color(red: 167 / 255, green: 182 / 255, blue: 1)
private let ink50 = Color(red: 247 / 255, green: 249 / 255, blue: 1)
private let ink500 = Color(red: 149 / 255, green: 159 / 255, blue: 185 / 255)
private let ink800 = Color(red: 41 / 255, green: 52 / 255, blue: 81 / 255)

private struct RecordingIndicator: View {
    let paused: Bool
    let size: CGFloat

    var body: some View {
        Group {
            if paused {
                Image(systemName: "pause.fill").resizable().scaledToFit().foregroundStyle(highlight)
            } else {
                Circle().fill(recordingRed)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(paused ? Text("Paused") : Text("Recording"))
    }
}

struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivity.self) { context in
            LockScreenView(context: context)
                .activityBackgroundTint(.black)
                .activitySystemActionForegroundColor(ink50)
                .widgetURL(Self.url(context))
        } dynamicIsland: { context in
            DynamicIsland {
                // Leading and trailing sit beside the camera; anything in
                // .center goes below it and pushes the rest out of the island.
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 7) {
                            RecordingIndicator(paused: context.state.paused == true, size: 10)
                                .accessibilityHidden(true)
                            Text(context.state.paused == true ? "Paused" : "Recording").font(.system(size: 16, weight: .semibold)).foregroundStyle(ink50)
                        }
                        Self.meta(context, short: true)
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(ink500)
                            .lineLimit(1)
                            .padding(.leading, 17)
                    }
                    .fixedSize()
                    .padding(.leading, 6)
                    .frame(maxHeight: .infinity, alignment: .center)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Self.time(context)
                        .font(.system(size: 28, weight: .medium).monospacedDigit())
                        .foregroundStyle(ink50)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                        .padding(.trailing, 6)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        // The latest line once there is one. A Live Activity
                        // can't animate, so no level bars pretending to move.
                        (context.state.paused == true ? Self.resumePrompt(context) :
                            context.state.lastLine.map { Text(verbatim: "…" + $0) } ?? Text("Listening. Text appears as each part is transcribed."))
                            .font(.system(size: 14))
                            .foregroundStyle(ink500)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if context.state.paused != true { Controls(context: context, compact: true) }
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 6)
                }
            } compactLeading: {
                RecordingIndicator(paused: context.state.paused == true, size: 12).padding(.leading, 4)
            } compactTrailing: {
                Self.time(context)
                    .font(.system(size: 14, weight: .medium).monospacedDigit())
                    .foregroundStyle(ink50)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 50)
            } minimal: {
                RecordingIndicator(paused: context.state.paused == true, size: 12)
            }
            .widgetURL(Self.url(context))
            .keylineTint(context.state.paused == true ? highlight : recordingRed)
        }
    }

    static func time(_ context: ActivityViewContext<RecordingActivity>) -> Text {
        context.state.paused == true ? Text(Image(systemName: "pause.fill")) : Text(context.attributes.startedAt, style: .timer)
    }

    static func resumePrompt(_ context: ActivityViewContext<RecordingActivity>) -> Text {
        if let prompt = context.state.resumePrompt { return Text(verbatim: prompt) }
        return Text("Resume recording")
    }

    static func url(_ context: ActivityViewContext<RecordingActivity>) -> URL? {
        URL(string: "linson-audio://live/\(context.attributes.sessionID)")
    }

    /// "Since 14:00 · 2 marks"; in the island, "14:00 · 2 marks".
    static func meta(_ context: ActivityViewContext<RecordingActivity>, short: Bool = false) -> Text {
        let time = Text(context.attributes.startedAt, style: .time)
        let since = short ? time : Text("Since \(time)")
        let marks = context.state.marks
        guard marks > 0 else { return since }
        let count = marks == 1 ? Text("\(marks) mark") : Text("\(marks) marks")
        return Text("\(since) · \(count)")
    }
}

private struct LockScreenView: View {
    let context: ActivityViewContext<RecordingActivity>

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Image("LinsonMark").resizable().scaledToFit()
                    .frame(width: 25, height: 25).padding(5)
                    .background(.white, in: Circle())
                    .accessibilityLabel("Linson Technology")
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        RecordingIndicator(paused: context.state.paused == true, size: 9)
                            .accessibilityHidden(true)
                        Text(context.state.paused == true ? "Paused" : "Recording")
                            .font(.system(size: 17, weight: .semibold)).foregroundStyle(ink50)
                    }
                    RecordingLiveActivity.meta(context)
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .foregroundStyle(ink500)
                }
                Spacer(minLength: 8)
                RecordingLiveActivity.time(context)
                    .font(.system(size: 30, weight: .medium).monospacedDigit())
                    .foregroundStyle(ink50)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 120, alignment: .trailing)
            }
            // No transcript on the lock screen: anyone can see it.
            if context.state.paused == true { RecordingLiveActivity.resumePrompt(context).foregroundStyle(ink50) }
            else { Controls(context: context) }
        }
        .padding(16)
    }
}

private struct Controls: View {
    let context: ActivityViewContext<RecordingActivity>
    /// Shorter pills in the island, where height is tight.
    var compact = false

    var body: some View {
        HStack(spacing: 8) {
            if compact {
                Image("Wordmark").resizable().scaledToFit()
                    .frame(width: 56, height: 16)
                    .environment(\.colorScheme, .dark)
                    .accessibilityLabel("Linson Technology")
            }
            Spacer()
            Button(intent: MarkMomentIntent(sessionID: context.attributes.sessionID)) {
                HStack(spacing: 6) {
                    Image(systemName: "star.fill").font(.system(size: 11, weight: .bold))
                    Text("Mark")
                }
            }
            .buttonStyle(Pill(accent: false, height: compact ? 30 : 34))
            Button(intent: ToggleSectionIntent(sessionID: context.attributes.sessionID)) {
                HStack(spacing: 6) {
                    Brackets().stroke(style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                        .frame(width: 11, height: 11)
                    if context.state.sectionOpen { Text("End section") } else { Text("Section") }
                }
            }
            .buttonStyle(Pill(accent: context.state.sectionOpen, height: compact ? 30 : 34))
        }
    }
}

private struct Pill: ButtonStyle {
    let accent: Bool
    let height: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(accent ? highlight : ink50)
            .padding(.horizontal, 12)
            .frame(height: height)
            .background(ink800, in: Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// The [ ] of a section, on the design's 24-unit grid.
private struct Brackets: Shape {
    func path(in rect: CGRect) -> Path {
        let u = rect.width / 24
        var p = Path()
        p.move(to: CGPoint(x: 9 * u, y: 4.5 * u)); p.addLine(to: CGPoint(x: 5.5 * u, y: 4.5 * u))
        p.addLine(to: CGPoint(x: 5.5 * u, y: 19.5 * u)); p.addLine(to: CGPoint(x: 9 * u, y: 19.5 * u))
        p.move(to: CGPoint(x: 15 * u, y: 4.5 * u)); p.addLine(to: CGPoint(x: 18.5 * u, y: 4.5 * u))
        p.addLine(to: CGPoint(x: 18.5 * u, y: 19.5 * u)); p.addLine(to: CGPoint(x: 15 * u, y: 19.5 * u))
        return p
    }
}
