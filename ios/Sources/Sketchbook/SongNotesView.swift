#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import SketchCore

/// The export as a Markdown file for the share sheet, or plain text for Copy.
struct SongExportFile: Transferable {
    let text: String
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { item in
            let url = FileManager.default.temporaryDirectory.appending(path: "LOOM songs for AI feedback.md")
            try Data(item.text.utf8).write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
        ProxyRepresentation(exporting: \.text)
    }
}

/// Lyrics and notes for one song. Saved as you type, so leaving never loses words.
struct SongNotesView: View {
    @ObservedObject var book: Book
    let song: Int
    @State private var text = ""
    @State private var loaded = false
    @FocusState private var focused: Bool
    @Environment(\.scenePhase) private var phase

    var body: some View {
        TextEditor(text: $text)
            .focused($focused)
            .font(.body)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 14)
            .background(Color.black)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text("Lyrics, verses, ideas, what the song is about…")
                        .foregroundStyle(.secondary).padding(.horizontal, 19).padding(.top, 8).allowsHitTesting(false)
                }
            }
            .navigationTitle(book.songTitle(song))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focused = false }
                }
            }
            .onAppear {
                guard !loaded else { return }
                text = book.notes(for: song)
                loaded = true
            }
            .task(id: text) {
                guard loaded else { return }
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled { book.setNotes(text, for: song) }
            }
            .onChange(of: phase) { _, phase in
                if phase != .active, loaded { book.setNotes(text, for: song) }
            }
            .onDisappear { if loaded { book.setNotes(text, for: song) } }
    }
}
#endif
