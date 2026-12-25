import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var asksToUnpair = false
    @State private var path: [Page] = []

    enum Page: Hashable { case lenses }

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $path) {
            Form {
                Section {
                    NavigationLink(value: Page.lenses) {
                        SettingLabel("Focal Lengths", "camera.aperture", .orange,
                                     detail: model.lensKit.shown.map(String.init).joined(separator: " · ") + " mm")
                    }
                    .accessibilityIdentifier("focal-lengths")
                } header: { Text("Lens") }

                Section("Recording") {
                    Toggle(isOn: $model.recordsAudio) { SettingLabel("Record Sound", "mic.fill", .red) }
                    Picker(selection: $model.countdown) {
                        Text("Off").tag(0)
                        ForEach([3, 5, 10], id: \.self) { Text("\($0) seconds").tag($0) }
                    } label: { SettingLabel("Countdown", "timer", .red) }
                    Picker(selection: $model.startsAtCurrentFrame) {
                        Text("Scene start").tag(false)
                        Text("Current frame").tag(true)
                    } label: { SettingLabel("Start At", "backward.end.fill", .red) }
                }

                Section {
                    Picker(selection: Binding { model.scene.shading ?? "SOLID" } set: { model.setShading($0) }) {
                        Text("Solid").tag("SOLID")
                        Text("Material Preview").tag("MATERIAL")
                        Text("Rendered").tag("RENDERED")
                    } label: { SettingLabel("Shading", "circle.lefthalf.filled", .blue) }
                    Picker(selection: $model.quality) {
                        ForEach(StreamQuality.allCases) { Text($0.label).tag($0) }
                    } label: { SettingLabel("Quality", "sparkles.tv.fill", .blue) }
                } header: { Text("Live View") } footer: {
                    Text("Solid is the smoothest. Shading also changes Blender's own viewport.")
                }

                Section("Guides") {
                    Toggle(isOn: $model.guides.thirds) { SettingLabel("Grid", "grid", .green) }
                    Toggle(isOn: $model.guides.level) { SettingLabel("Level", "level.fill", .green) }
                    Toggle(isOn: $model.guides.safeAreas) { SettingLabel("Safe Areas", "rectangle.inset.filled", .green) }
                    Picker(selection: $model.guides.mask) {
                        ForEach(Guides.Mask.allCases) { Text($0.label).tag($0) }
                    } label: { SettingLabel("Frame Shape", "aspectratio.fill", .green) }
                }

                Section {
                    LabeledContent { Text(model.pairing?.name ?? "—") } label: { SettingLabel("Computer", "desktopcomputer", .gray) }
                    Button("Unpair", role: .destructive) { asksToUnpair = true }
                        .confirmationDialog("Unpair from \(model.pairing?.name ?? "this computer")?",
                                            isPresented: $asksToUnpair, titleVisibility: .visible) {
                            Button("Unpair", role: .destructive) { dismiss(); model.forget() }
                        } message: { Text("You'll need to scan the code in Blender to connect again.") }
                } header: { Text("Connection") } footer: {
                    Text("BlendrCam \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                        .frame(maxWidth: .infinity).padding(.top, 12)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.accessibilityIdentifier("settings-done") } }
            .navigationDestination(for: Page.self) { _ in LensesPage() }
        }
        .tint(.yellow)
        .preferredColorScheme(.dark)
        #if DEBUG
        .task { if UserDefaults.standard.string(forKey: "showPanel") == "lenses" { path = [.lenses] } }
        #endif
    }
}

/// An icon tile like the ones in the system's Settings.
private struct SettingLabel: View {
    let title: String
    let icon: String
    let color: Color
    var detail: String?

    init(_ title: String, _ icon: String, _ color: Color, detail: String? = nil) {
        (self.title, self.icon, self.color, self.detail) = (title, icon, color, detail)
    }

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.white)
                if let detail { Text(detail).font(.footnote.monospacedDigit()).foregroundStyle(.secondary) }
            }
        } icon: {
            Image(systemName: icon).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 29, height: 29)
                .background(color.gradient, in: .rect(cornerRadius: 7))
        }
    }
}

// MARK: Focal lengths

private struct LensesPage: View {
    @Environment(AppModel.self) private var model
    @State private var builtIn: [BuiltInLens] = []
    @State private var entry = ""
    @FocusState private var isTyping: Bool

    private let columns = [GridItem(.adaptive(minimum: 84, maximum: 130), spacing: 10)]

