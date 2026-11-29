// macosdragfix — move a window by dragging its title band, with no modifiers.
// Workaround for the title-bar drag bug on macOS 27 beta (moves via AX, only when native drag fails).
// Active zone (relative to the window): x in [xoffset, width-xoffset], y in [yoffset, band].
// Leaves the top edge (yoffset) and the corners/sides (xoffset) free for resize.
// A plain click goes to the app. Over buttons, tabs, and fields it stays out,
// including when the hit is a label inside that control.
// ~/.macosdragfix.yml lists extra exclusion areas per app (created if missing).
//
// Usage: macosdragfix [--xoffset N] [--yoffset N] [--band N] [--mod ctrl+cmd] [--takeover N] [--debug]
//   -x/--xoffset  px to keep clear on the left and right   (default 10)
//   -y/--yoffset  px to keep clear from the top edge       (default 8)
//   -b/--band     title-band height from the top edge      (default 34)
//   -m/--mod      required modifier, e.g. ctrl+cmd         (default none)
//   -t/--takeover px of travel before checking whether the native drag moved the window (default 12)
//   -d/--debug    log one line per gesture to stderr
// Env fallback: MACOSDRAGFIX_XOFFSET, MACOSDRAGFIX_YOFFSET, MACOSDRAGFIX_BAND, MACOSDRAGFIX_MOD,
// MACOSDRAGFIX_TAKEOVER, MACOSDRAGFIX_DEBUG=1. MACOSDRAGFIX_FORCE_TAKEOVER=1 skips the native check (testing only).
import Foundation
import ApplicationServices
import CoreGraphics

let env = ProcessInfo.processInfo.environment
var xoffset = CGFloat(env["MACOSDRAGFIX_XOFFSET"].flatMap { Double($0) } ?? 10)
var yoffset = CGFloat(env["MACOSDRAGFIX_YOFFSET"].flatMap { Double($0) } ?? 8)
var band    = CGFloat(env["MACOSDRAGFIX_BAND"].flatMap { Double($0) } ?? 34)
var modStr  = (env["MACOSDRAGFIX_MOD"] ?? "").lowercased()
var takeoverPx = CGFloat(env["MACOSDRAGFIX_TAKEOVER"].flatMap { Double($0) } ?? 12)
var debug = env["MACOSDRAGFIX_DEBUG"] == "1"
let forceTakeover = env["MACOSDRAGFIX_FORCE_TAKEOVER"] == "1"   // testing only

do {
  let a = Array(CommandLine.arguments.dropFirst()); var i = 0
  func val() -> String? { i + 1 < a.count ? a[i+1] : nil }
  while i < a.count {
    switch a[i] {
    case "--xoffset","-x": if let v = val(), let d = Double(v) { xoffset = CGFloat(d) }; i += 1
    case "--yoffset","-y": if let v = val(), let d = Double(v) { yoffset = CGFloat(d) }; i += 1
    case "--band","-b":    if let v = val(), let d = Double(v) { band = CGFloat(d) }; i += 1
    case "--mod","-m":     if let v = val() { modStr = v.lowercased() }; i += 1
    case "--takeover","-t": if let v = val(), let d = Double(v) { takeoverPx = CGFloat(d) }; i += 1
    case "--debug","-d":   debug = true
    default: break
    }
    i += 1
  }
}

let interactiveRoles: Set<String> = [
  "AXButton","AXMenuButton","AXPopUpButton","AXRadioButton","AXCheckBox",
  "AXTextField","AXTextArea","AXSlider","AXComboBox","AXLink","AXStepper",
  "AXDisclosureTriangle","AXSegmentedControl","AXSearchField","AXMenuItem",
  "AXTabButton","AXTab","AXPageTab"
]

@_silgen_name("proc_pidpath")
func proc_pidpath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer, _ buffersize: UInt32) -> Int32

