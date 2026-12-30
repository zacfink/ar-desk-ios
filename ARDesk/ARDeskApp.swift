import SwiftUI
import ReplayKit
import ARKit
import SceneKit
import SpriteKit
import EventKit
import Vision
import Network

@main
struct ARDeskApp: App {
    var body: some Scene { WindowGroup { ContentView().ignoresSafeArea() } }
}

// Card test: teach it one card, then a live graph panel stands on that card.
final class Model: ObservableObject {
    @Published var cards = Model.savedCards()
    @Published var teaching = Model.savedCards().isEmpty
    @Published var status = ""
    static let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    static let maxCards = 6
    static func url(_ i: Int) -> URL { dir.appendingPathComponent("card\(i).png") }
    static let jokerURL = dir.appendingPathComponent("joker.png")
    @Published var hasJoker = FileManager.default.fileExists(atPath: Model.jokerURL.path)
    @Published var teachingJoker = false
    @Published var jokerShown = false
    var saveSetup: (() -> Void)?
    var saveMap: (() -> Void)?
    var rebuild: ((String) -> Void)?           // swap what a card shows, in place
    @Published var recording = false
    @Published var live = false                 // the Mac's Live View is watching: keep the screen clean
    @Published var headset = false              // phone-holder headset: same view in each eye
    static let mapURL = dir.appendingPathComponent("room.worldmap")
    static var mapLoaded = false
    static func savedCards() -> [Int] { (0..<maxCards).filter { FileManager.default.fileExists(atPath: url($0).path) } }
    static let cardWidth: CGFloat = 0.0635          // poker card, metres. ponytail: assumed, set to Zac's measured card width
    @Published var fixedFocus = UserDefaults.standard.bool(forKey: "fixedFocus")
    // Locked (default): a panel stays where it was put. It only moves if its card is seen
    // somewhere clearly new (10 cm+) and held there for a second. Nothing hides it.
    @Published var locked = UserDefaults.standard.object(forKey: "locked") as? Bool ?? true
    static var noLidar = false                       // set if LiDAR depth can't run alongside occlusion
    static var no4K = false                          // set if 4K + occlusion can't run together
    static var imageAspect: CGFloat = 0.75          // camera image width/height in portrait (0.5625 at 4K)
    weak var view: ARSCNView?
    var generation = 0                              // bumps on every restart so old card nodes get cleared
}

struct ContentView: View {
    @StateObject var model = Model()
    @AppStorage("seenHelp") var seenHelp = false
    @State var confirmReset = false
    @Environment(\.scenePhase) var phase
    var body: some View {
        content
            .onChange(of: phase) { _, p in if p != .active { model.saveMap?() } else { MacLink.shared.wake() } }
            .onAppear { UIApplication.shared.isIdleTimerDisabled = true; MacLink.shared.start() }   // hands-free: never auto-lock; find the Mac app
            .onChange(of: model.cards) { _, _ in MacLink.shared.sendCards() }
            .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
                // heat guard: 4K + LiDAR + Vision run hot; drop to 1080p without losing your panels
                let t = ProcessInfo.processInfo.thermalState
                if (t == .serious || t == .critical), !Model.no4K {
                    Model.no4K = true; restart(model, reset: false); model.status = "Phone is hot: lower resolution"
                }
            }
    }
    var content: some View {
        GeometryReader { geo in
            ZStack {
                // Headset: top half = one eye, bottom half = the other (portrait halves look right whichever way the
                // phone sits sideways in the holder). Mono: both eyes get the same camera view.
                // ponytail: no per-eye offset; add a ±32 mm camera shift per eye if panels feel flat
                let eyeH = model.headset ? geo.size.height / 2 - 2 : geo.size.height
                if model.headset { Color.black }
                ARContainer(model: model)
                    .frame(width: geo.size.width, height: eyeH)
                    .position(x: geo.size.width / 2, y: model.headset ? geo.size.height / 4 - 1 : geo.size.height / 2)
                if model.headset {
                    EyeView(model: model)
                        .frame(width: geo.size.width, height: eyeH)
                        .position(x: geo.size.width / 2, y: geo.size.height * 3 / 4 + 1)
                    ForEach([0.25, 0.75], id: \.self) { f in
                        Text(model.status).font(.caption.bold()).foregroundStyle(.white)
                            .padding(6).background(.black.opacity(0.5), in: Capsule())
                            .position(x: geo.size.width / 2, y: geo.size.height * f + eyeH * 0.35)
                    }
                    // hold anywhere for a second to leave headset mode
                    Color.clear.contentShape(Rectangle())
                        .onLongPressGesture(minimumDuration: 1) { model.headset = false }
                }
                if !model.headset {
                if model.teaching || model.teachingJoker {
                    // frame showing what gets captured (centre 50% of the camera image's width)
                    let shown = max(geo.size.width, geo.size.height * Model.imageAspect)
                    let w = shown * 0.5
                    CornerBrackets().stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .frame(width: w, height: w * 88 / 63).shadow(radius: 4)
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)
                }
                if !seenHelp { help }
                // Top: one glass menu instead of a row of buttons (less clutter in the camera view, like visionOS ornaments)
                VStack {
                    HStack(spacing: 10) {
                        if model.recording {
                            Button { toggleRecording(model) } label: { Label("Stop", systemImage: "stop.fill") }
                                .font(.footnote.bold()).padding(.horizontal, 14).padding(.vertical, 10)
                                .background(Color.red, in: Capsule()).foregroundStyle(.white)
                        }
                        Spacer()
                        if !model.recording && !model.live { Menu {
                            Button { toggleRecording(model) } label: { Label("Record demo", systemImage: "record.circle") }
                            Button { model.headset = true } label: { Label("Headset mode", systemImage: "visionpro") }
                            Toggle(isOn: Binding(get: { model.locked }, set: { model.locked = $0; UserDefaults.standard.set($0, forKey: "locked") })) {
                                Label("Lock panels in place", systemImage: "lock")
                            }
                            Toggle(isOn: Binding(get: { model.fixedFocus }, set: { model.fixedFocus = $0; UserDefaults.standard.set($0, forKey: "fixedFocus"); restart(model) })) {
                                Label("Fixed focus", systemImage: "camera.metering.center.weighted")
                            }
                            if !model.teaching && !model.teachingJoker {
                                if model.cards.count < Model.maxCards {
                                    Button { model.teaching = true; restart(model) } label: { Label("Add a card", systemImage: "plus.rectangle.portrait") }
                                }
                                Button { model.teachingJoker = true } label: { Label(model.hasJoker ? "Re-teach Joker" : "Teach the Joker", systemImage: "square.grid.2x2") }
                                if model.jokerShown { Button { model.saveSetup?() } label: { Label("Save setup", systemImage: "square.and.arrow.down") } }
                            }
                            Button { seenHelp = false } label: { Label("How it works", systemImage: "questionmark.circle") }
                            Divider()
                            Button(role: .destructive) { confirmReset = true } label: { Label("Forget all cards", systemImage: "trash") }
                        } label: {
                            Image(systemName: "ellipsis").font(.title3.bold()).frame(width: 48, height: 48)
                                .background(.ultraThinMaterial, in: Circle()).foregroundStyle(.white)
                        } }
                    }
                    Spacer()
                }
                .padding(.top, 60).padding(.horizontal, 16)
                .environment(\.colorScheme, .dark)
                .confirmationDialog("Forget all cards?", isPresented: $confirmReset, titleVisibility: .visible) {
                    Button("Forget all cards", role: .destructive) {
                        for i in 0..<Model.maxCards { try? FileManager.default.removeItem(at: Model.url(i)) }
                        try? FileManager.default.removeItem(at: Model.jokerURL); model.hasJoker = false
                        model.cards = []; model.teaching = true; restart(model)
                    }
                } message: { Text("You'll teach them again one by one.") }
                if !model.recording && !model.live {
                VStack(spacing: 14) {
                    Spacer()
                    let msg = model.teachingJoker ? "Joker: lay it flat, fill the frame" : model.teaching ? "Card \(model.cards.count + 1) · \(Panel.for(model.cards.count).name)\nLay it flat and fill the frame" : model.status
                    if !msg.isEmpty {
                        Text(msg).font(.subheadline.weight(.semibold)).foregroundStyle(.white).multilineTextAlignment(.center)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule()).environment(\.colorScheme, .dark)
                            .animation(.easeOut(duration: 0.2), value: msg)
                            .task(id: model.status) {
                                guard !model.teaching, !model.teachingJoker, !model.status.isEmpty else { return }
                                try? await Task.sleep(for: .seconds(3))
                                if !Task.isCancelled { withAnimation { model.status = "" } }
                            }
                    }
                    HStack(spacing: 12) {
                        if model.teachingJoker {
                            pill("Use joker") { capture(model) }
                            pill("Cancel", dim: true) { model.teachingJoker = false }
                        } else if model.teaching {
                            pill("Use this card") { capture(model) }
                            if !model.cards.isEmpty { pill("Cancel", dim: true) { model.teaching = false } }
                        } else if model.cards.isEmpty {
                            pill("Add card") { model.teaching = true; restart(model) }
                        }
                    }
                    .padding(.bottom, 40)
                }
                }
                }
            }
        }
    }
}

