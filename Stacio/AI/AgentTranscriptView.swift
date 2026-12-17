import AppKit

/// The scrolling transcript.
///
/// Rows are real views in a flipped stack inside an NSScrollView. A streaming
/// delta updates only the affected row, never the whole list. Following is
/// sticky: while the user is near the bottom new content keeps the view pinned;
/// scrolling up releases it.
@MainActor
final class AgentTranscriptView: NSView {
 private let scrollView = NSScrollView()
 private let stack = FlippedStackView()
 private var rows: [String: AgentRowView] = [:]
 private var allItems: [AgentItem] = []
 private var rowStates: [String: RowState] = [:]
 private struct RowState: Equatable {
     let item: AgentItem
     let width: CGFloat
     let active: Bool
     let completed: Bool
 }
 private let pageSize = 32
 private var visibleLimit = 32
 private var streamingTail: AgentItem?
 private var followScheduled = false
 private var completed = true
 private var turnActive = false
 private let earlier = NSButton(title: "显示更早的消息", target: nil, action: nil)
 private var orderedIDs: [String] = []
 private var lastMeasuredWidth: CGFloat = 0
 var appliedTextWidthForTesting: CGFloat? { lastMeasuredWidth > 0 ? lastMeasuredWidth : nil }
 private var isFollowing = true

 var onCopyRequest: ((String) -> Void)?

 override init(frame frameRect: NSRect) {
 super.init(frame: frameRect)
 translatesAutoresizingMaskIntoConstraints = false
 setUp()
 }

 required init?(coder: NSCoder) { return nil }

 private func setUp() {
 scrollView.translatesAutoresizingMaskIntoConstraints = false
 scrollView.hasVerticalScroller = true
 scrollView.hasHorizontalScroller = false
 scrollView.drawsBackground = false
 scrollView.automaticallyAdjustsContentInsets = false
 scrollView.contentInsets = NSEdgeInsets(top: AgentTheme.Metric.contentPaddingVertical, left:0, bottom: AgentTheme.Metric.contentPaddingVertical, right:0)
 scrollView.scrollerStyle = .overlay
 addSubview(scrollView)

 stack.translatesAutoresizingMaskIntoConstraints = false
 stack.orientation = .vertical
 stack.alignment = .leading
 stack.spacing = AgentTheme.Metric.messageGap
 stack.edgeInsets = NSEdgeInsets(top:0, left: AgentTheme.Metric.contentPaddingHorizontal, bottom:0, right: AgentTheme.Metric.contentPaddingHorizontal)
 earlier.target = self
 earlier.action = #selector(showEarlier)
 earlier.bezelStyle = .inline
 stack.addArrangedSubview(earlier)
 earlier.isHidden = true
 scrollView.documentView = stack

 NSLayoutConstraint.activate([
 scrollView.topAnchor.constraint(equalTo: topAnchor),
 scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
 scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
 scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
 stack.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor)
 ])

