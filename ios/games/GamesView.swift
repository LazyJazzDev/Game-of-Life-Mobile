import MetalKit
import SwiftUI
import UniformTypeIdentifiers

private final class GameMetalView: MTKView {
  let renderer = DemoRenderer()
  private var start = CGPoint.zero
  private var pointerDown = false
  // Last two-finger pan position forwarded to the game.
  private var panPoint = CGPoint.zero
  override init(frame: CGRect, device: MTLDevice?) {
    super.init(frame: frame, device: device)
    isMultipleTouchEnabled = true
    let pinch = UIPinchGestureRecognizer(target: self, action: #selector(magnify(_:)))
    addGestureRecognizer(pinch)
    let pan = UIPanGestureRecognizer(target: self, action: #selector(pan(_:)))
    pan.minimumNumberOfTouches = 2
    pan.maximumNumberOfTouches = 2
    addGestureRecognizer(pan)
  }
  required init(coder: NSCoder) { fatalError() }
  private func send(_ kind: Int, _ point: CGPoint, _ value: Double = 0) {
    guard bounds.width > 0 && bounds.height > 0 else { return }
    renderer.input(kind, x: point.x / bounds.width, y: point.y / bounds.height, value: value)
  }
  func smokeSizeTap(_ axis: Int) {
    guard bounds.height > bounds.width else { return }
    // Exercise the normal input -> readout -> native popover path in portrait.
    let bottom = max(bounds.width * 0.05, (window?.safeAreaInsets.bottom ?? 0) + 12)
    let point = CGPoint(
      x: bounds.width * 0.435,
      y: bounds.height - bottom - bounds.width * (axis == 1 ? 0.07875 : 0.02125))
    send(1, point)
    send(2, point)
  }
  // Taps a point given as fractions of the view, for store screenshots.
  func smokeTap(_ x: Double, _ y: Double) {
    let point = CGPoint(x: bounds.width * x, y: bounds.height * y)
    send(1, point)
    send(2, point)
  }

  #if targetEnvironment(simulator) || GOL_AGENT_DIAGNOSTICS
    // Use the real pinch input path to frame repeatable store captures.
    func smokeZoom(_ scale: Double) {
      guard scale.isFinite && scale > 0 else { return }
      send(6, CGPoint(x: bounds.midX, y: bounds.midY), scale)
    }
  #endif

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
    guard event?.allTouches?.count == 1, let touch = touches.first else {
      cancelPointer()
      return
    }
    start = touch.location(in: self)
    pointerDown = true
    send(1, start)
  }
  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
    if pointerDown, let touch = touches.first { send(0, touch.location(in: self)) }
  }
  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
    guard pointerDown, let touch = touches.first else { return }
    let end = touch.location(in: self)
    send(2, end)
    pointerDown = false
  }
  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { cancelPointer() }
  private func cancelPointer() {
    if pointerDown {
      renderer.input(5, x: 0, y: 0, value: 0)
      renderer.input(5, x: 0, y: 0, value: 1)
      pointerDown = false
    }
  }
  func cancelForResize() {
    // Focus loss clears both mouse buttons in the shared game input layer.
    // Cancelling only pointerDown leaves a two-finger pan held across a fold.
    for gesture in gestureRecognizers ?? [] {
      gesture.isEnabled = false
      gesture.isEnabled = true
    }
    renderer.input(5, x: 0, y: 0, value: 0)
    renderer.input(5, x: 0, y: 0, value: 1)
    pointerDown = false
    panPoint = .zero
  }

  @objc private func magnify(_ gesture: UIPinchGestureRecognizer) {
    cancelPointer()
    // Ending touches report the remaining finger, not the midpoint; moving the
    // pointer there would pan the grid by the difference.
    guard gesture.state == .began || gesture.state == .changed else { return }
    send(6, gesture.location(in: self), gesture.scale)
    gesture.scale = 1
  }
  @objc private func pan(_ gesture: UIPanGestureRecognizer) {
    cancelPointer()
    let point = gesture.location(in: self)
    if gesture.state == .began {
      panPoint = point
      send(1, point, 1)
    } else if gesture.state == .changed {
      panPoint = point
      send(0, point)
    } else {
      // Release where the pan last was, for the same reason as the pinch.
      send(2, panPoint, 1)
    }
  }
}

// Phones and closed foldables use upright portrait; iPad and fully open
// foldables follow system orientation. Locked-page icons still follow gravity.
private final class GameCanvasView: UIView {
  let metal = GameMetalView(frame: .zero, device: nil)
  private weak var lockedScene: UIWindowScene?
  private var entryOrientation: UIInterfaceOrientation = .portrait
  private var iconAngle: CGFloat?
  private var bottomControlInset: CGFloat?
  private var cutoutInsets: [CGFloat]?
  private var controlExtentLimit: CGFloat?
  private var controlPixelSize: CGFloat?
  private var hasHinge = false
  private var hingeExpanded = false
  private var controlOcclusions: [CGRect]?
  private weak var layoutScreen: UIScreen?
  private var layoutSmokeRows: [[String: Any]] = []
  // The short edge, in points, beyond which controls stop growing (iPad).
  private static let maxControlExtent: CGFloat = 560