// Scanner-style corners for the teach frame
struct CornerBrackets: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path(); let l = min(r.width, r.height) * 0.18
        for (c, dx, dy) in [(CGPoint(x: r.minX, y: r.minY), 1.0, 1.0), (CGPoint(x: r.maxX, y: r.minY), -1.0, 1.0),
                            (CGPoint(x: r.minX, y: r.maxY), 1.0, -1.0), (CGPoint(x: r.maxX, y: r.maxY), -1.0, -1.0)] {
            p.move(to: CGPoint(x: c.x + dx * l, y: c.y)); p.addLine(to: c); p.addLine(to: CGPoint(x: c.x, y: c.y + dy * l))
        }
        return p
    }
}

// The second eye: a plain SceneKit view of the same scene from the AR camera.
// (An ARSession drives only one ARSCNView, so a second ARSCNView on it crashes.)
struct EyeView: UIViewRepresentable {
    let model: Model
    func makeUIView(context: Context) -> SCNView {
        let v = SCNView()
        v.rendersContinuously = true
        v.preferredFramesPerSecond = 60
        if let main = model.view { v.scene = main.scene; v.pointOfView = main.pointOfView }
        return v
    }
    func updateUIView(_ v: SCNView, context: Context) {}
}

extension ContentView {
    // one-time how-to
    var help: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("How it works").font(.title2.bold())
            Label("Teach a card: lay it flat, fill the frame, tap Use this card", systemImage: "rectangle.portrait")
            Label("Pinch over the chart and slide to turn it", systemImage: "hand.pinch")
            Label("Tap a button by pushing your fingertip into it", systemImage: "hand.point.up.left")
            Label("Put down the Joker to bring up your whole setup", systemImage: "square.grid.2x2")
            Button("Got it") { seenHelp = true }
                .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 12)
                .background(Color(red: 0.36, green: 0.90, blue: 0.80), in: Capsule()).foregroundStyle(.black)
        }
        .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24)).padding(24)
    }
}

func toggleRecording(_ model: Model) {
    let r = RPScreenRecorder.shared()
    if model.recording {
        r.stopRecording { preview, _ in
            DispatchQueue.main.async {
                model.recording = false
                guard let preview, let root = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first?.rootViewController else { return }
                preview.previewControllerDelegate = PreviewCloser.shared
                root.present(preview, animated: true)
            }
        }
    } else {
        r.isMicrophoneEnabled = false
        r.startRecording { err in DispatchQueue.main.async { model.recording = err == nil } }
    }
}
enum Haptics {
    static let light = UIImpactFeedbackGenerator(style: .light), rigid = UIImpactFeedbackGenerator(style: .rigid)
    static func soft() { DispatchQueue.main.async { light.impactOccurred(intensity: 0.6) } }
    static func tap() { DispatchQueue.main.async { rigid.impactOccurred() } }
}

final class PreviewCloser: NSObject, RPPreviewViewControllerDelegate {
    static let shared = PreviewCloser()
    func previewControllerDidFinish(_ c: RPPreviewViewController) { c.dismiss(animated: true) }
}

func pill(_ t: String, dim: Bool = false, _ a: @escaping () -> Void) -> some View {
    Button(t, action: a).font(.title3.bold()).padding(.horizontal, 24).padding(.vertical, 14)
        .background(dim ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(Color(red: 0.36, green: 0.90, blue: 0.80)), in: Capsule())
        .foregroundStyle(dim ? Color.white : Color.black).environment(\.colorScheme, .dark)
}

func capture(_ model: Model) {
    guard let frame = model.view?.session.currentFrame else { return }
    let img = CIImage(cvPixelBuffer: frame.capturedImage).oriented(.right)   // upright for portrait
    let e = img.extent
    guard let cg = cardImage(img) ?? {
        // no card edges found: fall back to the frame box
        let w = e.width * 0.5, h = w * 88 / 63
        let crop = CGRect(x: e.midX - w / 2, y: e.midY - h / 2, width: w, height: h)
        return CIContext().createCGImage(img.cropped(to: crop), from: crop)
    }() else { return }
    if model.teachingJoker {
        try? UIImage(cgImage: cg).pngData()?.write(to: Model.jokerURL)
        model.hasJoker = true; model.teachingJoker = false
        restart(model); return
    }
    guard let slot = (0..<Model.maxCards).first(where: { !model.cards.contains($0) }) else { return }
    try? UIImage(cgImage: cg).pngData()?.write(to: Model.url(slot))
    model.cards = Model.savedCards()
    model.teaching = false
    restart(model)
}

// Find the card's exact edges, straighten it, and return just the card (portrait).
func cardImage(_ img: CIImage) -> CGImage? {
    let req = VNDetectRectanglesRequest()
    req.minimumAspectRatio = 0.55; req.maximumAspectRatio = 0.85   // card ≈ 0.71
    req.minimumSize = 0.15; req.minimumConfidence = 0.6; req.maximumObservations = 5
    try? VNImageRequestHandler(ciImage: img).perform([req])
    let e = img.extent
    guard let r = req.results?.max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height })
    else { return nil }
    func pt(_ p: CGPoint) -> CIVector { CIVector(x: e.minX + p.x * e.width, y: e.minY + p.y * e.height) }
    guard var out = CIFilter(name: "CIPerspectiveCorrection", parameters: [kCIInputImageKey: img,
        "inputTopLeft": pt(r.topLeft), "inputTopRight": pt(r.topRight),
        "inputBottomLeft": pt(r.bottomLeft), "inputBottomRight": pt(r.bottomRight)])?.outputImage else { return nil }
    if out.extent.width > out.extent.height { out = out.oriented(.right) }   // keep it portrait
    // trim 2% so no desk shows at the edges
    let x = out.extent.insetBy(dx: out.extent.width * 0.02, dy: out.extent.height * 0.02)
    return CIContext().createCGImage(out.cropped(to: x), from: x)
}

func restart(_ model: Model, reset: Bool = true) {
    guard let view = model.view else { return }
    if reset { model.generation += 1 }
    let refs: [ARReferenceImage] = model.cards.compactMap { i in
        guard let cg = UIImage(contentsOfFile: Model.url(i).path)?.cgImage else { return nil }
        let r = ARReferenceImage(cg, orientation: .up, physicalWidth: Model.cardWidth)
        r.name = "\(i)"
        return r
    }
    // World tracking keeps panels where cards were when a card blurs out of recognition;
    // tracked images still follow cards that move.
    let c = ARWorldTrackingConfiguration()
    c.isAutoFocusEnabled = !model.fixedFocus   // fixed focus: no hunting blur, but very close things can be soft
    // 4K camera feed: more pixels on small, far-away cards
    if let f = ARWorldTrackingConfiguration.recommendedVideoFormatFor4KResolution {
        c.videoFormat = f
        Model.imageAspect = f.imageResolution.height / f.imageResolution.width
    }
    // People occlusion: your hand draws in front of panels instead of behind them
    if ARWorldTrackingConfiguration.supportsFrameSemantics(.personSegmentationWithDepth) {
        c.frameSemantics.insert(.personSegmentationWithDepth)
    }
    // LiDAR depth for air taps
    if !Model.noLidar, ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { c.frameSemantics.insert(.sceneDepth) }
    if Model.no4K, let f = ARWorldTrackingConfiguration.supportedVideoFormats.first(where: { $0.imageResolution.width <= 1920 }) {
        c.videoFormat = f; Model.imageAspect = f.imageResolution.height / f.imageResolution.width
    }
    var all = refs
    if let cg = UIImage(contentsOfFile: Model.jokerURL.path)?.cgImage {
        let j = ARReferenceImage(cg, orientation: .up, physicalWidth: Model.cardWidth); j.name = "joker"; all.append(j)
    }
    c.detectionImages = Set(all)
    c.maximumNumberOfTrackedImages = Model.maxCards + 1
    // Remember the room: on first launch, start from the saved map so locked panels come back in place
    if !Model.mapLoaded, reset {
        Model.mapLoaded = true
        if let d = try? Data(contentsOf: Model.mapURL),
           let map = try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: d) {
            c.initialWorldMap = map
            view.session.run(c, options: [.resetTracking, .removeExistingAnchors])
            model.status = "Look around your desk to restore your panels"
            return
        }
    }
    view.session.run(c, options: reset ? [.resetTracking, .removeExistingAnchors] : [])
    model.status = refs.isEmpty ? "" : "Looking for \(refs.count) card\(refs.count == 1 ? "" : "s")…"
}

struct ARContainer: UIViewRepresentable {
    let model: Model
    func makeCoordinator() -> Coord { Coord(model) }
    func makeUIView(context: Context) -> ARSCNView {
        let v = ARSCNView()
        v.delegate = context.coordinator
        v.session.delegate = context.coordinator
        v.automaticallyUpdatesLighting = true
        model.view = v
        restart(model)
        return v
    }
    func updateUIView(_ v: ARSCNView, context: Context) {}

    final class Coord: NSObject, ARSCNViewDelegate, ARSessionDelegate {
        let model: Model
        init(_ m: Model) {
            model = m
            super.init()
            m.rebuild = { [weak self] name in self?.rebuild(name) }
            MacLink.shared.onLive = { [weak m] on in m?.live = on; if on { m?.status = "" } }
            MacLink.shared.onAssign = { [weak m] card in
                guard let m else { return }
                m.rebuild?("\(card)"); m.rebuild?("joker")
                m.status = "Card \(card + 1) → \(Panel.for(card).name)"
            }
        }
        // Rebuild a card's panel with its current assignment, keeping where it sits.
        func rebuild(_ name: String) {
            guard let old = cardNodes[name] else { return }
            if let c = chart, c.parent === old || c.parent?.parent === old { chart = nil }
            screens.removeAll { $0.parent === old || $0.parent?.parent === old }
            let fresh = name == "joker" ? makeSetupNode() : makeCardNode(name)
            old.childNodes.forEach { $0.removeFromParentNode() }
            fresh.childNodes.forEach { n in n.opacity = 0; old.addChildNode(n); n.runAction(.fadeIn(duration: 0.25)) }
        }
        var chart: SCNNode?
        var screens: [SCNNode] = []

