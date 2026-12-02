import SwiftUI
import AppKit

enum RecorderTranscriptPresentation {
    static let transcriptWidth: CGFloat = 392
    static let transcriptFont = NSFont.systemFont(ofSize: 14)
    static let panelWidth: CGFloat = 448
    static let captionWidth: CGFloat = panelWidth - 36
    static let captionFont = NSFont.systemFont(ofSize: 17, weight: .medium)

    struct Presentation {
        let text: String
        let height: CGFloat
    }

    static func visibleText(_ transcript: String) -> String {
        presentation(transcript).text
    }

    /// Measure the newest lines with the same TextKit settings used to render
    /// them. Sentence counts cannot bound a long, unpunctuated live partial.
    static func presentation(
        _ transcript: String,
        width: CGFloat = transcriptWidth,
        font: NSFont = transcriptFont,
        lineLimit: Int = 3
    ) -> Presentation {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Presentation(text: "", height: 0) }

        // Keep layout work bounded as the full recording grows. This is far
        // more than the 3–4 lines either recorder view can display; String's
        // suffix preserves composed characters, including Czech and emoji.
        var visible = String(trimmed.suffix(2_048))
        let storage = NSTextStorage(string: visible, attributes: [.font: font])
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: max(1, width), height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        manager.ensureLayout(for: container)

        var lineRanges: [NSRange] = []
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, _, _, range, _ in
            lineRanges.append(range)
        }
        if lineRanges.count > max(1, lineLimit) {
            let firstVisibleLine = lineRanges[lineRanges.count - max(1, lineLimit)]
            let characters = manager.characterRange(forGlyphRange: firstVisibleLine, actualGlyphRange: nil)
            visible = (visible as NSString).substring(from: characters.location)
            storage.setAttributedString(NSAttributedString(string: visible, attributes: [.font: font]))
            manager.ensureLayout(for: container)
        }
        return Presentation(text: visible, height: ceil(manager.usedRect(for: container).maxY))
    }

    static func shouldCenter(_ transcript: String) -> Bool {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = trimmed.split(whereSeparator: { $0.isWhitespace }).count
        return !trimmed.isEmpty && words <= 3 && trimmed.count <= 32
    }
}

/// The measured suffix is rendered by TextKit too, so SwiftUI's multiline
/// truncation cannot hide its newest words or substitute a tail ellipsis.
struct RecorderTranscriptView: View {
    let presentation: RecorderTranscriptPresentation.Presentation
    let revisedCharacters: Int

    var body: some View {
        RecorderTranscriptTextView(text: presentation.text, revisedCharacters: revisedCharacters)
            .frame(width: RecorderTranscriptPresentation.captionWidth, height: presentation.height)
            .accessibilityLabel(L("Live transcript"))
            .accessibilityValue(presentation.text)
    }
}

private struct RecorderTranscriptTextView: NSViewRepresentable {
    let text: String
    let revisedCharacters: Int

    func makeNSView(context: Context) -> NSTextView {
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        let container = NSTextContainer()
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        let view = NSTextView(frame: .zero, textContainer: container)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.textContainerInset = .zero
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        container.heightTracksTextView = false
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        let result = NSMutableAttributedString(string: text, attributes: [
            .font: RecorderTranscriptPresentation.captionFont, .foregroundColor: NSColor.labelColor
        ])
        if revisedCharacters > 0 {
            let suffix = String(text.suffix(revisedCharacters))
            let length = suffix.utf16.count
            result.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor,
                range: NSRange(location: result.length - length, length: length))
        }
        view.textStorage?.setAttributedString(result)
    }
}

/// The state the floating recorder pill renders. Owned by HUD, driven by the
/// controllers; the view re-reads `levelProvider` every frame.
@MainActor
public final class RecorderModel: ObservableObject {
    public enum Phase: Equatable { case hidden, recording, transcribing, message }

    @Published public var phase: Phase = .hidden
    @Published public var statusText: String = ""
    @Published public var hintText: String = ""
    @Published public var partialText: String = "" {
        didSet {
            let oldTail = String(oldValue.suffix(2_048))
            let newTail = String(partialText.suffix(2_048))
            let shared = newTail.commonPrefix(with: oldTail).count
            revisedCharacters = min(36, newTail.count - shared)
            caption = RecorderTranscriptPresentation.presentation(
                newTail, width: RecorderTranscriptPresentation.captionWidth,
                font: RecorderTranscriptPresentation.captionFont
            )
        }
    }
    private(set) var caption = RecorderTranscriptPresentation.Presentation(text: "", height: 0)
    private(set) var revisedCharacters = 0
    @Published public var startedAt: Date?
    private var initialRecordingStatus: String?
    /// Read on every frame; nil when nothing is recording.
    public var levelProvider: (() -> Float)?

    var cancelRecording: (() -> Void)?

    @Published var insertWithoutFormatting: (() -> Void)?

