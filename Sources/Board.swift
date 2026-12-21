import AppKit

// A native checkbox only tracks its indicator and title. Use a full-width toggle for the custom track.
final class SettingToggle: NSButton {
    convenience init(_ name:String) {
        self.init(frame:.zero)
        setButtonType(.toggle)
        isBordered = false
        title = name
        setAccessibilityRole(.checkBox)
        setAccessibilityLabel(name)
    }
    override func acceptsFirstMouse(for event:NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let enabled = state == .on
        let track = NSRect(x:bounds.width-40,y:4,width:40,height:22)
        let fill = enabled ? NSColor(srgbRed:1,green:0.42,blue:0.09,alpha:1) : NSColor(srgbRed:0.52,green:0.52,blue:0.54,alpha:1)
        fill.withAlphaComponent(isEnabled ? 1 : 0.45).setFill()
        NSBezierPath(roundedRect:track,xRadius:11,yRadius:11).fill()
        NSColor.white.setFill()
        NSBezierPath(ovalIn:NSRect(x:track.minX+(enabled ? 20:2),y:6,width:18,height:18)).fill()
        (title as NSString).draw(at:NSPoint(x:0,y:6),withAttributes:[
            .font:NSFont.systemFont(ofSize:14,weight:.medium),
            .foregroundColor:isEnabled ? NSColor.labelColor : NSColor.secondaryLabelColor
        ])
    }
}

final class WarmPopup: NSPopUpButton {
    override func draw(_ dirtyRect: NSRect) {
        let frame = bounds.insetBy(dx:4,dy:5)
        NSColor.controlBackgroundColor.setFill()
        NSBezierPath(roundedRect:frame,xRadius:6,yRadius:6).fill()
        ((titleOfSelectedItem ?? "") as NSString).draw(at:NSPoint(x:13,y:9),withAttributes:[
            .font:NSFont.systemFont(ofSize:13,weight:.medium), .foregroundColor:NSColor.labelColor
        ])
        let x = frame.maxX - 13
        let y = frame.midY
        let path = NSBezierPath()
        path.lineWidth = 1.8
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        for d: CGFloat in [-1,1] {
            path.move(to:NSPoint(x:x-3,y:y+d*2))
            path.line(to:NSPoint(x:x,y:y+d*5))
            path.line(to:NSPoint(x:x+3,y:y+d*2))
        }
        NSColor(srgbRed:1,green:0.45,blue:0.04,alpha:1).setStroke()
        path.stroke()
    }
}

private final class RankingRows: NSView {
    override var isFlipped: Bool { true }
    weak var board: Board?
    override func draw(_ dirtyRect:NSRect) { board?.drawRanking(dirtyRect) }
}