        // Screens grow as you step back so they stay readable; desk models (the chart) keep real size.
        // ponytail: linear past 40 cm, capped at 3×; tune the 0.4 / 3 if it feels off
        var lookedSid = -1
        func renderer(_ r: SCNSceneRenderer, updateAtTime t: TimeInterval) {
            guard let cam = r.pointOfView?.simdWorldPosition else { return }
            // tell the Mac which window card you're looking at, so its hotkey throws the front window there
            var best: (sid: Int, d: Float)?
            for n in screens where n.parent != nil && n.presentation.opacity > 0.1 {
                guard let nm = n.name, nm.hasPrefix("sid-"), let sid = Int(nm.dropFirst(4)), !(n.parent?.isHidden ?? true) else { continue }
                let p = r.projectPoint(n.presentation.worldPosition)
                guard p.z > 0, p.z < 1 else { continue }
                let c = (r as? SCNView)?.bounds.size ?? .zero
                let d = hypot(Float(p.x) - Float(c.width) / 2, Float(p.y) - Float(c.height) / 2)
                if d < (best?.d ?? .greatestFiniteMagnitude) { best = (sid, d) }
            }
            if let b = best, b.sid != lookedSid { lookedSid = b.sid; MacLink.shared.send("look \(b.sid)") }
            for n in screens where n.parent != nil {
                let d = simd_distance(cam, n.simdWorldPosition)
                n.simdScale = simd_float3(repeating: Float(min(3, max(1, d / 0.4))))
                // closer than ~25 cm (leaning over the cards) the screen turns see-through so it doesn't blind you
                n.opacity = CGFloat(min(1, max(0.15, (d - 0.12) / 0.15)))
            }
        }
        var lastHand: TimeInterval = 0
        var pinchX: CGFloat?
        let handReq: VNDetectHumanHandPoseRequest = { let r = VNDetectHumanHandPoseRequest(); r.maximumHandCount = 1; return r }()

        // Pinch to turn: thumb + index tips together = grab; sliding sideways turns the chart.
        // ponytail: 2D pinch from the camera image, no depth; add LiDAR depth to grab only near the chart
        // Vision (hands 15×/s, card rectangles + which-card 5×/s) runs on its own queue so the camera
        // view never stutters; results come back to the main thread. One frame in flight at a time.
        let visionQ = DispatchQueue(label: "vision", qos: .userInteractive)
        var visionBusy = false
        var lastRects: TimeInterval = 0
        func session(_ session: ARSession, didUpdate frame: ARFrame) {
            checkPresence(frame)
            guard !visionBusy, frame.timestamp - lastHand > 1.0 / 15 else { return }
            lastHand = frame.timestamp
            visionBusy = true
            let names = model.cards.map { "\($0)" } + (model.hasJoker ? ["joker"] : [])
            let wantCards = frame.timestamp - lastRects > 0.2
            let refs = Dictionary(uniqueKeysWithValues: names.compactMap { n in refThumb(n).map { (n, $0) } })
            visionQ.async {
                try? VNImageRequestHandler(cvPixelBuffer: frame.capturedImage, orientation: .right).perform([self.handReq])
                let claims = wantCards ? self.findCards(frame, refs) : nil
                DispatchQueue.main.async {
                    self.visionBusy = false
                    if let claims { self.lastRects = frame.timestamp; self.applyClaims(claims, frame) }
                    self.handleHands(frame)
                }
            }
        }
        func handleHands(_ frame: ARFrame) {
            if pinchX == nil { airTap(frame) }   // pinching never taps
            guard let chart else { return }
            guard let hand = handReq.results?.first,
                  let t = try? hand.recognizedPoint(.thumbTip), let i = try? hand.recognizedPoint(.indexTip),
                  t.confidence > 0.5, i.confidence > 0.5 else { release(chart); return }
            // pinch = tips closer than ~40% of the index finger's length, so it works at any hand size
            let gap = hypot(t.location.x - i.location.x, t.location.y - i.location.y)
            var finger: CGFloat = 0.12
            if let m = try? hand.recognizedPoint(.indexMCP), m.confidence > 0.3 { finger = hypot(i.location.x - m.location.x, i.location.y - m.location.y) }
            let pinched = gap < max(0.03, finger * 0.4)
            guard pinched else { release(chart); return }
            let x = (t.location.x + i.location.x) / 2, y = (t.location.y + i.location.y) / 2
            if pinchX == nil {
                // start a grab only when the pinch is over the chart on screen (Vision: portrait, y-up, 0…1)
                let res = frame.camera.imageResolution
                let size = CGSize(width: res.height, height: res.width)
                let p = frame.camera.projectPoint(chart.simdWorldPosition + simd_float3(0, 0.03, 0), orientation: .portrait, viewportSize: size)
                let cx = p.x / size.width, cy = 1 - p.y / size.height
                guard hypot(x - cx, y - cy) < 0.15 else { return }   // ponytail: 15% of screen radius, tune
            }
            if let px = pinchX {
                let dx = Float(x - px) * 2 * .pi   // full screen width = one full turn
                DispatchQueue.main.async { chart.eulerAngles.y += dx }
            } else {
                DispatchQueue.main.async { chart.removeAllActions(); self.model.status = "Grabbed ✊" }
            }
            pinchX = x
        }
        // Air tap: the index fingertip, seen by Vision, is mapped onto the screen and hit-tests the panels.
        // It's a touch when the fingertip's depth (from the occlusion depth map) reaches the panel's depth.
        // ponytail: depth from person-segmentation estimate (~±3 cm); sceneDepth (LiDAR) if it's too jumpy
        var touching = false
        var hoverName: String?, hoverSince: TimeInterval = 0, hoverLastSeen: TimeInterval = 0
        weak var hoverScene: SKScene?
        func setHover(_ name: String?, _ scene: SKScene?, _ t: TimeInterval) {
            if name != nil, name == hoverName, scene === hoverScene { hoverLastSeen = t; return }
            // sticky: a fingertip that jitters off the button for a moment keeps the hover
            if name == nil, hoverName != nil, t - hoverLastSeen < 0.3 { return }
            hoverLastSeen = t
            if let old = hoverName, let sc = hoverScene { sc.childNode(withName: "//" + old)?.run(.scale(to: 1, duration: 0.1)) }
            hoverName = name; hoverScene = scene; hoverSince = t
            if let name, let scene { scene.childNode(withName: "//" + name)?.run(.scale(to: 1.12, duration: 0.1)) }  // highlight: about to press
        }
        lazy var cursor: SCNNode = {
            let n = SCNNode(geometry: SCNSphere(radius: 0.003))
            n.geometry?.firstMaterial?.diffuse.contents = UIColor(red: 1, green: 0.31, blue: 0.71, alpha: 1)
            n.geometry?.firstMaterial?.readsFromDepthBuffer = false
            n.isHidden = true
            model.view?.scene.rootNode.addChildNode(n)
            return n
        }()
        func airTap(_ frame: ARFrame) {
            guard let view = model.view, let hand = handReq.results?.first,
                  let tip = try? hand.recognizedPoint(.indexTip), tip.confidence > 0.5 else { cursor.isHidden = true; setHover(nil, nil, frame.timestamp); return }
            // Vision (portrait, y-up, 0…1) → screen points (camera image is aspect-filled)
            let res = frame.camera.imageResolution
            let iw = res.height, ih = res.width, V = view.bounds.size
            let sc = max(V.width / iw, V.height / ih)
            let sp = CGPoint(x: tip.location.x * iw * sc - (iw * sc - V.width) / 2,
                             y: (1 - tip.location.y) * ih * sc - (ih * sc - V.height) / 2)
            guard let hit = view.hitTest(sp, options: [.searchMode: SCNHitTestSearchMode.closest.rawValue]).first(where: {
                      ($0.node.geometry?.firstMaterial?.diffuse.contents as? Tappable) != nil }),
                  let scene = hit.node.geometry?.firstMaterial?.diffuse.contents as? Tappable,
                  let depth = frame.sceneDepth?.depthMap ?? frame.estimatedDepthData else { cursor.isHidden = true; setHover(nil, nil, frame.timestamp); return }
            let tc = hit.textureCoordinates(withMappingChannel: 0)
            let sceneP = CGPoint(x: tc.x * scene.size.width, y: (1 - tc.y) * scene.size.height)
            setHover(scene.nodes(at: sceneP).compactMap(\.name).first, scene, frame.timestamp)
            // fingertip depth: portrait point → landscape depth map
            CVPixelBufferLockBaseAddress(depth, .readOnly); defer { CVPixelBufferUnlockBaseAddress(depth, .readOnly) }
            let dw = CVPixelBufferGetWidth(depth), dh = CVPixelBufferGetHeight(depth), row = CVPixelBufferGetBytesPerRow(depth)
            let u = Int((1 - tip.location.y) * CGFloat(dw)), v = Int((1 - tip.location.x) * CGFloat(dh))
            guard u >= 0, u < dw, v >= 0, v < dh, let base = CVPixelBufferGetBaseAddress(depth) else { return }
            // nearest depth in a 7×7 patch: LiDAR is coarse, and the finger is the closest thing there
            var fingerZ = Float.greatestFiniteMagnitude
            for yy in max(0, v - 3)...min(dh - 1, v + 3) {
                let rowp = (base + yy * row).assumingMemoryBound(to: Float32.self)
                for xx in max(0, u - 3)...min(dw - 1, u + 3) where rowp[xx] > 0.05 { fingerZ = min(fingerZ, rowp[xx]) }
            }
            guard fingerZ < 5 else { return }
            let camSpace = simd_mul(simd_inverse(frame.camera.transform), simd_float4(simd_float3(hit.worldCoordinates), 1))
            let panelZ = -camSpace.z
            cursor.isHidden = false
            cursor.simdWorldPosition = simd_float3(hit.worldCoordinates)
            let gap = fingerZ - panelZ   // > 0: finger still in front of the panel
            // tap = finger at (or past) the panel while on a button it has been on for 0.12 s; once per push
            if !touching, gap < 0.03, let name = hoverName, frame.timestamp - hoverSince > 0.12 {
                touching = true
                scene.tap(name)
                model.status = ""   // the buzz + the panel changing are the feedback
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            } else if touching, gap > 0.06 { touching = false }   // pulled back: ready for the next tap
        }