  override init(frame: CGRect) {
    super.init(frame: frame)
    isMultipleTouchEnabled = true
    addSubview(metal)
    if #available(iOS 27.1, *) {
      addInteraction(UIHingeInteraction { [weak self] _, update in
        guard let self, let hinge = update.hinge else { return }
        // Preserve the last known state during transient hierarchy migration.
        self.hasHinge = true
        self.hingeExpanded = hinge.status == .fullyOpen
        self.applyOrientationPolicy()
        self.setNeedsLayout()
      })
    }
    registerForTraitChanges([UITraitDisplayScale.self]) { (self: GameCanvasView, _: UITraitCollection) in
      self.setNeedsLayout()
    }
  }
  required init?(coder: NSCoder) { fatalError() }

  override func layoutSubviews() {
    super.layoutSubviews()
    let previousOcclusions = controlOcclusions
    let screen = window?.screen
    let surfaceChanged = metal.bounds.size != bounds.size || layoutScreen !== screen
    if surfaceChanged {
      metal.cancelForResize()
      layoutScreen = screen
    }
    if let screen, metal.contentScaleFactor != screen.scale {
      metal.contentScaleFactor = screen.scale
    }
    metal.frame = bounds
#if targetEnvironment(simulator)
    if let value = ProcessInfo.processInfo.environment["LONGMARCH_CAPTURE_CELL_PIXELS"],
      let pixels = Float(value), pixels.isFinite, pixels > 0 {
      metal.renderer.setGameCaptureCellPixels(pixels)
    }
#endif
    if let window, bounds.height > 0 {
      // Read the window inset: this view deliberately ignores SwiftUI safe
      // areas so its own inset can be zero. Keep an extra finger-sized gap.
      let safeBottom = convert(
        CGPoint(x: window.bounds.midX, y: window.bounds.maxY - window.safeAreaInsets.bottom),
        from: window
      ).y
      let homeInset = max(0, bounds.maxY - safeBottom)
      let fraction = homeInset > 0 ? (homeInset + 12) / bounds.height : 0
      if bottomControlInset != fraction {
        bottomControlInset = fraction
        metal.renderer.setGameBottomControlInset(Float(fraction))
      }
      // Any screen cutout (Dynamic Island, notch) widens the safe area on its edge.
      let safe = convert(window.bounds.inset(by: window.safeAreaInsets), from: window)
      let insets = [
        max(0, safe.minX - bounds.minX) / bounds.width, max(0, safe.minY - bounds.minY) / bounds.height,
        max(0, bounds.maxX - safe.maxX) / bounds.width,
      ]
      if cutoutInsets != insets {
        cutoutInsets = insets
        metal.renderer.setGameCutoutInsetsLeft(Float(insets[0]), top: Float(insets[1]), right: Float(insets[2]))
      }
      if hasHinge {
        // Match Harmony's 40 vp controls: UIKit points track display density,
        // unlike a fraction of the changing folded/unfolded screen width.
        let pixels = 40 * window.screen.scale
        if controlPixelSize != pixels {
          controlPixelSize = pixels
          metal.renderer.setGameControlPixelSize(Float(pixels))
        }
      }
      if #available(iOS 27.1, *), hasHinge, bounds.width > 0 {
        // UIKit supplies actual camera/system exclusions in this view's
        // coordinates, including interactive margins, on either display.
        let regions = reservedRegions(kind: .occlusion).filter { $0.isActive }.map { region in
          CGRect(x: region.frame.minX / bounds.width, y: region.frame.minY / bounds.height,
                 width: region.frame.width / bounds.width, height: region.frame.height / bounds.height)
        }
        if controlOcclusions != regions {
          controlOcclusions = regions
          metal.renderer.setGameControlOcclusions(regions.map { NSValue(cgRect: $0) })
        }
      }
      let limit = Self.maxControlExtent / bounds.height
      if controlExtentLimit != limit {
        controlExtentLimit = limit
        metal.renderer.setGameControlExtentLimit(Float(limit))
      }
      if surfaceChanged || previousOcclusions != controlOcclusions,
        ProcessInfo.processInfo.environment["LONGMARCH_SMOKE_LAYOUT"] != nil
      {
        layoutSmokeRows.append([
          "width_points": bounds.width, "height_points": bounds.height,
          "scale": window.screen.scale, "foldable": hasHinge,
          "occlusions": (controlOcclusions ?? []).map { String(describing: $0) },
          "control_pixels": controlPixelSize ?? 0,
          "renderer": String(describing: ObjectIdentifier(metal.renderer)),
          "screen": String(describing: ObjectIdentifier(window.screen)),
        ])
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
          .appendingPathComponent("LayoutSmoke.json")
        try? JSONSerialization.data(withJSONObject: layoutSmokeRows).write(to: url)
      }
    }
  }

  override func safeAreaInsetsDidChange() {
    super.safeAreaInsetsDidChange()
    setNeedsLayout()
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    setNeedsLayout()
    if window != nil,
      ProcessInfo.processInfo.environment["LONGMARCH_SMOKE_ORIENTATION"] != nil
    {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
        self?.checkOrientationLock()
      }
    }
    if window == nil {
      stopOrientationTracking()
    } else {
      applyOrientationPolicy()
    }
  }

  private func applyOrientationPolicy() {
    let rotates = traitCollection.userInterfaceIdiom == .pad || hingeExpanded
    if rotates {
      stopOrientationTracking()
      GameAppDelegate.orientationMask = .all
      window?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
      metal.renderer.setGameIconRotation(0)
    } else if lockedScene == nil, traitCollection.userInterfaceIdiom == .phone,
      let scene = window?.windowScene
    {
      entryOrientation = .portrait
      lockedScene = scene
      GameAppDelegate.orientationMask = .portrait
      scene.windows.first(where: { $0.isKeyWindow })?.rootViewController?
        .setNeedsUpdateOfSupportedInterfaceOrientations()
      scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
      UIDevice.current.beginGeneratingDeviceOrientationNotifications()
      NotificationCenter.default.addObserver(
        self, selector: #selector(deviceDidRotate),
        name: UIDevice.orientationDidChangeNotification, object: nil)
      deviceDidRotate()

    }
  }

  func stopOrientationTracking() {
    guard let scene = lockedScene else { return }
    NotificationCenter.default.removeObserver(
      self, name: UIDevice.orientationDidChangeNotification, object: nil)
    UIDevice.current.endGeneratingDeviceOrientationNotifications()
    lockedScene = nil
    iconAngle = nil
    GameAppDelegate.orientationMask = GameAppDelegate.defaultOrientations
    scene.windows.first(where: { $0.isKeyWindow })?.rootViewController?
      .setNeedsUpdateOfSupportedInterfaceOrientations()
  }

  private func angle(for orientation: UIInterfaceOrientation) -> CGFloat {
    switch orientation {
    case .landscapeLeft: return .pi / 2
    case .landscapeRight: return -.pi / 2
    case .portraitUpsideDown: return .pi
    default: return 0
    }
  }

  @objc func deviceDidRotate() {
    // Supply sensor directions in headless smoke runs; production uses the
    // real device notification even while interface rotation is locked.
    switch ProcessInfo.processInfo.environment["LONGMARCH_SMOKE_ORIENTATION"] {
    case "left": updateIcons(for: .landscapeLeft)
    case "right", "exit": updateIcons(for: .landscapeRight)
    case "portrait": updateIcons(for: .portrait)
    default: updateIcons(for: UIDevice.current.orientation)
    }
  }

  private func updateIcons(for deviceOrientation: UIDeviceOrientation) {
#if targetEnvironment(simulator)
    // Store fixtures must not inherit the simulator's last sensor direction.
    let environment = ProcessInfo.processInfo.environment
    if environment["LONGMARCH_CAPTURE_CELL_PIXELS"] != nil || environment["GOL_STORE_SCENE"] != nil {
      if iconAngle != 0 {
        iconAngle = 0
        metal.renderer.setGameIconRotation(0)
      }
      return
    }
#endif
    guard lockedScene != nil else { return }
    let upright: UIInterfaceOrientation
    switch deviceOrientation {
    case .portrait: upright = .portrait
    case .portraitUpsideDown: upright = .portraitUpsideDown
    case .landscapeLeft: upright = .landscapeRight
    case .landscapeRight: upright = .landscapeLeft
    default: return  // Flat/unknown devices keep the last useful icon orientation.
    }
    // Framebuffer coordinates point down: compensate the device turn instead
    // of applying the window-orientation transform to the icon a second time.
    let radians = angle(for: entryOrientation) - angle(for: upright)
    guard iconAngle != radians else { return }
    iconAngle = radians
    metal.renderer.setGameIconRotation(Float(radians))
  }

  // Exercise the actual UIWindowScene rotation policy. Conventional phones
  // reject this request; foldable phones accept it and relayout the canvas.
  private func checkOrientationLock() {
    guard let scene = window?.windowScene else { return }
    let before = scene.interfaceOrientation
    let beforeBounds = bounds
    let requested: UIInterfaceOrientationMask = before == .portrait ? .landscapeRight : .portrait
    var rejected = false
    var rejection = ""
    scene.requestGeometryUpdate(.iOS(interfaceOrientations: requested)) { error in
      rejected = true
      rejection = error.localizedDescription
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      guard let self, self.window?.windowScene === scene else { return }
      var gestureController = self.window?.rootViewController
      while let child = gestureController?.childForScreenEdgesDeferringSystemGestures {
        gestureController = child
      }
      let result: [String: Any] = [
        "defers_bottom_gestures": gestureController?.preferredScreenEdgesDeferringSystemGestures
          .contains(.bottom) ?? false,
        "rotation_rejected": rejected,
        "rotation_error": rejection,
        "foldable_policy": self.hingeExpanded,
        "interface_portrait": scene.interfaceOrientation == .portrait,
        "control_pixel_size": self.controlPixelSize ?? 0,
        "screen_scale": self.window?.screen.scale ?? 0,
        "interface_unchanged": scene.interfaceOrientation == before,
        "bounds_unchanged": self.bounds == beforeBounds,
        "view_transform_identity": self.metal.transform.isIdentity,
        "canvas_fills_window": self.window.map {
          self.convert(self.bounds, to: $0).integral == $0.bounds.integral
        } ?? false,
        "icon_angle": self.iconAngle ?? 0,
        "bottom_control_margin_points": (self.bottomControlInset ?? 0) * self.bounds.height,
        "window_bottom_safe_area_points": self.window?.safeAreaInsets.bottom ?? 0,
      ]
      let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("OrientationSmoke.json")
      try? JSONSerialization.data(withJSONObject: result).write(to: url)
      if ProcessInfo.processInfo.environment["LONGMARCH_SMOKE_ORIENTATION"] == "exit" {
        self.stopOrientationTracking()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: requested))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
          let restored = ["rotation_restored": scene.interfaceOrientation != before]
          let exitURL = url.deletingLastPathComponent().appendingPathComponent(
            "OrientationExitSmoke.json")
          try? JSONSerialization.data(withJSONObject: restored).write(to: exitURL)
        }
      }
    }
  }
}