final class Board: NSView {
    override var isFlipped: Bool { true }
    var fullSize = false { didSet { needsDisplay = true } }
    private let navigation = [
        [105,107,113], [114,115,116], [117,119,121], [], [-1,126], [123,125,124]
    ]
    private let keypad = [
        [71,75,67,78], [89,91,92,69], [86,87,88], [83,84,85,76], [82,-1,65]
    ]
    private let extras = [
        105:"F13",107:"F14",113:"F15",114:"Ins",115:"Home",116:"PgUp",
        117:"Del",119:"End",121:"PgDn",62:"⌃",71:"Clear",75:"/",67:"×",78:"−",
        69:"+",76:"↵",65:".",81:"=",82:"0",83:"1",84:"2",85:"3",86:"4",87:"5",
        88:"6",89:"7",91:"8",92:"9",106:"F16",64:"F17",79:"F18",80:"F19",90:"F20"
    ]
    func keyName(_ key:Int) -> String {
        let name = extras[key] ?? names[key] ?? "键 \(key)"
        return (key == 81 || keypad.contains { $0.contains(key) }) ? "小键盘 " + name : name
    }
    var mode = 0 { didSet {
        clearHour()
        if let area = hourTracking { removeTrackingArea(area); hourTracking = nil }
        if mode == 2 {
            let area = NSTrackingArea(rect:hourPlot,options:[.activeAlways,.mouseMoved,.mouseEnteredAndExited],owner:self,userInfo:nil)
            addTrackingArea(area)
            hourTracking = area
        }
        resetRanking()
    } }
    private let hourStep:CGFloat = 23.6
    private var hourPlot:NSRect { NSRect(x:38.2,y:104,width:24*hourStep,height:115) }
    private var hourTracking:NSTrackingArea?
    private(set) var selectedHour:Int?
    var hourDetail:String {
        guard let h = selectedHour else { return "" }
        let count = data.hours[h]
        let share = Double(count)*100/Double(max(1,data.total))
        let period = String(format:"%02d:00–%02d:00",h,h+1)
        return "\(period)   ·   \(count.formatted()) 次   ·   占比 " + String(format:"%.1f%%",share)
    }
    private func hour(at event:NSEvent) -> Int? {
        let point = convert(event.locationInWindow,from:nil)
        guard hourPlot.contains(point) else { return nil }
        return min(23,Int((point.x-hourPlot.minX)/hourStep))
    }
    func clearHour() {
        selectedHour = nil
        needsDisplay = true
    }
    override func mouseMoved(with event:NSEvent) {
        guard mode == 2 else { return }
        let h = hour(at:event)
        if h != selectedHour { selectedHour = h; needsDisplay = true }
    }
    override func mouseEntered(with event:NSEvent) { mouseMoved(with:event) }
    override func mouseExited(with event:NSEvent) {
        if mode == 2 { clearHour() }
    }
    private let scroll = NSScrollView(frame:NSRect(x:22,y:107,width:602,height:200))
    private let list = RankingRows()
    private(set) var ranked = [Int]()
    var scrollPosition: CGFloat { scroll.contentView.bounds.minY }
    override init(frame:NSRect) {
        super.init(frame:frame)
        list.board = self
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = list
        addSubview(scroll)
        resetRanking()
    }
    required init?(coder:NSCoder) { fatalError("Programmatic view") }
    func resetRanking() {
        updateRanking()
        list.scroll(.zero)
    }
    private func updateRanking() {
        needsDisplay = true
        scroll.isHidden = mode != 1
        guard mode == 1 else { return }
        ranked = data.top
        let size = NSSize(width:scroll.contentSize.width,height:CGFloat(max(5,ranked.count)*40))
        if list.frame.size != size {
            let y = min(max(0,scrollPosition),size.height-scroll.contentSize.height)
            list.setFrameSize(size)
            list.scroll(NSPoint(x:0,y:y))
        }
        list.needsDisplay = true
    }
    var data = Counts() { didSet { updateRanking() } }
    var state = "" { didSet { needsDisplay = true } }
    private let rows = [
        [53,122,120,99,118,96,97,98,100,101,109,103,111],
        [50,18,19,20,21,23,22,26,28,25,29,27,24,51],
        [48,12,13,14,15,17,16,32,34,31,35,33,30,42],
        [57,0,1,2,3,5,4,38,40,37,41,39,36],
        [56,6,7,8,9,11,45,46,43,47,44,60],
        [63,59,58,55,49,54,61,123,126,125,124]
    ]
    private let legends = [
        "esc F1 F2 F3 F4 F5 F6 F7 F8 F9 F10 F11 F12",
        "` 1 2 3 4 5 6 7 8 9 0 - = ⌫",
        "tab Q W E R T Y U I O P [ ] \\",
        "caps A S D F G H J K L ; ' ↩",
        "⇧ Z X C V B N M , . / ⇧",
        "fn ⌃ ⌥ ⌘ Space ⌘ ⌥ ← ↑ ↓ →"
    ]
    private let wide: [Int:CGFloat] = [51:1.9,48:1.6,42:1.3,57:1.9,36:2,56:2.45,60:2.45,49:4.3,55:1.3,54:1.3]
    private let stops: [(CGFloat,CGFloat,CGFloat)] = [
        (255,244,174), (255,205,66), (255,137,34), (231,57,31), (157,12,30)
    ]
    func heat(_ intensity: CGFloat) -> (fill:NSColor,text:NSColor) {
        let position = intensity * CGFloat(stops.count - 1)
        let i = min(Int(position), stops.count - 2)
        let a = stops[i], b = stops[i+1]
        func mix(_ x:CGFloat,_ y:CGFloat) -> CGFloat {
            (x + (y-x)*(position-CGFloat(i))) / 255
        }
        let r = mix(a.0,b.0), g = mix(a.1,b.1), bValue = mix(a.2,b.2)
        func linear(_ x:CGFloat) -> CGFloat {
            x <= 0.04045 ? x/12.92 : pow((x+0.055)/1.055,2.4)
        }
        let luminance = 0.2126*linear(r) + 0.7152*linear(g) + 0.0722*linear(bValue)
        return (NSColor(srgbRed:r,green:g,blue:bValue,alpha:1), luminance > 0.179 ? .black : .white)
    }
    private let accent = NSColor(srgbRed:0.97,green:0.39,blue:0.08,alpha:1)
    private let ink = NSColor.labelColor
    private let muted = NSColor.secondaryLabelColor
    private func box(_ x:CGFloat,_ y:CGFloat,_ w:CGFloat,_ h:CGFloat,_ color:NSColor,_ r:CGFloat = 6) {
        color.setFill()
        NSBezierPath(roundedRect:NSRect(x:x,y:y,width:w,height:h),xRadius:r,yRadius:r).fill()
    }
    private func label(_ s:String,_ x:CGFloat,_ y:CGFloat,_ size:CGFloat,_ color:NSColor,
                       _ weight:NSFont.Weight = .regular, align: CGFloat = 0) {
        let a: [NSAttributedString.Key:Any] = [.font:NSFont.monospacedDigitSystemFont(ofSize:size,weight:weight),.foregroundColor:color]
        let str = s as NSString
        str.draw(at:NSPoint(x:x-str.size(withAttributes:a).width*align,y:y),withAttributes:a)
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        let peak = data.keys.max() ?? 0
        let total = data.total
        if mode == 3 {
            if !state.isEmpty { label(state,157,23,12,muted) }
            box(22,60,602,240,.controlBackgroundColor,14)
            box(40,121,566,1,.separatorColor,0)
            box(40,183,566,1,.separatorColor,0)
            label("每小时自动同步到 iCloud Drive/KeyboardMonitor",40,249,12,muted)
            return
        }
        if mode == 0 {
            box(22,60,bounds.width-44,276,.controlBackgroundColor,14)
        } else if mode == 1 {
            box(22,60,602,260,.controlBackgroundColor,14)
            label("排行榜 · \(ranked.count) 个键",40,77,15,ink,.semibold)
            label("次数     占比",604,79,12,muted,align:1)
            if ranked.isEmpty { label("这段时间还没有按键记录",323,192,13,muted,align:0.5) }
            return
        } else {
            box(22,60,602,170,.controlBackgroundColor,14)
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let offset = NSAffineTransform()
        offset.translateX(by:0,yBy:mode == 2 ? 0 : -14)
        offset.concat()
        if mode == 0 {
            label("热力图",40,91,15,ink,.semibold)
            label("\(total.formatted()) 次  ·  \(data.keys.filter{$0>0}.count) 个键",bounds.width-43,92,14,muted,.medium,align:1)
        }
        if mode == 0 {
            func keycap(_ code:Int,_ x:CGFloat,_ row:Int,_ width:CGFloat,_ height:CGFloat = 35) {
                guard code >= 0 else { return }
                let y = CGFloat(127+row*35)
                let n = data.keys[code]
                let style = n == 0 ? (fill:ink.withAlphaComponent(0.055),text:ink) : heat(sqrt(CGFloat(n)/CGFloat(max(1,peak))))
                let text = extras[code] ?? names[code] ?? ""
                box(x,y,width-4,height-4,style.fill)
                label(text,x+(width-4)/2,y+(height-19)/2,text.count >= 4 && width < 50 ? 10:12,style.text,.medium,align:0.5)
            }
            for (i,base) in rows.enumerated() {
                let row = fullSize && i == 5 ? [59,55,58,49,61,54,63,62] : base
                let unit = 570 / row.reduce(CGFloat(0)) { $0 + (wide[$1] ?? 1) }
                var x:CGFloat = 40
                for code in row {
                    let width = unit*(wide[code] ?? 1)
                    keycap(code,x,i,width)
                    x += width
                }
            }
            if fullSize {
                for (i,row) in navigation.enumerated() {
                    for (j,key) in row.enumerated() { keycap(key,CGFloat(622+j*40),i,40) }
                }
                for (i,row) in keypad.enumerated() {
                    for (j,key) in row.enumerated() {
                        keycap(key,CGFloat(756+j*36),i+1,key == 82 ? 72:36,key == 69 || key == 76 ? 70:35)
                    }
                }
            }
            return
        }
        if mode == 2 { drawHours() }
    }
    private func drawHours() {
        label("时段",40,76,15,ink,.semibold)
        let high = data.hours.max() ?? 0
        if selectedHour != nil {
            label(hourDetail,96,77,13,ink,.medium)
        }
        if high > 0 {
            label("峰值  \(high.formatted()) 次",604,77,13,muted,align:1)
        }
        for (i,n) in data.hours.enumerated() {
            let ratio = CGFloat(n)/CGFloat(max(high,1))
            let h = max(2,77*ratio)
            let x = hourPlot.minX + (CGFloat(i)+0.5)*hourStep
            let active = selectedHour == i
            if active { box(x-11.5,104,23,113,accent.withAlphaComponent(0.15),5) }
            let fill = n == 0 ? NSColor.separatorColor : heat(0.15+0.72*ratio).fill
            box(x-9,188-h,18,h,active || selectedHour == nil ? fill : fill.withAlphaComponent(0.52),3)
            if active || ((i%3 == 0 || i==23) && abs((selectedHour ?? -10)-i)>1) {
                label(String(format:"%02d",i),x,197,11,active ? ink:muted,active ? .bold:.regular,align:0.5)
            }
        }
    }
    private lazy var names: [Int:String] = {
        var result = [Int:String]()
        for (keys,texts) in zip(rows,legends) {
            for (key,name) in zip(keys,texts.split(separator:" ")) { result[key] = String(name) }
        }
        return result
    }()
    fileprivate func drawRanking(_ rect:NSRect) {
        let total = data.total
        let peak = ranked.first.map { data.keys[$0] } ?? 0
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let offset = NSAffineTransform()
        offset.translateX(by:-22,yBy:0)
        offset.concat()
        let sides = [55:"左 ⌘",54:"右 ⌘",56:"左 ⇧",60:"右 ⇧",58:"左 ⌥",61:"右 ⌥",59:"左 ⌃",62:"右 ⌃"]
        for (i,key) in ranked.enumerated() {
            guard CGFloat(i*40) < rect.maxY && CGFloat((i+1)*40) > rect.minY else { continue }
            let n = data.keys[key]
            let y = CGFloat(6+i*40)
            label(String(format:"%02d",i+1),41,y,12,i<3 ? accent:muted,.semibold)
            label(sides[key] ?? keyName(key),80,y-1,14,ink,.semibold)
            label(n.formatted(),533,y,13,ink,align:1)
            label(String(format:"%.1f%%",100*Double(n)/Double(max(total,1))),604,y,12,muted,align:1)
            box(80,y+23,524,4,ink.withAlphaComponent(0.06),2)
            box(80,y+23,max(2,524*CGFloat(n)/CGFloat(max(1,peak))),4,heat(0.16 + 0.72 * CGFloat(n)/CGFloat(max(1,peak))).fill,2)
        }
    }
}
