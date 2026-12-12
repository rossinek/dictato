import AppIntents
import SwiftUI
import WidgetKit

@main
struct DictascadeWidgetBundle: WidgetBundle {
    var body: some Widget {
        RecordingLiveActivity()
        RecordControl()
    }
}

// MARK: - Control (Control Center, lock screen, Action Button)

struct RecordControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.dictascade.app.record") {
            ControlWidgetButton(action: RecordControlIntent()) {
                Label("Record", image: "dictascade")
            }
        }
        .displayName("Record")
        .description("Starts a Dictascade recording, or stops the one in progress.")
    }
}

// MARK: - Live Activity

struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingAttributes.self) { context in
            LockScreenView(context: context)
                // The whole transcript copies (or shows the recording) in the app.
                .widgetURL(context.state.phase == .transcribed ? transcriptURL(context) : nil)
                .activityBackgroundTint(.black.opacity(0.6))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                // One low row beside the camera in every phase, like the lock
                // screen: the app on the left (it opens the app), the phase on
                // the right — time and stop while recording (all of it stops),
                // then only a spinner, then the copy icon.
                DynamicIslandExpandedRegion(.leading) {
                    AppButton(size: 40)
                        .frame(maxHeight: .infinity)
                        .padding(.leading, 6)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Group {
                        switch context.state.phase {
                        case nil:
                            StopArea {
                                HStack(spacing: 12) {
                                    ElapsedTime(state: context.state, alignment: .trailing)
                                        .font(.headline.weight(.semibold))
                                        .foregroundStyle(context.state.pausedAt != nil ? .yellow : .red)
                                        // Room for "888:88" (17 pt: 59 pt).
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                        .frame(width: 62, alignment: .trailing)
                                    StopIcon(size: 26)
                                }
                            }
                        // Just the icon in the stop's place (no label in the island).
                        case .transcribing:
                            Spinner(state: context.state, size: 24)
                        case .transcribed:
                            CopyIcon(size: 26)
                        }
                    }
                    .frame(maxHeight: .infinity)
                    .padding(.trailing, 8)
                }
            } compactLeading: {
                if context.state.phase == nil {
                    RecordingIndicator(isPaused: context.state.pausedAt != nil, compact: true)
                        .padding(.leading, 4)
                } else {
                    AppGlyph(size: 18)
                        .padding(.leading, 4)
                }
            } compactTrailing: {
                switch context.state.phase {
                case nil:
                    ElapsedTime(state: context.state, alignment: .trailing)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                        .frame(maxWidth: 52)
                case .transcribing:
                    Spinner(state: context.state, size: 13)
                case .transcribed:
                    CopyIcon(size: 16)
                }
            } minimal: {
                if context.state.phase == nil {
                    Circle()
                        .fill(.red)
                        .frame(width: 10, height: 10)
                } else {
                    Spinner(state: context.state, size: 13)
                }
            }
            .keylineTint(context.state.phase == nil ? .red : .white.opacity(0.3))
        }
    }
}

/// The transcribed activity is ended, so it shows only on the lock screen.
private func transcriptURL(_ context: ActivityViewContext<RecordingAttributes>) -> URL? {
    URL(string: "dictascade://copy?id=\(context.attributes.recordingID)")
}

private struct LockScreenView: View {
    let context: ActivityViewContext<RecordingAttributes>

    var body: some View {
        switch context.state.phase {
        case nil:
            recording
        case .transcribing:
            transcribing
        case .transcribed:
            transcribed
        }
    }

    private var recording: some View {
        RecordingRow(state: context.state, iconSize: 52, stopSize: 30, timeFont: .title3, timeWidth: 72)
            .padding(16)
    }

    private var transcribing: some View {
        HStack(spacing: 12) {
            AppButton(size: 52)
            Spacer(minLength: 0)
            PhaseStatus(text: "Transcribing…", font: .title3, slot: 30) {
                Spinner(state: context.state, size: 26)
            }
        }
        .padding(16)
    }

    /// The whole card copies (`widgetURL`), so the icon here is not a link.
    private var transcribed: some View {
        HStack(spacing: 12) {
            AppIcon(size: 52)
            // nil when Notification Body is Private.
            if let preview = context.state.transcriptPreview {
                Text(preview)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if context.state.copiesOnTap != false {
                    CopyIcon(size: 30)
                        .padding(.horizontal, 4)
                }
            } else {
                Spacer(minLength: 0)
                PhaseStatus(text: "Transcript ready", font: .title3, slot: 30) {
                    if context.state.copiesOnTap != false {
                        CopyIcon(size: 30)
                    }
                }
            }
        }
        .padding(16)
    }
}

/// A phase's status on the right of the row, where the time and stop are while
/// recording: a label and an icon in the stop icon's place.
private struct PhaseStatus<Icon: View>: View {
    let text: String
    let font: Font
    /// The stop icon's size.
    let slot: CGFloat
    @ViewBuilder let icon: Icon

    var body: some View {
        HStack(spacing: 12) {
            Text(text)
                .font(font.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            icon
                .frame(width: slot, height: slot)
                .padding(.horizontal, 4)
        }
    }
}

/// A faint ring that fills while transcribing, up to the estimated end, then
/// stays full. A spinner can't turn in a Live Activity (`ProgressView()` and
/// symbol effects stand still there); only timer views move on their own.
private struct Spinner: View {
    let state: RecordingAttributes.ContentState
    /// The ring's diameter.
    var size: CGFloat = 24