    public init() {}

    /// Compatibility for callers that still treat the primary copy as one
    /// message. New recorder flows should set status and hint separately.
    public var text: String {
        get { statusText }
        set { statusText = newValue }
    }

    /// Recording already has an animated microphone indicator. Repeating the
    /// engine name (for example, "Live · Soniox" or "Local transcription")
    /// adds noise without helping the user; phase changes still show status.
    var presentedStatusText: String {
        phase == .recording && statusText == initialRecordingStatus ? "" : statusText
    }

    var compactStatusText: String {
        if phase == .recording,
           statusText == L("Live · Soniox") || statusText == L("Local transcription") {
            return L("Listening…")
        }
        return statusText
    }

    var presentedPartialText: String {
        RecorderTranscriptPresentation.visibleText(partialText)
    }

    var centersPresentedPartialText: Bool {
        RecorderTranscriptPresentation.shouldCenter(presentedPartialText)
    }

    func beginRecording() {
        partialText = ""
    }

    func beginRecording(status: String, hint: String) {
        beginRecording()
        statusText = status
        initialRecordingStatus = status
        hintText = hint
        phase = .recording
    }

    func beginTranscribing(status: String, hint: String) {
        statusText = status
        hintText = hint
        phase = .transcribing
    }

    func endInteraction() {
        insertWithoutFormatting = nil
        statusText = ""
        hintText = ""
        partialText = ""
        initialRecordingStatus = nil
    }
}

/// A compact status row with a prominent rolling transcript underneath.
public struct RecorderPillView: View {
    @ObservedObject var model: RecorderModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme

    private let barCount = 7
    private let cornerRadius: CGFloat = 24

    public init(model: RecorderModel) { self.model = model }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if reduceTransparency {
            content
                .background(Color(nsColor: .windowBackgroundColor), in: shape)
                .overlay(shape.strokeBorder(.primary.opacity(0.15)))
        } else {
#if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                if contrast == .increased {
                    content.glassEffect(in: shape)
                } else {
                    content.background(Color(nsColor: .windowBackgroundColor)
                        .opacity(colorScheme == .dark ? 0.30 : 0.46), in: shape)
                        .glassEffect(.clear, in: shape)
                }
            } else {
                materialBackground(shape)
            }
#else
            materialBackground(shape)
#endif
        }
    }

    private func materialBackground(_ shape: RoundedRectangle) -> some View {
        content
            .background(.ultraThinMaterial, in: shape)
            .overlay(shape.strokeBorder(.primary.opacity(0.12)))
            .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                indicator.frame(width: 38, height: 25)
                Text(model.compactStatusText)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)
                Spacer(minLength: 8)
                if model.phase == .recording, let startedAt = model.startedAt {
                    TimelineView(.periodic(from: startedAt, by: 1)) { context in
                        Text(Self.clock(context.date.timeIntervalSince(startedAt)))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }
                }
                if model.phase == .recording || model.phase == .transcribing {
                    Button { model.cancelRecording?() } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .help(L("Cancel recording"))
                    .accessibilityLabel(L("Cancel recording"))
                }
            }
            if !model.caption.text.isEmpty {
                Rectangle().fill(Color(nsColor: .separatorColor))
                    .frame(height: 1)
                    .accessibilityHidden(true)
                RecorderTranscriptView(presentation: model.caption,
                    revisedCharacters: model.phase == .recording && contrast != .increased ? model.revisedCharacters : 0)
            }
            if !model.hintText.isEmpty {
                Text(model.hintText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(width: RecorderTranscriptPresentation.panelWidth, alignment: .leading)
    }

    @ViewBuilder private var indicator: some View {
        switch model.phase {
        case .recording:
            Group {
                if reduceMotion {
                    waveform(level: 0.28, time: 0)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                        waveform(level: CGFloat(model.levelProvider?() ?? 0),
                                 time: context.date.timeIntervalSinceReferenceDate)
                    }
                }
            }
            .accessibilityHidden(true)
        case .transcribing:
            ProgressView().controlSize(.small)
                .accessibilityLabel(L("Transcribing"))
        case .message, .hidden:
            Image(systemName: "mic.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
        }
    }

    private func waveform(level: CGFloat, time: TimeInterval) -> some View {
        let strength = sqrt(min(max(level, 0), 1))
        return HStack(spacing: 2) {
            ForEach(0..<barCount, id: \.self) { index in
                let distance = abs(Double(index) - 3) / 3
                let variation = 0.82 + 0.18 * cos(time * 11 - Double(index) * 0.9)
                let height = 4 + Double(strength) * (1 - 0.55 * distance) * variation * 24
                Capsule()
                    .fill(Color.accentColor.opacity(1 - 0.34 * distance))
                    .frame(width: 3, height: height)
            }
        }
        .frame(width: 38, height: 28)
    }

    private static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
