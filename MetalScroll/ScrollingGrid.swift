import UIKit
import os

/// The technique, in one view:
///
/// - A `UIScrollView` with no content runs the *physics* — touch tracking,
///   deceleration, rubber-banding. It sits on top, transparent and empty,
///   so it owns every touch but draws nothing.
/// - A `MetalGridView` underneath does all the *drawing*.
/// - The entire contract between them is one number: `contentOffset.y`.
final class ScrollingGridView: UIView, UIScrollViewDelegate {
    let gridView = MetalGridView()
    private let scrollView = UIScrollView()
    private var zoom: ZoomInteraction!

    /// ProMotion picks its refresh rate from what clients *request*, not
    /// from what they draw. An on-demand MTKView presents frames but never
    /// votes, so during a fling the panel hunts between 80 and 120 Hz — and
    /// every 12.5 ms frame at 80 Hz is a logged hitch. This display link
    /// draws nothing; it exists purely to pin the panel at 120 Hz while the
    /// scroll physics are live.
    private var rateRequest: CADisplayLink?
    private var scrollInterval: OSSignpostIntervalState? // marks the scroll in traces

    override init(frame: CGRect) {
        super.init(frame: frame)
        scrollView.delegate = self
        scrollView.backgroundColor = .clear
        addSubview(gridView)
        addSubview(scrollView) // topmost, so it receives all touches
        zoom = ZoomInteraction(scrollView: scrollView, gridView: gridView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        gridView.layout.spacing = 1 / traitCollection.displayScale // one device pixel
        gridView.frame = bounds
        scrollView.frame = bounds
        scrollView.contentSize = CGSize(
            width: bounds.width,
            height: gridView.layout.contentHeight(forWidth: bounds.width)
        )
    }

    /// Fires every frame while dragging, decelerating and bouncing.
    /// Forwarding the offset is the whole technique.
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        gridView.scrollOffset = scrollView.contentOffset.y
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard rateRequest == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(rateRequestDidFire))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        rateRequest = link
        scrollInterval = pointsOfInterest.beginInterval("Scroll")
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { endRateRequest() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        endRateRequest()
    }

    @objc private func rateRequestDidFire() {} // the request *is* the link

    private func endRateRequest() {
        rateRequest?.invalidate()
        rateRequest = nil
        if let scrollInterval { pointsOfInterest.endInterval("Scroll", scrollInterval) }
        scrollInterval = nil
    }
}