 scrollView.contentView.postsBoundsChangedNotifications = true
 NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
 }

 deinit {
 NotificationCenter.default.removeObserver(self)
 }

 /// Content width with a sane fallback: during the first load the scroll view has
 /// not laid out yet, and a0 width would collapse every wrapping label.
 private func resolvedContentWidth() -> CGFloat {
 let available = scrollView.contentSize.width
 if available > 80 { return available }
 let bounds = scrollView.bounds.width
 if bounds > 80 { return bounds }
 return 320
 }

 // The inspector host has its new bounds before Auto Layout resizes the clip view.
 // Reflow existing text without replacing its storage or changing the selection.
 func resizeVisibleMessages(to width: CGFloat) {
     guard width > 80, abs(width - lastMeasuredWidth) > 0.5 else { return }
     let rowWidth = width - 2 * AgentTheme.Metric.contentPaddingHorizontal
     for row in rows.values {
         row.reflowText(rowWidth: rowWidth)
     }
     lastMeasuredWidth = width
 }

 func reload(items: [AgentItem], completed: Bool = true, turnActive: Bool = false) {
     if allItems.first?.id != items.first?.id {
         visibleLimit = pageSize
         isFollowing = true
     } else if !isFollowing, items.count > allItems.count {
         visibleLimit += items.count - allItems.count
     }
     streamingTail = nil
     allItems = items
     self.completed = completed
     self.turnActive = turnActive
     renderWindow()
 }

 @objc private func showEarlier() {
     guard allItems.count > visibleLimit else { return }
     let anchor = orderedIDs.first.flatMap { rows[$0] }
     let offset = (anchor?.frame.minY ?? 0) - scrollView.contentView.bounds.minY
     isFollowing = false
     visibleLimit += pageSize
     renderWindow()
     layoutSubtreeIfNeeded()
     if let anchor {
         scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, anchor.frame.minY - offset)))
     }
 }

 private func renderWindow() {
     let items = allItems.suffix(visibleLimit)
     earlier.isHidden = items.count == allItems.count
     let identifiers = items.map(\.id)
     let width = resolvedContentWidth()
     lastMeasuredWidth = width
     let lastUser = items.lastIndex { $0.kind == .user } ?? -1
     if identifiers != orderedIDs {
         let keep = Set(identifiers)
         for id in orderedIDs where !keep.contains(id) {
             rows.removeValue(forKey: id)?.removeFromSuperview()
             rowStates.removeValue(forKey: id)
         }
         for (index, item) in items.enumerated() {
             let row = rows[item.id] ?? makeRow(for: item)
             rows[item.id] = row
             if row.superview == nil {
                 stack.insertArrangedSubview(row, at: index + 1)
                 pinRowWidth(row)
             } else if stack.arrangedSubviews[index + 1] !== row {
                 stack.removeArrangedSubview(row)
                 stack.insertArrangedSubview(row, at: index + 1)
             }
         }
         orderedIDs = identifiers
     }
     for index in items.indices {
         let item = index == allItems.indices.last ? streamingTail ?? items[index] : items[index]
         let ended = index + 1 < items.endIndex ? items[index + 1].kind == .user : (completed || item.endedForBudget == true)
         let state = RowState(item: item, width: width, active: item.kind == .assistant && turnActive && index > lastUser,
                              completed: item.kind == .assistant && ended && !item.aborted && !item.isStreaming && !item.text.isEmpty)
         guard state != rowStates[item.id], let row = rows[item.id] else { continue }
         rowStates[item.id] = state
         let assistant = row as? AgentAssistantMessageView
         assistant?.setReasoningTurnActive(state.active)
         row.update(item: item, width: width)
         assistant?.showCompletion(state.completed)
     }
     if isFollowing { scheduleFollow() }
 }

 func updateStreaming(item: AgentItem) {
     guard let row = rows[item.id] else { return }
     // A full reload supplies the definitive snapshot. Do not mutate allItems
     // on each delta; that would copy the conversation's entire items array.
     streamingTail = item
     row.update(item: item, width: resolvedContentWidth())
     rowStates.removeValue(forKey: item.id)
     if isFollowing { scheduleFollow() }
 }

 /// Defer until the document has its actual frame. Asking the stack for its
 /// fitting size in every token/scroll notification runs the constraint solver.
 private func scheduleFollow() {
     guard !followScheduled else { return }
     followScheduled = true
     DispatchQueue.main.async { [weak self] in
         guard let self else { return }
         self.followScheduled = false
         if self.isFollowing { self.scrollToBottom(animated: false) }
     }
 }

 func scrollToBottom(animated: Bool) {
 layoutSubtreeIfNeeded()
 let height = stack.frame.height
 let visible = scrollView.contentSize.height
 let target = max(0, height - visible + scrollView.contentInsets.bottom)
 if target <= 0 { return }
 let point = NSPoint(x:0, y: target)
 if animated {
 NSAnimationContext.runAnimationGroup { context in
 context.duration = 0.18
 scrollView.contentView.animator().setBoundsOrigin(point)
 }
 } else {
 scrollView.contentView.setBoundsOrigin(point)
 }
 isFollowing = true
 }

 /// Pins a row to the transcript content width after it joins the stack.
 private func pinRowWidth(_ row: AgentRowView) {
 guard row.superview === stack else { return }
 row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -AgentTheme.Metric.contentPaddingHorizontal * 2).isActive = true
 }

 private func makeRow(for item: AgentItem) -> AgentRowView {
 switch item.kind {
 case .user:
 return AgentUserMessageView(onCopy: { [weak self] text in self?.onCopyRequest?(text) })
 case .tool:
 return AgentToolCardView()
 case .error:
 return AgentErrorRowView()
 case .rejected:
 return AgentRejectedRowView()
 case .assistant:
 return AgentAssistantMessageView(onCopy: { [weak self] text in self?.onCopyRequest?(text) })
 }
 }

 private var lastScrollY: CGFloat = 0
 @objc private func boundsChanged() {
 let visible = scrollView.contentView.bounds
 defer { lastScrollY = visible.minY }
 guard visible.minY != lastScrollY else { return }
 let total = stack.frame.height
 let distance = total - (visible.origin.y + visible.height)
 isFollowing = distance <= 8
 }
}

/// Top-down vertical stack that pins content to the top of the clip view.
final class FlippedStackView: NSStackView {
 override var isFlipped: Bool { return true }

 override func layout() {
 super.layout()
 if let documentView = superview {
 let width = documentView.bounds.width
 if abs(frame.width - width) > 0.5 {
 frame.size.width = width
 }
 }
 }
}
