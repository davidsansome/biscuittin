import UIKit

/// The Crop tab's picture (§13.5): the whole photo, with the part being kept in a frame.
///
/// The frame always comes to rest centred and as large as fits; the photo moves behind it.
final class CropView: UIView {
    /// Fires while the user drags or pinches.
    var onCropChange: ((CropArea) -> Void)?
    var lockedRatio: () -> Double? = { nil }

    private let photo = UIImageView()
    private let dimming = (0..<4).map { _ in UIView() }
    private let frameView = CropFrameView()

    private var sourceSize = CGSize(width: 1, height: 1)
    private var recipe = EditRecipe()
    /// The frame on screen, and how many points one photo pixel covers. They differ from their
    /// resting values only while a handle is being dragged.
    private var box = CGRect.zero
    private var scale: CGFloat = 1

    private var gestureStart: (crop: CropArea, box: CGRect, handle: CropHandle?)?
    private let pan = UIPanGestureRecognizer()
    private let pinch = UIPinchGestureRecognizer()
    private var laidOutSize = CGSize.zero

    /// Room for the corner handles and a glimpse of what is being cut off.
    private static let margin: CGFloat = 28
    private static let smallestFrame: CGFloat = 56
    private static let smallestSide: CGFloat = 32

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        photo.contentMode = .scaleToFill
        addSubview(photo)
        for view in dimming {
            view.backgroundColor = UIColor.black.withAlphaComponent(0.65)
            view.isUserInteractionEnabled = false
            addSubview(view)
        }
        frameView.isUserInteractionEnabled = false
        addSubview(frameView)

        pan.addTarget(self, action: #selector(handlePan))
        pan.maximumNumberOfTouches = 2
        pan.delegate = self
        addGestureRecognizer(pan)
        pinch.addTarget(self, action: #selector(handlePinch))
        pinch.delegate = self
        addGestureRecognizer(pinch)

        isAccessibilityElement = true
        accessibilityTraits = .image
        accessibilityLabel = "Crop"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - Content

    func setImage(_ image: UIImage?) { photo.image = image }

    func show(_ recipe: EditRecipe, sourceSize: CGSize, animated: Bool) {
        self.recipe = recipe
        self.sourceSize = sourceSize
        settle(animated: animated)
    }

    func setGridVisible(_ visible: Bool) { frameView.setGridVisible(visible) }

    override var accessibilityValue: String? {
        get {
            let size = recipe.outputSize(for: sourceSize)
            return "\(Int(size.width)) by \(Int(size.height)) pixels"
        }
        set {}
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOutSize else { return }
        laidOutSize = bounds.size
        settle(animated: false)
    }

    private var turnedSize: CGSize { recipe.turnedSize(of: sourceSize) }

    private func cropSize(_ crop: CropArea) -> CGSize {
        CGSize(width: crop.width * turnedSize.width, height: crop.height * turnedSize.height)
    }

    /// Brings the frame to rest. UIKit animates everything from where it is now.
    private func settle(animated: Bool) {
        let area = bounds.insetBy(dx: Self.margin, dy: Self.margin)
        let size = cropSize(recipe.crop)
        guard area.width > 0, area.height > 0, size.width > 0, size.height > 0 else { return }
        let change = {
            self.scale = min(area.width / size.width, area.height / size.height)
            self.box = CGRect(x: area.midX - size.width * self.scale / 2,
                              y: area.midY - size.height * self.scale / 2,
                              width: size.width * self.scale, height: size.height * self.scale)
            self.place()
        }
        guard animated, window != nil else { return change() }
        // Turn and zoom about the frame's centre, whatever it was before.
        reanchorPhoto()
        UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction], animations: change)
    }

    /// The photo pixel at the centre of the crop.
    private var centerPixel: CGPoint {
        let geometry = recipe.geometry(for: sourceSize)
        return CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
            .applying(geometry.transform.inverted())
    }

    private var linearTransform: CGAffineTransform {
        let t = recipe.geometry(for: sourceSize).transform
        return CGAffineTransform(a: t.a, b: t.b, c: t.c, d: t.d, tx: 0, ty: 0)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
    }

    /// Moves the photo's anchor to the crop's centre without moving the photo.
    private func reanchorPhoto() {
        let anchor = CGPoint(x: centerPixel.x / sourceSize.width, y: centerPixel.y / sourceSize.height)
        let old = photo.layer.anchorPoint
        let offset = CGPoint(x: (anchor.x - old.x) * photo.bounds.width, y: (anchor.y - old.y) * photo.bounds.height)
            .applying(photo.transform)
        UIView.performWithoutAnimation {
            photo.layer.anchorPoint = anchor
            photo.center = CGPoint(x: photo.center.x + offset.x, y: photo.center.y + offset.y)
        }
    }

