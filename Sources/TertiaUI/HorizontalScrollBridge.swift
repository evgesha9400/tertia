import AppKit
import SwiftUI

@MainActor
public final class HorizontalScrollController: ObservableObject {
    @Published public private(set) var offset: CGFloat = 0
    @Published public private(set) var maxOffset: CGFloat = 0
    fileprivate weak var scrollView: NSScrollView?

    public init() {}

    public var canScrollLeft: Bool { offset > 2 }
    public var canScrollRight: Bool { maxOffset > 2 && offset < maxOffset - 2 }

    fileprivate func attach(_ scrollView: NSScrollView) {
        self.scrollView = scrollView
        syncMetrics()
    }

    public func syncMetrics() {
        guard let sv = scrollView else { return }
        let viewW = sv.contentView.bounds.width
        let docW = sv.documentView?.frame.width ?? viewW
        let maxX = max(0, docW - viewW)
        let curX = min(max(sv.contentView.bounds.origin.x, 0), maxX)
        if abs(curX - offset) > 0.5 || abs(maxX - maxOffset) > 0.5 {
            offset = curX; maxOffset = maxX
        }
    }

    public func step(by delta: CGFloat, animated: Bool = true) {
        guard let sv = scrollView else { return }
        scroll(to: sv.contentView.bounds.origin.x + delta, animated: animated)
    }

    public func scrollToReveal(minX: CGFloat, width: CGFloat, animated: Bool = true) {
        guard let sv = scrollView else { return }
        let curX = sv.contentView.bounds.origin.x, viewW = sv.contentView.bounds.width
        guard viewW > 0 else { return }
        if minX < curX + 4 { scroll(to: minX - 12, animated: animated) }
        else if minX + width > curX + viewW - 4 { scroll(to: minX + width - viewW + 12, animated: animated) }
    }

    public func scroll(to x: CGFloat, animated: Bool = true) {
        guard let sv = scrollView else { return }
        let viewW = sv.contentView.bounds.width, docW = sv.documentView?.frame.width ?? viewW
        let maxX = max(0, docW - viewW), clamped = min(max(x, 0), maxX)
        let point = NSPoint(x: clamped, y: sv.contentView.bounds.origin.y)
        offset = clamped; maxOffset = maxX
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.2; ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ctx.allowsImplicitAnimation = true
                sv.contentView.animator().setBoundsOrigin(point)
            }, completionHandler: { [weak self] in Task { @MainActor [weak self] in self?.finishScroll() } })
        } else {
            sv.contentView.setBoundsOrigin(point)
            sv.reflectScrolledClipView(sv.contentView)
            syncMetrics()
        }
    }

    private func finishScroll() {
        guard let sv = scrollView else { return }
        sv.reflectScrolledClipView(sv.contentView)
        syncMetrics()
    }
}

struct HorizontalScrollBridge: NSViewRepresentable {
    let controller: HorizontalScrollController

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { [weak coordinator = context.coordinator, weak view] in
            if let view { coordinator?.attachIfNeeded(from: view) }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.controller = controller
        DispatchQueue.main.async { [weak coordinator = context.coordinator, weak nsView] in
            if let nsView { coordinator?.attachIfNeeded(from: nsView) }
            coordinator?.controller?.syncMetrics()
        }
    }

    @MainActor
    final class Coordinator {
        weak var controller: HorizontalScrollController?
        private weak var observedClip: NSClipView?
        private weak var observedDoc: NSView?
        nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []

        init(controller: HorizontalScrollController) { self.controller = controller }
        deinit { tokens.forEach(NotificationCenter.default.removeObserver) }

        func attachIfNeeded(from view: NSView) {
            guard let sv = findScrollView(from: view) else { return }
            let clip = sv.contentView, doc = sv.documentView
            if observedClip === clip && observedDoc === doc { controller?.attach(sv); return }
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens.removeAll()
            observedClip = clip; observedDoc = doc
            clip.postsBoundsChangedNotifications = true; clip.postsFrameChangedNotifications = true
            let nc = NotificationCenter.default
            let handler: @Sendable (Notification) -> Void = { [weak controller] _ in
                Task { @MainActor [weak controller] in controller?.syncMetrics() }
            }
            tokens.append(nc.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main, using: handler))
            tokens.append(nc.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: .main, using: handler))
            if let doc {
                doc.postsFrameChangedNotifications = true
                tokens.append(nc.addObserver(forName: NSView.frameDidChangeNotification, object: doc, queue: .main, using: handler))
            }
            controller?.attach(sv)
        }

        private func findScrollView(from view: NSView) -> NSScrollView? {
            if let sv = view.enclosingScrollView { return sv }
            var cur = view.superview
            while let s = cur { if let sv = s as? NSScrollView { return sv }; cur = s.superview }
            return nil
        }
    }
}