struct ExcludeArea {
  var name = ""
  var x: CGFloat = 0
  var y: CGFloat = 0
  var width: CGFloat?
  var height: CGFloat?
  var right: CGFloat?
  var bottom: CGFloat?
  func contains(_ p: CGPoint, _ size: CGSize) -> Bool {
    let w = width ?? max(0, size.width - x - (right ?? 0))
    let h = height ?? max(0, size.height - y - (bottom ?? 0))
    return p.x >= x && p.y >= y && p.x < x + w && p.y < y + h
  }
}
struct AppRule {
  var name: String
  var bundle = ""
  var xoffset: CGFloat?
  var yoffset: CGFloat?
  var band: CGFloat?
  var exclude: [ExcludeArea] = []
}

let configPath = NSHomeDirectory() + "/.macosdragfix.yml"
let defaultConfig = """
# Per-app rules for macosdragfix. The key is the app name.
# bundle is optional; a window matches the name or the bundle id.
# Areas are points from the window's top-left.
# right / bottom measure from the opposite edges when width / height are omitted.
# band, xoffset, yoffset override the global values for that app.
# A button, field, or tab that Accessibility exposes is always left to the app.
# Edits apply on the next click.

"1Password":
  bundle: com.1password.1password
  exclude:
    - name: search
      x: 248
      y: 0
      right: 8
      height: 48

# Chrome tabs are measured from the live tab strip, so the empty
# title-bar area grows and shrinks with the open tabs. Add an exclude
# only for a control Accessibility does not report.
"""

var appRules: [AppRule] = []
var configMtime: Date?
var idCache: [pid_t: (name: String, bundle: String)] = [:]

func unquote(_ s: String) -> String {
  if s.count >= 2, let a = s.first, let b = s.last,
     (a == "\"" && b == "\"") || (a == "'" && b == "'") {
    return String(s.dropFirst().dropLast())
  }
  return s
}
func splitKV(_ s: String) -> (String, String)? {
  guard let i = s.firstIndex(of: ":") else { return nil }
  let k = String(s[..<i]).trimmingCharacters(in: .whitespaces)
  let v = String(s[s.index(after: i)...]).trimmingCharacters(in: .whitespaces)
  return k.isEmpty ? nil : (k, v)
}
func applyArea(_ area: inout ExcludeArea, _ k: String, _ v: String) {
  if k == "name" { area.name = unquote(v); return }
  guard let n = Double(v) else { return }
  switch k {
  case "x": area.x = CGFloat(n)
  case "y": area.y = CGFloat(n)
  case "width": area.width = CGFloat(n)
  case "height": area.height = CGFloat(n)
  case "right": area.right = CGFloat(n)
  case "bottom": area.bottom = CGFloat(n)
  default: break
  }
}
func parseConfig(_ text: String) -> [AppRule] {
  var apps: [AppRule] = []
  var inExclude = false
  for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
    let line = String(raw)
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
    let indent = line.prefix { $0 == " " }.count
    if indent == 0 {
      inExclude = false
      var name = trimmed
      if name.hasSuffix(":") { name.removeLast() }
      name = unquote(name.trimmingCharacters(in: .whitespaces))
      if !name.isEmpty { apps.append(AppRule(name: name)) }
      continue
    }
    guard !apps.isEmpty else { continue }
    let i = apps.count - 1
    if indent == 2 && trimmed == "exclude:" { inExclude = true; continue }
    if indent == 2, let (k, v) = splitKV(trimmed) {
      inExclude = false
      switch k {
      case "bundle": apps[i].bundle = unquote(v)
      case "xoffset": if let n = Double(v) { apps[i].xoffset = CGFloat(n) }
      case "yoffset": if let n = Double(v) { apps[i].yoffset = CGFloat(n) }
      case "band": if let n = Double(v) { apps[i].band = CGFloat(n) }
      default: break
      }
      continue
    }
    if inExclude && trimmed.hasPrefix("-") {
      var area = ExcludeArea()
      let rest = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
      if let (k, v) = splitKV(String(rest)) { applyArea(&area, k, v) }
      apps[i].exclude.append(area)
      continue
    }
    if inExclude, var area = apps[i].exclude.last, let (k, v) = splitKV(trimmed) {
      applyArea(&area, k, v)
      apps[i].exclude[apps[i].exclude.count - 1] = area
    }
  }
  return apps
}
func loadConfigIfChanged() {
  let fm = FileManager.default
  if !fm.fileExists(atPath: configPath) {
    do {
      try defaultConfig.write(toFile: configPath, atomically: true, encoding: .utf8)
      FileHandle.standardError.write("macosdragfix: wrote \(configPath)\n".data(using: .utf8)!)
    } catch {
      FileHandle.standardError.write("macosdragfix: could not write \(configPath): \(error)\n".data(using: .utf8)!)
    }
  }
  let mtime = (try? fm.attributesOfItem(atPath: configPath)[.modificationDate]) as? Date
  if mtime == configMtime { return }
  configMtime = mtime
  let text = (try? String(contentsOfFile: configPath, encoding: .utf8)) ?? ""
  appRules = parseConfig(text)
}
func appIdentity(_ e: AXUIElement) -> (name: String, bundle: String) {
  var pid: pid_t = 0
  AXUIElementGetPid(e, &pid)
  if let hit = idCache[pid] { return hit }
  var buf = [CChar](repeating: 0, count: 4096)
  var name = ""
  var bundle = ""
  if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 {
    var url = URL(fileURLWithPath: String(cString: buf))
    while url.path != "/" {
      if url.pathExtension == "app" {
        name = url.deletingPathExtension().lastPathComponent
        let info = url.appendingPathComponent("Contents/Info.plist")
        if let data = try? Data(contentsOf: info),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
          bundle = plist["CFBundleIdentifier"] as? String ?? ""
          if let n = plist["CFBundleName"] as? String, !n.isEmpty { name = n }
        }
        break
      }
      url.deleteLastPathComponent()
    }
  }
  let pair = (name, bundle)
  idCache[pid] = pair
  return pair
}
func ruleFor(_ id: (name: String, bundle: String)) -> AppRule? {
  for r in appRules {
    if !r.bundle.isEmpty && r.bundle.caseInsensitiveCompare(id.bundle) == .orderedSame { return r }
    if r.name.caseInsensitiveCompare(id.name) == .orderedSame { return r }
  }
  return nil
}

