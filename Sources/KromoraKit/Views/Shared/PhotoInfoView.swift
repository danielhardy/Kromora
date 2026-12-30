import MapKit
import SwiftUI

extension ImageMetadata {
    /// The few facts information leads with. Absent fields are left out.
    func summaryRows(fileType: String) -> [Row] {
        let camera = [make, model].compactMap { $0 }.joined(separator: " ")
        let exposure = [shutterSpeed, aperture, iso].compactMap { $0 }.joined(separator: " · ")
        var dimensions = ""
        if let pixelWidth, let pixelHeight, pixelWidth > 0, pixelHeight > 0 {
            dimensions = "\(pixelWidth) × \(pixelHeight)"
        }
        return [
            ("Camera", camera), ("Lens", lens ?? ""), ("Exposure", exposure),
            ("Dimensions", dimensions), ("File type", fileType),
        ].compactMap { label, value in value.isEmpty ? nil : Row(label: label, value: value) }
    }

    /// The photo's identity, as the information panel lists it.
    static func identityRows(name: String, fileType: String) -> [Row] {
        [Row(label: "Name", value: name), Row(label: "File Type", value: fileType)]
    }
}

/// How a metadata row is laid out: the Mac's label column, or label and value at opposite edges.
enum PhotoMetadataLayout {
    case columns
    case spread
}

struct PhotoMetadataRow: View {
    let row: ImageMetadata.Row
    let layout: PhotoMetadataLayout

    var body: some View {
        switch layout {
        case .columns:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(row.label)
                    .font(InspectorStyle.fieldLabel)
                    .foregroundStyle(.secondary)
                    .frame(width: 92, alignment: .leading)
                Text(row.value)
                    .font(InspectorStyle.fieldValue)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .spread:
            HStack(alignment: .firstTextBaseline) {
                Text(row.label).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(row.value).multilineTextAlignment(.trailing).textSelection(.enabled)
            }
            .font(.subheadline)
            .accessibilityElement(children: .combine)
        }
    }
}

/// One metadata section's content; Location is a map when the photo has a position. The host draws
/// the section's title and disclosure.
struct PhotoMetadataSectionRows: View {
    let section: ImageMetadata.Section
    let coordinate: GPSCoordinate?
    let layout: PhotoMetadataLayout

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if section.title == "Location", let coordinate {
                InfoLocationCard(coordinate: coordinate)
            } else {
                ForEach(section.rows) { PhotoMetadataRow(row: $0, layout: layout) }
            }
        }
    }
}

/// Information about the open photo: histogram, camera details, Edit History and Virtual Copies.
/// The caller decides how it is presented, and keeps the histogram signal on while it is.
struct PhotoInfoView: View {
    let viewModel: AppViewModel
    let histogramHeight: CGFloat
    /// `nil` where information is a permanent pane.
    var onClose: (() -> Void)?
    @State private var showsDetails = false
    @State private var showsHistory = false
    @State private var showsCopies = false
    @State private var snapshotName = ""

    var body: some View {
        // The open document's metadata, as the Mac Info panel reads it. The collection's copy is
        // filled lazily for thumbnails and may not have arrived for the photo on screen.
        let metadata = viewModel.info.metadata
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header
                HistogramPanel(
                    data: viewModel.info.histogram, isLoading: viewModel.info.isHistogramLoading,
                    errorMessage: viewModel.info.histogramErrorMessage ?? "Histogram unavailable",
                    height: histogramHeight)
                summary(metadata.summaryRows(fileType: viewModel.currentPhotoFileType))
                VStack(alignment: .leading, spacing: 0) {
                    section(
                        "More Details", symbol: "info.circle", identifier: "info-more-details",
                        isExpanded: $showsDetails
                    ) {
                        details(metadata)
                    }
                    section(
                        "Edit History", symbol: "clock.arrow.circlepath",
                        identifier: "info-edit-history", isExpanded: $showsHistory
                    ) {
                        EditHistoryContent(viewModel: viewModel, snapshotName: $snapshotName)
                    }
                    section(
                        "Virtual Copies", symbol: "square.on.square",
                        identifier: "info-virtual-copies", isExpanded: $showsCopies
                    ) {
                        VStack(alignment: .leading, spacing: 8) {
                            VirtualCopyControls(viewModel: viewModel)
                            if !viewModel.canCreateVirtualCopy,
                               viewModel.virtualCopySourceDescription == nil {
                                Text("Virtual copies are not available for this photo")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .onAppear { viewModel.refreshVirtualCopyEstimate() }
                    }
                }
            }
            .padding(12)
        }
        .accessibilityIdentifier("review-photo-information")
        // There is no status bar here, and the root alert cannot present over a sheet.
        .alert(
            "Something went wrong",
            isPresented: Binding(
                get: { viewModel.editHistory.failureMessage != nil },
                set: { if !$0 { viewModel.editHistory.dismissFailure() } }
            ),
            presenting: viewModel.editHistory.failureMessage
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
    }

    private var header: some View {
        HStack {
            Text(viewModel.currentPhotoName)
                .font(.headline)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .frame(width: 44, height: 44)
                        .background(Color.primary.opacity(0.1), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close information")
                .accessibilityIdentifier("info-close")
            }
        }
        .frame(minHeight: 44)
    }

    @ViewBuilder
    private func summary(_ rows: [ImageMetadata.Row]) -> some View {
        if rows.isEmpty {
            Text("Photo information unavailable")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            VStack(spacing: 8) {
                ForEach(rows) { PhotoMetadataRow(row: $0, layout: .spread) }
            }
        }
    }

    private func details(_ metadata: ImageMetadata) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(metadata.sections) { section in
                VStack(alignment: .leading, spacing: 6) {
                    Text(section.title).font(.subheadline.weight(.semibold))
                    PhotoMetadataSectionRows(
                        section: section, coordinate: metadata.gpsCoordinate, layout: .spread)
                }
            }
        }
    }

    private func section(
        _ title: String, symbol: String, identifier: String, isExpanded: Binding<Bool>,
        @ViewBuilder content: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            Button {
                isExpanded.wrappedValue.toggle()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: symbol).foregroundStyle(KromoraTheme.primaryAccent)
                    Text(title)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded.wrappedValue ? "Expanded" : "Collapsed")
            .accessibilityIdentifier(identifier)
            if isExpanded.wrappedValue {
                content().padding(.bottom, 12)
            }
        }
    }
}

/// Compact map preview pinned at the photo's embedded GPS position, with selectable monospaced
/// latitude/longitude beneath. It never requests the user's location or reverse-geocodes; the
/// pin and values render even when map imagery cannot load.
struct InfoLocationCard: View {
    let coordinate: GPSCoordinate

    private var position: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Map(
                initialPosition: .region(
                    MKCoordinateRegion(
                        center: position,
                        latitudinalMeters: 2_000, longitudinalMeters: 2_000)),
                interactionModes: []
            ) {
                Marker("", coordinate: position)
            }
            .mapControlVisibility(.hidden)
            .id(coordinate)
            .frame(height: 120)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .accessibilityLabel("Map of photo location")

            VStack(alignment: .leading, spacing: 2) {
                Text(coordinate.latitudeLabel)
                Text(coordinate.longitudeLabel)
            }
            .font(InspectorStyle.fieldValue.monospaced())
            .textSelection(.enabled)
        }
    }
}
