import SwiftUI

struct TakesView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var starredOnly = false
    @State private var renaming: Library.Take?
    @State private var deleting: Library.Take?
    @State private var newName = ""

    var body: some View {
        let takes = model.library.takes.filter { !starredOnly || $0.star }
        NavigationStack {
            List(takes) { take in
                row(take)
                    .swipeActions(edge: .trailing) {
                        Button("Delete", systemImage: "trash") { deleting = take }.tint(.red)
                        Button("Rename", systemImage: "pencil") { startRenaming(take) }.tint(.gray)
                    }
                    .swipeActions(edge: .leading) {
                        Button(take.star ? "Unstar" : "Star", systemImage: "star") { model.star(take) }.tint(.yellow)
                    }
            }
            .overlay {
                if takes.isEmpty {
                    ContentUnavailableView(starredOnly ? "No Starred Takes" : "No Takes Yet", systemImage: "film.stack",
                                           description: Text(starredOnly ? "Star the ones you like to find them here."
                                                                         : "Press the shutter to record one."))
                }
            }
            .navigationTitle("Takes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Toggle("Starred", systemImage: starredOnly ? "star.fill" : "star", isOn: $starredOnly)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .tint(.yellow)
        .alert("Rename Take", isPresented: Binding { renaming != nil } set: { if !$0 { renaming = nil } }) {
            TextField("Name", text: $newName)
            Button("Rename") { if let renaming { model.rename(renaming, to: newName) } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete \(deleting?.name ?? "take")?",
                            isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } },
                            titleVisibility: .visible, presenting: deleting) { take in
            Button("Delete Take", role: .destructive) { model.delete(take) }
        } message: { _ in
            Text("This removes its movement and sound from the Blender file. You can undo it in Blender.")
        }
    }

    private func row(_ take: Library.Take) -> some View {
        HStack(spacing: 14) {
            Button {
                model.play(take)
                dismiss()  // Playback is in the live view.
            } label: { Image(systemName: "play.circle.fill").font(.title) }
                .accessibilityLabel("Play \(take.name)")
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(take.name).font(.headline)
                    if take.star { Image(systemName: "star.fill").font(.caption).foregroundStyle(.yellow).accessibilityLabel("Starred") }
                }
                Text(Duration.seconds(take.seconds).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 1, fractionalSecondsLength: 1))))
                    .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer()
            if take.used {
                Text("In use").font(.subheadline).foregroundStyle(.secondary)
            } else {
                Button("Use") { model.use(take) }.buttonStyle(.bordered)
            }
            Menu {
                Button(take.star ? "Remove Star" : "Star", systemImage: "star") { model.star(take) }
                Button("Rename", systemImage: "pencil") { startRenaming(take) }
                Button("Delete", systemImage: "trash", role: .destructive) { deleting = take }
            } label: { Image(systemName: "ellipsis").frame(width: 36, height: 36).contentShape(.rect) }
                .accessibilityLabel("More for \(take.name)")
        }
        .buttonStyle(.borderless)
    }

    private func startRenaming(_ take: Library.Take) {
        newName = take.name
        renaming = take
    }
}