func role(_ e: AXUIElement) -> String? {
  var v: CFTypeRef?
  if AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &v) == .success { return v as? String }
  return nil
}
func subrole(_ e: AXUIElement) -> String? {
  var v: CFTypeRef?
  if AXUIElementCopyAttributeValue(e, kAXSubroleAttribute as CFString, &v) == .success { return v as? String }
  return nil
}
func parent(_ e: AXUIElement) -> AXUIElement? {
  var v: CFTypeRef?
  if AXUIElementCopyAttributeValue(e, kAXParentAttribute as CFString, &v) == .success,
     let p = v, CFGetTypeID(p) == AXUIElementGetTypeID() { return (p as! AXUIElement) }
  return nil
}
func yieldsToApp(_ start: AXUIElement) -> Bool {
  var e = start
  for _ in 0..<12 {
    if let r = role(e) {
      if r == "AXWindow" || r == "AXApplication" { return false }
      if interactiveRoles.contains(r) { return true }
    }
    if let s = subrole(e), interactiveRoles.contains(s) { return true }
    guard let p = parent(e) else { return false }
    e = p
  }
  return false
}
func children(_ e: AXUIElement) -> [AXUIElement] {
  var v: CFTypeRef?
  guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &v) == .success, let v else { return [] }
  if let a = v as? [AXUIElement], !a.isEmpty { return a }
  guard CFGetTypeID(v) == CFArrayGetTypeID() else { return [] }
  let arr = v as! CFArray
  var out: [AXUIElement] = []
  for i in 0..<CFArrayGetCount(arr) {
    if let p = CFArrayGetValueAtIndex(arr, i) {
      out.append(Unmanaged<AXUIElement>.fromOpaque(p).takeUnretainedValue())
    }
  }
  return out
}
func isChrome(_ id: (name: String, bundle: String)) -> Bool {
  if id.bundle.hasPrefix("com.google.Chrome") { return true }
  return id.name.caseInsensitiveCompare("Google Chrome") == .orderedSame
}
// Real tab and button frames in the title band. The tab strip group itself is
// wider than a tab, so the empty gap after the last tab stays draggable and
// follows how many tabs are open. Chrome nests the radios several groups deep.
// Returns nil when the time budget runs out: the caller then declines the drag
// rather than risk hijacking a tab the scan never saw.
func chromeOccupied(_ window: AXUIElement, _ origin: CGPoint, _ size: CGSize, _ bandH: CGFloat) -> [CGRect]? {
  AXUIElementSetMessagingTimeout(window, 0.15)
  let deadline = Date().addingTimeInterval(0.3)
  var rects: [CGRect] = []
  var queue: [(AXUIElement, Int)] = [(window, 0)]
  var qi = 0
  var seen = 0
  let maxW = min(380, max(120, size.width * 0.7))
  while qi < queue.count && seen < 200 && rects.count < 64 {
    if Date() > deadline { return nil }
    let (e, depth) = queue[qi]
    qi += 1
    seen += 1
    if depth > 12 { continue }
    let r = role(e) ?? ""
    if r == "AXWebArea" || r == "AXTextArea" { continue }
    var below = false
    if let (p, s) = frame(e), s.width > 1, s.height > 1 {
      let relY = p.y - origin.y
      if relY > bandH + 4 { below = true }
      let inBand = relY + s.height > 0 && relY < bandH + 12
      let tab = r == "AXRadioButton" || r == "AXTab" || r == "AXTabButton" || r == "AXPageTab" || r == "AXTabGroup"
      let button = r == "AXButton" || r == "AXPopUpButton" || r == "AXMenuButton"
      if inBand && (tab || button) && s.height < bandH + 30 && s.width < maxW {
        rects.append(CGRect(x: p.x - 2, y: p.y - 2, width: s.width + 4, height: s.height + 4))
        continue
      }
    }
    if below || depth >= 12 { continue }
    for c in children(e) { queue.append((c, depth + 1)) }
  }
  return rects
}
let sysWide: AXUIElement = {
  let e = AXUIElementCreateSystemWide()
  AXUIElementSetMessagingTimeout(e, 0.25)   // a stuck app must not stall the hit test
  return e
}()
func hit(_ p: CGPoint) -> AXUIElement? {
  var e: AXUIElement?
  if AXUIElementCopyElementAtPosition(sysWide, Float(p.x), Float(p.y), &e) == .success { return e }
  return nil
}
func climbToWindow(_ start: AXUIElement) -> AXUIElement? {
  var e = start
  for _ in 0..<15 {
    if let r = role(e), r == (kAXWindowRole as String) { return e }
    var wv: CFTypeRef?
    if AXUIElementCopyAttributeValue(e, kAXWindowAttribute as CFString, &wv) == .success,
       let w = wv, CFGetTypeID(w) == AXUIElementGetTypeID() { return (w as! AXUIElement) }
    var pv: CFTypeRef?
    if AXUIElementCopyAttributeValue(e, kAXParentAttribute as CFString, &pv) == .success,
       let p = pv, CFGetTypeID(p) == AXUIElementGetTypeID() { e = (p as! AXUIElement) } else { break }
  }
  return nil
}
func frame(_ w: AXUIElement) -> (CGPoint, CGSize)? {
  var pv: CFTypeRef?; var sv: CFTypeRef?
  guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &pv) == .success,
        AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sv) == .success else { return nil }
  var p = CGPoint.zero; var s = CGSize.zero
  AXValueGetValue(pv as! AXValue, .cgPoint, &p); AXValueGetValue(sv as! AXValue, .cgSize, &s)
  return (p, s)
}
func setPos(_ w: AXUIElement, _ p: CGPoint) {
  var pt = p
  if let v = AXValueCreate(.cgPoint, &pt) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) }
}
func modOK(_ f: CGEventFlags) -> Bool {
  if modStr.isEmpty { return true }
  var ok = true
  if modStr.contains("ctrl")  { ok = ok && f.contains(.maskControl) }
  if modStr.contains("cmd")   { ok = ok && f.contains(.maskCommand) }
  if modStr.contains("alt") || modStr.contains("opt") { ok = ok && f.contains(.maskAlternate) }
  if modStr.contains("shift") { ok = ok && f.contains(.maskShift) }
  return ok
}

