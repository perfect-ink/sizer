import Foundation
import CoreGraphics

enum WindowSnap {
    case left, right, top, bottom                       // halves  (⌃⌥⌘+arrow)
    case topLeft, topRight, bottomLeft, bottomRight     // quarters (⌃⌥⇧+arrow)
    case maximize                                        // ⌃⌥⌘M
    case center                                          // ⌃⌥⌘C – 75% of visible frame
    case center50                                        // ⌃⌥X  – 50% of visible frame
}

/// AX origin (top-left corner, y downward) for a window of `size` placed at `snap`
/// inside `v` (NS visible frame, bottom-left origin).
///
/// Each snap position has a fixed anchor corner/edge that stays at the screen
/// boundary even when `size` is clamped by the window's minimum-size constraint.
func axOrigin(snap: WindowSnap, size s: CGSize, visibleFrame v: CGRect, primaryH: CGFloat) -> CGPoint {
    let topAX    = primaryH - v.maxY
    let bottomAX = primaryH - (v.minY + s.height)
    let rightX   = v.maxX - s.width

    switch snap {
    case .left:        return CGPoint(x: v.minX, y: topAX)
    case .right:       return CGPoint(x: rightX, y: topAX)
    case .top:         return CGPoint(x: v.minX, y: topAX)
    case .bottom:      return CGPoint(x: v.minX, y: bottomAX)
    case .topLeft:     return CGPoint(x: v.minX, y: topAX)
    case .topRight:    return CGPoint(x: rightX, y: topAX)
    case .bottomLeft:  return CGPoint(x: v.minX, y: bottomAX)
    case .bottomRight: return CGPoint(x: rightX, y: bottomAX)
    case .maximize:    return CGPoint(x: v.minX, y: topAX)
    case .center:
        return CGPoint(x: v.minX + (v.width - s.width) / 2,
                       y: primaryH - v.midY - s.height / 2)
    case .center50:
        return CGPoint(x: v.minX + (v.width - s.width) / 2,
                       y: primaryH - v.midY - s.height / 2)
    }
}

func desiredSize(for snap: WindowSnap, visibleFrame v: CGRect) -> CGSize {
    switch snap {
    case .left, .right:      return CGSize(width: v.width / 2, height: v.height)
    case .top, .bottom:      return CGSize(width: v.width,     height: v.height / 2)
    case .topLeft, .topRight,
         .bottomLeft, .bottomRight:
                              return CGSize(width: v.width / 2, height: v.height / 2)
    case .maximize:          return CGSize(width: v.width,     height: v.height)
    case .center:            return CGSize(width: v.width * 0.75, height: v.height * 0.75)
    case .center50:          return CGSize(width: v.width * 0.50, height: v.height * 0.50)
    }
}

/// The size a snap should end at: the current size if it already matches the
/// desired size (within 2pt), otherwise the desired size.
func snapEndSize(snap: WindowSnap, currentSize: CGSize, visibleFrame v: CGRect) -> CGSize {
    let desired = desiredSize(for: snap, visibleFrame: v)
    if abs(currentSize.width - desired.width) <= 2 && abs(currentSize.height - desired.height) <= 2 {
        return currentSize
    }
    return desired
}

/// AX resizes are anchored at the window's top-left corner. When the left or top
/// edge is doing most of the moving, reposition first and then resize toward the
/// stationary opposite edge. Right/bottom-edge resizes use the inverse order.
func shouldRepositionBeforeResizing(from start: CGRect, to end: CGRect) -> Bool {
    let edgeMovements = [
        (amount: abs(end.minX - start.minX), movesFromTopLeft: true),
        (amount: abs(end.maxX - start.maxX), movesFromTopLeft: false),
        (amount: abs(end.minY - start.minY), movesFromTopLeft: true),
        (amount: abs(end.maxY - start.maxY), movesFromTopLeft: false)
    ]

    return edgeMovements.max(by: { $0.amount < $1.amount })?.movesFromTopLeft ?? false
}