    var body: some View {
        let start = state.transcriptionStart ?? .now
        let end = max(state.transcriptionEstimatedEnd ?? start.addingTimeInterval(3), start.addingTimeInterval(0.5))
        ProgressView(timerInterval: start...end, countsDown: false,
                     label: { EmptyView() }, currentValueLabel: { EmptyView() })
            .progressViewStyle(.circular)
            .tint(.white)
            .frame(width: size, height: size)
            .accessibilityLabel("Transcribing")
    }
}

/// Tapping the transcript copies it (the tap opens the app, which copies: iOS
/// refuses the pasteboard to the widget extension and to the app in the
/// background). Drawn like the stop icon.
private struct CopyIcon: View {
    let size: CGFloat

    var body: some View {
        Image(systemName: "doc.on.doc.fill")
            .font(.system(size: size * 0.8, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .accessibilityLabel("Copy Transcript")
    }
}

/// Ticks on its own, so the activity needs no updates while recording.
private struct ElapsedTime: View {
    let state: RecordingAttributes.ContentState
    /// The timer reserves room for its widest value; this places the digits in it.
    var alignment: TextAlignment = .leading

    var body: some View {
        Text(timerInterval: state.timerStart...Date.distantFuture, pauseTime: state.pausedAt, countsDown: false, showsHours: false)
            .monospacedDigit()
            .multilineTextAlignment(alignment)
    }
}

/// Decorative animated waveform (live levels can't be sent to a Live Activity).
private struct RecordingIndicator: View {
    let isPaused: Bool
    var compact = false
    var small = false

    var body: some View {
        Image(systemName: isPaused ? "pause.fill" : "waveform")
            .font(compact ? .caption.weight(.bold) : small ? .title3.weight(.semibold) : .title2.weight(.semibold))
            .foregroundStyle(isPaused ? .yellow : .red)
            .symbolEffect(.variableColor.iterative.reversing, options: .repeating, isActive: !isPaused)
    }
}

/// `[app]  …  0:03 [stop]`: the whole row stops, only the app button on
/// the left opens the app. The root is a ZStack: a Button as the lock screen
/// view's root renders an empty card.
private struct RecordingRow: View {
    let state: RecordingAttributes.ContentState
    let iconSize: CGFloat
    let stopSize: CGFloat
    let timeFont: Font
    /// Room for "00:00" (the timer otherwise takes all free width).
    let timeWidth: CGFloat

    var body: some View {
        let isPaused = state.pausedAt != nil
        ZStack(alignment: .leading) {
            StopArea {
                HStack(spacing: 12) {
                    // Room for the app button laid over the stop area.
                    Color.clear.frame(width: iconSize, height: iconSize)
                    Spacer(minLength: 0)
                    ElapsedTime(state: state, alignment: .trailing)
                        .font(timeFont.weight(.semibold))
                        .foregroundStyle(isPaused ? .yellow : .red)
                        // Not fixedSize(): a timer text with it renders an empty card.
                        // Room for "888:88" (17 pt: 59 pt, 20 pt: 68 pt).
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(width: timeWidth, alignment: .trailing)
                    StopIcon(size: stopSize)
                        .padding(.horizontal, 4)
                }
            }
            AppButton(size: iconSize)
        }
    }
}

/// Stops in the app without opening it (`StopRecordingActivityIntent`); the
/// whole content is the button. Inactive, the content is shown as it is.
private struct StopArea<Content: View>: View {
    var active = true
    @ViewBuilder let content: Content

    var body: some View {
        if active {
            Button(intent: StopRecordingActivityIntent()) {
                content.contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop Recording")
        } else {
            content
        }
    }
}

/// The stop glyph alone: no button shape, the whole card is the button.
private struct StopIcon: View {
    let size: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(.red.gradient)
            .frame(width: size, height: size)
            .shadow(color: .red.opacity(0.55), radius: size * 0.35)
            .accessibilityHidden(true)
    }
}

/// Opens the app without stopping: the app icon, small.
private struct AppButton: View {
    let size: CGFloat

    var body: some View {
        Link(destination: URL(string: "dictascade://open")!) {
            AppIcon(size: size)
        }
        .accessibilityLabel("Open Dictascade")
    }
}

/// The app icon, drawn (a widget can't show the app's own icon).
private struct AppIcon: View {
    let size: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(LinearGradient(
                colors: [Color(.displayP3, red: 0.105, green: 0.105, blue: 0.105),
                         Color(.displayP3, red: 0.111, green: 0.086, blue: 0.239)],
                startPoint: .top, endPoint: .bottom))
            .overlay {
                AppGlyph(size: size * 0.5)
            }
            .overlay {
                RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 0.75)
            }
            .frame(width: size, height: size)
    }
}

/// The app icon's mark alone, in its colors.
private struct AppGlyph: View {
    let size: CGFloat

    var body: some View {
        Image("dictascade")
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(LinearGradient(
                colors: [Color(.displayP3, red: 0.385, green: 0.726, blue: 0.797),
                         Color(.displayP3, red: 0.136, green: 0.257, blue: 0.454)],
                startPoint: .top, endPoint: .bottom))
            .accessibilityHidden(true)
    }
}
