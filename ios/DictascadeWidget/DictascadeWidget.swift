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
                Label("Record", systemImage: "mic.fill")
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
                .activityBackgroundTint(.black.opacity(0.6))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    RecordingIndicator(isPaused: context.state.pausedAt != nil)
                        .padding(.leading, 6)
                        .frame(maxHeight: .infinity)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    StopButton(size: 44)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 2) {
                        Text(context.attributes.recordingName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        ElapsedTime(state: context.state)
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.red)
                    }
                }
            } compactLeading: {
                RecordingIndicator(isPaused: context.state.pausedAt != nil, compact: true)
            } compactTrailing: {
                ElapsedTime(state: context.state)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                    .frame(maxWidth: 52)
            } minimal: {
                Circle()
                    .fill(.red)
                    .frame(width: 10, height: 10)
            }
            .keylineTint(.red)
        }
    }
}

private struct LockScreenView: View {
    let context: ActivityViewContext<RecordingAttributes>

    var body: some View {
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
}

/// Ticks on its own, so the activity needs no updates while recording.
private struct ElapsedTime: View {
    let state: RecordingAttributes.ContentState

    var body: some View {
        Text(timerInterval: state.timerStart...Date.distantFuture, pauseTime: state.pausedAt, countsDown: false, showsHours: false)
            .monospacedDigit()
            .multilineTextAlignment(.leading)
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

private struct StopButton: View {
    let size: CGFloat

    var body: some View {
        Button(intent: StopRecordingActivityIntent()) {
            ZStack {
                Circle()
                    .fill(.white.opacity(0.2))
                RoundedRectangle(cornerRadius: size * 0.08)
                    .fill(.red)
                    .frame(width: size * 0.36, height: size * 0.36)
            }
            .frame(width: size, height: size)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Stop Recording")
    }
}
