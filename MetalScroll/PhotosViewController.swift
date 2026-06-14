import UIKit
import Metal
import os

/// Pick how many photos to show, then the grid takes the screen —
/// thumbnails stream into the atlas and pop into the grid as they arrive,
/// replacing their white placeholders.
final class PhotosViewController: UIViewController {
    private let deniedLabel = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let buttons = [100, 1_000, 5_000, 10_000, 20_000].map { count in
            var config = UIButton.Configuration.borderedProminent()
            config.title = "Get \(count.formatted()) photos"
            return UIButton(configuration: config,
                            primaryAction: UIAction { [weak self] _ in self?.load(count) })
        }

        deniedLabel.text = "Photo library access is needed for this app."
        deniedLabel.font = .preferredFont(forTextStyle: .footnote)
        deniedLabel.textColor = .secondaryLabel
        deniedLabel.isHidden = true

        let stack = UIStackView(arrangedSubviews: buttons + [deniedLabel])
        stack.axis = .vertical
        stack.spacing = 16
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    private func load(_ count: Int) {
        pointsOfInterest.emitEvent("Pick photo count", "\(count)")
        Task {
            guard let atlas = await PhotoAtlas.request(itemCount: count,
                                                       device: MTLCreateSystemDefaultDevice()!)
            else {
                deniedLabel.isHidden = false
                return
            }
            let grid = ScrollingGridView(frame: view.bounds)
            grid.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            grid.gridView.layout.itemCount = atlas.itemCount
            grid.gridView.atlas = atlas
            view.addSubview(grid) // covers the picker, edge to edge
        }
    }
}
