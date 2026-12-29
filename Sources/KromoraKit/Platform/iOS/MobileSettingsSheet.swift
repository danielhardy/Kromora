#if os(iOS)
    import SwiftUI

    /// The settings iPhone and iPad have so far: how a mask's overlay looks.
    @MainActor
    struct MobileSettingsSheet: View {
        @Bindable var settings: KromoraSettings
        @Environment(\.dismiss) private var dismiss

        var body: some View {
            NavigationStack {
                Form {
                    Section("Mask overlay") {
                        Picker("Overlay style", selection: $settings.maskOverlayAppearance.inspection) {
                            ForEach(MaskInteractionState.OverlayInspection.allCases, id: \.self) {
                                Text($0.title).tag($0)
                            }
                        }
                        ColorPicker(
                            "Overlay color",
                            selection: Binding(
                                get: { settings.maskOverlayAppearance.color.color },
                                set: { color in
                                    if let value = MaskOverlayColor(color) {
                                        settings.maskOverlayAppearance.color = value
                                    }
                                }),
                            supportsOpacity: false
                        )
                        .disabled(settings.maskOverlayAppearance.inspection == .grayscale)
                        LabeledContent("Overlay opacity") {
                            Slider(value: $settings.maskOverlayAppearance.opacity, in: 0.05...1)
                                .accessibilityLabel("Overlay opacity")
                        }
                    }
                }
                .navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }
#endif
