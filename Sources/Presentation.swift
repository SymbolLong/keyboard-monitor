import AppKit
import QuartzCore

enum Corner: Int, Codable, CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight
    var left:Bool { self == .topLeft || self == .bottomLeft }
    var top:Bool { self == .topLeft || self == .topRight }
    var title:String { ["左上角","右上角","左下角","右下角"][rawValue] }
}

enum ClickEffect:Int, Codable, CaseIterable {
    case ripple, focus, burst, target

    var title:String { ["涟漪","聚焦","星芒","准星"][rawValue] }
    var hint:String { ["双环向外扩散","四角向点击处收拢","光芒从中心迸发","十字准星锁定点击处"][rawValue] }

    // Both the picker and the live indicator use the same centered geometry.
    func path(inner:Bool) -> CGPath {
        let p = CGMutablePath()
        func ring(_ radius:CGFloat) {
            p.addEllipse(in:CGRect(x:-radius,y:-radius,width:2*radius,height:2*radius))
        }
        if inner {
            ring(self == .ripple ? 22 : self == .target ? 27 : 11)
        } else {
            switch self {
            case .ripple: ring(40)
            case .focus:
                for x:CGFloat in [-1,1] {
                    for y:CGFloat in [-1,1] {
                        p.move(to:CGPoint(x:x*12,y:y*30))
                        p.addLine(to:CGPoint(x:x*30,y:y*30))
                        p.addLine(to:CGPoint(x:x*30,y:y*12))
                    }
                }
            case .burst, .target:
                let count = self == .burst ? 12 : 4
                for i in 0..<count {
                    let angle = 2 * CGFloat.pi * CGFloat(i) / CGFloat(count)
                    let start:CGFloat = self == .target ? 12 : 22
                    let end:CGFloat = self == .burst && i%2 == 1 ? 33 : 44
                    p.move(to:CGPoint(x:cos(angle)*start,y:sin(angle)*start))
                    p.addLine(to:CGPoint(x:cos(angle)*end,y:sin(angle)*end))
                }
            }
        }
        return p
    }

    func indicator(in bounds:CGRect) -> CALayer {
        let root = CALayer()
        root.frame = bounds
        root.shadowOpacity = 0.55
        root.shadowRadius = 2
        root.shadowOffset = .zero
        for inner in [false,true] {
            let group = CALayer()
            group.position = CGPoint(x:bounds.midX,y:bounds.midY)
            let outline = path(inner:inner)
            for edge in [true,false] {
                let stroke = CAShapeLayer()
                stroke.path = outline
                stroke.fillColor = nil
                stroke.strokeColor = (edge ? NSColor.white.withAlphaComponent(0.9) : NSColor.controlAccentColor).cgColor
                stroke.lineWidth = (inner ? 3 : 4) + (edge ? 2 : 0)
                stroke.lineCap = .round
                stroke.lineJoin = .round
                group.addSublayer(stroke)
            }
            root.addSublayer(group)
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { continue }
            let scale = CAKeyframeAnimation(keyPath:"transform.scale")
            switch self {
            case .ripple: scale.values = inner ? [0.36,0.72,1.38] : [0.32,0.86,1.12]
            case .focus: scale.values = inner ? [0.6,1.2,1] : [1.42,0.62,0.74]
            case .burst: scale.values = inner ? [0.7,1.55,1] : [0.38,0.92,1.1]
            case .target: scale.values = inner ? [1.45,0.86,1] : [1.1,0.7,0.8]
            }
            scale.keyTimes = [0,0.42,1]
            scale.duration = self == .ripple ? 0.55 : 0.32
            scale.calculationMode = .cubic
            scale.fillMode = .forwards
            scale.isRemovedOnCompletion = false
            group.add(scale,forKey:"scale")
        }
        return root
    }
}

extension ClickEffect {
    var icon:NSImage {
        let image = NSImage(size:NSSize(width:14,height:14),flipped:false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.translateBy(x:rect.midX,y:rect.midY)
            ctx.scaleBy(x:0.14,y:0.14)
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setLineWidth(8)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.addPath(self.path(inner:false))
            ctx.addPath(self.path(inner:true))
            ctx.strokePath()
            return true
        }
        image.isTemplate = true
        return image
    }
}