/// Finish a snap once the window has been sent to `endSize` at its target origin.
///
/// A resize applied before the window reaches its target origin can be clamped
/// because the window would run off the screen (e.g. Center → Left Half grows the
/// window downward while it is still centred). Now that the window sits at its
/// target origin, retry the size. If it still doesn't fit, the window has a minimum
/// (or maximum) size, so move it to keep the snap's anchor edge flush.
func settleSnapFrame(snap: WindowSnap, endSize: CGSize, visibleFrame v: CGRect, primaryH: CGFloat,
                     readSize: () -> CGSize,
                     readPosition: () -> CGPoint,
                     setSize: (CGSize) -> Void,
                     setPosition: (CGPoint) -> Void) {
    func close(_ a: CGSize, _ b: CGSize) -> Bool { abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1 }
    func close(_ a: CGPoint, _ b: CGPoint) -> Bool { abs(a.x - b.x) <= 1 && abs(a.y - b.y) <= 1 }

    var actual = readSize()
    if !close(actual, endSize) {
        setSize(endSize)
        actual = readSize()
    }
    // Always verify the origin: a window moved while still large can be clamped by the
    // screen edge (e.g. Right Half) and end at the right size but the wrong place.
    let target = axOrigin(snap: snap, size: actual, visibleFrame: v, primaryH: primaryH)
    if close(readPosition(), target) { return }
    setPosition(target)
}

// MARK: - Drag to snap

/// How close to a screen edge the cursor must be for a dragged window to snap.
private let dragEdgeDepth: CGFloat = 6
/// How much of each screen edge, from either end, counts as that corner. The middle
/// half of the edge is left for the halves and for Maximize.
private let dragCornerShare: CGFloat = 0.25

/// Whether a screen holds the cursor (NS coordinates). The cursor sits on a screen's
/// left and top boundary but never on its right or bottom one, so a point shared by
/// two displays belongs to exactly one of them.
func screenFrame(_ f: CGRect, contains p: CGPoint) -> Bool {
    p.x >= f.minX && p.x < f.maxX && p.y > f.minY && p.y <= f.maxY
}

/// The snap for a window dropped with the cursor at `p`, or nil away from the edges.
/// Uses the full screen frame: the cursor can pass over the menu bar and the Dock.
func dragSnap(at p: CGPoint, screenFrame f: CGRect) -> WindowSnap? {
    guard screenFrame(f, contains: p) else { return nil }
    let left = p.x - f.minX, right = f.maxX - p.x
    let top = f.maxY - p.y, bottom = p.y - f.minY
    guard min(left, right, top, bottom) <= dragEdgeDepth else { return nil }

    let cornerX = f.width * dragCornerShare
    let cornerY = f.height * dragCornerShare
    if top <= cornerY    && left  <= cornerX { return .topLeft }
    if top <= cornerY    && right <= cornerX { return .topRight }
    if bottom <= cornerY && left  <= cornerX { return .bottomLeft }
    if bottom <= cornerY && right <= cornerX { return .bottomRight }

    if left <= dragEdgeDepth  { return .left }
    if right <= dragEdgeDepth { return .right }
    return top <= dragEdgeDepth ? .maximize : .bottom
}

/// Where `snap` puts a window, in NS coordinates (bottom-left origin).
func snapFrame(for snap: WindowSnap, visibleFrame v: CGRect) -> CGRect {
    let size = desiredSize(for: snap, visibleFrame: v)
    let origin = axOrigin(snap: snap, size: size, visibleFrame: v, primaryH: 0)
    return CGRect(x: origin.x, y: -origin.y - size.height, width: size.width, height: size.height)
}

/// True if a window was dragged, not resized (its size changes) or left in place
/// while something inside it, such as text or a file, was dragged.
func isWindowMove(from start: CGRect, to now: CGRect) -> Bool {
    abs(now.width - start.width) <= 2 && abs(now.height - start.height) <= 2
        && max(abs(now.minX - start.minX), abs(now.minY - start.minY)) >= 5
}

/// Picks the window at `bounds` from an app's window frames. Right after a drop an app
/// can still report a slightly old position, so match on size and take the nearest.
func indexOfWindow(at bounds: CGRect, in frames: [CGRect]) -> Int? {
    func distance(_ f: CGRect) -> CGFloat { hypot(f.minX - bounds.minX, f.minY - bounds.minY) }
    return frames.indices
        .filter { abs(frames[$0].width - bounds.width) <= 2 && abs(frames[$0].height - bounds.height) <= 2 }
        .min { distance(frames[$0]) < distance(frames[$1]) }
}
