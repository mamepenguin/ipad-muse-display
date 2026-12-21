import UIKit

/// Theme colors for daytime ambient mode and low-glare amber night mode.
struct MusePalette {
    let backgroundTop: UIColor
    let backgroundGlow: UIColor
    let primaryText: UIColor
    let secondaryText: UIColor
    let controlFill: UIColor
    let controlBorder: UIColor
    let controlIcon: UIColor
    let cardFill: UIColor
    let cardBorder: UIColor
    let footerBar: UIColor
    let avatarBorder: UIColor
    let avatarNightTintAlpha: CGFloat

    static let standard = MusePalette(
        backgroundTop: UIColor(red: 0.016, green: 0.024, blue: 0.038, alpha: 1.0),
        backgroundGlow: UIColor(red: 0.055, green: 0.095, blue: 0.155, alpha: 1.0),
        primaryText: UIColor(red: 0.955, green: 0.968, blue: 0.988, alpha: 1.0),
        secondaryText: UIColor(red: 0.541, green: 0.608, blue: 0.706, alpha: 1.0),
        controlFill: UIColor(white: 1.0, alpha: 0.07),
        controlBorder: UIColor(white: 1.0, alpha: 0.11),
        controlIcon: UIColor(red: 0.74, green: 0.80, blue: 0.88, alpha: 1.0),
        cardFill: UIColor(white: 1.0, alpha: 0.055),
        cardBorder: UIColor(white: 1.0, alpha: 0.11),
        footerBar: UIColor(white: 1.0, alpha: 0.14),
        avatarBorder: UIColor(white: 1.0, alpha: 0.14),
        avatarNightTintAlpha: 0.0
    )

    static let night = MusePalette(
        backgroundTop: UIColor(red: 0.028, green: 0.012, blue: 0.012, alpha: 1.0),
        backgroundGlow: UIColor(red: 0.090, green: 0.030, blue: 0.024, alpha: 1.0),
        primaryText: UIColor(red: 0.73, green: 0.31, blue: 0.21, alpha: 1.0),
        secondaryText: UIColor(red: 0.51, green: 0.21, blue: 0.15, alpha: 1.0),
        controlFill: UIColor(red: 0.51, green: 0.21, blue: 0.15, alpha: 0.18),
        controlBorder: UIColor(red: 0.73, green: 0.31, blue: 0.21, alpha: 0.26),
        controlIcon: UIColor(red: 0.73, green: 0.31, blue: 0.21, alpha: 1.0),
        cardFill: UIColor(red: 0.28, green: 0.10, blue: 0.08, alpha: 0.28),
        cardBorder: UIColor(red: 0.62, green: 0.24, blue: 0.17, alpha: 0.32),
        footerBar: UIColor(red: 0.73, green: 0.31, blue: 0.21, alpha: 0.24),
        avatarBorder: UIColor(red: 0.38, green: 0.15, blue: 0.11, alpha: 0.85),
        avatarNightTintAlpha: 0.58
    )
}

/// Crisp Core Graphics template icons (SF Symbols are unavailable on iOS 12).
enum MuseIcons {
    enum Kind {
        case mic
        case micOff
        case moon
        case sun
        case gear
        case stop
        case pause
    }