        func session(_ session: ARSession, didFailWithError error: Error) {
            // fall back step by step: first drop 4K, then LiDAR depth
            if !Model.no4K { Model.no4K = true } else if !Model.noLidar { Model.noLidar = true } else { return }
            DispatchQueue.main.async { restart(self.model) }
        }
        func release(_ chart: SCNNode) {
            guard pinchX != nil else { return }
            pinchX = nil
            DispatchQueue.main.async { self.model.status = "Let go" }
        }

        // Each card's panel lives in its own node in world space. Three things move or hide it:
        // 1. ARKit's image tracking (when it sees the card well) sets its exact pose.
        // 2. Our own finder: Vision finds card-shaped rectangles (even small, far ones), a pixel match
        //    says which card each is, and a raycast onto the desk places it. Position only; rotation kept.
        // 3. Presence check: the spot is in view, the phone is steady, and the pixels there don't look
        //    like the card → hide after 1 s. Blur or looking away never hides a panel.
        var refThumbs: [String: [Float]] = [:]
        var cardNodes: [String: SCNNode] = [:]
        var gen = -1
        var absentSince: [String: TimeInterval] = [:]
        var lastCheck: TimeInterval = 0
        var lastForward: simd_float3?
        var trusted: [UUID: Bool] = [:]
        var lastHintFound: TimeInterval = 0

        // ---- plain status hints ----
        func hint(_ frame: ARFrame, seen: Set<String>) {
            if !seen.isEmpty || !shown.isEmpty { lastHintFound = frame.timestamp }
            var msg: String?
            if case .limited(let why) = frame.camera.trackingState {
                switch why {
                case .excessiveMotion: msg = "Hold still"
                case .insufficientFeatures: msg = "Point at the desk"
                case .initializing, .relocalizing: msg = "Getting ready…"
                default: break
                }
            } else if let l = frame.lightEstimate, l.ambientIntensity < 250 {
                msg = "Too dark: turn a light on"
            } else if !model.cards.isEmpty, frame.timestamp - lastHintFound > 3 {
                msg = "Move closer to a card"
            }
            if let msg, model.status != msg { model.status = msg }
        }
        let ci = CIContext()
        // Which taught card does this straightened crop show? Only a clear winner counts (look-alike faces).
        func classify(_ crop: CIImage, _ names: [String]) -> (name: String, score: Float)? {
            classify(crop, Dictionary(uniqueKeysWithValues: names.compactMap { n in refThumb(n).map { (n, $0) } }))
        }
        func classify(_ crop: CIImage, _ refs: [String: [Float]]) -> (name: String, score: Float)? {
            var out = crop
            if out.extent.width > out.extent.height { out = out.oriented(.right) }
            guard let t = thumb(out) else { return nil }
            let scores = refs.map { (n, r) in (n, max(ncc(t, r), ncc(Array(t.reversed()), r))) }
                .sorted { $0.1 > $1.1 }
            guard let top = scores.first, top.1 > 0.5,                        // ponytail: 0.5 match, 0.08 margin, tune
                  top.1 - (scores.dropFirst().first?.1 ?? 0) > 0.08 else { return nil }
            return (top.0, top.1)
        }
        func straighten(_ img: CIImage, _ tl: CGPoint, _ tr: CGPoint, _ bl: CGPoint, _ br: CGPoint) -> CIImage? {
            CIFilter(name: "CIPerspectiveCorrection", parameters: [kCIInputImageKey: img,
                "inputTopLeft": CIVector(cgPoint: tl), "inputTopRight": CIVector(cgPoint: tr),
                "inputBottomLeft": CIVector(cgPoint: bl), "inputBottomRight": CIVector(cgPoint: br)])?.outputImage
        }
        // card corners (image top = -z) projected into the camera image (CI is y-up)
        func corners(_ t: simd_float4x4, _ frame: ARFrame, _ W: CGFloat, _ H: CGFloat) -> [CGPoint] {
            let w = Float(Model.cardWidth) / 2, h = w * 88 / 63
            return [(-w, -h), (w, -h), (-w, h), (w, h)].map { (x, z) -> CGPoint in
                let world = t * simd_float4(x, 0, z, 1)
                let p = frame.camera.projectPoint(simd_make_float3(world), orientation: .landscapeRight, viewportSize: CGSize(width: W, height: H))
                return CGPoint(x: p.x, y: H - p.y)
            }
        }

        // ---- no flicker: fade, and a jump to a new spot needs two sightings that agree ----
        var shown = Set<String>()
        var pending: [String: simd_float3] = [:]
        func show(_ name: String, _ on: Bool) {
            guard let node = cardNodes[name], shown.contains(name) != on else { return }
            node.removeAction(forKey: "fade")
            if name == "joker" { model.jokerShown = on; model.saveSetup = { [weak self] in self?.saveSetup(); self?.saveMap() } }
            model.saveMap = { [weak self] in self?.saveMap() }
            if on {
                shown.insert(name); node.isHidden = false; node.scale = SCNVector3(0.94, 0.94, 0.94)
                let grow = SCNAction.scale(to: 1, duration: 0.3); grow.timingMode = .easeOut
                node.runAction(.group([.fadeIn(duration: 0.25), grow]), forKey: "fade")
                Haptics.soft()
                model.status = "Pinned ✓"
            } else {
                shown.remove(name)
                node.runAction(.sequence([.fadeOut(duration: 0.3), .hide()]), forKey: "fade")
                model.status = "Card's not there: hidden"
            }
        }
        // Locked mode: ignore jitter and small nudges; a deliberate move (10 cm+, held 1 s) re-hooks the panel.
        var moveCand: [String: (pos: simd_float3, since: TimeInterval)] = [:]
        func relocate(_ name: String, _ t: simd_float4x4, _ now: TimeInterval) {
            guard let n = cardNodes[name] else { return }
            let pos = simd_make_float3(t.columns.3)
            if simd_distance(n.simdPosition, pos) < 0.10 { moveCand[name] = nil; return }
            if let c = moveCand[name], simd_distance(c.pos, pos) < 0.03 {
                if now - c.since > 1.0 {
                    n.runAction(.sequence([.fadeOut(duration: 0.15), .run { $0.simdTransform = t }, .fadeIn(duration: 0.2)]))
                    moveCand[name] = nil
                    model.status = "Moved ✓"
                }
            } else { moveCand[name] = (pos, now) }
        }
        func place(_ name: String, at pos: simd_float3) -> Bool {
            let n = cardNode(name)
            if simd_distance(n.simdPosition, pos) < 0.05 || !shown.contains(name) { n.simdPosition = pos; pending[name] = nil; return true }
            if let p = pending[name], simd_distance(p, pos) < 0.03 { n.simdPosition = pos; pending[name] = nil; return true }
            pending[name] = pos   // first sighting somewhere new: wait for a second one
            return false
        }

        // 2. Own finder (vision queue): every card-shaped rectangle, scored against every taught card.
        // Look-alikes (Q/K/J of diamonds): a rectangle only counts for a clear winner.
        var lastSeenNow = Set<String>()
        func findCards(_ frame: ARFrame, _ refs: [String: [Float]]) -> [String: CGPoint] {
            let req = VNDetectRectanglesRequest()
            req.minimumAspectRatio = 0.55; req.maximumAspectRatio = 0.85   // card ≈ 0.71
            req.minimumSize = 0.03; req.minimumConfidence = 0.5; req.maximumObservations = 8
            try? VNImageRequestHandler(cvPixelBuffer: frame.capturedImage, orientation: .up).perform([req])
            let img = CIImage(cvPixelBuffer: frame.capturedImage)
            let W = img.extent.width, H = img.extent.height
            var claims: [String: (score: Float, at: CGPoint)] = [:]
            for r in req.results ?? [] {
                func pt(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * W, y: p.y * H) }
                guard let crop = straighten(img, pt(r.topLeft), pt(r.topRight), pt(r.bottomLeft), pt(r.bottomRight)),
                      let c = classify(crop, refs), c.score > (claims[c.name]?.score ?? 0) else { continue }
                claims[c.name] = (c.score, CGPoint(x: r.boundingBox.midX, y: 1 - r.boundingBox.midY))  // image coords, top-left origin
            }
            return claims.mapValues(\.at)
        }
        func applyClaims(_ claims: [String: CGPoint], _ frame: ARFrame) {
            guard let view = model.view else { return }
            for (name, c) in claims where !lastSeenNow.contains(name) {   // ARKit already has it: skip
                let q = frame.raycastQuery(from: c, allowing: .estimatedPlane, alignment: .horizontal)
                guard let hit = view.session.raycast(q).first else { continue }
                let n = cardNode(name)
                if n.simdPosition == .zero {
                    // first sighting: lay it flat, top edge facing away from you
                    n.simdTransform = hit.worldTransform
                    let toCam = frame.camera.transform.columns.3 - hit.worldTransform.columns.3
                    n.simdEulerAngles = simd_float3(0, atan2(toCam.x, toCam.z), 0)
                }
                if model.locked && shown.contains(name) {
                    var t = n.simdTransform; t.columns.3 = hit.worldTransform.columns.3
                    relocate(name, t, frame.timestamp); continue
                }
                guard place(name, at: simd_make_float3(hit.worldTransform.columns.3)) else { continue }
                absentSince[name] = nil; show(name, true)
            }
            jokerDedupe()
        }

