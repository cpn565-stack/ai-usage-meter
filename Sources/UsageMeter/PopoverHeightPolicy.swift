import AppKit

/// Pure logical-point geometry. The fixed control area includes attention and footer.
enum PopoverHeightPolicy {
    static func budget(anchor: CGRect, visibleFrame: CGRect) -> CGFloat {
        let below = max(0, min(anchor.minY, visibleFrame.maxY) - visibleFrame.minY)
        return floor(max(0, below - 28))
    }

    static func size(naturalList: CGFloat, fixed: CGFloat, budget: CGFloat?,
                     fallbackList: CGFloat = 460) -> (list: CGFloat, content: CGFloat) {
        let fixed = ceil(max(0, fixed))
        // In extremely small available geometry prioritize intact controls; AppKit
        // can reposition the popover. A normal display uses the measured budget.
        let cap = budget.map { max(1, floor($0) - fixed) } ?? fallbackList
        let list = min(max(ceil(naturalList), 1), cap)
        return (list, fixed + list)
    }
}