// Native-first: the app gets every event and may start its own window drag.
// Only when the window has not moved after `takeoverPx` of pointer travel
// (the broken-gesture case) does the tool take over and move it through AX.
// Taking over while a native drag is live makes WindowServer cancel that drag
// ("client initiated window drag trait excluded") and snap the window back.
enum Phase { case idle, watching, native, takeover, ineligible }
enum Eligibility { case pending, no, yes(AXUIElement, CGPoint) }

var phase = Phase.idle
var gid: UInt64 = 0
var gWid: CGWindowID = 0
var gCgStart = CGPoint.zero
var gMouseStart = CGPoint.zero
var gDown = Date()
var gAx: AXUIElement?
var gAxStart = CGPoint.zero
var gLastSet = CGPoint.zero
var gMoves = 0
let graceSec = 0.15
var tapPort: CFMachPort?

let axQueue = DispatchQueue(label: "it.m6i.macosdragfix.ax", qos: .userInteractive)
let eligLock = NSLock()
var eligibility: (UInt64, Eligibility) = (0, .no)

func log(_ s: String) {
  if debug { FileHandle.standardError.write("macosdragfix: \(s)\n".data(using: .utf8)!) }
}

func windowInfo(_ wid: CGWindowID) -> (CGRect, pid_t)? {
  guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]],
        let w = list.first, (w[kCGWindowNumber as String] as? Int).map({ CGWindowID($0) }) == wid,
        let b = w[kCGWindowBounds as String] as? NSDictionary,
        let r = CGRect(dictionaryRepresentation: b as CFDictionary),
        let pid = w[kCGWindowOwnerPID as String] as? Int32 else { return nil }
  return (r, pid)
}
func windowUnder(_ event: CGEvent, _ loc: CGPoint) -> (CGWindowID, CGRect)? {
  let wid = CGWindowID(event.getIntegerValueField(.mouseEventWindowUnderMousePointer))
  if wid != 0, let (r, _) = windowInfo(wid), r.contains(loc) { return (wid, r) }
  guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
  for w in list where (w[kCGWindowLayer as String] as? Int) == 0 {
    if let b = w[kCGWindowBounds as String] as? NSDictionary,
       let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.contains(loc),
       let n = w[kCGWindowNumber as String] as? Int { return (CGWindowID(n), r) }
  }
  return nil
}

