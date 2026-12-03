/// Dictation and meetings share one capture slot, including permission prompts
/// and finalization, so their hotkeys cannot start overlapping recordings.
@MainActor
enum CaptureState {
    static var isActive = false
}
