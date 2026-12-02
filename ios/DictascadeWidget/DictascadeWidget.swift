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
                // Leading and trailing sit beside the camera, the bottom spans the
                // width: indicator and time on top, name and the button below.
                DynamicIslandExpandedRegion(.leading) {
                    IslandIndicator(state: context.state)
                        .frame(maxHeight: .infinity)
                        .padding(.leading, 10)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Group {
                        if context.state.phase == nil {
                            ElapsedTime(state: context.state, alignment: .trailing)
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(.red)
                        }
                    }
                    // Fill the region so the time ends where the Stop button does.
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    .padding(.trailing, 10)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(context.attributes.recordingName)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(islandSubtitle(context))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                        if context.state.phase == nil {
                            StopButton(size: 40)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 4)
                }
            } compactLeading: {
                IslandIndicator(state: context.state, compact: true)
            } compactTrailing: {
                if context.state.phase == nil {
                    ElapsedTime(state: context.state, alignment: .trailing)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                        .frame(maxWidth: 52)
                } else {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.secondary)
                }
            } minimal: {
                Circle()
                    .fill(.red)
                    .frame(width: 10, height: 10)
            }
            .keylineTint(.red)
        }
    }
}

/// The transcribed activity is ended, so it shows only on the lock screen.
private func transcriptURL(_ context: ActivityViewContext<RecordingAttributes>) -> URL? {
    URL(string: "dictascade://copy?id=\(context.attributes.recordingID)")
}

private func islandSubtitle(_ context: ActivityViewContext<RecordingAttributes>) -> String {
    switch context.state.phase {
    case nil: return context.state.pausedAt != nil ? "Paused" : context.attributes.modeName
    case .transcribing: return "Transcribing…"
    case .transcribed: return context.state.transcriptPreview ?? "Transcript ready"
    }
}

/// Waveform while recording, a pulsing text bubble while transcribing.
private struct IslandIndicator: View {
    let state: RecordingAttributes.ContentState
    var compact = false

    var body: some View {
        if state.phase == nil {
            RecordingIndicator(isPaused: state.pausedAt != nil, compact: compact)
        } else {
            Image(systemName: "text.bubble")
                .font(compact ? .caption.weight(.bold) : .title2.weight(.semibold))
                .foregroundStyle(.secondary)
                .symbolEffect(.pulse, options: .repeating)
        }
    }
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
        HStack(spacing: 14) {
            RecordingIndicator(isPaused: context.state.pausedAt != nil)
            VStack(alignment: .leading, spacing: 2) {
                Text(context.attributes.recordingName)
                    .font(.headline)
                    .lineLimit(1)
                ElapsedTime(state: context.state)
                    .font(.title.weight(.semibold))
                    .foregroundStyle(.red)
            }
            Spacer(minLength: 8)
            StopButton(size: 52)
        }
        .padding(16)
    }

    private var transcribing: some View {
        HStack(spacing: 14) {
            Image(systemName: "text.bubble")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.secondary)
                .symbolEffect(.pulse, options: .repeating)
            VStack(alignment: .leading, spacing: 2) {
                Text(context.attributes.recordingName)
                    .font(.headline)
                    .lineLimit(1)
                Text("Transcribing…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private var transcribed: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(context.attributes.recordingName)
                        .lineLimit(1)
                    if let duration = context.state.duration {
                        Text(Duration.seconds(duration).formatted(.time(pattern: .minuteSecond)))
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.subheadline.weight(.semibold))
                // nil when Show Transcript in Notifications is off.
                if let preview = context.state.transcriptPreview {
                    Text(preview)
                        .font(.subheadline)
                        .lineLimit(3)
                } else {
                    Text("Transcript ready")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if context.state.copiesOnTap != false {
                CopyBadge()
            }
        }
        .padding(16)
    }
}

/// Shows that tapping the transcript copies it (the tap opens the app, which
/// copies: iOS refuses the pasteboard to the widget extension and to the app in
/// the background).
private struct CopyBadge: View {
    var body: some View {
        Image(systemName: "doc.on.doc")
            .font(.title3.weight(.semibold))
            .foregroundStyle(.white)
            .frame(width: 52, height: 52)
            .background(.white.opacity(0.2), in: .circle)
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

    var body: some View {
        Image(systemName: isPaused ? "pause.fill" : "waveform")
            .font(compact ? .caption.weight(.bold) : .title2.weight(.semibold))
            .foregroundStyle(isPaused ? .yellow : .red)
            .symbolEffect(.variableColor.iterative.reversing, options: .repeating, isActive: !isPaused)
    }
}

/// Opens the app, which stops, transcribes and copies (Copy Transcript), and
/// ends the Live Activity.
private struct StopButton: View {
    let size: CGFloat

    var body: some View {
        Link(destination: URL(string: "dictascade://stop")!) {
            ZStack {
                Circle()
                    .fill(.white.opacity(0.2))
                RoundedRectangle(cornerRadius: size * 0.08)
                    .fill(.red)
                    .frame(width: size * 0.36, height: size * 0.36)
            }
            .frame(width: size, height: size)
        }
        .accessibilityLabel("Stop Recording")
    }
}