        // Joker shows every panel; hide single cards' panels while it's up so nothing appears twice.
        func jokerDedupe() {
            let j = shown.contains("joker")
            for (name, n) in cardNodes where name != "joker" { n.childNodes.forEach { $0.isHidden = j } }
        }

        // ---- remember the room: each shown panel becomes a named ARAnchor saved in the world map ----
        func saveMap() {
            guard let session = model.view?.session, !shown.isEmpty else { return }
            for a in session.currentFrame?.anchors ?? [] where a.name?.hasPrefix("card-") == true { session.remove(anchor: a) }
            for name in shown { if let n = cardNodes[name] { session.add(anchor: ARAnchor(name: "card-" + name, transform: n.simdWorldTransform)) } }
            session.getCurrentWorldMap { map, _ in
                guard let map, let d = try? NSKeyedArchiver.archivedData(withRootObject: map, requiringSecureCoding: true) else { return }
                try? d.write(to: Model.mapURL)
            }
        }
        func renderer(_ r: SCNSceneRenderer, didAdd node: SCNNode, for anchor: ARAnchor) {
            guard let full = anchor.name, full.hasPrefix("card-") else { return }
            let name = String(full.dropFirst(5)), t = anchor.transform
            DispatchQueue.main.async {
                guard !self.shown.contains(name), name == "joker" || self.model.cards.contains(Int(name) ?? -1) else { return }
                let n = self.cardNode(name); n.simdTransform = t; self.show(name, true)
                self.jokerDedupe()
                self.model.status = "Restored ✓"
            }
        }

        func cardNode(_ name: String) -> SCNNode {
            if let n = cardNodes[name] { return n }
            let n = name == "joker" ? makeSetupNode() : makeCardNode(name)
            n.isHidden = true; n.opacity = 0
            model.view?.scene.rootNode.addChildNode(n)
            cardNodes[name] = n
            return n
        }

        func checkPresence(_ frame: ARFrame) {
            guard let view = model.view else { return }
            if gen != model.generation {   // restarted: drop old nodes (cards may be re-taught)
                gen = model.generation
                cardNodes.values.forEach { $0.removeFromParentNode() }
                cardNodes = [:]; refThumbs = [:]; absentSince = [:]; chart = nil; screens = []
                shown = []; pending = [:]; trusted = [:]
            }
            var seen = Set<String>()
            // 1. ARKit tracking, every frame — but only once our own picture test agrees it's that card
            for case let a as ARImageAnchor in frame.anchors where a.isTracked {
                guard let name = a.referenceImage.name, trusted[a.identifier] == true else { continue }
                let n = cardNode(name)
                if model.locked && shown.contains(name) { relocate(name, a.transform, frame.timestamp); continue }
                n.simdTransform = a.transform
                pending[name] = nil
                seen.insert(name); absentSince[name] = nil; show(name, true)
            }
            guard frame.timestamp - lastCheck > 0.2 else { return }
            lastCheck = frame.timestamp
            let img = CIImage(cvPixelBuffer: frame.capturedImage)
            let W = img.extent.width, H = img.extent.height
            let names = model.cards.map { "\($0)" } + (model.hasJoker ? ["joker"] : [])
            hint(frame, seen: seen)

            // wrong-card guard: re-check each tracked ARKit match (look-alike faces can fool ARKit)
            for case let a as ARImageAnchor in frame.anchors where a.isTracked {
                guard let name = a.referenceImage.name else { continue }
                let pts = corners(a.transform, frame, W, H)
                let big = hypot(pts[0].x - pts[3].x, pts[0].y - pts[3].y) > 120
                guard big, !handCovers(frame, pts, W, H), let crop = straighten(img, pts[0], pts[1], pts[2], pts[3]) else {
                    if trusted[a.identifier] == nil { trusted[a.identifier] = true }   // too small to judge: trust ARKit
                    continue
                }
                if let c = classify(crop, names) { trusted[a.identifier] = c.name == name }
            }

            // 2. our own finder runs on the vision queue (findCards) and lands in applyClaims.
            lastSeenNow = seen

            // 3. presence check for shown cards nobody found this round (Follow mode only)
            if model.locked { return }
            let fwd = -simd_make_float3(frame.camera.transform.columns.2)
            defer { lastForward = fwd }
            guard let lf = lastForward, acos(min(1, simd_dot(fwd, lf))) < 0.05,   // steady: < ~3° turn per 0.2 s
                  case .normal = frame.camera.trackingState else { return }
            for name in names where !seen.contains(name) && shown.contains(name) {
                guard let node = cardNodes[name], let ref = refThumb(name) else { continue }
                let pts = corners(node.simdTransform, frame, W, H)
                let inView = pts.allSatisfy { $0.x > 0 && $0.x < W && $0.y > 0 && $0.y < H }
                let big = hypot(pts[0].x - pts[3].x, pts[0].y - pts[3].y) > 120
                // a hand (or anyone) over the card hides it from the camera, not from the desk
                let covered = handCovers(frame, pts + [CGPoint(x: (pts[0].x + pts[3].x) / 2, y: (pts[0].y + pts[3].y) / 2)], W, H)
                guard inView, big, !covered else { absentSince[name] = nil; continue }   // can't judge: keep it as is
                let f = CIFilter(name: "CIPerspectiveCorrection", parameters: [kCIInputImageKey: img,
                    "inputTopLeft": CIVector(cgPoint: pts[0]), "inputTopRight": CIVector(cgPoint: pts[1]),
                    "inputBottomLeft": CIVector(cgPoint: pts[2]), "inputBottomRight": CIVector(cgPoint: pts[3])])
                guard let out = f?.outputImage, let t = thumb(out) else { continue }
                if max(ncc(t, ref), ncc(Array(t.reversed()), ref)) > 0.45 { absentSince[name] = nil }
                else {
                    let since = absentSince[name] ?? frame.timestamp
                    absentSince[name] = since
                    if frame.timestamp - since > 1.0 { show(name, false) }
                }
            }
        }
        // Person segmentation mask (same orientation as the camera image, low-res): any point on a hand?
        func handCovers(_ frame: ARFrame, _ pts: [CGPoint], _ W: CGFloat, _ H: CGFloat) -> Bool {
            guard let seg = frame.segmentationBuffer else { return false }
            CVPixelBufferLockBaseAddress(seg, .readOnly); defer { CVPixelBufferUnlockBaseAddress(seg, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(seg) else { return false }
            let sw = CVPixelBufferGetWidth(seg), sh = CVPixelBufferGetHeight(seg), row = CVPixelBufferGetBytesPerRow(seg)
            let px = base.assumingMemoryBound(to: UInt8.self)
            return pts.contains { p in   // p is CI (y-up) image coords
                let x = Int(p.x / W * CGFloat(sw)), y = Int((H - p.y) / H * CGFloat(sh))
                return x >= 0 && x < sw && y >= 0 && y < sh && px[y * row + x] > 0
            }
        }

        func refThumb(_ name: String) -> [Float]? {
            if let t = refThumbs[name] { return t }
            let url = name == "joker" ? Model.jokerURL : Model.url(Int(name) ?? 0)
            guard let cg = UIImage(contentsOfFile: url.path)?.cgImage,
                  let t = thumb(CIImage(cgImage: cg)) else { return nil }
            refThumbs[name] = t
            return t
        }
        // 32×44 grey thumbnail (big enough to tell Q/K/J faces apart)
        func thumb(_ im: CIImage) -> [Float]? {
            let tw = 32, th = 44, e = im.extent
            guard e.width > 0, e.height > 0 else { return nil }
            let small = im.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)
                .concatenating(CGAffineTransform(scaleX: CGFloat(tw) / e.width, y: CGFloat(th) / e.height)))
            var px = [UInt8](repeating: 0, count: tw * th * 4)
            ci.render(small, toBitmap: &px, rowBytes: tw * 4, bounds: CGRect(x: 0, y: 0, width: tw, height: th),
                      format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            return stride(from: 0, to: px.count, by: 4).map { Float(px[$0]) + Float(px[$0 + 1]) + Float(px[$0 + 2]) }
        }
        // normalized cross-correlation: 1 = same picture, ~0 = unrelated; ignores lighting changes
        func ncc(_ a: [Float], _ b: [Float]) -> Float {
            let ma = a.reduce(0, +) / Float(a.count), mb = b.reduce(0, +) / Float(b.count)
            var num: Float = 0, da: Float = 0, db: Float = 0
            for k in a.indices { let x = a[k] - ma, y = b[k] - mb; num += x * y; da += x * x; db += y * y }
            return da > 0 && db > 0 ? num / (da * db).squareRoot() : 0
        }

        // ---- Joker = your whole setup: every panel, laid out around the Joker ----
        // Offsets are in the Joker's frame (x right, -z away from you). "Save setup" records where your
        // individual cards' panels sit relative to the Joker right now.
        static let defaultSetup: [[Float]] = [[-0.22, 0, -0.04], [0, 0, -0.12], [0.22, 0, -0.04], [0.40, 0, 0.02]]
        func setupOffsets() -> [[Float]] {
            (UserDefaults.standard.array(forKey: "setup") as? [[Float]]) ?? Self.defaultSetup
        }
        func makeSetupNode() -> SCNNode {
            let node = SCNNode()
            let outline = SCNPlane(width: Model.cardWidth * 1.06, height: Model.cardWidth * 88 / 63 * 1.06)
            outline.firstMaterial?.diffuse.contents = UIColor(red: 1, green: 0.31, blue: 0.71, alpha: 0.35)
            let o = SCNNode(geometry: outline); o.eulerAngles.x = -.pi / 2
            node.addChildNode(o)
            for (i, off) in setupOffsets().enumerated() where i < Panel.all.count {
                let child = makeCardNode("\(i)", outline: false)
                child.simdPosition = simd_float3(off[0], off[1], off[2])
                child.name = "setup-\(i)"
                node.addChildNode(child)
            }
            return node
        }
        func saveSetup() {
            guard let j = cardNodes["joker"], shown.contains("joker") else { return }
            var offs = setupOffsets()
            let inv = simd_inverse(j.simdWorldTransform)
            for (name, n) in cardNodes where name != "joker" && shown.contains(name) {
                guard let i = Int(name), i < offs.count else { continue }
                let p = inv * simd_float4(n.simdWorldPosition, 1)
                offs[i] = [p.x, 0, p.z]
                j.childNode(withName: "setup-\(i)", recursively: false)?.simdPosition = simd_float3(p.x, 0, p.z)
            }
            UserDefaults.standard.set(offs, forKey: "setup")
            model.status = "Setup saved ✓"
        }

        func makeCardNode(_ name: String, outline showOutline: Bool = true) -> SCNNode {
            let node = SCNNode()
            let size = CGSize(width: Model.cardWidth, height: Model.cardWidth * 88 / 63)

            // teal outline hugging the card
            let outline = SCNPlane(width: size.width * 1.06, height: size.height * 1.06)
            outline.firstMaterial?.diffuse.contents = Look.accent.withAlphaComponent(0.3)
            let o = SCNNode(geometry: outline); o.eulerAngles.x = -.pi / 2
            if showOutline { node.addChildNode(o) }

            // panel standing up behind the card's top edge
            let pw: CGFloat = 0.14, ph: CGFloat = 0.09
            let panel = SCNPlane(width: pw, height: ph)
            panel.cornerRadius = 0.006
            let m = panel.firstMaterial!
            let i = Int(name) ?? 0
            m.diffuse.contents = Panel.for(i).scene()
            m.diffuse.contentsTransform = SCNMatrix4Translate(SCNMatrix4MakeScale(1, -1, 1), 0, 1, 0) // SpriteKit is y-up
            m.isDoubleSided = true
            m.lightingModel = .constant
            let p = SCNNode(geometry: panel)
            // pivot at the panel's bottom edge so it grows upward, never into the desk
            p.pivot = SCNMatrix4MakeTranslation(0, -Float(ph / 2), 0)
            p.position = SCNVector3(0, 0.005, -Float(size.height / 2) - 0.01)
            screens.append(p)
            // always turn to face you (around the vertical axis only, so it stays upright)
            let face = SCNBillboardConstraint(); face.freeAxes = .Y
            p.constraints = [face]
            if let sid = Panel.for(i).stream {
                // your Mac, live: a bigger 16:10 screen, fed by deskcast on the Mac
                let mw: CGFloat = 0.26, mh: CGFloat = 0.1625
                let plane = SCNPlane(width: mw, height: mh)
                plane.cornerRadius = 0.004
                let mm = plane.firstMaterial!
                mm.diffuse.contents = MacLink.shared.last[sid] ?? MacLink.placeholder
                mm.lightingModel = .constant; mm.isDoubleSided = true
                MacLink.shared.add(mm, sid)
                p.geometry = plane
                let bez = SCNPlane(width: mw + 0.008, height: mh + 0.008); bez.cornerRadius = 0.007
                bez.firstMaterial?.diffuse.contents = Look.glass; bez.firstMaterial?.lightingModel = .constant
                bez.firstMaterial?.isDoubleSided = true
                let bn = SCNNode(geometry: bez); bn.position.z = -0.0015; bn.renderingOrder = -1
                p.addChildNode(bn)
                p.pivot = SCNMatrix4MakeTranslation(0, -Float(mh / 2), 0)
                p.name = "sid-\(sid)"
                // ◀ window name ▶ bar above the screen: air-tap to flip through your Mac's windows
                let bar = SCNPlane(width: mw, height: 0.028); bar.cornerRadius = 0.004
                bar.firstMaterial?.diffuse.contents = MacBar(sid)
                bar.firstMaterial?.diffuse.contentsTransform = SCNMatrix4Translate(SCNMatrix4MakeScale(1, -1, 1), 0, 1, 0)
                bar.firstMaterial?.lightingModel = .constant; bar.firstMaterial?.isDoubleSided = true
                let b = SCNNode(geometry: bar); b.position = SCNVector3(0, Float(mh / 2) + 0.02, 0)
                p.addChildNode(b)
                MacLink.shared.start()
            }
            // card 1 = a real 3D chart standing on the card; the rest = flat panels
            if Panel.for(i).lines.isEmpty { let c = Chart3D.node(); chart = c; node.addChildNode(c) } else { node.addChildNode(p) }
            refThumbs[name] = nil   // card may have been re-taught
            return node
        }

    }
}

