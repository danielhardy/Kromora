import SwiftUI

/// Explicit exit from white-balance sampling. It is its own view so that the pointer-rate sample
/// point invalidates these two buttons and not the whole editor.
struct WhiteBalanceSampleBar: View {
    let viewModel: AppViewModel

    var body: some View {
        HStack {
            Button("Cancel", systemImage: "xmark") { viewModel.cancelWhiteBalanceSampling() }
                .frame(minHeight: 44)
                .accessibilityIdentifier("white-balance-sample-cancel")
                .accessibilityHint("Keep the current white balance")
            Spacer()
            Button("Done", systemImage: "checkmark") { viewModel.commitWhiteBalanceSampling() }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.whiteBalance.samplerPoint == nil)
                .accessibilityIdentifier("white-balance-sample-done")
                .accessibilityHint("Apply the sampled white balance as one edit")
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("White balance sample controls")
    }
}