private struct GridDimensionPicker: View {
  let axis: Int
  @State var value: Double
  let apply: (Int) -> Void
  let close: () -> Void

  var body: some View {
    VStack(spacing: 16) {
      HStack {
        Text(axis == 1 ? LocalizedStringKey("Grid width") : "Grid height").font(.headline)
        Spacer()
        Button("Done") {
          apply(Int(value))
          close()
        }
      }
      HStack {
        Text("\(Int(value))").font(.title2.monospacedDigit())
        Spacer()
        Stepper(
          "Adjust by one cell",
          value: Binding(
            get: { Int(value) },
            set: {
              value = Double($0)
              apply($0)
            }),
          in: 2...256
        ).labelsHidden()
      }
      Slider(value: $value, in: 2...256, step: 1) { editing in
        // Keep the native thumb responsive; resize the grid once the user
        // finishes scrubbing instead of rebuilding thousands of cells per move.
        if !editing { apply(Int(value)) }
      }
      .accessibilityLabel(axis == 1 ? LocalizedStringKey("Grid width") : "Grid height")
      .accessibilityValue("\(Int(value))")
      HStack {
        Text("2")
        Spacer()
        Text("256")
      }.font(.caption).foregroundStyle(.secondary)
    }.padding(20)
  }
}

private struct PatternFile: Identifiable {
  let url: URL
  let modified: Date
  var id: URL { url }
  var name: String { url.deletingPathExtension().lastPathComponent }
}

// Conventional iPhone and closed foldables always use upright portrait.
// Device orientation remains available to its icons without rotating the UIWindow.
// Fully open foldables follow system rotation. iPad rotates freely: the App Store requires all four orientations from apps
// that support multitasking, and its layout follows the window's short edges.
@MainActor
final class GameAppDelegate: NSObject, UIApplicationDelegate {
  static let defaultOrientations: UIInterfaceOrientationMask =
    UIDevice.current.userInterfaceIdiom == .pad ? .all : .portrait
  static var orientationMask = defaultOrientations

  func application(
    _ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?
  ) -> UIInterfaceOrientationMask {
    Self.orientationMask
  }
}

// The prepared resource folder: the game's shaders and patterns (Info.plist
// LongMarchGameResources, generated by prepare_resources.py).
enum GameResources {
  static let url = Bundle.main.resourceURL!.appendingPathComponent(
    Bundle.main.object(forInfoDictionaryKey: "LongMarchGameResources") as? String ?? "GameResources")
}

// A named pattern from the built-in Life Lexicon library (game/patterns/library.json).
struct BuiltinPattern: Decodable, Identifiable {
  let name: String
  let category: String
  let width: Int
  let height: Int
  let period: Int?
  let speed: String?
  let rle: String
  var id: String { category + ":" + name }

  static let categories: [(id: String, title: String)] = [
    ("still", String(localized: "Still lifes")), ("oscillator", String(localized: "Oscillators")),
    ("spaceship", String(localized: "Spaceships")), ("gun", String(localized: "Guns")),
    ("puffer", String(localized: "Puffers and rakes")), ("methuselah", String(localized: "Methuselahs")),
    ("other", String(localized: "Other structures")),
  ]

  static let all: [BuiltinPattern] = {
    struct Document: Decodable { let patterns: [BuiltinPattern] }
    guard
      let data = try? Data(contentsOf: GameResources.url.appendingPathComponent("Patterns/library.json")),
      let document = try? JSONDecoder().decode(Document.self, from: data)
    else { return [] }
    return document.patterns
  }()