// The former mouse-down checks, now off the tap thread so the down is not delayed.
func evaluate(_ id: UInt64, _ loc: CGPoint, _ cgOrigin: CGPoint) {
  func done(_ e: Eligibility, _ why: String) {
    eligLock.lock(); if eligibility.0 == id { eligibility.1 = e }; eligLock.unlock()
    if case .no = e { log("gesture \(id) ineligible: \(why)") }
  }
  guard let h = hit(loc) else { return done(.no, "no AX element") }
  if yieldsToApp(h) { return done(.no, "control") }
  guard let w = climbToWindow(h), let (wp, ws) = frame(w) else { return done(.no, "no AX window") }
  if abs(wp.x - cgOrigin.x) > 2 || abs(wp.y - cgOrigin.y) > 2 { return done(.no, "AX/CG window mismatch") }
  loadConfigIfChanged()
  let id2 = appIdentity(w)
  let rule = ruleFor(id2)
  let xo = rule?.xoffset ?? xoffset, yo = rule?.yoffset ?? yoffset, bd = rule?.band ?? band
  let relX = loc.x - wp.x, relY = loc.y - wp.y
  guard relY >= yo && relY <= bd && relX >= xo && relX <= ws.width - xo else { return done(.no, "outside band") }
  if rule?.exclude.contains(where: { $0.contains(CGPoint(x: relX, y: relY), ws) }) == true { return done(.no, "excluded") }
  if isChrome(id2) {
    guard let occ = chromeOccupied(w, wp, ws, bd) else { return done(.no, "chrome scan timed out") }
    if occ.contains(where: { $0.contains(loc) }) { return done(.no, "chrome tab") }
  }
  AXUIElementSetMessagingTimeout(w, 1)   // don't let a stuck app hold the mover for the default 6s
  done(.yes(w, wp), "")
}

