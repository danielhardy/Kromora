#if os(macOS)
    import AppKit

    // MARK: - Export format control

    /// The format choice belongs to the export flow, alongside the destination, rather than in the
    /// editor toolbar. Keeping this as an AppKit accessory also lets the Save panel update its filename
    /// extension and content-type filter as the user changes the explicit export choice.
    @MainActor
    final class ExportFormatAccessoryView: NSView {
        private let picker: NSSegmentedControl
        private let qualitySlider: NSSlider
        private let qualityValueLabel: NSTextField
        private let metadataCheckbox: NSButton
        private let locationCheckbox: NSButton
        private let photosCheckbox: NSButton
        private let albumField: NSTextField
        /// The Quality grid row; hidden (closing its space) for lossless formats.
        private var qualityGridRow: NSGridRow?
        private let sharpeningMedium: NSPopUpButton
        private let sharpeningStrength: NSPopUpButton
        /// Batch-only naming controls; nil for a single photo, which has `singleName` instead.
        private let naming: NamingControls?
        /// Single-photo output name field (the format extension is appended on write); nil for batches.
        private let singleName: SingleNameControls?
        var onSelectionChanged: ((ExportFormat) -> Void)?

        /// Prefix/suffix/Look controls with a live example built from the first batch item.
        @MainActor
        private final class NamingControls: NSObject, NSTextFieldDelegate {
            let prefixField = NSTextField(string: "")
            let suffixField = NSTextField(string: "")
            let lookCheckbox = NSButton(
                checkboxWithTitle: "Append Look name", target: nil, action: nil)
            let exampleLabel = NSTextField(labelWithString: "")
            let exampleSource: String
            let exampleLook: String?
            let fileExtension: () -> String

            init(
                policy: ExportFilenamePolicy, exampleSource: String, exampleLook: String?,
                fileExtension: @escaping () -> String
            ) {
                self.exampleSource = exampleSource
                self.exampleLook = exampleLook
                self.fileExtension = fileExtension
                super.init()
                prefixField.stringValue = policy.prefix
                suffixField.stringValue = policy.suffix
                prefixField.placeholderString = "Prefix (optional)"
                suffixField.placeholderString = "Suffix (optional)"
                prefixField.setAccessibilityLabel("Filename prefix")
                suffixField.setAccessibilityLabel("Filename suffix")
                for field in [prefixField, suffixField] {
                    field.delegate = self
                    field.translatesAutoresizingMaskIntoConstraints = false
                    field.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
                }
                lookCheckbox.state = policy.appendsLook ? .on : .off
                lookCheckbox.target = self
                lookCheckbox.action = #selector(changed)
                lookCheckbox.setAccessibilityLabel("Append Look name to filename")
                exampleLabel.textColor = .secondaryLabelColor
                exampleLabel.lineBreakMode = .byTruncatingMiddle
                exampleLabel.setAccessibilityLabel("Example filename")
                refreshExample()
            }

            var policy: ExportFilenamePolicy {
                ExportFilenamePolicy(
                    appendsLook: lookCheckbox.state == .on,
                    prefix: prefixField.stringValue, suffix: suffixField.stringValue
                )
            }

            func refreshExample() {
                exampleLabel.stringValue =
                    policy.baseName(source: exampleSource, look: exampleLook)
                    + "." + fileExtension()
            }

            @objc func changed() { refreshExample() }
            func controlTextDidChange(_ notification: Notification) { refreshExample() }
        }

        /// The editable output name for exactly one photo. The text excludes the extension, which
        /// follows the selected format.
        @MainActor
        private final class SingleNameControls {
            let field = NSTextField(string: "")
            let extensionLabel = NSTextField(labelWithString: "")
            let defaultName: String

            init(defaultName: String) {
                self.defaultName = defaultName
                field.stringValue = defaultName
                field.placeholderString = defaultName
                field.translatesAutoresizingMaskIntoConstraints = false
                field.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
                field.setAccessibilityLabel("Output filename")
                extensionLabel.textColor = .secondaryLabelColor
                extensionLabel.setContentHuggingPriority(.required, for: .horizontal)
                extensionLabel.setAccessibilityLabel("Filename extension")
            }

            func resolvedName(format: ExportFormat) -> String {
                ExportFilenamePolicy.userBaseName(field.stringValue, format: format) ?? defaultName
            }
        }

        init(
            selectedFormat: ExportFormat,
            quality: Double = 0.95,
            photosAvailable: Bool = true,
            batchNaming: (
                policy: ExportFilenamePolicy, exampleSource: String, exampleLook: String?
            )? =
                nil,
            singleName defaultSingleName: String? = nil
        ) {
            qualitySlider = NSSlider(
                value: quality, minValue: 0.5, maxValue: 1, target: nil, action: nil)
            qualityValueLabel = NSTextField(labelWithString: "")
            picker = NSSegmentedControl(
                labels: ExportFormat.allCases.map(\.rawValue),
                trackingMode: .selectOne,
                target: nil,
                action: nil
            )
            metadataCheckbox = NSButton(
                checkboxWithTitle: "Preserve camera metadata", target: nil, action: nil
            )
            locationCheckbox = NSButton(
                checkboxWithTitle: "Include location metadata", target: nil, action: nil
            )
            photosCheckbox = NSButton(
                checkboxWithTitle: "Also add to Photos", target: nil, action: nil
            )
            albumField = NSTextField(string: "")
            sharpeningMedium = NSPopUpButton(frame: .zero, pullsDown: false)
            sharpeningStrength = NSPopUpButton(frame: .zero, pullsDown: false)
            let pickerRef = picker
            naming = batchNaming.map {
                NamingControls(
                    policy: $0.policy, exampleSource: $0.exampleSource, exampleLook: $0.exampleLook,
                    fileExtension: {
                        let index = pickerRef.selectedSegment
                        let all = ExportFormat.allCases
                        return (all.indices.contains(index) ? all[index] : .jpeg).fileExtension
                    }
                )
            }
            singleName =
                batchNaming == nil
                ? defaultSingleName.map { SingleNameControls(defaultName: $0) } : nil
            super.init(frame: .zero)

            picker.translatesAutoresizingMaskIntoConstraints = false
            picker.target = self
            picker.action = #selector(selectionChanged)
            picker.selectedSegment = ExportFormat.allCases.firstIndex(of: selectedFormat) ?? 0
            picker.setAccessibilityLabel("Export format")
            picker.setAccessibilityHelp("Choose TIFF, JPEG, PNG, or HEIF for the exported image")
            // Naming controls are created before the picker selection is applied. Refresh now so the
            // initial example uses the remembered format's extension as soon as the panel opens.
            naming?.refreshExample()
            singleName?.extensionLabel.stringValue = "." + selectedFormat.fileExtension

            metadataCheckbox.state = .on
            metadataCheckbox.target = self
            metadataCheckbox.action = #selector(metadataSelectionChanged)
            metadataCheckbox.setAccessibilityLabel("Preserve camera metadata")
            metadataCheckbox.setAccessibilityHelp(
                "Keep camera and capture metadata without enabling location sharing"
            )

            locationCheckbox.state = .off
            locationCheckbox.target = self
            locationCheckbox.action = #selector(locationSelectionChanged)
            locationCheckbox.setAccessibilityLabel("Include location metadata")
            locationCheckbox.setAccessibilityHelp(
                "Share the source photo's precise GPS location; off by default"
            )

            qualitySlider.target = self
            qualitySlider.action = #selector(qualityChanged)
            qualitySlider.translatesAutoresizingMaskIntoConstraints = false
            qualitySlider.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
            qualitySlider.setAccessibilityLabel("Export quality")
            qualitySlider.setAccessibilityHelp(
                "Compression quality for JPEG and HEIF; TIFF and PNG are lossless")
            qualityValueLabel.textColor = .secondaryLabelColor
            qualityValueLabel.setContentHuggingPriority(.required, for: .horizontal)
            let qualityRow = NSStackView(views: [qualitySlider, qualityValueLabel])
            qualityRow.spacing = 8
            updateQualityControls()

            photosCheckbox.setAccessibilityLabel("Also add to Photos")
            if !photosAvailable {
                photosCheckbox.isEnabled = false
                photosCheckbox.toolTip = "Adding to Photos isn't available"
            }
            photosCheckbox.target = self
            photosCheckbox.action = #selector(photosSelectionChanged)

            albumField.placeholderString = "Album (optional)"
            albumField.isEnabled = false
            albumField.setAccessibilityLabel("Photos album name")

            sharpeningMedium.addItems(withTitles: ["None", "Screen", "Matte", "Glossy"])
            sharpeningMedium.selectItem(at: 0)
            sharpeningMedium.setAccessibilityLabel("Output sharpening medium")
            sharpeningStrength.addItems(withTitles: ["Low", "Standard", "High"])
            sharpeningStrength.selectItem(at: 1)
            sharpeningStrength.setAccessibilityLabel("Output sharpening strength")

            albumField.translatesAutoresizingMaskIntoConstraints = false
            albumField.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
            sharpeningMedium.setAccessibilityHelp("Output medium the sharpening is tuned for")
            sharpeningStrength.setAccessibilityHelp("How strongly to sharpen for the chosen medium")

            // One label column (trailing-aligned) and one control column, grouped into sections.
            var rows: [[NSView]] = [
                [Self.rowLabel("Format:"), picker],
                [Self.rowLabel("Quality:"), qualityRow],
                [Self.separator()],
                [Self.rowLabel("Metadata:"), metadataCheckbox],
                [NSGridCell.emptyContentView, locationCheckbox],
                [Self.separator()],
                [Self.rowLabel("Photos:"), photosCheckbox],
                [Self.rowLabel("Album:"), albumField],
                [Self.separator()],
                [Self.rowLabel("Sharpen for:"), sharpeningMedium],
                [Self.rowLabel("Amount:"), sharpeningStrength],
            ]
            if let naming {
                rows += [
                    [Self.separator()],
                    [Self.rowLabel("Prefix:"), naming.prefixField],
                    [Self.rowLabel("Suffix:"), naming.suffixField],
                    [NSGridCell.emptyContentView, naming.lookCheckbox],
                    [Self.rowLabel("Example:"), naming.exampleLabel],
                ]
            }
            if let singleName {
                let nameRow = NSStackView(views: [singleName.field, singleName.extensionLabel])
                nameRow.spacing = 2
                rows += [
                    [Self.separator()],
                    [Self.rowLabel("Name:"), nameRow],
                ]
            }
            let grid = NSGridView(views: rows)
            grid.translatesAutoresizingMaskIntoConstraints = false
            grid.columnSpacing = 8
            grid.rowSpacing = 8
            grid.column(at: 0).xPlacement = .trailing
            grid.column(at: 1).xPlacement = .leading
            for index in 0..<grid.numberOfRows {
                let row = grid.row(at: index)
                row.yPlacement = .center
                if grid.cell(atColumnIndex: 0, rowIndex: index).contentView is NSBox {
                    row.mergeCells(in: NSRange(location: 0, length: 2))
                    row.topPadding = 4
                    row.bottomPadding = 4
                }
            }
            // Tighten the two checkboxes that belong to one group.
            grid.row(at: 4).topPadding = -4
            qualityGridRow = grid.row(at: 1)
            updateQualityControls()
            addSubview(grid)
            NSLayoutConstraint.activate([
                grid.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
                grid.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
                grid.topAnchor.constraint(equalTo: topAnchor, constant: 12),
                grid.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
                widthAnchor.constraint(greaterThanOrEqualToConstant: 420),
            ])
        }

        private static func rowLabel(_ title: String) -> NSTextField {
            let label = NSTextField(labelWithString: title)
            label.alignment = .right
            label.setContentHuggingPriority(.required, for: .horizontal)
            return label
        }

        private static func separator() -> NSBox {
            let box = NSBox()
            box.boxType = .separator
            return box
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        var selectedFormat: ExportFormat {
            let index = picker.selectedSegment
            guard ExportFormat.allCases.indices.contains(index) else { return .jpeg }
            return ExportFormat.allCases[index]
        }

        /// The naming choice; the default policy when the accessory has no naming controls.
        var filenamePolicy: ExportFilenamePolicy { naming?.policy ?? .sourceNameWithLook }

        /// Test seam: type into the naming fields as a user would.
        func setNaming(prefix: String, suffix: String, appendsLook: Bool) {
            guard let naming else { return }
            naming.prefixField.stringValue = prefix
            naming.suffixField.stringValue = suffix
            naming.lookCheckbox.state = appendsLook ? .on : .off
            naming.refreshExample()
        }

        var namingExample: String? { naming?.exampleLabel.stringValue }

        /// The base name (no extension) the single photo will be written with, or nil for a batch.
        /// Invalid or empty text falls back to the default name; collisions are resolved at write time.
        var singleOutputName: String? { singleName?.resolvedName(format: selectedFormat) }

        /// Test seam: type into the single-photo name field.
        func setSingleName(_ text: String) { singleName?.field.stringValue = text }

        /// The full filename shown in setup for a single photo, e.g. `DSC001.jpg`.
        var singleNameDisplay: String? {
            singleOutputName.map { $0 + "." + selectedFormat.fileExtension }
        }

        /// The compression quality; ignored by lossless formats.
        var quality: Double { qualitySlider.doubleValue }

        var photosOptions: PhotosExportOptions? {
            guard photosCheckbox.state == .on else { return nil }
            return PhotosExportOptions(albumName: albumField.stringValue)
        }

        var metadataPolicy: ExportMetadataPolicy {
            metadataCheckbox.state == .on ? .preserve : .strip
        }

        var locationPolicy: ExportLocationPolicy {
            metadataCheckbox.state == .on && locationCheckbox.state == .on ? .include : .exclude
        }

        var outputSharpening: OutputSharpening {
            let media = OutputSharpeningMedium.allCases[sharpeningMedium.indexOfSelectedItem]
            let strengthIndex = max(
                0,
                min(
                    OutputSharpeningStrength.allCases.count - 1,
                    sharpeningStrength.indexOfSelectedItem))
            return OutputSharpening(
                medium: media, strength: OutputSharpeningStrength.allCases[strengthIndex])
        }

        /// The options this accessory describes, shared by single and batch export so a control can't
        /// apply to one and be silently dropped by the other.
        func exportOptions(destination: ExportDestination) -> ExportOptions {
            ExportOptions(
                format: selectedFormat,
                quality: quality,
                filenamePolicy: filenamePolicy,
                destination: destination,
                metadata: metadataPolicy,
                location: locationPolicy,
                photos: photosOptions,
                outputSharpening: outputSharpening
            )
        }

        /// Select a sharpening choice programmatically (tests; the popups are otherwise user-driven).
        func select(outputSharpening: OutputSharpening) {
            if let medium = OutputSharpeningMedium.allCases.firstIndex(of: outputSharpening.medium)
            {
                sharpeningMedium.selectItem(at: medium)
            }
            if let strength = OutputSharpeningStrength.allCases.firstIndex(
                of: outputSharpening.strength)
            {
                sharpeningStrength.selectItem(at: strength)
            }
        }

        /// Lossless formats have no quality, so the whole row is hidden. The slider keeps its value
        /// while hidden, so returning to a lossy format restores the user's choice.
        private func updateQualityControls() {
            let supported = selectedFormat.supportsQuality
            qualitySlider.isEnabled = supported
            qualityValueLabel.stringValue = "\(Int((qualitySlider.doubleValue * 100).rounded()))%"
            qualityGridRow?.isHidden = !supported
        }

        /// Whether the Quality row (label, slider, value) is hidden.
        var isQualityRowHidden: Bool { qualityGridRow?.isHidden ?? false }

        /// Select a format programmatically, as a user click would (tests).
        func select(format: ExportFormat) {
            guard let index = ExportFormat.allCases.firstIndex(of: format) else { return }
            picker.selectedSegment = index
            selectionChanged()
        }

        /// Set the quality as dragging the slider would (tests).
        func setQuality(_ value: Double) {
            qualitySlider.doubleValue = value
            qualityChanged()
        }

        @objc private func qualityChanged() { updateQualityControls() }

        @objc private func selectionChanged() {
            updateQualityControls()
            naming?.refreshExample()
            singleName?.extensionLabel.stringValue = "." + selectedFormat.fileExtension
            onSelectionChanged?(selectedFormat)
        }

        @objc private func metadataSelectionChanged() {
            locationCheckbox.isEnabled = metadataCheckbox.state == .on
        }

        @objc private func locationSelectionChanged() {}

        @objc private func photosSelectionChanged() {
            albumField.isEnabled = photosCheckbox.state == .on
        }
    }
#endif