  var detail: String {
    var parts: [String] = []
    if let speed {
      parts.append(
        speed.replacingOccurrences(of: " diagonal", with: " " + String(localized: "diagonal"))
          .replacingOccurrences(of: " orthogonal", with: " " + String(localized: "orthogonal"))
          .replacingOccurrences(of: " oblique", with: " " + String(localized: "oblique")))
    }
    if let period, period > 1 { parts.append("p\(period)") }
    parts.append("\(width)×\(height)")
    return parts.joined(separator: " · ")
  }

  // Life .cells text for the run-length encoded cells.
  var cells: String {
    var rows: [String] = []
    var row = ""
    var count = ""
    for c in rle {
      if c.isNumber {
        count.append(c)
        continue
      }
      let n = Int(count) ?? 1
      count = ""
      switch c {
      case "b": row += String(repeating: ".", count: n)
      case "o": row += String(repeating: "O", count: n)
      case "$", "!":
        rows.append(row)
        if c == "$" { rows.append(contentsOf: Array(repeating: "", count: n - 1)) }
        row = ""
      default: break
      }
      if c == "!" { break }
    }
    let lines = rows.map { $0.padding(toLength: width, withPad: ".", startingAt: 0) }
    return "!Name: \(name)\n!Life Lexicon (Stephen A. Silver et al.), adapted under CC BY-SA 3.0: https://creativecommons.org/licenses/by-sa/3.0/\n" + lines.joined(separator: "\n") + "\n"
  }
}

// Life patterns saved inside the app, listed before the system document picker.
private enum PatternLibrary {
  static var isStoreCapture: Bool {
    #if targetEnvironment(simulator)
      return ProcessInfo.processInfo.environment["LONGMARCH_CAPTURE_CELL_PIXELS"] != nil
    #else
      return false
    #endif
  }

  static var directory: URL {
    let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Patterns", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }

  static func files() -> [PatternFile] {
    // Screenshot fixtures must not expose or depend on existing simulator saves.
    // Leave those files intact; only the fixture's listing is empty.
    if isStoreCapture { return [] }
    let urls =
      (try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    return urls.filter { $0.pathExtension.lowercased() == "cells" }.map { url in
      let modified =
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        ?? .distantPast
      return PatternFile(url: url, modified: modified)
    }.sorted { $0.modified > $1.modified }
  }

  // A file in the library, without directories or reserved characters.
  static func url(named name: String) -> URL? {
    var base = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if base.lowercased().hasSuffix(".cells") { base.removeLast(6) }
    base = base.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|")).joined(separator: "_")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return base.isEmpty ? nil : directory.appendingPathComponent(base).appendingPathExtension("cells")
  }
}

private struct PatternLibraryView: View {
  let saving: Bool
  let choose: (URL) -> Void
  let system: () -> Void
  let cancel: () -> Void
  @State private var files = PatternLibrary.files()
  @State private var name = Self.captureSaveName ?? ("Life " + Date().formatted(
    .verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)",
      timeZone: .current, calendar: .current)))
  private static var captureSaveName: String? {
    let env = ProcessInfo.processInfo.environment
    guard env["LONGMARCH_CAPTURE_PANEL"] == "save",
      let value = env["LONGMARCH_CAPTURE_SAVE_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
      !value.isEmpty else { return nil }
    return value
  }
  @State private var replacing: URL?
  @State private var query = ""
  @State private var folderQuery = ""
  // Smoke runs can open a folder directly with LONGMARCH_SMOKE_FOLDER.
  @State private var path = ProcessInfo.processInfo.environment["LONGMARCH_SMOKE_FOLDER"].map { [$0] } ?? []

  // The folder of the patterns the user saved; the others are built-in categories.
  private static let mine = "mine"

  private static func matches(_ name: String, _ query: String) -> Bool {
    query.isEmpty || name.localizedCaseInsensitiveContains(query)
  }

  var body: some View {
    NavigationStack(path: $path) {
      root
        .navigationTitle(saving ? LocalizedStringKey("Save Pattern") : "Open Pattern")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
          if saving {
            ToolbarItem(placement: .confirmationAction) {
              Button("Save", action: save).disabled(PatternLibrary.url(named: name) == nil)
            }
          }
        }
        .navigationDestination(for: String.self) { folder($0) }
    }
    .preferredColorScheme(.dark)
    .statusBarHidden(PatternLibrary.isStoreCapture)
    .alert(
      "Replace Pattern?", isPresented: Binding(get: { replacing != nil }, set: { if !$0 { replacing = nil } })
    ) {
      Button("Cancel", role: .cancel) { replacing = nil }
      Button("Replace", role: .destructive) {
        if let url = replacing { choose(url) }
        replacing = nil
      }
    } message: {
      Text("“\(replacing?.deletingPathExtension().lastPathComponent ?? "")” already exists. Do you want to replace it?")
    }
  }

  @ViewBuilder private var root: some View {
    if saving {
      List {
        Section {
          TextField("File name", text: $name).submitLabel(.done).onSubmit(save)
        }
        savedSection(files, header: String(localized: "My Patterns"))
        systemSection
      }
    } else {
      List {
        if query.isEmpty {
          Section {
            folderLink(Self.mine, title: String(localized: "My Patterns"), count: files.count, symbol: "folder.fill.badge.person.crop")
            ForEach(BuiltinPattern.categories, id: \.id) { category in
              folderLink(
                category.id, title: category.title,
                count: BuiltinPattern.all.filter { $0.category == category.id }.count, symbol: "folder.fill")
            }
          }
        } else {
          let saved = files.filter { Self.matches($0.name, query) }
          if !saved.isEmpty { savedSection(saved, header: String(localized: "My Patterns") + " · \(saved.count)") }
          ForEach(BuiltinPattern.categories, id: \.id) { category in
            let items = builtins(category.id, query)
            if !items.isEmpty {
              Section("\(category.title) · \(items.count)") { ForEach(items) { builtinRow($0) } }
            }
          }
        }
        systemSection
      }
      .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search patterns")
    }
  }