    private func place() {
        photo.layer.anchorPoint = CGPoint(x: centerPixel.x / sourceSize.width, y: centerPixel.y / sourceSize.height)
        photo.bounds = CGRect(origin: .zero, size: sourceSize)
        photo.center = CGPoint(x: box.midX, y: box.midY)
        photo.transform = linearTransform
        placeFrame()
    }

    private func placeFrame() {
        frameView.frame = box
        frameView.layoutIfNeeded()
        let far: CGFloat = 4000
        dimming[0].frame = CGRect(x: -far, y: -far, width: 2 * far + bounds.width, height: far + box.minY)
        dimming[1].frame = CGRect(x: -far, y: box.maxY, width: 2 * far + bounds.width, height: far)
        dimming[2].frame = CGRect(x: -far, y: box.minY, width: far + box.minX, height: box.height)
        dimming[3].frame = CGRect(x: box.maxX, y: box.minY, width: far, height: box.height)
    }

    // MARK: - Gestures

    private func handle(at point: CGPoint) -> CropHandle? {
        let reach: CGFloat = 26
        guard box.insetBy(dx: -reach, dy: -reach).contains(point) else { return nil }
        // Never more than a third of the frame, so that a small one can still be dragged about.
        let inner = CGSize(width: min(reach, box.width / 3), height: min(reach, box.height / 3))
        let x = point.x < box.minX + inner.width ? -1 : point.x > box.maxX - inner.width ? 1 : 0
        let y = point.y < box.minY + inner.height ? -1 : point.y > box.maxY - inner.height ? 1 : 0
        return x == 0 && y == 0 ? nil : CropHandle(x: x, y: y)
    }

    private func begin(handle: CropHandle?) {
        gestureStart = (recipe.crop, box, handle)
        setGridVisible(true)
    }

    private func finish() {
        guard let start = gestureStart else { return }
        gestureStart = nil
        setGridVisible(false)
        if start.handle != nil { settle(animated: true) }
    }

    @objc private func handlePan() {
        let movement = pan.translation(in: self)
        switch pan.state {
        case .began:
            guard gestureStart == nil else { return }
            let location = pan.location(in: self)
            begin(handle: handle(at: CGPoint(x: location.x - movement.x, y: location.y - movement.y)))
        case .changed:
            guard let start = gestureStart else { return }
            if let handle = start.handle { drag(handle, by: movement, from: start.box) } else { movePhoto() }
        case .ended, .cancelled, .failed:
            if pinch.state != .changed { finish() }
        default:
            break
        }
    }

    @objc private func handlePinch() {
        switch pinch.state {
        case .began:
            if gestureStart == nil { begin(handle: nil) }
        case .changed:
            if gestureStart?.handle == nil { movePhoto() }
        case .ended, .cancelled, .failed:
            if pan.state != .changed {
                finish()
            } else if gestureStart?.handle == nil {
                // One finger is still down: go on from here, at the new zoom.
                gestureStart = (recipe.crop, box, nil)
                pan.setTranslation(.zero, in: self)
            }
        default:
            break
        }
    }

    /// Dragging and pinching the photo, with the frame staying where it is.
    private func movePhoto() {
        guard let start = gestureStart else { return }
        let turned = turnedSize
        let pinching = pinch.state == .changed || pinch.state == .began
        let startSize = CGSize(width: start.crop.width * turned.width, height: start.crop.height * turned.height)
        let startScale = start.box.width / startSize.width
        // Zooming in keeps less of the photo.
        let least = min(1, Self.smallestSide / min(startSize.width, startSize.height))
        let factor = max(least, 1 / (pinching ? pinch.scale : 1))

        var target = start.crop
        target.width *= factor
        target.height *= factor
        let moved = photoOffset(for: pan.state == .changed || pan.state == .began ? pan.translation(in: self) : .zero,
                                scale: startScale / factor)
        target.centerX -= moved.x / turned.width
        target.centerY -= moved.y / turned.height
        recipe.crop = target.constrained(angle: recipe.straighten, in: turned)
        settle(animated: false)
        onCropChange?(recipe.crop)
    }