// One look for every panel: dark glass, white type, one accent (visionOS-style: legible over any background).
enum Look {
    static let glass = UIColor(white: 0.07, alpha: 0.80)
    static let ink = UIColor.white
    static let dim = UIColor(white: 1, alpha: 0.62)
    static let chip = UIColor(white: 1, alpha: 0.14)
    static let accent = UIColor(red: 0.36, green: 0.90, blue: 0.80, alpha: 1)
    static let bold = "AvenirNext-Bold", medium = "AvenirNext-Medium"
}

// A live line graph (random walk) so the panel visibly updates.
final class GraphScene: SKScene {
    var values: [CGFloat] = Array(repeating: 0.5, count: 60)
    let line = SKShapeNode(), title = SKLabelNode(text: "Live · card 1")
    var last: TimeInterval = 0

    override init(size: CGSize) {
        super.init(size: size)
        backgroundColor = Look.glass
        line.strokeColor = Look.accent
        line.lineWidth = 6; line.lineJoin = .round
        addChild(line)
        title.fontName = Look.bold; title.fontSize = 40
        title.fontColor = Look.ink
        title.horizontalAlignmentMode = .left
        title.position = CGPoint(x: 30, y: size.height - 60)
        addChild(title)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func update(_ t: TimeInterval) {
        guard t - last > 0.08 else { return }
        last = t
        values.removeFirst()
        values.append(min(0.95, max(0.05, values.last! + .random(in: -0.07...0.07))))
        let p = CGMutablePath(), w = size.width - 60, h = size.height - 130
        for (i, v) in values.enumerated() {
            let pt = CGPoint(x: 30 + w * CGFloat(i) / CGFloat(values.count - 1), y: 30 + h * v)
            i == 0 ? p.move(to: pt) : p.addLine(to: pt)
        }
        line.path = p
    }
}

// Which panel each taught card opens, in teaching order. Sample content for now.
struct Panel {
    let name: String
    let lines: [String]
    static let all = [
        Panel(name: "Live chart", lines: []),
        Panel(name: "Mac screen", lines: ["mac"]),
        Panel(name: "Calendar", lines: ["[Time] [Event]", "[Time] [Event]", "[Time] [Event]"]),
        Panel(name: "Notifications", lines: ["Messages: [Preview]", "GitHub: [Preview]", "Mail: [Preview]"]),
        Panel(name: "Mac window 1", lines: ["mac"]),   // windows listed in ~/.config/deskcast/windows on the Mac
        Panel(name: "Mac window 2", lines: ["mac"]),
    ]
    // What card i shows: chosen in the Mac app, else teaching order.
    static var assign: [String: Int] = UserDefaults.standard.dictionary(forKey: "assign") as? [String: Int] ?? [:]
    static func `for`(_ card: Int) -> Panel {
        let k = assign["\(card)"] ?? card
        return all[(k % all.count + all.count) % all.count]
    }
    static func set(_ card: Int, _ panel: Int) {
        assign["\(card)"] = panel; UserDefaults.standard.set(assign, forKey: "assign")
    }
    // stream number deskcast sends for this panel: 0 = whole screen, 1… = the windows
    var stream: Int? { name == "Mac screen" ? 0 : name.hasPrefix("Mac window ") ? Int(name.dropFirst(11)) : nil }
    func scene() -> SKScene {
        if lines.isEmpty { return GraphScene(size: CGSize(width: 700, height: 450)) }
        if name == "Calendar" { return CalendarScene(size: CGSize(width: 700, height: 450)) }
        if name == "Notifications" { return NotifScene(size: CGSize(width: 700, height: 450)) }
        let s = SKScene(size: CGSize(width: 700, height: 450))
        s.backgroundColor = Look.glass
        let ink = Look.ink
        let title = SKLabelNode(text: name)
        title.fontName = Look.bold; title.fontSize = 44; title.fontColor = Look.dim
        title.horizontalAlignmentMode = .left; title.position = CGPoint(x: 30, y: 370)
        s.addChild(title)
        for (k, l) in lines.enumerated() {
            let n = SKLabelNode(text: l)
            n.fontName = Look.medium; n.fontSize = 36; n.fontColor = ink
            n.horizontalAlignmentMode = .left; n.position = CGPoint(x: 30, y: 280 - CGFloat(k) * 80)
            s.addChild(n)
        }
        return s
    }
}

// 3D bar chart (sample data) sitting on the card. Real geometry, so you can walk around it.
enum Chart3D {
    static let data: [[Float]] = [[0.3, 0.5, 0.4, 0.8], [0.2, 0.6, 0.5, 0.7], [0.4, 0.3, 0.7, 0.9]]  // ponytail: sample, swap for real data
    static func node() -> SCNNode {
        let root = SCNNode()
        let teal = UIColor(red: 0.06, green: 0.46, blue: 0.43, alpha: 1)
        let colors = [teal, UIColor(red: 0.49, green: 0.83, blue: 0.99, alpha: 1), UIColor(red: 0.77, green: 0.71, blue: 0.99, alpha: 1)]
        let gap: Float = 0.016, w: CGFloat = 0.011, maxH: Float = 0.08
        let base = SCNBox(width: 0.075, height: 0.002, length: 0.06, chamferRadius: 0.002)
        base.firstMaterial?.diffuse.contents = UIColor(white: 1, alpha: 0.85)
        let b = SCNNode(geometry: base); b.position.y = 0.001
        root.addChildNode(b)
        for (r, row) in data.enumerated() {
            for (c, v) in row.enumerated() {
                let h = CGFloat(v * maxH)
                let box = SCNBox(width: w, height: h, length: w, chamferRadius: 0.001)
                box.firstMaterial?.diffuse.contents = colors[r]
                box.firstMaterial?.lightingModel = .physicallyBased
                let n = SCNNode(geometry: box)
                n.position = SCNVector3(Float(c) * gap - 1.5 * gap, Float(h / 2) + 0.002, Float(r) * gap - gap)
                root.addChildNode(n)
            }
        }
        root.runAction(.repeatForever(.rotateBy(x: 0, y: .pi * 2, z: 0, duration: 20)))  // slow turn until pinch lands
        return root
    }
}

// Latest Messages / Mail / GitHub from the Mac (deskcast runs mac/notifs.sh every 30 s).
final class NotifScene: SKScene {
    static let all = NSHashTable<NotifScene>.weakObjects()
    var rows: [SKLabelNode] = []
    override init(size: CGSize) {
        super.init(size: size)
        backgroundColor = Look.glass
        let title = SKLabelNode(text: "Notifications")
        title.fontName = Look.bold; title.fontSize = 44; title.fontColor = Look.dim
        title.horizontalAlignmentMode = .left; title.position = CGPoint(x: 30, y: 370)
        addChild(title)
        for k in 0..<3 {
            let n = SKLabelNode(text: "")
            n.fontName = Look.medium; n.fontSize = 28; n.fontColor = Look.ink
            n.horizontalAlignmentMode = .left; n.position = CGPoint(x: 30, y: 280 - CGFloat(k) * 90)
            n.numberOfLines = 2; n.preferredMaxLayoutWidth = 640; n.verticalAlignmentMode = .center
            addChild(n); rows.append(n)
        }
        NotifScene.all.add(self)
        show(MacLink.shared.notifs)
        MacLink.shared.start()
    }
    required init?(coder: NSCoder) { fatalError() }
    func show(_ lines: [String]) {
        let ls = lines.isEmpty ? ["Waiting for your Mac…"] : lines
        for (k, r) in rows.enumerated() { r.text = k < ls.count ? ls[k] : "" }
    }
}

// Today's and tomorrow's events from the iPhone calendar.
// A panel scene with buttons you can tap in the air (named SKNodes).
protocol Tappable: SKScene { func tap(_ name: String) }

// ◀ name ▶ above a Mac screen: air-tap the arrows to switch which window it shows
final class MacBar: SKScene, Tappable {
    static let all = NSHashTable<MacBar>.weakObjects()
    let sid: Int
    let title = SKLabelNode(text: "")
    init(_ sid: Int) {
        self.sid = sid
        super.init(size: CGSize(width: 930, height: 100))
        backgroundColor = Look.glass
        for (n, x, t) in [("prev", 60.0, "◀"), ("next", 870.0, "▶")] {
            let b = SKShapeNode(rectOf: CGSize(width: 100, height: 80), cornerRadius: 16)
            b.fillColor = Look.chip; b.strokeColor = .clear
            b.name = n; b.position = CGPoint(x: x, y: 50)
            let l = SKLabelNode(text: t); l.fontSize = 44; l.fontName = Look.bold; l.verticalAlignmentMode = .center
            b.addChild(l); addChild(b)
        }
        title.text = MacBar.short(MacLink.shared.titles[sid] ?? (sid == 0 ? "Whole screen" : "Window \(sid)"))
        title.fontName = Look.bold; title.fontSize = 36; title.fontColor = .white
        title.verticalAlignmentMode = .center; title.position = CGPoint(x: 465, y: 50)
        addChild(title)
        MacBar.all.add(self)
    }
    required init?(coder: NSCoder) { fatalError() }
    func tap(_ name: String) { MacLink.shared.send("\(name) \(sid)") }
    // "Privacy & Security (System Settings)" → "System Settings", capped so it never runs under the arrows
    static func short(_ t: String) -> String {
        var s = t
        if let o = t.lastIndex(of: "("), t.hasSuffix(")") { s = String(t[t.index(after: o)..<t.index(before: t.endIndex)]) }
        return s.count > 30 ? String(s.prefix(29)) + "…" : s
    }
}

func button(_ text: String, name: String, at p: CGPoint) -> SKShapeNode {
    let b = SKShapeNode(rectOf: CGSize(width: 170, height: 64), cornerRadius: 32)
    b.name = name; b.position = p; b.lineWidth = 0
    let l = SKLabelNode(text: text)
    l.fontName = Look.bold; l.fontSize = 28; l.verticalAlignmentMode = .center; l.name = name
    b.addChild(l)
    return b
}

final class CalendarScene: SKScene, Tappable {
    let store = EKEventStore()
    var last: TimeInterval = -100
    var day = 0   // 0 today, 1 tomorrow
    var buttons: [SKShapeNode] = []
    func tap(_ name: String) {
        day = name == "tomorrow" ? 1 : 0
        last = -100
        styleButtons()
    }
    func styleButtons() {
        for b in buttons {
            let on = (b.name == "tomorrow") == (day == 1)
            b.fillColor = on ? Look.accent : Look.chip
            (b.children.first as? SKLabelNode)?.fontColor = on ? UIColor(white: 0.05, alpha: 1) : .white
        }
    }
    var labels: [SKLabelNode] = []