  // One folder of the open sheet: the saved patterns or a built-in category.
  private func folder(_ id: String) -> some View {
    let title = id == Self.mine ? String(localized: "My Patterns") : BuiltinPattern.categories.first { $0.id == id }?.title ?? id
    return List {
      if id == Self.mine {
        let saved = files.filter { Self.matches($0.name, folderQuery) }
        if saved.isEmpty && folderQuery.isEmpty {
          Text("No saved patterns yet").foregroundStyle(.secondary)
        }
        savedRows(saved)
      } else {
        ForEach(builtins(id, folderQuery)) { builtinRow($0) }
      }
    }
    .navigationTitle(title)
    .searchable(text: $folderQuery, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search patterns")
    .onAppear { folderQuery = "" }
  }

  private func builtins(_ category: String, _ query: String) -> [BuiltinPattern] {
    BuiltinPattern.all.filter { $0.category == category && Self.matches($0.name, query) }
  }

  private func folderLink(_ id: String, title: String, count: Int, symbol: String) -> some View {
    NavigationLink(value: id) {
      HStack(spacing: 12) {
        Image(systemName: symbol).foregroundStyle(.tint)
        Text(title).foregroundStyle(Color(uiColor: .label))
        Spacer()
        Text("\(count)").foregroundStyle(Color(uiColor: .secondaryLabel)).monospacedDigit()
      }
    }
  }

  private func savedSection(_ saved: [PatternFile], header: String) -> some View {
    Section(header) {
      if saved.isEmpty {
        Text("No saved patterns yet").foregroundStyle(.secondary)
      }
      savedRows(saved)
    }
  }

  private func savedRows(_ saved: [PatternFile]) -> some View {
    ForEach(saved) { file in
      Button {
        if saving { replacing = file.url } else { choose(file.url) }
      } label: {
        HStack(spacing: 12) {
          Image(systemName: "doc.text").foregroundStyle(.tint)
          VStack(alignment: .leading, spacing: 2) {
            Text(file.name).foregroundStyle(Color(uiColor: .label)).lineLimit(1)
            Text(file.modified, format: .dateTime.year().month().day().hour().minute())
              .font(.footnote).foregroundStyle(Color(uiColor: .secondaryLabel))
          }
        }
      }
    }
    .onDelete { offsets in
      for index in offsets { try? FileManager.default.removeItem(at: saved[index].url) }
      files = PatternLibrary.files()
    }
  }

  private func builtinRow(_ pattern: BuiltinPattern) -> some View {
    Button {
      openBuiltin(pattern)
    } label: {
      HStack(spacing: 12) {
        Image(systemName: "square.grid.3x3.fill").foregroundStyle(.tint)
        VStack(alignment: .leading, spacing: 2) {
          Text(pattern.name).foregroundStyle(Color(uiColor: .label)).lineLimit(1)
          Text(pattern.detail).font(.footnote).foregroundStyle(Color(uiColor: .secondaryLabel))
        }
      }
    }
  }

  private var systemSection: some View {
    Section {
      Button(saving ? LocalizedStringKey("Save to Files…") : "Open from Files…", action: system)
    } footer: {
      if !saving { Text("Built-in patterns are adapted from the Life Lexicon by Stephen A. Silver et al. and licensed under [CC BY-SA 3.0](https://creativecommons.org/licenses/by-sa/3.0/).") }
    }
  }

  private func openBuiltin(_ pattern: BuiltinPattern) {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("Builtin.cells")
    do {
      try pattern.cells.write(to: url, atomically: true, encoding: .utf8)
      choose(url)
    } catch {
      cancel()
    }
  }

  private func save() {
    guard let url = PatternLibrary.url(named: name) else { return }
    if FileManager.default.fileExists(atPath: url.path) { replacing = url } else { choose(url) }
  }
}

private struct DesktopGameView: UIViewRepresentable {
  let agent: LifeAgent
  let active: Bool
  var status: (Double, String?) -> Void
  final class Coordinator: NSObject, UIDocumentPickerDelegate,
    UIPopoverPresentationControllerDelegate
  {
    weak var view: GameMetalView?
    var error: (String?) -> Void = { _ in }
    private var exporting = false
    private var temporary: URL?
    private weak var sizePopover: UIViewController?
    private var sizeOrientationObserver: NSObjectProtocol?
    private weak var library: UIViewController?
    private var libraryHandled = false
    private var smokePatternLoaded = false
    private var captureStarted = false

    private func recordCaptureReady(_ panel: String = "canvas") {
      #if targetEnvironment(simulator)
      let env = ProcessInfo.processInfo.environment
      guard let token = env["LONGMARCH_CAPTURE_TOKEN"], captureStarted else { return }
      let proof: [String: Any] = ["token": token, "pattern": env["LONGMARCH_CAPTURE_PATTERN"] ?? "",
        "panel": panel, "ready": true]
      let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("store-capture-ready.json")
      if let data = try? JSONSerialization.data(withJSONObject: proof, options: .sortedKeys) {
        try? data.write(to: url, options: .atomic)
      }
      #endif
    }

    func captureAfterFirstFrame() {
      guard !captureStarted,
        ProcessInfo.processInfo.environment["LONGMARCH_CAPTURE_PATTERN"] != nil
      else { return }
      captureStarted = true
      view?.renderer.requestFileAction(1)
    }

    func confirmDestructiveAction(_ action: Int, request:UInt64) {
      guard let view, let root = view.window?.rootViewController,
        root.presentedViewController == nil
      else {
        view?.renderer.completeConfirmation(false, request:request)
        return
      }
      let reset = action == 1
      let builtin = action == 3
      let alert = UIAlertController(
        title: NSLocalizedString(reset ? "Reset canvas?" : builtin ? "Load a random built-in pattern?" : "Randomize canvas?", comment: ""),
        message: NSLocalizedString(reset ? "This will clear all cells on the canvas." : builtin ? "This will replace the canvas with a randomly selected built-in pattern." : "This will replace all cells with a new random pattern.", comment: ""),
        preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: ""), style: .cancel) { [weak view] _ in
        view?.renderer.completeConfirmation(false, request:request)
      })
      alert.addAction(UIAlertAction(title: NSLocalizedString(reset ? "Reset" : builtin ? "Load" : "Randomize", comment: ""), style: .destructive) { [weak view] _ in
        view?.renderer.completeConfirmation(true, request:request)
      })
      root.present(alert, animated: true)
    }

    func requestSize(_ axis: Int, value: Int, bounds: CGRect) {
      guard let view, let root = view.window?.rootViewController,
        root.presentedViewController == nil
      else { return }
      let content = GridDimensionPicker(
        axis: axis, value: Double(value),
        apply: { [weak view] value in
          view?.renderer.setGridDimension(axis, value: value)
        },
        close: { [weak self] in
          self?.sizePopover?.dismiss(animated: true)
          self?.stopSizeOrientationObserver()
        })
      let controller = UIHostingController(rootView: content)
      controller.modalPresentationStyle = .popover
      controller.preferredContentSize = CGSize(width: min(340, view.bounds.width - 24), height: 216)
      if let popover = controller.popoverPresentationController {
        // Point at the center of the rendered slider, wherever the rail sits.
        popover.sourceView = view
        popover.sourceRect = CGRect(
          x: bounds.minX * view.bounds.width, y: bounds.minY * view.bounds.height,
          width: bounds.width * view.bounds.width, height: bounds.height * view.bounds.height)
        popover.permittedArrowDirections = .any
        popover.delegate = self
      }
      sizePopover = controller
      root.present(controller, animated: true)
      if view.traitCollection.userInterfaceIdiom == .pad {
        // Turning an iPad moves the slider out from under the popover arrow.
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        let start = UIDevice.current.orientation
        sizeOrientationObserver = NotificationCenter.default.addObserver(
          forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
          let now = UIDevice.current.orientation
          guard now.isPortrait || now.isLandscape, now != start else { return }
          self?.sizePopover?.dismiss(animated: true)
          self?.stopSizeOrientationObserver()
        }
      }
    }

