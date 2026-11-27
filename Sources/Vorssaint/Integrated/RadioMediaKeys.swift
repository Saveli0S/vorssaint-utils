import AppKit
import ApplicationServices

// Only the two system transport buttons are candidates. Both edges of an owned press
// go to the same destination, even when its action ends the recommendation session.
struct MediaPress {
  enum Action { case next, dislike }
  enum Result { case pass, consume, perform(Action) }
  private var held = Set<Int>()

  mutating func route(_ data: Int, ownsPlayback: Bool) -> Result {
    let key = (data >> 16) & 0xffff
    guard [17,18,19,20].contains(key) else { return .pass }
    let edge = (data >> 8) & 0xff
    if edge == 11 { return held.remove(key) != nil ? .consume : .pass }
    guard edge == 10 else { return .pass }
    if held.contains(key) { return .consume }
    guard ownsPlayback, data & 1 == 0 else { return .pass }
    held.insert(key)
    return .perform(key == 17 || key == 19 ? .next : .dislike)
  }
}

@MainActor final class MediaKeys {
  private var tap: CFMachPort?
  private var source: CFRunLoopSource?
  private var press = MediaPress()
  let ownsPlayback: () -> Bool
  let perform: (MediaPress.Action) -> Void

  init(ownsPlayback: @escaping () -> Bool, perform: @escaping (MediaPress.Action) -> Void) {
    self.ownsPlayback = ownsPlayback
    self.perform = perform
  }
  func install() -> Bool {
    if let tap { return CGEvent.tapIsEnabled(tap:tap) }
    guard AXIsProcessTrusted() else { return false }
    let type = UInt32(NSEvent.EventType.systemDefined.rawValue)
    let callback: CGEventTapCallBack = { _,type,event,context in
      guard let context else { return Unmanaged.passUnretained(event) }
      return MainActor.assumeIsolated {
        Unmanaged<MediaKeys>.fromOpaque(context).takeUnretainedValue().handle(type,event)
      }
    }
    guard let port = CGEvent.tapCreate(tap:.cgSessionEventTap,place:.headInsertEventTap,options:.defaultTap,
      eventsOfInterest:1 << type,callback:callback,userInfo:Unmanaged.passUnretained(self).toOpaque()) else { return false }
    guard let source = CFMachPortCreateRunLoopSource(nil,port,0) else { CFMachPortInvalidate(port); return false }
    self.source = source
    self.tap = port
    CFRunLoopAddSource(CFRunLoopGetMain(),source,.commonModes)
    CGEvent.tapEnable(tap:port,enable:true)
    return true
  }
  private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      press = MediaPress()
      if let tap { CGEvent.tapEnable(tap:tap,enable:true) }
    } else if let e = NSEvent(cgEvent:event), e.type == .systemDefined, e.subtype.rawValue == 8 {
      switch press.route(e.data1,ownsPlayback:ownsPlayback()) {
      case .pass: break
      case .consume: return nil
      case .perform(let action): perform(action); return nil
      }
    }
    return Unmanaged.passUnretained(event)
  }
}
