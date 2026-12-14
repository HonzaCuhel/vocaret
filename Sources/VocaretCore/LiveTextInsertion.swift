import Foundation

/// One verified edit at a time. An editor can revise its selection or lose
/// focus between any two captions, including while the last write settles.
@MainActor
protocol LiveTextField {
    func replace(_ previous: String, with text: String) async -> Bool
}

struct DictationEdit: Equatable {
    let range: NSRange
    let replacement: String

    init(start: Int, previous: String, text: String) {
        // Keep whole graphemes, but count AX positions in UTF-16. Canonically
        // equivalent spellings can have different UTF-16 lengths.
        var offset = 0
        var suffix = text.startIndex
        for (a, b) in zip(previous, text) {
            guard a.utf16.elementsEqual(b.utf16) else { break }
            offset += a.utf16.count
            suffix = text.index(after: suffix)
        }
        range = NSRange(location: start + offset, length: previous.utf16.count - offset)
        replacement = String(text[suffix...])
    }
}

@MainActor
final class LiveTextInsertion {
    private let field: any LiveTextField
    private var written = ""
    private var pending: String?
    private var worker: Task<Void, Never>?
    private var interrupted = false
    private var ending = false
    private var committed = false

    init(field: any LiveTextField) { self.field = field }

    func preview(_ text: String) {
        guard !ending, !interrupted else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return }
        pending = value
        guard worker == nil else { return }
        worker = Task {
            defer { worker = nil }
            while let next = pending, !ending, !interrupted {
                pending = nil
                await write(next)
            }
        }
    }

    /// Stop queueing hypotheses as soon as the microphone stops. Any write
    /// already dispatched must settle before we can reconcile the final text.
    func stopPreviews() {
        pending = nil
        ending = true
    }

    func finish(_ text: String) async -> InsertOutcome? {
        stopPreviews()
        await worker?.value
        guard !Task.isCancelled else { return .cancelled }
        if interrupted { return .pasteUnconfirmed }
        guard !written.isEmpty else { return nil }
        // Even if text matches, verify that the field still contains it.
        let last = Task { await write(text) }
        worker = last
        await last.value
        worker = nil
        guard !Task.isCancelled else { return .cancelled }
        committed = true
        return interrupted ? .pasteUnconfirmed : .insertedViaAccessibility
    }

    @discardableResult
    func cancel() -> Task<Void, Never>? {
        guard !committed, worker != nil || !written.isEmpty else { return nil }
        stopPreviews()
        committed = true
        let last = worker
        return Task {
            await last?.value
            // Never undo the user's own typing or remove text in another field.
            guard !interrupted, !written.isEmpty else { return }
            await write("")
        }
    }

    private func write(_ text: String) async {
        if await field.replace(written, with: text) {
            written = text
        } else {
            // A failed acknowledgment can still mean the application wrote
            // the text. Never follow it by pasting the entire transcript.
            interrupted = true
        }
    }
}