    private func stopSizeOrientationObserver() {
      guard let observer = sizeOrientationObserver else { return }
      NotificationCenter.default.removeObserver(observer)
      UIDevice.current.endGeneratingDeviceOrientationNotifications()
      sizeOrientationObserver = nil
    }

    func adaptivePresentationStyle(
      for controller: UIPresentationController,
      traitCollection: UITraitCollection
    ) -> UIModalPresentationStyle { controller.presentedViewController === library ? .automatic : .none }

    // Open and save start in the in-app pattern library; the system document
    // picker is one link away. Dismissing the library cancels the request.
    func request(_ action: Int) {
      guard let view, let root = view.window?.rootViewController, root.presentedViewController == nil
      else {
        cancel()
        return
      }
      if action == 3 {
        guard let pattern = BuiltinPattern.all.randomElement() else {
          view.renderer.completeFile("") { [weak self] _ in self?.error(NSLocalizedString("Built-in patterns are unavailable.", comment:"")) }
          return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("RandomBuiltin.cells")
        do {
          try pattern.cells.write(to:url,atomically:true,encoding:.utf8)
          view.renderer.completeFile(url.path) { [weak self] message in self?.error(message) }
        } catch {
          view.renderer.completeFile("") { [weak self] _ in self?.error(error.localizedDescription) }
        }
        return
      }
      // LONGMARCH_SMOKE_PATTERN opens a built-in pattern by name instead of the library.
      if action == 1, !smokePatternLoaded,
        let name = ProcessInfo.processInfo.environment["LONGMARCH_CAPTURE_PATTERN"]
          ?? ProcessInfo.processInfo.environment["LONGMARCH_SMOKE_PATTERN"],
        let pattern = BuiltinPattern.all.first(where: { $0.name == name })
      {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Builtin.cells")
        if (try? pattern.cells.write(to: url, atomically: true, encoding: .utf8)) != nil {
          smokePatternLoaded = true
          view.renderer.completeFile(url.path) { [weak self] message in
            guard let self else { return }
            self.error(message)
            guard message == nil, self.captureStarted else { return }
            let env = ProcessInfo.processInfo.environment
            if let text = env["LONGMARCH_CAPTURE_CELL_PIXELS"], let pixels = Float(text), pixels > 0 {
              self.view?.renderer.setGameCaptureCellPixels(pixels)
            }
            if let text = env["LONGMARCH_CAPTURE_ZOOM"], let zoom = Double(text),
              zoom.isFinite, zoom > 0
            {
              self.view?.renderer.input(6, x: 0.5, y: 0.5, value: min(10, zoom))
            }
            // Explicit live device exercise; frozen store scenes remain unchanged.
            if env["LONGMARCH_LIVE_LIGHTNING"] == "1" {
              self.view?.renderer.agentCommand("{\"action\":\"speed\",\"value\":3}") { [weak self] _ in
                self?.view?.renderer.agentCommand("{\"action\":\"play\",\"value\":1}") { _ in }
              }
            }
            if let panel = env["LONGMARCH_CAPTURE_PANEL"], panel == "library" || panel == "save" {
              self.view?.renderer.requestFileAction(panel == "save" ? 2 : 1)
            }
            if let value = env["LONGMARCH_CAPTURE_STEPS_PER_FRAME"], let steps = Int32(value),
              let valueFrames = env["LONGMARCH_CAPTURE_FRAMES"], let frames = Int32(valueFrames) {
              self.view?.renderer.captureGameLightning(steps, frames: frames) { ok in
                let proof: [String:Any] = ["ok":ok,"stepsPerFrame":steps,"frames":frames,
                  "generation":Int(steps)*Int(frames),"finalFrameFirstGeneration":Int(steps)*(Int(frames)-1)+1,
                  "frozenTemporalFrame":true]
                let url=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0]
                  .appendingPathComponent("store-lightning-evidence.json")
                if let data=try? JSONSerialization.data(withJSONObject:proof,options:.sortedKeys) {
                  try? data.write(to:url,options:.atomic)
                }
                if ok { self.recordCaptureReady() }
              }
            } else if env["LONGMARCH_CAPTURE_PANEL"] == nil {
              self.recordCaptureReady()
            }
          }
          return
        }
      }
      libraryHandled = false
      let content = PatternLibraryView(
        saving: action == 2,
        choose: { [weak self] url in self?.finishLibrary { self?.complete(url) } },
        system: { [weak self] in self?.finishLibrary { self?.systemRequest(action) } },
        cancel: { [weak self] in self?.finishLibrary { self?.cancel() } })
      let controller = UIHostingController(rootView: content)
      if view.traitCollection.userInterfaceIdiom == .pad {
        // A centered floating panel on iPad; a resizable bottom sheet on iPhone.
        controller.modalPresentationStyle = .formSheet
        controller.preferredContentSize = CGSize(width: 540, height: 620)
      } else if let sheet = controller.sheetPresentationController {
        sheet.detents = [.medium(), .large()]
        sheet.prefersGrabberVisible = true
      }
      controller.presentationController?.delegate = self
      library = controller
      root.present(controller, animated: true) { [weak self] in
        self?.recordCaptureReady(action == 2 ? "save" : "library")
      }
    }

    private func finishLibrary(_ next: @escaping () -> Void) {
      libraryHandled = true
      if let library { library.dismiss(animated: true, completion: next) } else { next() }
    }

    func presentationControllerDidDismiss(_ controller: UIPresentationController) {
      if controller.presentedViewController === sizePopover { stopSizeOrientationObserver() }
      guard controller.presentedViewController === library, !libraryHandled else { return }
      libraryHandled = true
      cancel()
    }

    private func complete(_ url: URL) {
      view?.renderer.completeFile(url.path) { [weak self] message in self?.error(message) }
    }