struct Presentation: Codable {
    var keys = false, clicks = false, all = false
    var size = 1, delay = 1
    var excluded = [String]()
    // Older preferences have no corner. Ignore the previous free-form coordinates.
    var effect:ClickEffect?
    var clickStyle:ClickEffect { effect ?? .ripple }
    var corner:Corner?
    var placement:Corner { corner ?? .bottomRight }
    mutating func excludeApplications(_ urls:[URL]) {
        let ids = urls.compactMap { Bundle(url:$0)?.bundleIdentifier }
        excluded = Array(Set(excluded + ids)).sorted()
    }
    func allows(_ id:String?, secure:Bool) -> Bool {
        guard !secure, let id else { return false }
        return !excluded.contains(id)
    }
}

private final class Caption: NSView {
    var value = ""
    var size:CGFloat = 36
    var left = false
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect:NSRect) {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.windowBackgroundColor
        shadow.shadowBlurRadius = 4
        let attrs:[NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:size,weight:.semibold),
            .foregroundColor:NSColor.labelColor,.shadow:shadow]
        let text = value as NSString
        let extent = text.size(withAttributes:attrs)
        text.draw(at:NSPoint(x:left ? 10 : bounds.width-extent.width-10,y:(bounds.height-extent.height)/2),withAttributes:attrs)
    }
}

final class Overlay: NSPanel {
    private var timer:Timer?
    private var count = 0
    private var last = ""
    private static let typingLimit = 8
    private var appendUntil: Double = 0
    var visibleLabel:String { caption.value }
    private let caption = Caption()
    var onHide:(()->Void)?
    init(ring:Bool = false) {
        super.init(contentRect:NSRect(origin:.zero,size:ring ? NSSize(width:120,height:120) : NSSize(width:452,height:88)),
                   styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:true)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        level = .floating
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle]
        contentView = caption
        caption.wantsLayer = true
    }
    func hide() {
        timer?.invalidate()
        timer = nil
        orderOut(nil)
        last = ""
        appendUntil = 0
        caption.value = ""
        caption.needsDisplay = true
        count = 0
        onHide?()
        onHide = nil
    }
    private func display(for duration:Double, fade:Double) {
        timer?.invalidate()
        caption.needsDisplay = true
        orderFrontRegardless()
        let animation = CABasicAnimation(keyPath:"opacity")
        animation.fromValue = 1
        animation.toValue = 0
        animation.beginTime = CACurrentMediaTime()+duration-fade
        animation.duration = fade
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
        caption.layer?.add(animation,forKey:"fade")
        let end = Timer(timeInterval:duration,repeats:false) { [weak self] _ in self?.hide() }
        end.fireDate = Date().addingTimeInterval(duration)
        timer = end
        RunLoop.main.add(end,forMode:.common)
    }
    func show(_ text:String,_ config:Presentation,typing:Bool = false,now:Double = ProcessInfo.processInfo.systemUptime) {
        guard let area = NSScreen.main?.visibleFrame else { return }
        let corner = config.placement
        caption.left = corner.left
        setFrameOrigin(CGPoint(x:corner.left ? area.minX+22 : area.maxX-frame.width-22,
                               y:corner.top ? area.maxY-frame.height-16 : area.minY+16))
        caption.size = [26,36,48][config.size]
        let continuing = typing && now < appendUntil
        if continuing && last != text {
            // Expand a leading repeat when it becomes part of a word.
            let prefix = count > 1 ? String(repeating:last,count:min(count,Self.typingLimit-1)) : caption.value
            caption.value = String((prefix + text).suffix(Self.typingLimit))
            let font = NSFont.systemFont(ofSize:caption.size,weight:.semibold)
            while caption.value.count > 1 && (caption.value as NSString).size(withAttributes:[.font:font]).width > frame.width-20 {
                caption.value.removeFirst()
            }
            last = ""
            count = 0
        } else {
            count = last == text && (continuing || (!typing && appendUntil == 0)) ? count+1 : 1
            last = text
            caption.value = text + (count > 1 ? " ×\(count)" : "")
        }
        appendUntil = typing ? now + 0.3 : 0
        display(for:[1,1.5,3][config.delay],fade:0.24)
    }
    func pulse(at point:CGPoint,style:ClickEffect) {
        setFrameOrigin(CGPoint(x:point.x-frame.width/2,y:point.y-frame.height/2))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        caption.layer?.sublayers = [style.indicator(in:caption.bounds)]
        CATransaction.commit()
        display(for:0.55,fade:0.27)
    }
}
