// macosdragfix — move a window by dragging its title band, with no modifiers.
// Workaround for the title-bar drag bug on macOS 27 beta (moves via AX).
// Active zone (relative to the window): x in [xoffset, width-xoffset], y in [yoffset, band].
// Leaves the top edge (yoffset) and the corners/sides (xoffset) free for resize.
// A plain click goes to the app. Over buttons, tabs, and fields it stays out,
// including when the hit is a label inside that control.
// ~/.macosdragfix.yml lists extra exclusion areas per app (created if missing).
// Apple's own apps (bundle id com.apple.*) are left alone unless --all-apps is given,
// because native title bars are not affected by the bug.
//
// Usage: macosdragfix [--xoffset N] [--yoffset N] [--band N] [--mod ctrl+cmd] [--all-apps]
//   -x/--xoffset  px to keep clear on the left and right   (default 10)
//   -y/--yoffset  px to keep clear from the top edge       (default 8)
//   -b/--band     title-band height from the top edge      (default 34)
//   -m/--mod      required modifier, e.g. ctrl+cmd         (default none)
//   --all-apps    also act on Apple's own apps              (default off)
// Env fallback: MACOSDRAGFIX_XOFFSET, MACOSDRAGFIX_YOFFSET, MACOSDRAGFIX_BAND, MACOSDRAGFIX_MOD.
import Foundation
import ApplicationServices
import CoreGraphics

let env = ProcessInfo.processInfo.environment
var xoffset = CGFloat(env["MACOSDRAGFIX_XOFFSET"].flatMap { Double($0) } ?? 10)
var yoffset = CGFloat(env["MACOSDRAGFIX_YOFFSET"].flatMap { Double($0) } ?? 8)
var band    = CGFloat(env["MACOSDRAGFIX_BAND"].flatMap { Double($0) } ?? 34)
var modStr  = (env["MACOSDRAGFIX_MOD"] ?? "").lowercased()
var allApps = false
// MACOSDRAGFIX_DEBUG=1 or --debug logs every decision to stderr.
var debug = ["1","true","yes"].contains((env["MACOSDRAGFIX_DEBUG"] ?? "").lowercased())
func dbg(_ m: @autoclosure () -> String) {
  if debug { FileHandle.standardError.write("debug: \(m())\n".data(using: .utf8)!) }
}

do {
  let a = Array(CommandLine.arguments.dropFirst()); var i = 0
  func val() -> String? { i + 1 < a.count ? a[i+1] : nil }
  while i < a.count {
    switch a[i] {
    case "--xoffset","-x": if let v = val(), let d = Double(v) { xoffset = CGFloat(d) }; i += 1
    case "--yoffset","-y": if let v = val(), let d = Double(v) { yoffset = CGFloat(d) }; i += 1
    case "--band","-b":    if let v = val(), let d = Double(v) { band = CGFloat(d) }; i += 1
    case "--mod","-m":     if let v = val() { modStr = v.lowercased() }; i += 1
    case "--all-apps":     allApps = true
    case "--debug":        debug = true
    default: break
    }
    i += 1
  }
}
let threshold: CGFloat = 4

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
  var ignore = false
  var exclude: [ExcludeArea] = []
}

