import SwiftUI

/// The sampler loupe. It is the only reader of the pointer-rate point and image, so a pointer move
/// re-evaluates this view and not its containing editor surface.
struct WhiteBalanceLoupeOverlay: View {
    let state: WhiteBalanceSamplerState
    let viewportSize: CGSize

    var body: some View {
        if state.isSampling, let point = state.samplerPoint, let image = state.loupeImage {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.none)
                .frame(width: 132, height: 132)
                .clipShape(Circle())
                .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                .overlay {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .regular))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.8), radius: 2)
                }
                .shadow(radius: 5)
                .allowsHitTesting(false)
                .position(
                    x: min(max(point.x + 78, 72), max(72, viewportSize.width - 72)),
                    y: min(max(point.y - 78, 72), max(72, viewportSize.height - 72))
                )
                .accessibilityLabel("White balance sampling loupe")
        }
    }
}
