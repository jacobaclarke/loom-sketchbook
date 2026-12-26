#if os(iOS)
import SwiftUI
import SketchCore

struct SamplePicker: View {
    let bank: SampleImport
    let save: ([Sketch]) -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<UUID> = []
    @State private var error: String?

    private var available: [Sketch] {
        bank.entries.compactMap { $0.saved == nil ? $0.sample : nil }
    }

    var body: some View {
        let samples = available
        let chosen = samples.filter { selected.contains($0.id) }
        let saved = bank.entries.filter { $0.saved != nil }
        NavigationStack {
            List {
                if samples.isEmpty {
                    ContentUnavailableView("All samples saved", systemImage: "checkmark.circle",
                        description: Text("Every sample in this bank is already on this iPhone."))
                } else {
                    Section {
                        Button(chosen.count == samples.count ? "Deselect all" : "Select all new") {
                            selected = chosen.count == samples.count ? [] : Set(samples.map(\.id))
                        }
                        ForEach(samples) { item in
                            let checked = selected.contains(item.id)
                            Button {
                                if !selected.insert(item.id).inserted { selected.remove(item.id) }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                        .font(.title3).accessibilityHidden(true)
                                    summary(item)
                                }.frame(minHeight: 44).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityAddTraits(checked ? .isSelected : [])
                        }
                    } header: { Text("New to this iPhone · \(samples.count)") }
                }
                if !saved.isEmpty {
                    Section {
                        ForEach(saved) { entry in
                            HStack(spacing: 12) {
                                Image(systemName: "checkmark").foregroundStyle(.secondary).accessibilityHidden(true)
                                summary(entry.sample, saved: entry.saved)
                            }.accessibilityElement(children: .combine)
                        }
                    } header: { Text("Already saved · \(saved.count)") }
                    footer: { Text("Exact copies appear once, even if you renamed them on the phone.") }
                }
            }
            .navigationTitle("LOOM samples")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(samples.isEmpty ? "Done" : "Cancel") { dismiss() } }
                if !samples.isEmpty {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save (\(chosen.count))") { error = save(chosen) }.disabled(chosen.isEmpty)
                    }
                }
            }
            .alert("Import interrupted", isPresented: presented($error)) {
                Button("OK", role: .cancel) { }
            } message: { Text(error ?? "") }
        }
    }

    private func summary(_ item: Sketch, saved: Sketch? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(item.name.isEmpty ? "Untitled sample" : item.name).font(.headline)
            if let saved, saved.name != item.name { Text("Saved as \(saved.title)").font(.subheadline) }
            Text(item.detail).font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