let configPath = NSHomeDirectory() + "/.macosdragfix.yml"
let defaultConfig = """
# Per-app rules for macosdragfix. The key is the app name.
# bundle is optional; a window matches the name or the bundle id.
# Areas are points from the window's top-left.
# right / bottom measure from the opposite edges when width / height are omitted.
# band, xoffset, yoffset override the global values for that app.
# ignore: true leaves that app completely alone.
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
      case "ignore": apps[i].ignore = ["true","yes","1"].contains(unquote(v).lowercased())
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
  return appIdentity(pid: pid)
}
func appIdentity(pid: pid_t) -> (name: String, bundle: String) {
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
func chromeOccupied(_ window: AXUIElement, _ origin: CGPoint, _ size: CGSize, _ bandH: CGFloat) -> [CGRect] {
  AXUIElementSetMessagingTimeout(window, 0.4)
  var rects: [CGRect] = []
  var queue: [(AXUIElement, Int)] = [(window, 0)]
  var qi = 0
  var seen = 0
  let maxW = min(380, max(120, size.width * 0.7))
  while qi < queue.count && seen < 200 && rects.count < 64 {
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
let systemWide: AXUIElement = {
  let s = AXUIElementCreateSystemWide()
  // This runs off the event tap, so a slow app no longer stalls the pointer.
  // Chromium answers its first hit test slowly; still never wait the default 6 s.
  AXUIElementSetMessagingTimeout(s, 2)
  return s
}()
func hit(_ p: CGPoint) -> AXUIElement? {
  var e: AXUIElement?
  let err = AXUIElementCopyElementAtPosition(systemWide, Float(p.x), Float(p.y), &e)
  if err == .success { return e }
  dbg("hit test failed: AXError \(err.rawValue)")
  return nil
}
// Topmost normal window under the point, from the WindowServer. This asks no
// app anything, so clicks outside a title band never touch Accessibility (which
// would switch Chromium/Electron apps into their costly accessibility mode).
// Windows above the normal layer are skipped: the Dock, for one, keeps an
// invisible full-screen window there. Whether such a window really took the
// click is settled later by comparing the AX hit's process with this one.
func windowUnder(_ p: CGPoint) -> (pid: pid_t, bounds: CGRect)? {
  guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as? [[String: Any]] else { return nil }
  for info in list {
    guard let b = info[kCGWindowBounds as String] as? NSDictionary,
          let r = CGRect(dictionaryRepresentation: b), r.contains(p) else { continue }
    let layer = info[kCGWindowLayer as String] as? Int ?? 0
    let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
    if alpha <= 0 { continue }
    if layer != 0 {
      dbg("skipping layer \(layer) window of \(info[kCGWindowOwnerName as String] as? String ?? "?")")
      continue
    }
    guard let pid = info[kCGWindowOwnerPID as String] as? Int32 else { return nil }
    return (pid, r)
  }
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

// State below is only touched on the main thread (event tap and its run loop).
var candidate = false, moving = false, buttonDown = false
var win: AXUIElement?
var winStart = CGPoint.zero, mouseStart = CGPoint.zero
var downGen = 0
var tapPort: CFMachPort?

// The mouse-down is always passed through at once. Deciding whether it starts a
// window move needs Accessibility queries into the target app, which can be slow
// or hang; doing that inside the tap would stall the pointer for the whole
// system. So the decision runs here and reports back to the main thread.
// Config, rules and idCache are only touched on this queue.
let decideQueue = DispatchQueue(label: "it.m6i.macosdragfix.decide", qos: .userInteractive)

func decide(_ loc: CGPoint) -> (AXUIElement, CGPoint)? {
  loadConfigIfChanged()
  // Cheap pre-check without asking the app: is the click in a title band at all?
  guard let under = windowUnder(loc) else { dbg("\(loc): no normal window on top"); return nil }
  let id = appIdentity(pid: under.pid)
  let rule = ruleFor(id)
  dbg("\(loc): window of \(id.name) [\(id.bundle)] at \(under.bounds)")
  if rule?.ignore == true { dbg("app ignored by config"); return nil }
  if !allApps && id.bundle.hasPrefix("com.apple.") && rule == nil { dbg("Apple app skipped"); return nil }
  let xo = rule?.xoffset ?? xoffset
  let yo = rule?.yoffset ?? yoffset
  let bd = rule?.band ?? band
  func inBand(_ origin: CGPoint, _ size: CGSize) -> Bool {
    let relX = loc.x - origin.x, relY = loc.y - origin.y
    return relY >= yo && relY <= bd && relX >= xo && relX <= size.width - xo
  }
  if !inBand(under.bounds.origin, under.bounds.size) { dbg("outside title band"); return nil }

  // Only now ask the app what is under the pointer.
  let t0 = Date()
  guard let h = hit(loc) else { return nil }
  var hitPid: pid_t = 0
  AXUIElementGetPid(h, &hitPid)
  if hitPid != under.pid {
    dbg("pointer is over another process (\(appIdentity(pid: hitPid).name)), e.g. Dock or a menu")
    return nil
  }
  dbg("hit \(role(h) ?? "?")/\(subrole(h) ?? "-") in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
  if yieldsToApp(h) { dbg("control under pointer, left to the app"); return nil }
  guard let w = climbToWindow(h) else { dbg("no AXWindow above the hit element"); return nil }
  guard let (wp, ws) = frame(w) else { dbg("window has no AX frame"); return nil }
  if !inBand(wp, ws) { dbg("outside title band of AX frame \(wp) \(ws)"); return nil }
  let rel = CGPoint(x: loc.x - wp.x, y: loc.y - wp.y)
  if rule?.exclude.contains(where: { $0.contains(rel, ws) }) == true { dbg("in an exclude area"); return nil }
  if isChrome(id), chromeOccupied(w, wp, ws, bd).contains(where: { $0.contains(loc) }) { dbg("on a Chrome tab"); return nil }
  dbg("candidate: window will follow the drag")
  return (w, wp)
}

// AX position updates are synchronous in the target app. Chrome on an external
// display often answers slower than the mouse event rate; doing that work inside
// the event tap stalls the pointer. Apply only the newest point, off the tap.
let moveQueue = DispatchQueue(label: "it.m6i.macosdragfix.move", qos: .userInteractive)
let moveLock = NSLock()
var pendingWin: AXUIElement?
var pendingPos: CGPoint?
var moveBusy = false

func requestMove(_ w: AXUIElement, _ p: CGPoint) {
  moveLock.lock()
  pendingWin = w
  pendingPos = p
  let start = !moveBusy
  if start { moveBusy = true }
  moveLock.unlock()
  if start { moveQueue.async { drainMoves() } }
}

func drainMoves() {
  while true {
    moveLock.lock()
    guard let w = pendingWin, let p = pendingPos else {
      moveBusy = false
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

let cb: CGEventTapCallBack = { _, type, event, _ in
  if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
    if let tapPort { CGEvent.tapEnable(tap: tapPort, enable: true) }
    // Pass the event on unchanged; returning nil here would drop it.
    return Unmanaged.passUnretained(event)
  }
  switch type {
  case .leftMouseDown:
    candidate = false; moving = false; win = nil; buttonDown = true
    downGen &+= 1
    if !modOK(event.flags) { break }
    let gen = downGen
    let loc = event.location
    decideQueue.async {
      let result = decide(loc)
      DispatchQueue.main.async {
        // Ignore a late answer for a click that is already over.
        if result != nil && (gen != downGen || !buttonDown) { dbg("answer came after the button was released") }
        guard gen == downGen, buttonDown, let (w, wp) = result else { return }
        AXUIElementSetMessagingTimeout(w, 1)   // don't let a stuck app hold the mover for 6 s
        candidate = true; win = w; winStart = wp; mouseStart = loc
      }
    }
    // the down is delivered: the click reaches the app
  case .leftMouseDragged:
    if candidate, let w = win {
      let loc = event.location
      let wasMoving = moving
      if !moving && (abs(loc.x - mouseStart.x) + abs(loc.y - mouseStart.y) > threshold) {
        moving = true
      }
      if moving {
        if !wasMoving { dbg("moving window") }
        requestMove(w, CGPoint(x: winStart.x + (loc.x - mouseStart.x), y: winStart.y + (loc.y - mouseStart.y)))
        return nil
      }
    }
  case .leftMouseUp:
    candidate = false; moving = false; win = nil; buttonDown = false
  default: break
  }
  // The tap does not own the event: passing it on must not add a retain.
  return Unmanaged.passUnretained(event)
}

loadConfigIfChanged()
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
  while !AXIsProcessTrusted() { sleep(1) }
}
guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
        options: .defaultTap, eventsOfInterest: mask, callback: cb, userInfo: nil) else {
  FileHandle.standardError.write("macosdragfix: event tap not created after Accessibility was granted\n".data(using: .utf8)!); exit(1)
}
tapPort = tap
CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0), .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)
let modNote = modStr.isEmpty ? "none" : modStr
FileHandle.standardError.write("macosdragfix active — xoffset=\(Int(xoffset)) yoffset=\(Int(yoffset)) band=\(Int(band)) mod=\(modNote) allApps=\(allApps) apps=\(appRules.count) config=\(configPath)\n".data(using: .utf8)!)
CFRunLoopRun()