    /// Moving an edge or corner, with the photo staying where it is.
    private func drag(_ handle: CropHandle, by movement: CGPoint, from start: CGRect) {
        let turned = turnedSize
        let ratio = lockedRatio()
        let smallest = max(Self.smallestFrame, Self.smallestSide * scale)
        var width = max(smallest, start.width + CGFloat(handle.x) * movement.x)
        var height = max(smallest, start.height + CGFloat(handle.y) * movement.y)
        if let ratio {
            if handle.y == 0 { height = width / ratio }
            else if handle.x == 0 { width = height * ratio }
            else {
                width = (width + height * ratio) / 2
                height = width / ratio
            }
        }
        let shift = photoOffset(for: CGPoint(x: CGFloat(handle.x) * (width - start.width) / 2,
                                             y: CGFloat(handle.y) * (height - start.height) / 2), scale: scale)
        guard let from = gestureStart?.crop else { return }
        let target = CropArea(centerX: from.centerX + shift.x / turned.width,
                              centerY: from.centerY + shift.y / turned.height,
                              width: width / scale / turned.width, height: height / scale / turned.height)
        let crop = from.limited(towards: target, keepingShape: ratio != nil, angle: recipe.straighten, in: turned)

        // Back to the screen, relative to where the frame was when the drag began.
        let radians = recipe.straighten * .pi / 180
        let dx = (crop.centerX - from.centerX) * turned.width * scale
        let dy = (crop.centerY - from.centerY) * turned.height * scale
        let center = CGPoint(x: start.midX + dx * cos(radians) - dy * sin(radians),
                             y: start.midY + dx * sin(radians) + dy * cos(radians))
        let size = CGSize(width: crop.width * turned.width * scale, height: crop.height * turned.height * scale)
        box = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                     width: size.width, height: size.height)
        recipe.crop = crop
        placeFrame()
        onCropChange?(crop)
    }

    /// Converts a distance on screen to one in the turned but not straightened photo.
    private func photoOffset(for movement: CGPoint, scale: CGFloat) -> CGPoint {
        let radians = -recipe.straighten * .pi / 180
        return CGPoint(x: (movement.x * cos(radians) - movement.y * sin(radians)) / scale,
                       y: (movement.x * sin(radians) + movement.y * cos(radians)) / scale)
    }
}

extension CropView: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (gestureRecognizer === pan && other === pinch) || (gestureRecognizer === pinch && other === pan)
    }
}

/// An edge or corner of the crop frame: −1, 0 or 1 along each axis.
struct CropHandle {
    let x: Int
    let y: Int
}

/// The frame's outline, corner handles and grid.
private final class CropFrameView: UIView {
    private let outline = UIView()
    private let gridLines = (0..<4).map { _ in UIView() }
    private let handles = (0..<8).map { _ in UIView() }

    override init(frame: CGRect) {
        super.init(frame: frame)
        outline.layer.borderColor = UIColor.white.cgColor
        outline.layer.borderWidth = 1
        addSubview(outline)
        for line in gridLines {
            line.backgroundColor = UIColor.white.withAlphaComponent(0.5)
            line.alpha = 0
            addSubview(line)
        }
        for handle in handles {
            handle.backgroundColor = .white
            addSubview(handle)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setGridVisible(_ visible: Bool) {
        UIView.animate(withDuration: 0.2) { self.gridLines.forEach { $0.alpha = visible ? 1 : 0 } }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        outline.frame = bounds
        let line = 1 / max(1, traitCollection.displayScale)
        gridLines[0].frame = CGRect(x: bounds.width / 3, y: 0, width: line, height: bounds.height)
        gridLines[1].frame = CGRect(x: bounds.width * 2 / 3, y: 0, width: line, height: bounds.height)
        gridLines[2].frame = CGRect(x: 0, y: bounds.height / 3, width: bounds.width, height: line)
        gridLines[3].frame = CGRect(x: 0, y: bounds.height * 2 / 3, width: bounds.width, height: line)

        // Two bars for each corner, sitting just outside the outline.
        let thickness: CGFloat = 3
        let length = min(22, bounds.width / 3, bounds.height / 3)
        for (index, corner) in [(0, 0), (1, 0), (0, 1), (1, 1)].enumerated() {
            let isRight = corner.0 == 1, isBottom = corner.1 == 1
            let x = isRight ? bounds.width : -thickness, y = isBottom ? bounds.height : -thickness
            handles[index * 2].frame = CGRect(x: isRight ? bounds.width + thickness - length : -thickness,
                                              y: y, width: length, height: thickness)
            handles[index * 2 + 1].frame = CGRect(x: x,
                                                  y: isBottom ? bounds.height + thickness - length : -thickness,
                                                  width: thickness, height: length)
        }
    }
}