    override init(size: CGSize) {
        super.init(size: size)
        backgroundColor = Look.glass
        let title = SKLabelNode(text: "Calendar")
        title.fontName = Look.bold; title.fontSize = 44
        title.fontColor = Look.dim
        title.horizontalAlignmentMode = .left; title.position = CGPoint(x: 30, y: 370)
        addChild(title)
        buttons = [button("Today", name: "today", at: CGPoint(x: 410, y: 385)), button("Tomorrow", name: "tomorrow", at: CGPoint(x: 595, y: 385))]
        buttons.forEach { addChild($0) }
        styleButtons()
        for k in 0..<4 {
            let n = SKLabelNode(text: k == 0 ? "Loading…" : "")
            n.fontName = Look.medium; n.fontSize = 32
            n.fontColor = Look.ink
            n.horizontalAlignmentMode = .left; n.position = CGPoint(x: 30, y: 290 - CGFloat(k) * 72)
            addChild(n); labels.append(n)
        }
        store.requestFullAccessToEvents { ok, _ in
            if !ok { DispatchQueue.main.async { self.labels[0].text = "Allow calendar in Settings" } }
            else { self.last = -100 }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func update(_ t: TimeInterval) {
        guard t - last > 60 else { return }
        last = t
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return }
        let now = Date(), cal = Calendar.current
        let dayStart = cal.date(byAdding: .day, value: day, to: cal.startOfDay(for: now))!
        let start = day == 0 ? now : dayStart
        let end = cal.date(byAdding: .day, value: 1, to: dayStart)!
        let events = store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: nil))
            .filter { !$0.isAllDay }.sorted { $0.startDate < $1.startDate }.prefix(4)
        let f = DateFormatter(); f.dateFormat = "h:mm a"
        for (k, l) in labels.enumerated() {
            if k < events.count { let e = events[events.index(events.startIndex, offsetBy: k)]; l.text = "\(f.string(from: e.startDate))  \(e.title ?? "")" }
            else { l.text = k == 0 && events.isEmpty ? (day == 0 ? "Nothing else today" : "Nothing tomorrow") : "" }
        }
    }
}