    static func image(_ kind: Kind, size: CGFloat = 20) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        let img = renderer.image { ctx in
            let cg = ctx.cgContext
            let s = size / 24.0
            cg.scaleBy(x: s, y: s)
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            cg.setLineWidth(1.9)
            UIColor.white.setStroke()
            UIColor.white.setFill()

            switch kind {
            case .mic:
                let body = UIBezierPath(roundedRect: CGRect(x: 9, y: 3, width: 6, height: 11), cornerRadius: 3)
                body.lineWidth = 1.9
                body.stroke()
                let arc = UIBezierPath()
                arc.addArc(withCenter: CGPoint(x: 12, y: 11), radius: 6.8, startAngle: 0, endAngle: .pi, clockwise: true)
                arc.lineWidth = 1.9
                arc.stroke()
                let stem = UIBezierPath()
                stem.move(to: CGPoint(x: 12, y: 18))
                stem.addLine(to: CGPoint(x: 12, y: 21))
                stem.lineWidth = 1.9
                stem.stroke()

            case .micOff:
                let body = UIBezierPath(roundedRect: CGRect(x: 9, y: 3, width: 6, height: 11), cornerRadius: 3)
                body.lineWidth = 1.9
                body.stroke()
                let arc = UIBezierPath()
                arc.addArc(withCenter: CGPoint(x: 12, y: 11), radius: 6.8, startAngle: 0, endAngle: .pi, clockwise: true)
                arc.lineWidth = 1.9
                arc.stroke()
                let stem = UIBezierPath()
                stem.move(to: CGPoint(x: 12, y: 18))
                stem.addLine(to: CGPoint(x: 12, y: 21))
                stem.lineWidth = 1.9
                stem.stroke()
                let slash = UIBezierPath()
                slash.move(to: CGPoint(x: 4, y: 4))
                slash.addLine(to: CGPoint(x: 20, y: 20))
                slash.lineWidth = 2.0
                slash.stroke()

            case .moon:
                let path = UIBezierPath()
                path.move(to: CGPoint(x: 19.6, y: 14.3))
                path.addArc(withCenter: CGPoint(x: 12, y: 12), radius: 7.9, startAngle: 0.29, endAngle: -.pi * 0.52, clockwise: true)
                path.addArc(withCenter: CGPoint(x: 15.2, y: 8.8), radius: 5.9, startAngle: -.pi * 0.72, endAngle: 0.42, clockwise: false)
                path.close()
                path.lineWidth = 1.9
                path.stroke()

            case .sun:
                let center = CGPoint(x: 12, y: 12)
                let core = UIBezierPath(ovalIn: CGRect(x: 8.2, y: 8.2, width: 7.6, height: 7.6))
                core.lineWidth = 1.9
                core.stroke()
                for i in 0..<8 {
                    let angle = CGFloat(i) * (.pi / 4.0)
                    let p1 = CGPoint(x: center.x + cos(angle) * 6.9, y: center.y + sin(angle) * 6.9)
                    let p2 = CGPoint(x: center.x + cos(angle) * 9.5, y: center.y + sin(angle) * 9.5)
                    let ray = UIBezierPath()
                    ray.move(to: p1)
                    ray.addLine(to: p2)
                    ray.lineWidth = 1.9
                    ray.lineCapStyle = .round
                    ray.stroke()
                }

            case .gear:
                let center = CGPoint(x: 12, y: 12)
                let gear = UIBezierPath()
                let teeth = 8
                let outerR: CGFloat = 9.4
                let innerR: CGFloat = 6.9
                for i in 0..<(teeth * 2) {
                    let angle = CGFloat(i) * (.pi / CGFloat(teeth))
                    let r = (i % 2 == 0) ? outerR : innerR
                    let spread: CGFloat = (i % 2 == 0) ? 0.14 : 0.18
                    let a1 = angle - spread
                    let a2 = angle + spread
                    let pt1 = CGPoint(x: center.x + cos(a1) * r, y: center.y + sin(a1) * r)
                    let pt2 = CGPoint(x: center.x + cos(a2) * r, y: center.y + sin(a2) * r)
                    if i == 0 {
                        gear.move(to: pt1)
                    } else {
                        gear.addLine(to: pt1)
                    }
                    gear.addLine(to: pt2)
                }
                gear.close()
                gear.lineWidth = 1.75
                gear.lineJoinStyle = .round
                gear.stroke()
                let hole = UIBezierPath(ovalIn: CGRect(x: 9.0, y: 9.0, width: 6.0, height: 6.0))
                hole.lineWidth = 1.75
                hole.stroke()

            case .stop:
                let rect = UIBezierPath(roundedRect: CGRect(x: 6.2, y: 6.2, width: 11.6, height: 11.6), cornerRadius: 2.8)
                rect.fill()

            case .pause:
                let left = UIBezierPath(roundedRect: CGRect(x: 7.2, y: 5.5, width: 3.0, height: 13.0), cornerRadius: 1.4)
                let right = UIBezierPath(roundedRect: CGRect(x: 13.8, y: 5.5, width: 3.0, height: 13.0), cornerRadius: 1.4)
                left.fill()
                right.fill()
            }
        }
        return img.withRenderingMode(.alwaysTemplate)
    }
}

/// Button with immediate touch-down scale feedback and critically-damped release.
final class PressScaleButton: UIButton {
    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            if isHighlighted {
                UIView.animate(withDuration: 0.08, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
                    self.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
                    self.alpha = 0.80
                }
            } else {
                UIView.animate(
                    withDuration: 0.28,
                    delay: 0,
                    usingSpringWithDamping: 0.88,
                    initialSpringVelocity: 0.4,
                    options: [.beginFromCurrentState, .allowUserInteraction]
                ) {
                    self.transform = .identity
                    self.alpha = self.isEnabled ? 1.0 : 0.45
                }
            }
        }
    }

    override var isEnabled: Bool {
        didSet {
            alpha = isEnabled ? 1.0 : 0.45
        }
    }
}

/// Lightweight 4-bar animated speaking indicator using composite-only scaleY transforms.
final class VoiceWaveView: UIView {
    private var bars: [CALayer] = []
    private var animating = false
    private var barColor: UIColor = UIColor(red: 0.25, green: 0.90, blue: 0.55, alpha: 1.0)

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        isUserInteractionEnabled = false
        for _ in 0..<4 {
            let bar = CALayer()
            bar.backgroundColor = barColor.cgColor
            bar.cornerRadius = 1.5
            bar.anchorPoint = CGPoint(x: 0.5, y: 1.0)
            layer.addSublayer(bar)
            bars.append(bar)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let barW: CGFloat = 3.0
        let gap: CGFloat = 3.0
        let heights: [CGFloat] = [10, 15, 9, 13]
        for (i, bar) in bars.enumerated() {
            let h = min(bounds.height, heights[i])
            bar.bounds = CGRect(x: 0, y: 0, width: barW, height: h)
            bar.position = CGPoint(x: CGFloat(i) * (barW + gap) + barW / 2, y: bounds.height)
        }
    }

    func setColor(_ color: UIColor) {
        barColor = color
        for bar in bars {
            bar.backgroundColor = color.cgColor
        }
    }

    func setAnimating(_ active: Bool) {
        guard animating != active else { return }
        animating = active
        isHidden = !active
        let delays: [CFTimeInterval] = [0.0, 0.16, 0.32, 0.10]
        for (i, bar) in bars.enumerated() {
            bar.removeAnimation(forKey: "wave")
            if active {
                let anim = CABasicAnimation(keyPath: "transform.scale.y")
                anim.fromValue = 0.35
                anim.toValue = 1.0
                anim.duration = 0.48
                anim.autoreverses = true
                anim.repeatCount = .infinity
                anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                anim.beginTime = CACurrentMediaTime() + delays[i]
                bar.add(anim, forKey: "wave")
            }
        }
    }
}