    var body: some View {
        let kit = model.lensKit
        Form {
            Section { preview(kit).listRowInsets(EdgeInsets()).listRowBackground(Color.clear) }
            if !builtIn.isEmpty {
                group("This \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone")'s Cameras",
                      note: "Matches how your own photos and videos look.") {
                    ForEach(builtIn) { chip($0.millimeters, name: $0.name) }
                }
            }
            group("Your Own", note: "Type any length from \(LensKit.range.lowerBound) to \(LensKit.range.upperBound) mm.") {
                ForEach(kit.custom, id: \.self) { lens in
                    chip(lens).overlay(alignment: .topTrailing) { deleteButton(lens) }
                }
                addField
            }
            group("Common Lenses", note: nil) {
                ForEach(LensKit.common, id: \.self) { chip($0) }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Focal Lengths")
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.selection, trigger: kit)
        .task { if builtIn.isEmpty { builtIn = await Task.detached { BuiltInLens.all() }.value } }
    }

    /// The row exactly as the viewfinder will show it.
    private func preview(_ kit: LensKit) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                ForEach(kit.shown, id: \.self) { lens in
                    Text("\(lens)")
                        .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                        .frame(width: 32, height: 32)
                        .background(.black.opacity(0.6), in: .circle)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(8).background(.white.opacity(0.12), in: .capsule)
            Text(kit.isFull ? "The viewfinder is full. Turn one off to add another." : "In the viewfinder")
                .font(.footnote).foregroundStyle(kit.isFull ? .yellow : .secondary)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 12)
        .background(LinearGradient(colors: [Color(white: 0.24), Color(white: 0.13)], startPoint: .top, endPoint: .bottom),
                    in: .rect(cornerRadius: 18))
        .animation(.snappy(duration: 0.25), value: kit)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("In the viewfinder: \(kit.shown.map(String.init).joined(separator: ", ")) millimeters")
        .accessibilityIdentifier("lens-preview")
    }

    private func group(_ title: String, note: String?, @ViewBuilder content: () -> some View) -> some View {
        Section {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 12, content: content)
                .padding(.vertical, 6)
        } header: { Text(title) } footer: { if let note { Text(note) } }
    }

    private func chip(_ lens: Int, name: String? = nil) -> some View {
        let isOn = model.lensKit.shown.contains(lens)
        return Button { model.lensKit.toggle(lens) } label: {
            VStack(spacing: 1) {
                Text("\(lens)").font(.system(.title3, design: .rounded, weight: .semibold).monospacedDigit())
                Text(name ?? "mm").font(.caption2).opacity(0.75).lineLimit(1).minimumScaleFactor(0.7)
            }
            .foregroundStyle(isOn ? .black : .white)
            .frame(maxWidth: .infinity, minHeight: 56)
            .padding(.horizontal, 4)
            .background(isOn ? AnyShapeStyle(.yellow) : AnyShapeStyle(.white.opacity(0.1)),
                        in: .rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(!model.lensKit.canToggle(lens))
        .opacity(model.lensKit.canToggle(lens) || isOn ? 1 : 0.45)
        .animation(.snappy(duration: 0.2), value: isOn)
        .accessibilityLabel("\(lens) millimeters\(name.map { ", \($0)" } ?? "")")
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("\(name == nil ? "lens" : "camera")-\(lens)")
    }

    private func deleteButton(_ lens: Int) -> some View {
        Button { remove(lens) } label: {
            Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                .foregroundStyle(.white, Color(white: 0.35)).font(.system(size: 19))
                .frame(width: 34, height: 34).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .offset(x: 11, y: -11)
        .disabled(model.lensKit.shown == [lens])
        .accessibilityLabel("Delete \(lens) millimeters")
        .accessibilityIdentifier("delete-\(lens)")
    }

    private var typed: Int? { Int(entry).flatMap { LensKit.range.contains($0) ? $0 : nil } }

    private var addField: some View {
        HStack(spacing: 4) {
            TextField("mm", text: $entry)
                .keyboardType(.numberPad).focused($isTyping).multilineTextAlignment(.center)
                .font(.system(.title3, design: .rounded, weight: .semibold).monospacedDigit())
                .onChange(of: entry) { _, new in entry = String(new.filter(\.isNumber).prefix(3)) }
                .onSubmit(add)
                .accessibilityLabel("Focal length to add")
                .accessibilityIdentifier("lens-entry")
            Button(action: add) {
                Image(systemName: "plus.circle.fill").font(.title2).frame(width: 40, height: 44).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(typed == nil ? Color.secondary : .yellow)
            .disabled(typed == nil)
            .accessibilityLabel("Add focal length")
            .accessibilityIdentifier("lens-add")
        }
        .padding(.leading, 8)
        .frame(minHeight: 56)
        .background { RoundedRectangle(cornerRadius: 14).strokeBorder(.secondary, style: StrokeStyle(lineWidth: 1, dash: [5, 4])) }
    }

    private func add() {
        guard let lens = typed else { return }
        withAnimation(.snappy) { model.lensKit.add(lens, suggested: LensKit.common + builtIn.map(\.millimeters)) }
        entry = ""
        isTyping = false
    }

    private func remove(_ lens: Int) { withAnimation(.snappy) { model.lensKit.remove(custom: lens) } }
}