// AX position updates are synchronous in the target app; apply only the newest
// point, off the tap, and never one from an earlier gesture.
let moveQueue = DispatchQueue(label: "it.m6i.macosdragfix.move", qos: .userInteractive)
let moveLock = NSLock()
var pendingWin: AXUIElement?
var pendingPos: CGPoint?
var pendingGen: UInt64 = 0
var currentGen: UInt64 = 0
var moveBusy = false

func requestMove(_ w: AXUIElement, _ p: CGPoint) {
  moveLock.lock()
  pendingWin = w; pendingPos = p; pendingGen = currentGen
  let start = !moveBusy
  if start { moveBusy = true }
  moveLock.unlock()
  if start { moveQueue.async { drainMoves() } }
}
func cancelMoves(newGen: UInt64) {
  moveLock.lock(); pendingWin = nil; pendingPos = nil; currentGen = newGen; moveLock.unlock()
}
func drainMoves() {
  while true {
    moveLock.lock()
    guard let w = pendingWin, let p = pendingPos, pendingGen == currentGen else {
      pendingWin = nil; pendingPos = nil; moveBusy = false
      moveLock.unlock()
      return
    }
    pendingPos = nil
    moveLock.unlock()
    setPos(w, p)
  }
}

let mask: CGEventMask =
  (1 << CGEventType.leftMouseDown.rawValue) |
  (1 << CGEventType.leftMouseDragged.rawValue) |
  (1 << CGEventType.leftMouseUp.rawValue)

func target(_ loc: CGPoint) -> CGPoint {
  CGPoint(x: gAxStart.x + (loc.x - gMouseStart.x), y: gAxStart.y + (loc.y - gMouseStart.y))
}

let cb: CGEventTapCallBack = { _, type, event, _ in
  if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
    if let tapPort { CGEvent.tapEnable(tap: tapPort, enable: true) }
    phase = .idle; gAx = nil
    return Unmanaged.passUnretained(event)
  }
  let loc = event.location
  switch type {
  case .leftMouseDown:
    gid &+= 1; gAx = nil; phase = .ineligible
    cancelMoves(newGen: gid)
    if !modOK(event.flags) { break }
    guard let (wid, r) = windowUnder(event, loc) else { log("gesture \(gid) ineligible: no window"); break }
    let relY = loc.y - r.minY
    if relY < 0 || relY > maxBand { break }                         // cheap pre-filter
    log("gesture \(gid) watching wid=\(wid)")
    phase = .watching; gWid = wid; gCgStart = r.origin; gMouseStart = loc; gDown = Date()
    eligLock.lock(); eligibility = (gid, .pending); eligLock.unlock()
    let id = gid, origin = r.origin
    axQueue.async { evaluate(id, loc, origin) }
    // the down is delivered at once: the click reaches the app
  case .leftMouseDragged:
    switch phase {
    case .watching:
      let d = hypot(loc.x - gMouseStart.x, loc.y - gMouseStart.y)
      if d < takeoverPx { break }
      guard let (r, _) = windowInfo(gWid) else { phase = .ineligible; break }
      if !forceTakeover && hypot(r.minX - gCgStart.x, r.minY - gCgStart.y) >= 1 {
        phase = .native; log("gesture \(gid) native"); break      // native drag works: stay out
      }
      // a native drag can start a little late: keep watching for a grace period
      if !forceTakeover && Date().timeIntervalSince(gDown) < graceSec { break }
      eligLock.lock(); let e = eligibility.0 == gid ? eligibility.1 : .no; eligLock.unlock()
      switch e {
      case .no: phase = .ineligible
      case .pending:
        if d > 60 || Date().timeIntervalSince(gDown) > 0.4 { phase = .ineligible; log("gesture \(gid) ineligible: AX too slow") }
      case .yes(let w, let p):
        phase = .takeover; gAx = w; gAxStart = p; gMoves = 0; gLastSet = target(loc)
        log("gesture \(gid) takeover (window did not move)")
        requestMove(w, target(loc))
        return nil
      }
    case .takeover:
      // if a native drag shows up anyway, it is moving the window too: step aside
      gMoves += 1
      if !forceTakeover && gMoves % 4 == 0, let (r, _) = windowInfo(gWid),
         hypot(r.minX - gLastSet.x, r.minY - gLastSet.y) > 60 {
        phase = .native; gAx = nil; cancelMoves(newGen: gid)
        log("gesture \(gid) native drag appeared, stepping aside"); break
      }
      if let w = gAx { gLastSet = target(loc); requestMove(w, gLastSet) }
      return nil
    default: break
    }
  case .leftMouseUp:
    if phase == .takeover, let w = gAx { requestMove(w, target(loc)) } else { cancelMoves(newGen: gid) }
    phase = .idle; gAx = nil
  default: break
  }
  return Unmanaged.passUnretained(event)
}