// Receives your Mac screen from deskcast (Bonjour _ardesk._tcp): 4-byte length + JPEG, repeated.
final class MacLink {
    static let shared = MacLink()
    var materials: [Int: NSHashTable<SCNMaterial>] = [:]
    var last: [Int: UIImage] = [:]
    var browser: NWBrowser?, conn: NWConnection?
    var tries = 0
    let q = DispatchQueue(label: "maclink")
    var titles: [Int: String] = [:]
    var lastLook = ""
    var notifs: [String] = []
    var onAssign: ((Int) -> Void)?
    var onLive: ((Bool) -> Void)?
    // Live View on the Mac (for FaceTime demos): stream this screen ~12 fps while the Mac asks for it.
    var liveOn = false, liveBusy = false, liveLast: CFTimeInterval = 0
    let liveCI = CIContext()
    func setLive(_ on: Bool) {   // main thread
        guard on != liveOn else { return }
        let r = RPScreenRecorder.shared()
        liveOn = on; onLive?(on)
        guard on else { r.stopCapture(); return }
        r.startCapture(handler: { sb, type, _ in
            guard type == .video, self.liveOn, !self.liveBusy, let px = sb.imageBuffer else { return }
            let t = CACurrentMediaTime(); guard t - self.liveLast > 0.08 else { return }
            self.liveLast = t; self.liveBusy = true
            let ci = CIImage(cvPixelBuffer: px), k = 720 / ci.extent.width
            let small = ci.transformed(by: CGAffineTransform(scaleX: k, y: k))
            guard let jpg = self.liveCI.jpegRepresentation(of: small, colorSpace: CGColorSpaceCreateDeviceRGB(),
                      options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.55]),
                  let c = self.conn else { self.liveBusy = false; return }
            // drop frames while one is still sending, so the picture never lags behind
            c.send(content: Data(("live " + jpg.base64EncodedString() + "\n").utf8), completion: .contentProcessed { _ in self.liveBusy = false })
        }, completionHandler: { err in
            if err != nil { DispatchQueue.main.async { self.liveOn = false; self.onLive?(false) } }
        })
    }
    // One frame of the real screen (camera + panels + buttons) via ReplayKit in-app capture, sent to the Mac.
    func sendShot() {
        let r = RPScreenRecorder.shared()
        guard !r.isRecording, !liveOn else { return }
        var sent = false
        r.startCapture(handler: { sb, type, _ in
            guard type == .video, !sent, let px = sb.imageBuffer else { return }
            sent = true
            let ci = CIImage(cvPixelBuffer: px), k = 900 / ci.extent.width
            let small = ci.transformed(by: CGAffineTransform(scaleX: k, y: k))
            if let cg = CIContext().createCGImage(small, from: small.extent),
               let jpg = UIImage(cgImage: cg).jpegData(compressionQuality: 0.7) { self.send("shot " + jpg.base64EncodedString()) }
            DispatchQueue.main.async { r.stopCapture() }
        })
    }
    // Tell the Mac app which cards exist (photo + what each shows) so you can choose there.
    func sendCards() {
        q.async {
            guard self.conn != nil else { return }
            self.send("panels " + Panel.all.map(\.name).joined(separator: "|"))
            for i in Model.savedCards() {
                guard let img = UIImage(contentsOfFile: Model.url(i).path) else { continue }
                let w: CGFloat = 180, h = w * img.size.height / max(img.size.width, 1)
                let small = UIGraphicsImageRenderer(size: CGSize(width: w, height: h)).image { _ in img.draw(in: CGRect(x: 0, y: 0, width: w, height: h)) }
                let k = Panel.assign["\(i)"] ?? i
                if let jpg = small.jpegData(compressionQuality: 0.7) { self.send("card \(i) \(k) " + jpg.base64EncodedString()) }
            }
        }
    }
    func send(_ line: String) {
        if line.hasPrefix("look") { lastLook = line }
        conn?.send(content: Data((line + "\n").utf8), completion: .contentProcessed { _ in })
    }
    func add(_ m: SCNMaterial, _ sid: Int) {
        if materials[sid] == nil { materials[sid] = .weakObjects() }
        materials[sid]?.add(m)
    }
    static let placeholder: UIImage = UIGraphicsImageRenderer(size: CGSize(width: 800, height: 500)).image { ctx in
        UIColor(white: 0.07, alpha: 1).setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 500))
        let c = NSMutableParagraphStyle(); c.alignment = .center
        ("Connecting to your Mac…" as NSString).draw(in: CGRect(x: 40, y: 190, width: 720, height: 60), withAttributes:
            [.font: UIFont(name: "AvenirNext-Bold", size: 40)!, .foregroundColor: UIColor.white, .paragraphStyle: c])
        ("Keep AR Desk running on the Mac (menu bar)" as NSString).draw(in: CGRect(x: 40, y: 255, width: 720, height: 50), withAttributes:
            [.font: UIFont(name: "AvenirNext-Medium", size: 26)!, .foregroundColor: UIColor(white: 1, alpha: 0.6), .paragraphStyle: c])
    }

    // Back on screen (after a prompt, lock or app switch): the old link and Bonjour browse may be dead; start fresh.
    func wake() {
        q.async {
            if let c = self.conn {   // only a dead link gets replaced; one still connecting is left alone
                switch c.state { case .ready, .preparing, .setup: return; default: break }
            }
            print("link: wake → reconnect")
            self.conn?.cancel(); self.conn = nil
            self.browser?.cancel(); self.browser = nil
            DispatchQueue.main.async { self.start() }
        }
    }
    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_ardesk._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { results, _ in
            guard self.conn == nil, !results.isEmpty else { return }
            self.retry()
        }
        b.start(queue: q)
        browser = b
    }
    func connect(_ e: NWEndpoint) {
        let c = NWConnection(to: e, using: .tcp)
        c.stateUpdateHandler = { st in
            switch st {
            case .ready:
                c.send(content: Data(deskcastToken.utf8), completion: .contentProcessed { _ in })   // prove it's Zac's phone
                if !self.lastLook.isEmpty { c.send(content: Data((self.lastLook + "\n").utf8), completion: .contentProcessed { _ in }) }
                self.readFrame(c)
                self.sendCards()
            case .waiting:
                c.cancel()   // this path (e.g. loopback/AWDL copy of the service) can't reach it: try the next one
            case .failed, .cancelled:
                print("link: \(st)")
                DispatchQueue.main.async { self.setLive(false) }
                if self.conn === c { self.conn = nil }
                self.q.asyncAfter(deadline: .now() + 2) { if self.conn == nil { self.retry() } }
            default: break
            }
        }
        conn = c
        c.start(queue: q)
    }
    // Bonjour lists the Mac once per network path; cycle through them until one connects
    func retry() {
        guard let rs = browser?.browseResults, !rs.isEmpty else { return }
        let r = Array(rs)[tries % rs.count]; tries += 1
        connect(r.endpoint)
    }
    // packet: 1-byte stream id, 4-byte big-endian length, JPEG
    func readFrame(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 5, maximumLength: 5) { head, _, done, err in
            guard let head, head.count == 5, err == nil, !done else { print("link: head fail err=\(String(describing: err)) done=\(done) n=\(head?.count ?? -1)"); c.cancel(); return }
            let sid = Int(head[head.startIndex])
            let n = Int(head.dropFirst().withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
            if n == 0 { self.readFrame(c); return }   // empty packet: nothing to show, keep the link
            c.receive(minimumIncompleteLength: n, maximumLength: n) { body, _, done, err in
                guard let body, err == nil, !done else { print("link: body fail sid=\(sid) n=\(n) err=\(String(describing: err)) done=\(done)"); c.cancel(); return }
                if sid == 0xF3 {   // Mac Live View opened ("1") or closed ("0")
                    let on = body.first == UInt8(ascii: "1")
                    DispatchQueue.main.async { self.setLive(on) }
                } else if sid == 0xF2 {   // the Mac asks for a screenshot of this screen (UI checks from the Mac)
                    DispatchQueue.main.async { self.sendShot() }
                } else if sid == 0xF1 {   // "assign CARD PANEL" from the Mac app
                    let p = String(decoding: body, as: UTF8.self).split(separator: " ")
                    if p.count == 3, p[0] == "assign", let c = Int(p[1]), let k = Int(p[2]) {
                        DispatchQueue.main.async { Panel.set(c, k); self.onAssign?(c) }
                    }
                } else if sid == 0xF0 {   // notification lines for the Notifications card
                    let lines = String(decoding: body, as: UTF8.self).split(separator: "\n").map(String.init)
                    self.notifs = lines
                    DispatchQueue.main.async { NotifScene.all.allObjects.forEach { $0.show(lines) } }
                } else if sid >= 0x80 {   // title packet: what window this stream shows
                    let t = String(decoding: body, as: UTF8.self)
                    self.titles[sid - 0x80] = t
                    DispatchQueue.main.async { MacBar.all.allObjects.filter { $0.sid == sid - 0x80 }.forEach { $0.title.text = MacBar.short(t) } }
                } else if let img = UIImage(data: body) {
                    self.last[sid] = img
                    let mats = self.materials[sid]?.allObjects ?? []
                    DispatchQueue.main.async { mats.forEach { $0.diffuse.contents = img } }
                }
                self.readFrame(c)
            }
        }
    }
}