    private func systemRequest(_ action: Int) {
      guard let view, let root = view.window?.rootViewController else { return }
      if action == 2 {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Life.cells")
        temporary = url
        view.renderer.completeFile(url.path) { [weak self] message in
          guard let self else { return }
          if let message {
            self.error(message)
            return
          }
          self.exporting = true
          let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
          picker.delegate = self
          root.present(picker, animated: true)
        }
      } else {
        exporting = false
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.delegate = self
        root.present(picker, animated: true)
      }
    }
    func documentPicker(
      _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
    ) {
      if exporting {
        cleanup()
        return
      }
      guard let url = urls.first else {
        cancel()
        return
      }
      let scoped = url.startAccessingSecurityScopedResource()
      view?.renderer.completeFile(url.path) { [weak self] message in
        if scoped { url.stopAccessingSecurityScopedResource() }
        self?.error(message)
      }
    }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
      if !exporting { cancel() }
      cleanup()
    }
    private func cancel() { view?.renderer.completeFile("") { _ in } }
    private func cleanup() {
      if let temporary { try? FileManager.default.removeItem(at: temporary) }
      temporary = nil
    }
  }
  func makeCoordinator() -> Coordinator { Coordinator() }
  func makeUIView(context: Context) -> GameCanvasView {
    let canvas = GameCanvasView(frame: .zero)
    let view = canvas.metal
    context.coordinator.view = view
    agent.renderer = view.renderer
    view.renderer.canvasLayoutChanged = { [weak agent] bounds, inset in
      guard let agent else { return }
      if agent.canvasBounds != bounds { agent.canvasBounds = bounds }
      if abs(agent.rulerInset-inset) > 0.0001 { agent.rulerInset = inset }
    }
    context.coordinator.error = { status(0, $0) }
    view.renderer.confirmationRequest = { [weak coordinator = context.coordinator] action, request in
      coordinator?.confirmDestructiveAction(action, request:request)
    }
    view.renderer.fileRequest = { [weak coordinator = context.coordinator] action in
      coordinator?.request(action)
    }
    view.renderer.sizeRequest = { [weak coordinator = context.coordinator] axis, value, bounds in
      coordinator?.requestSize(axis, value: value, bounds: bounds)
    }
    view.renderer.start(view: view, resources: GameResources.url) {
      [weak coordinator = context.coordinator] _, _, fps, _, _, _, frames, error in
      status(fps, error)
      if error == nil && frames > 0 { coordinator?.captureAfterFirstFrame() }
    }
    if let file = ProcessInfo.processInfo.environment["LONGMARCH_SMOKE_FILE"] {
      // Opens the pattern library the way the open/save buttons do, for screenshots.
      let delay = Double(ProcessInfo.processInfo.environment["LONGMARCH_SMOKE_FILE_DELAY"] ?? "1") ?? 1
      DispatchQueue.main.asyncAfter(deadline: .now() + max(1, delay)) { [weak coordinator = context.coordinator] in
        coordinator?.request(file == "save" ? 2 : 1)
      }
    }
    if let axis = ProcessInfo.processInfo.environment["LONGMARCH_SMOKE_SIZE_PICKER"] {
      DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak view] in
        view?.smokeSizeTap(axis == "height" ? 2 : 1)
      }
    }
    // LONGMARCH_SMOKE_TAPS="x,y;x,y" taps view fractions one second apart.
    if let taps = ProcessInfo.processInfo.environment["LONGMARCH_SMOKE_TAPS"] {
      for (i, tap) in taps.split(separator: ";").enumerated() {
        let v = tap.split(separator: ",").compactMap { Double($0) }
        guard v.count == 2 else { continue }
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(i + 1)) { [weak view] in
          view?.smokeTap(v[0], v[1])
        }
      }
    }
    #if targetEnvironment(simulator) || GOL_AGENT_DIAGNOSTICS
      if let value = ProcessInfo.processInfo.environment["LONGMARCH_SMOKE_ZOOM"],
        let scale = Double(value)
      {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak view] in
          view?.smokeZoom(scale)
        }
      }
    #endif
    return canvas
  }
  func updateUIView(_ view: GameCanvasView, context: Context) {
    view.metal.renderer.setActive(active)
    if active { view.deviceDidRotate() }
  }
  static func dismantleUIView(_ view: GameCanvasView, coordinator: Coordinator) {
    view.stopOrientationTracking()
    view.metal.renderer.stop()
  }
}
// UIKit owns presentation position and velocity; SwiftUI only owns the chosen edge.
// Hit testing passes through the canvas except for the actual capsule.
private final class CapsuleOverlayView: UIView {
  weak var capsule: UIView?
  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    guard let capsule else { return nil }
    let frame = capsule.layer.presentation()?.frame ?? capsule.frame
    guard frame.contains(point) else { return nil }
    return capsule.hitTest(CGPoint(x:point.x-frame.minX,y:point.y-frame.minY), with:event)
  }
}

private struct AgentDockingView<Content: View>: UIViewControllerRepresentable {
  let canvas: CGRect
  let inset: CGFloat
  @Binding var top: Bool
  @ViewBuilder var content: () -> Content
  func makeUIViewController(context: Context) -> AgentDockingController<Content> {
    AgentDockingController(content: content())
  }
  func updateUIViewController(_ controller: AgentDockingController<Content>, context: Context) {
    controller.update(content:content(), canvas:canvas, inset:inset, top:top) { top = $0 }
  }
}