loadConfigIfChanged()
let maxBand = appRules.compactMap { $0.band }.reduce(band, max) + 12
if CommandLine.arguments.contains("--dump-config") {
  for r in appRules {
    let areas = r.exclude.map { $0.name.isEmpty ? "area" : $0.name }.joined(separator: ", ")
    print("\(r.name) bundle=\(r.bundle.isEmpty ? "-" : r.bundle) exclude=[\(areas)]")
  }
  exit(0)
}
if !AXIsProcessTrusted() {
  _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
  FileHandle.standardError.write("macosdragfix: waiting for Accessibility for this binary. Remove the old entry with −, then enable the new one. Toggling the existing switch does not update it.\n".data(using: .utf8)!)
  var waited = 0
  while !AXIsProcessTrusted() {
    sleep(1); waited += 1
    if waited == 10 {
      // Some processes never see a grant made while they run. Under launchd
      // (KeepAlive) exiting restarts us, and the new process sees the grant.
      FileHandle.standardError.write("macosdragfix: Accessibility not visible after 10s; exiting so launchd restarts us\n".data(using: .utf8)!)
      exit(0)
    }
  }
}
guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
        options: .defaultTap, eventsOfInterest: mask, callback: cb, userInfo: nil) else {
  FileHandle.standardError.write("macosdragfix: event tap not created after Accessibility was granted\n".data(using: .utf8)!); exit(1)
}
tapPort = tap
CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0), .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)
// Watchdog: the disabled-tap notification can be missed; revive a disabled tap.
let watchdog = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 2, 2, 0, 0) { _ in
  if !CGEvent.tapIsEnabled(tap: tap) {
    CGEvent.tapEnable(tap: tap, enable: true)
    phase = .idle; gAx = nil
    FileHandle.standardError.write("macosdragfix: re-enabled a disabled event tap\n".data(using: .utf8)!)
  }
}
CFRunLoopAddTimer(CFRunLoopGetCurrent(), watchdog, .commonModes)
let modNote = modStr.isEmpty ? "none" : modStr
FileHandle.standardError.write("macosdragfix active — xoffset=\(Int(xoffset)) yoffset=\(Int(yoffset)) band=\(Int(band)) mod=\(modNote) takeover=\(Int(takeoverPx))\(forceTakeover ? " FORCE_TAKEOVER" : "")\(debug ? " debug" : "") apps=\(appRules.count) config=\(configPath)\n".data(using: .utf8)!)
CFRunLoopRun()
