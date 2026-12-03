import SwiftUI
import UIKit

/// Shows the view an engine draws the video into.
struct PlayerSurface: UIViewRepresentable {
    let view: PlayerSurfaceView

    func makeUIView(context: Context) -> PlayerSurfaceView {
        // Transparent: the SwiftUI layer behind already paints black, and the ambient light
        // has to show through the letterbox area around the picture.
        view.makeTransparent()
        return view
    }

    func updateUIView(_ uiView: PlayerSurfaceView, context: Context) {}
}

/// Passes all touches through to SwiftUI so gesture modifiers on the ZStack work correctly.
final class PlayerSurfaceView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

    /// Clears the background of this view and the player views inside it. KSMEPlayer draws
    /// into a CAMetalLayer, which is opaque by default and turns its clear colour into black.
    func makeTransparent() {
        func clear(_ view: UIView) {
            view.backgroundColor = .clear
            view.isOpaque = false
            clearLayers(view.layer)
            view.subviews.forEach(clear)
        }
        func clearLayers(_ layer: CALayer) {
            layer.isOpaque = false
            layer.backgroundColor = nil
            layer.sublayers?.forEach(clearLayers)
        }
        clear(self)
    }

    /// Puts a player's own view in, over the whole surface.
    func show(_ player: UIView?) {
        subviews.forEach { $0.removeFromSuperview() }
        guard let player else { return }
        player.translatesAutoresizingMaskIntoConstraints = false
        addSubview(player)
        NSLayoutConstraint.activate([
            player.leadingAnchor.constraint(equalTo: leadingAnchor),
            player.trailingAnchor.constraint(equalTo: trailingAnchor),
            player.topAnchor.constraint(equalTo: topAnchor),
            player.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    override func didAddSubview(_ subview: UIView) {
        super.didAddSubview(subview)
        makeTransparent()
    }
}

/// The subtitle line inside the picture in picture window, which shows only the video's layer.
final class PipSubtitles {
    private var textLayer: CATextLayer?

    func add(to targetLayer: CALayer) {
        guard textLayer == nil else { return }
        let textLayer = CATextLayer()
        textLayer.isWrapped = true
        textLayer.alignmentMode = .center
        textLayer.contentsScale = UIScreen.main.scale
        textLayer.fontSize = 16
        textLayer.foregroundColor = UIColor.white.cgColor
        textLayer.shadowColor = UIColor.black.cgColor
        textLayer.shadowRadius = 3
        textLayer.shadowOpacity = 1.0
        textLayer.shadowOffset = CGSize(width: 0, height: 1)
        textLayer.truncationMode = .end
        textLayer.backgroundColor = UIColor.black.withAlphaComponent(0.55).cgColor
        textLayer.cornerRadius = 4
        textLayer.string = ""
        textLayer.isHidden = true

        let bounds = targetLayer.bounds
        let height: CGFloat = 60
        let hPad: CGFloat = 20
        textLayer.frame = CGRect(x: hPad, y: bounds.height - height - 12,
                                 width: bounds.width - hPad * 2, height: height)
        textLayer.zPosition = 9999

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        targetLayer.addSublayer(textLayer)
        CATransaction.commit()

        self.textLayer = textLayer
    }

    func remove() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer?.removeFromSuperlayer()
        CATransaction.commit()
        textLayer = nil
    }

    func update(_ text: String) {
        guard let layer = textLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if text.isEmpty {
            layer.isHidden = true
            layer.string = ""
        } else {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineBreakMode = .byWordWrapping
            let font = UIFont.systemFont(ofSize: 16, weight: .semibold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.white,
                .paragraphStyle: style,
            ]
            layer.string = NSAttributedString(string: text, attributes: attrs)
            layer.isHidden = false

            if let parent = layer.superlayer {
                let parentBounds = parent.bounds
                let hPad: CGFloat = 20
                let maxWidth = parentBounds.width - hPad * 2
                let textSize = (text as NSString).boundingRect(
                    with: CGSize(width: maxWidth - 16, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: attrs, context: nil).size
                let layerHeight = min(textSize.height + 12, 80)
                let layerWidth = min(textSize.width + 16, maxWidth)
                let x = (parentBounds.width - layerWidth) / 2
                layer.frame = CGRect(x: x, y: parentBounds.height - layerHeight - 12,
                                     width: layerWidth, height: layerHeight)
            }
        }

        CATransaction.commit()
    }
}
