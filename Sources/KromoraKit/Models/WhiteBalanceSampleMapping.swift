import CoreGraphics

/// Maps a canvas touch into the displayed layout image's normalized coordinates. The preview's
/// virtual extent already carries the applied orientation, while `layoutExtent` locates the crop
/// inside that extent; navigation then supplies fit, resize, pan, and zoom placement.
enum WhiteBalanceSampleMapping {
    static func normalizedPoint(
        at viewportPoint: CGPoint,
        virtualExtent: CGRect,
        layoutExtent: CGRect,
        viewportSize: CGSize,
        navigation: CanvasNavigation
    ) -> CGPoint? {
        guard virtualExtent.width > 0, virtualExtent.height > 0,
            layoutExtent.width > 0, layoutExtent.height > 0,
            viewportSize.width > 0, viewportSize.height > 0
        else { return nil }

        let transform = navigation.transform(
            imageExtent: virtualExtent, viewportSize: viewportSize)
        guard transform.scale > 0 else { return nil }
        let imagePointX = (viewportPoint.x - transform.origin.x) / transform.scale
            - (layoutExtent.minX - virtualExtent.minX)
        let imagePointY = (viewportPoint.y - transform.origin.y) / transform.scale
            - (virtualExtent.maxY - layoutExtent.maxY)
        let point = CGPoint(
            x: imagePointX / layoutExtent.width,
            y: imagePointY / layoutExtent.height
        )
        guard point.x >= 0, point.x <= 1, point.y >= 0, point.y <= 1 else { return nil }
        return point
    }
}
