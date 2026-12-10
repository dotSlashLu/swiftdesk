import CoreGraphics

/// The same transform renders desktop pixels and maps a tap back to those pixels.
struct RemoteViewport {
    let imageRect: CGRect
    let scale: CGFloat

    init?(desktopSize: CGSize, viewport: CGRect, focus: CGRect?, keyboard: CGRect) {
        guard desktopSize.width > 0, desktopSize.height > 0, !viewport.isEmpty else { return nil }
        let scale = min(viewport.width / desktopSize.width, viewport.height / desktopSize.height)
        let size = CGSize(width: desktopSize.width * scale, height: desktopSize.height * scale)
        let image = CGRect(
            x: viewport.midX - size.width / 2,
            y: viewport.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
        self.scale = scale
        let occlusion = keyboard.intersection(viewport)
        if let focus, !occlusion.isEmpty {
            let target = Self.viewRect(for: focus, scale: scale, imageOrigin: image.origin)
            let delta = Self.translation(for: target, avoiding: occlusion, in: viewport)
            imageRect = image.offsetBy(dx: delta.width, dy: delta.height)
        } else {
            imageRect = image
        }
    }

    func viewRect(for remoteRect: CGRect) -> CGRect {
        Self.viewRect(for: remoteRect, scale: scale, imageOrigin: imageRect.origin)
    }

    func remotePoint(at viewPoint: CGPoint) -> CGPoint? {
        guard imageRect.contains(viewPoint) else { return nil }
        return CGPoint(x: (viewPoint.x - imageRect.minX) / scale, y: (viewPoint.y - imageRect.minY) / scale)
    }

    private static func viewRect(for remoteRect: CGRect, scale: CGFloat, imageOrigin: CGPoint) -> CGRect {
        remoteRect.applying(CGAffineTransform(scaleX: scale, y: scale))
            .offsetBy(dx: imageOrigin.x, dy: imageOrigin.y)
    }

    private static func translation(for target: CGRect, avoiding keyboard: CGRect, in viewport: CGRect) -> CGSize {
        let occlusion = keyboard.insetBy(dx: -12, dy: -12).intersection(viewport)
        guard !target.intersection(occlusion).isEmpty else { return .zero }

        // A docked keyboard spans the viewport. A floating one leaves other directions open.
        let candidates = [
            CGSize(width: 0, height: occlusion.minY - target.maxY),
            CGSize(width: 0, height: occlusion.maxY - target.minY),
            CGSize(width: occlusion.minX - target.maxX, height: 0),
            CGSize(width: occlusion.maxX - target.minX, height: 0),
        ]
        return candidates.filter { delta in
            viewport.contains(target.offsetBy(dx: delta.width, dy: delta.height))
        }.min { lhs, rhs in
            abs(lhs.width) + abs(lhs.height) < abs(rhs.width) + abs(rhs.height)
        } ?? .zero
    }
}
