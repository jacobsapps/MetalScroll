import UIKit
import os

/// Tiered pinch-to-zoom, Photos-style: pinching crossfades the grid between
/// column tiers (31 → 15 → 5 → 3 → 1), zooming about the pinch point.
///
/// While the fingers move, progress is mapped so that cell size tracks the
/// pinch scale exactly. On release it settles to whichever layout is nearer
/// (with a velocity assist), and a pinch that keeps going past a tier simply
/// chains into the next one. The crossfade itself is drawn by MetalGridView.
final class ZoomInteraction: NSObject, UIGestureRecognizerDelegate {
    private static let tiers = [31, 15, 5, 3, 1]

    private let scrollView: UIScrollView
    private let gridView: MetalGridView
    private var settle: (from: CGFloat, to: CGFloat, start: CFTimeInterval)?
    private var fadeTarget: CGFloat = 0
    private var fade: (from: CGFloat, to: CGFloat, start: CFTimeInterval)?
    private var fadeLink: CADisplayLink?
    private var pinchInterval: OSSignpostIntervalState? // marks the transition in traces

    init(scrollView: UIScrollView, gridView: MetalGridView) {
        self.scrollView = scrollView
        self.gridView = gridView
        super.init()
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch))
        pinch.delegate = self
        scrollView.addGestureRecognizer(pinch)
    }

    /// Allow pinching and scrolling at the same time, as in Photos.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    @objc private func handlePinch(_ pinch: UIPinchGestureRecognizer) {
        guard settle == nil else { return } // let a release animation finish first

        switch pinch.state {
        case .changed:
            if gridView.transition == nil {
                guard abs(pinch.scale - 1) > 0.01 else { return }
                begin(zoomingIn: pinch.scale > 1, at: pinch.location(in: gridView))
            }
            update(pinch)
        case .ended, .cancelled, .failed:
            finish(pinch)
        default:
            break
        }
    }

    // MARK: Transition lifecycle

    private func begin(zoomingIn: Bool, at location: CGPoint) {
        guard let index = Self.tiers.firstIndex(of: gridView.layout.columns) else { return }
        let next = zoomingIn ? index + 1 : index - 1
        guard Self.tiers.indices.contains(next) else { return } // already at the end tier

        let current = gridView.layout
        var target = current
        target.columns = Self.tiers[next]

        // Lattice lock. Both layers zoom about one point Q with conjugate
        // scales, so picking Q such that the anchor cell's centre coincides
        // in both layers — centreB − Q = ratio · (centreA − Q) — makes it
        // coincide at *every* progress. Equal pitch + one shared centre means
        // the two grids' lines stay locked together for the whole gesture,
        // and the crossfade reads as each slot dissolving in place.
        //
        // Q must also stay on screen: the growing layer covers the screen
        // iff it does (zooming about an off-screen point slides the grid's
        // edge into view, exposing the void around the content).
        let width = gridView.bounds.width
        let ratio = target.pitch(forWidth: width) / current.pitch(forWidth: width)
        let item = anchorItem(near: location, current: current, target: target, ratio: ratio)
        let centerA = current.itemCenter(item, forWidth: width)
        let centerB = target.itemCenter(item, forWidth: width)
        let a = CGPoint(x: centerA.x, y: centerA.y - scrollView.contentOffset.y)

        // Scroll the target layout so the anchor cell starts at the fingers'
        // height — then, if that puts Q off screen vertically, clamp Q and
        // solve the same lock equation for the offset instead. The offset
        // must also respect the scroll range, so Q is re-derived from the
        // final offset: the lock is exact, coverage is best-effort.
        var offset = clampedOffset(centerB.y - location.y, in: target)
        let qY = (ratio * a.y - (centerB.y - offset)) / (ratio - 1)
        if qY < 0 || qY > gridView.bounds.height {
            let clampedQY = min(max(qY, 0), gridView.bounds.height)
            offset = clampedOffset(centerB.y - (ratio * a.y - clampedQY * (ratio - 1)), in: target)
        }

        let b = CGPoint(x: centerB.x, y: centerB.y - offset)
        let anchor = CGPoint(x: (ratio * a.x - b.x) / (ratio - 1),
                             y: (ratio * a.y - b.y) / (ratio - 1))

        fadeTarget = 0
        cancelFade() // a chained pinch could leave the previous tier's fade running
        pinchInterval = pointsOfInterest.beginInterval("Pinch", "\(current.columns) → \(target.columns)")
        gridView.transition = GridTransition(target: target, targetOffset: offset,
                                             progress: 0, fade: 0, anchor: anchor)
    }

    /// The transition is over — committed, cancelled, or abandoned.
    private func endPinchInterval() {
        if let pinchInterval { pointsOfInterest.endInterval("Pinch", pinchInterval) }
        pinchInterval = nil
    }

    /// The cell that anchors the transition: as close to the fingers as
    /// possible among cells whose zoom centre lands on screen horizontally.
    /// Q.x depends only on the anchor's column in each layout, and shifting
    /// the anchor along a row leaves it unchanged until the target column
    /// wraps — so the touched row plus its neighbours (whose wrap phase
    /// differs) visit every reachable value.
    private func anchorItem(near location: CGPoint, current: GridLayout,
                            target: GridLayout, ratio: CGFloat) -> Int {
        let width = gridView.bounds.width
        let contentPoint = CGPoint(x: location.x, y: location.y + scrollView.contentOffset.y)
        let touched = current.item(at: contentPoint, forWidth: width)

        var best = touched
        var bestDistance = CGFloat.infinity
        for rowShift in [0, -1, 1] {
            for column in 0..<current.columns {
                let item = (touched / current.columns + rowShift) * current.columns + column
                guard (0..<current.itemCount).contains(item) else { continue }
                let aX = current.itemCenter(item, forWidth: width).x
                let bX = target.itemCenter(item, forWidth: width).x
                let qX = (ratio * aX - bX) / (ratio - 1)
                guard qX >= 0, qX <= width else { continue }
                // Prefer the touched row; within a row, the nearest column.
                let distance = abs(aX - location.x) + abs(CGFloat(rowShift)) * width
                if distance < bestDistance {
                    best = item
                    bestDistance = distance
                }
            }
        }
        return best
    }

    private func update(_ pinch: UIPinchGestureRecognizer) {
        guard var transition = gridView.transition else { return }
        let width = gridView.bounds.width

        // Map pinch scale to morph progress so cell size tracks the fingers:
        // pitchA * scale == mix(pitchA, pitchB, progress).
        let ratio = transition.target.pitch(forWidth: width) / gridView.layout.pitch(forWidth: width)
        let progress = (pinch.scale - 1) / (ratio - 1)

        if progress >= 1 {        // passed the next tier mid-pinch: commit and chain
            commit()
            pinch.scale = 1
        } else if progress <= 0 { // reversed direction: cancel; a new transition will begin
            gridView.transition = nil
            endPinchInterval()
            pinch.scale = 1
        } else {
            transition.progress = progress
            gridView.transition = transition
            updateFade(forProgress: progress)
        }
    }

    private func finish(_ pinch: UIPinchGestureRecognizer) {
        guard let transition = gridView.transition else { return }
        let zoomingIn = transition.target.columns < gridView.layout.columns
        let flungTowardsTarget = zoomingIn ? pinch.velocity > 1 : pinch.velocity < -1
        animateSettle(committing: transition.progress > 0.5 || flungTowardsTarget)
    }

    private func commit() {
        guard let transition = gridView.transition else { return }
        gridView.layout = transition.target
        gridView.transition = nil // before touching contentOffset, which pans active transitions
        endPinchInterval()
        scrollView.contentSize = CGSize(
            width: gridView.bounds.width,
            height: transition.target.contentHeight(forWidth: gridView.bounds.width)
        )
        scrollView.contentOffset = CGPoint(
            x: 0,
            y: clampedOffset(transition.targetOffset, in: transition.target)
        )
    }

    private func clampedOffset(_ y: CGFloat, in layout: GridLayout) -> CGFloat {
        let inset = scrollView.adjustedContentInset
        let minY = -inset.top
        let maxY = max(minY, layout.contentHeight(forWidth: gridView.bounds.width)
                             - gridView.bounds.height + inset.bottom)
        return min(max(y, minY), maxY)
    }

    // MARK: Crossfade

    /// Photos doesn't crossfade interactively: the geometry stays glued to
    /// the fingers, but the incoming layer's opacity is all-or-nothing — a
    /// quick 0.2 s fade that fires once the gesture passes the halfway point
    /// (and fires back the other way if the pinch retreats past it).
    private func updateFade(forProgress progress: CGFloat) {
        let target: CGFloat = progress > 0.5 ? 1 : 0
        guard target != fadeTarget else { return }
        fadeTarget = target

        fade = (from: gridView.transition?.fade ?? 0, to: target, start: CACurrentMediaTime())
        if fadeLink == nil {
            let link = CADisplayLink(target: self, selector: #selector(stepFade))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            fadeLink = link
        }
    }

    @objc private func stepFade(_ link: CADisplayLink) {
        guard var transition = gridView.transition, let fade else { return cancelFade() }

        let time = min((CACurrentMediaTime() - fade.start) / 0.2, 1)
        transition.fade = fade.from + (fade.to - fade.from) * time
        gridView.transition = transition

        if time >= 1 { cancelFade() }
    }

    private func cancelFade() {
        fadeLink?.invalidate()
        fadeLink = nil
        fade = nil
    }

    // MARK: Release animation

    private func animateSettle(committing: Bool) {
        guard let transition = gridView.transition else { return }
        settle = (from: transition.progress, to: committing ? 1 : 0, start: CACurrentMediaTime())
        let link = CADisplayLink(target: self, selector: #selector(stepSettle))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
    }

    @objc private func stepSettle(_ link: CADisplayLink) {
        guard var transition = gridView.transition, let settle else {
            link.invalidate()
            settle = nil
            return
        }
        let time = min((CACurrentMediaTime() - settle.start) / 0.25, 1)
        transition.progress = settle.from + (settle.to - settle.from) * (1 - pow(1 - time, 2))
        gridView.transition = transition
        updateFade(forProgress: transition.progress)

        if time >= 1 {
            link.invalidate()
            self.settle = nil
            if settle.to == 1 {
                commit()
            } else {
                gridView.transition = nil
                endPinchInterval()
            }
        }
    }
}