private final class AgentDockingController<Content: View>: UIViewController {
  private let host: UIHostingController<Content>
  private var canvas = CGRect.zero
  private var inset: CGFloat = 8
  private var top = false
  private var onDock: (Bool) -> Void = { _ in }
  private var origin = CGPoint.zero
  private var dragging = false
  private var animator: UIViewPropertyAnimator?
  private lazy var pan = UIPanGestureRecognizer(target:self, action:#selector(drag(_:)))
  init(content: Content) { host = UIHostingController(rootView:content); super.init(nibName:nil,bundle:nil) }
  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
  override func loadView() {
    let overlay = CapsuleOverlayView(); overlay.backgroundColor = .clear
    view = overlay
    addChild(host); host.view.backgroundColor = .clear
    host.safeAreaRegions = []
    overlay.addSubview(host.view); host.didMove(toParent:self); overlay.capsule = host.view
    pan.maximumNumberOfTouches = 1
    host.view.addGestureRecognizer(pan)
  }
  private var target: CGPoint {
    CGPoint(x:canvas.midX,y:top ? canvas.minY+27+inset : canvas.maxY-27-inset)
  }
  private func stopAtPresentation() {
    let position = host.view.layer.presentation()?.position ?? host.view.center
    animator?.stopAnimation(true); animator = nil
    host.view.center = position
  }
  func update(content:Content, canvas:CGRect, inset:CGFloat, top:Bool, onDock:@escaping (Bool)->Void) {
    loadViewIfNeeded()
    host.rootView = content; self.onDock = onDock
    let resized = self.canvas != canvas
    let changed = resized || self.inset != inset || self.top != top
    self.canvas = canvas; self.inset = inset; self.top = top
    host.view.bounds.size = CGSize(width:max(100,min(540,canvas.width-32)),height:54)
    if resized {
      stopAtPresentation(); dragging = false
      pan.isEnabled = false; pan.isEnabled = true
      host.view.center = target
    } else if changed && !dragging {
      if animator != nil { settle(velocity:.zero) }
      else { host.view.center = target } // Native ruler inset is already animated.
    }
  }
  private func settle(velocity:CGPoint) {
    stopAtPresentation()
    let destination = target, delta = CGPoint(x:destination.x-host.view.center.x,y:destination.y-host.view.center.y)
    func normalized(_ speed:CGFloat,_ distance:CGFloat)->CGFloat {
      abs(distance) > 1 ? max(-20,min(20,speed/distance)) : 0
    }
    let timing = UISpringTimingParameters(dampingRatio:0.86,
      initialVelocity:CGVector(dx:normalized(velocity.x,delta.x),dy:normalized(velocity.y,delta.y)))
    let motion = UIViewPropertyAnimator(duration:0.45,timingParameters:timing)
    motion.addAnimations { self.host.view.center = destination }
    motion.addCompletion { [weak self, weak motion] _ in
      if self?.animator === motion { self?.animator = nil }
    }
    animator = motion; motion.startAnimation()
  }
  @objc private func drag(_ gesture:UIPanGestureRecognizer) {
    switch gesture.state {
    case .began:
      stopAtPresentation(); dragging = true; origin = host.view.center
    case .changed:
      let offset = gesture.translation(in:view)
      let halfWidth = host.view.bounds.width/2
      host.view.center = CGPoint(
        x:max(canvas.minX+halfWidth,min(canvas.maxX-halfWidth,origin.x+offset.x)),
        y:max(canvas.minY+27,min(canvas.maxY-27,origin.y+offset.y)))
    case .ended, .cancelled:
      dragging = false
      let speed = gesture.state == .ended ? gesture.velocity(in:view) : .zero
      if gesture.state == .ended { top = host.view.center.y+speed.y*0.18 < canvas.midY }
      settle(velocity:speed); onDock(top)
    default: break
    }
  }
}

// The Game of Life page: the hosted desktop game filling the display.
struct GamesView: View {
  @Environment(\.scenePhase) private var phase
  @State private var error: String?
  @StateObject private var agent = LifeAgent()
  @State private var agentVisible = false
  @AppStorage("agent.dockTop") private var agentDockTop = false
  var body: some View {
    ZStack {
    DesktopGameView(agent: agent, active: phase == .active) { _, message in error = message }
      .ignoresSafeArea()
      .defersSystemGestures(on: .bottom)
      .background(.black)
        // Keep the canvas full-screen, but let the sibling chat respect the
        // keyboard safe area. An overlay on the full-screen canvas inherits
        // its unconstrained geometry and can leave the composer under the keyboard.
        GeometryReader { geometry in
          let bounds = agent.canvasBounds
          let canvas = CGRect(x:bounds.minX*geometry.size.width,y:bounds.minY*geometry.size.height,
                              width:bounds.width*geometry.size.width,height:bounds.height*geometry.size.height)
          let inset = 8 + agent.rulerInset*geometry.size.height
          if agentVisible {
            AgentPanel(agent:agent, onCollapse: { agentVisible=false })
            .frame(height:min(540,geometry.size.height*0.72))
            .frame(width:geometry.size.width-16)
            .position(x:geometry.size.width/2,y:geometry.size.height-min(540,geometry.size.height*0.72)/2-30)
          } else {
            AgentDockingView(canvas:canvas,inset:inset,top:$agentDockTop) {
              HStack(spacing:8) {
                if agent.busy {
                  if agent.storeSceneEnabled { FrozenAgentProgress() }
                  else { ProgressView().tint(Color(red:0.61,green:0.84,blue:1)) }
                }
                Button { agentVisible=true } label: {
                  HStack {
                    Text(agent.busy ? agent.progress : agent.outcome.isEmpty ? agent.text("让 Agent 帮你探索…","Explore with Agent…") : agent.outcome)
                      .font(.subheadline).lineLimit(2)
                    Spacer()
                    if !agent.busy { Image(systemName:agent.outcome.isEmpty ? "sparkles" : "bubble.left.and.text.bubble.right") }
                  }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                if agent.busy { Button(agent.text("停止","Stop")) { agent.cancel() }.buttonStyle(.bordered) }
              }.padding(.horizontal,16).frame(minHeight:54)
                .background(agent.busy ? Color(red:0.10,green:0.19,blue:0.27) : Color.black.opacity(0.7),in:Capsule())
                .foregroundStyle(agent.busy ? Color(red:0.78,green:0.91,blue:1) : .white)
            }.frame(width:geometry.size.width,height:geometry.size.height)
          }
        }.ignoresSafeArea(.container)
      }
      .onAppear {
        #if targetEnvironment(simulator)
        if agent.regionReviewScene {
          Task { @MainActor in
            _ = await agent.checkOpenAIRegion()
            agentVisible=true
            let proof:[String:Any] = ["scenario":"mainland","simulatedStorefront":"CHN","decision":agent.openAIRegion.rawValue,"networkRequests":0,"fixture":true]
            let path=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("RegionReviewScene.json")
            try? JSONSerialization.data(withJSONObject:proof,options:.prettyPrinted).write(to:path,options:.atomic)
          }
        }
        if ProcessInfo.processInfo.environment["GOL_STORE_SCENE"] == "ai-glider" {
          Task { @MainActor in
            do { try await agent.prepareStoreScene(); agentVisible=true }
            catch { self.error=error.localizedDescription }
          }
        }
        #endif
        #if targetEnvironment(simulator) || GOL_AGENT_DIAGNOSTICS
          if let prompt=ProcessInfo.processInfo.environment["LONGMARCH_AGENT_SMOKE"] {
            UIApplication.shared.isIdleTimerDisabled=true
            agentVisible=true; agent.consent=true
            DispatchQueue.main.asyncAfter(deadline:.now()+3) { agent.send(prompt) }
          }
        #endif
      }
      .onChange(of:agent.busy) { _,busy in
        if busy { agentVisible=false }
        #if targetEnvironment(simulator) || GOL_AGENT_DIAGNOSTICS
        if ProcessInfo.processInfo.environment["LONGMARCH_AGENT_SMOKE"] != nil {
          UIApplication.shared.isIdleTimerDisabled=busy
        }
        #endif
      }
      .onChange(of:phase) { _,value in if value != .active { agent.cancel() } }
      .alert(
        "Game error", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
      ) {
        Button("OK") { error = nil }
      } message: {
        Text(error ?? "")
      }
  }
}
