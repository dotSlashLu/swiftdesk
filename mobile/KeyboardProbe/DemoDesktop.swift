import UIKit

enum DemoField: String, CaseIterable {
    case title
    case notes

    var label: String { rawValue.capitalized }

    var rect: CGRect {
        switch self {
        case .title: CGRect(x: 236, y: 218, width: 728, height: 60)
        case .notes: CGRect(x: 236, y: 644, width: 728, height: 60)
        }
    }

    var next: DemoField { self == .title ? .notes : .title }
}

enum DemoDesktop {
    static let size = CGSize(width: 1200, height: 800)

    static func render(values: [DemoField: String], focus: DemoField?) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let background = UIColor(red: 0.81, green: 0.87, blue: 0.94, alpha: 1)
            context.cgContext.setFillColor(background.cgColor)
            context.cgContext.fill(CGRect(origin: .zero, size: size))

            UIColor.white.setFill()
            UIBezierPath(roundedRect: CGRect(x: 196, y: 112, width: 808, height: 638), cornerRadius: 22).fill()
            draw("Project notes", in: CGRect(x: 236, y: 140, width: 728, height: 40), font: .systemFont(ofSize: 32, weight: .semibold))

            for field in DemoField.allCases {
                let rect = field.rect
                let outline = UIBezierPath(roundedRect: rect, cornerRadius: 10)
                (field == focus ? UIColor.systemBlue : UIColor(red: 0.72, green: 0.77, blue: 0.83, alpha: 1)).setStroke()
                outline.lineWidth = field == focus ? 3 : 1
                outline.stroke()
                draw(field.label, in: CGRect(x: rect.minX, y: rect.minY - 30, width: rect.width, height: 26), font: .systemFont(ofSize: 19, weight: .medium))
                let text = values[field] ?? ""
                let textRect = rect.insetBy(dx: 16, dy: 14)
                context.cgContext.saveGState()
                context.cgContext.clip(to: textRect)
                draw(text, in: textRect, font: .systemFont(ofSize: 23))
                context.cgContext.restoreGState()
            }
        }
    }

    private static func draw(_ text: String, in rect: CGRect, font: UIFont) {
        (text as NSString).draw(in: rect, withAttributes: [.font: font, .foregroundColor: UIColor.black])
    }
}
