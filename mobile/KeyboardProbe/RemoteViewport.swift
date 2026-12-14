import CoreGraphics

/// The same transform renders desktop pixels and maps a tap back to those pixels.
struct RemoteViewport {
    let imageRect: CGRect
    let scale: CGFloat

    init?(desktopSize: CGSize, viewport: CGRect, focus: CGRect?, keyboard: CGRect,
          zoom: CGFloat = 1, pan: CGPoint = .zero, caret: CGRect? = nil) {
        guard desktopSize.width > 0, desktopSize.height > 0, !viewport.isEmpty else { return nil }
        let scale = min(viewport.width / desktopSize.width, viewport.height / desktopSize.height) * zoom
        let size = CGSize(width: desktopSize.width * scale, height: desktopSize.height * scale)
        let xTravel = max(0, (size.width - viewport.width) / 2)
        let yTravel = max(0, (size.height - viewport.height) / 2)
        let image = CGRect(
            x: viewport.midX - size.width / 2 + min(xTravel, max(-xTravel, pan.x)),
            y: viewport.midY - size.height / 2 + min(yTravel, max(-yTravel, pan.y)),
            width: size.width,
            height: size.height
        )
        self.scale = scale
        let occlusion = keyboard.intersection(viewport)
        guard !occlusion.isEmpty else {
            imageRect = image
            return
        }
        let targets = [focus, caret].compactMap { $0 }
        let delta = targets.lazy.compactMap { rect in
            Self.translation(for: Self.viewRect(for: rect, scale: scale, imageOrigin: image.origin),
                             avoiding: occlusion, in: viewport)
        }.first ?? .zero
        imageRect = image.offsetBy(dx: delta.width, dy: delta.height)
    }

    func viewRect(for remoteRect: CGRect) -> CGRect {
        Self.viewRect(for: remoteRect, scale: scale, imageOrigin: imageRect.origin)
    }

    func remotePoint(at viewPoint: CGPoint, clamp: Bool = false) -> CGPoint? {
        guard clamp || imageRect.contains(viewPoint) else { return nil }
        let x = (viewPoint.x - imageRect.minX) / scale
        let y = (viewPoint.y - imageRect.minY) / scale
        return CGPoint(x: max(0, min(imageRect.width / scale - 1, x)),
                       y: max(0, min(imageRect.height / scale - 1, y)))
    }

    private static func viewRect(for remoteRect: CGRect, scale: CGFloat, imageOrigin: CGPoint) -> CGRect {
        remoteRect.applying(CGAffineTransform(scaleX: scale, y: scale))
            .offsetBy(dx: imageOrigin.x, dy: imageOrigin.y)
    }

    private static func translation(for target: CGRect, avoiding keyboard: CGRect, in viewport: CGRect) -> CGSize? {
        let occlusion = keyboard.insetBy(dx: -12, dy: -12).intersection(viewport)
        if viewport.contains(target), target.intersection(occlusion).isEmpty { return .zero }

        // Each strip is a place the target can fit without crossing the keyboard.
        let regions = [
            CGRect(x: viewport.minX, y: viewport.minY, width: viewport.width, height: occlusion.minY - viewport.minY),
            CGRect(x: viewport.minX, y: occlusion.maxY, width: viewport.width, height: viewport.maxY - occlusion.maxY),
            CGRect(x: viewport.minX, y: viewport.minY, width: occlusion.minX - viewport.minX, height: viewport.height),
            CGRect(x: occlusion.maxX, y: viewport.minY, width: viewport.maxX - occlusion.maxX, height: viewport.height),
        ]
        return regions.compactMap { region -> CGSize? in
            guard target.width <= region.width, target.height <= region.height else { return nil }
            let dx = max(region.minX - target.minX, min(0, region.maxX - target.maxX))
            let dy = max(region.minY - target.minY, min(0, region.maxY - target.maxY))
            return CGSize(width: dx, height: dy)
        }.min { lhs, rhs in
            abs(lhs.width) + abs(lhs.height) < abs(rhs.width) + abs(rhs.height)
        }
    }
}
