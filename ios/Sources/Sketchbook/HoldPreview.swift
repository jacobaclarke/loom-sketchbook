#if os(iOS)
import SwiftUI
import UIKit
import SketchCore

private enum PreviewMode: String, CaseIterable {
    case note = "Note", melody = "Melody", chords = "Chords"

    var phrase: PresetPhrase? {
        switch self {
        case .note: nil
        case .melody: .melody
        case .chords: .chords
        }
    }
}

struct HoldPreviewPicker: View {
    @AppStorage("holdPreviewMode") private var mode = PreviewMode.chords
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Hold a sound name to preview", systemImage: "hand.tap")
                .font(.subheadline).foregroundStyle(.secondary)
            if typeSize.isAccessibilitySize { picker.pickerStyle(.menu) }
            else { picker.pickerStyle(.segmented) }
        }
    }

    private var picker: some View {
        Picker("Hold preview", selection: $mode) {
            ForEach(PreviewMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
    }
}

// A preview observes the finger; it must never win against the list's pan,
// even if the user starts scrolling after the sound has started.
private final class PreviewPress: UILongPressGestureRecognizer {
    var origin: CGPoint = .zero
    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
}

private struct PreviewGesture: UIGestureRecognizerRepresentable {
    let start: () -> Void
    let stop: () -> Void

    func makeUIGestureRecognizer(context: Context) -> PreviewPress {
        let press = PreviewPress()
        press.minimumPressDuration = 0.45
        press.allowableMovement = 8
        press.cancelsTouchesInView = false
        return press
    }

    func handleUIGestureRecognizerAction(_ press: PreviewPress, context: Context) {
        switch press.state {
        case .began:
            press.origin = press.location(in: nil)
            start()
        case .changed:
            // UIKit only enforces allowableMovement before recognition.
            let point = press.location(in: nil)
            if hypot(point.x - press.origin.x, point.y - press.origin.y) > press.allowableMovement {
                stop()
            }
        case .ended, .cancelled, .failed: stop()
        default: break
        }
    }
}

struct HoldPreview: ViewModifier {
    let book: Book
    let item: Sketch
    let context: FollowContext?
    @AppStorage("holdPreviewMode") private var mode = PreviewMode.chords
    @Environment(\.scenePhase) private var phase
    @State private var owner = UUID()

    private func stop() {
        if book.listening.holdID == owner { book.stopListening() }
    }

    private func preview(loop: Bool) {
        if item.kind == .sequence {
            book.previewSequence(item, in: context, owner: owner, loop: loop)
        } else {
            book.previewPreset(item, phrase: mode.phrase, owner: owner, loop: loop)
        }
    }

    func body(content: Content) -> some View {
        if item.kind == .preset || item.kind == .sequence {
            let active = book.listening.holdID == owner
            VStack(alignment: .leading, spacing: 3) {
                content
                if active, let message = book.listening.message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .foregroundStyle(active ? item.kind.ink : Color.primary)
            .background(active ? item.kind.ink.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .gesture(PreviewGesture(start: { preview(loop: true) }, stop: stop))
            .onChange(of: phase) { _, phase in if phase != .active { stop() } }
            .onChange(of: context) { _, _ in stop() }
            .onChange(of: item.id) { _, _ in stop() }
            .onChange(of: mode) { _, _ in stop() }
            .onDisappear { stop() }
            .accessibilityElement(children: .combine)
            .accessibilityAction(named: Text(item.isDrumSequence ? "Preview with current kit" : item.kind == .sequence ? "Preview with current sound" : "Preview \(mode.rawValue)")) {
                preview(loop: false)
            }
            .accessibilityAction(named: "Stop preview") { stop() }
        } else {
            content
            Spacer(minLength: 0)
        }
    }
}
#endif
