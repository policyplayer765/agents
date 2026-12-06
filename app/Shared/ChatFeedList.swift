#if os(iOS)
import ChatLayout
import SwiftUI
import UIKit

@MainActor
final class ChatFeedController: NSObject, UICollectionViewDelegate {
    private enum RowID: Hashable {
        case message(String, occurrence: Int)
        case runningTasks
    }

    private struct Row: Equatable {
        let item: Item?
        let index: Int
        let presentation: ChatFeedRowPresentation

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.item == rhs.item && lhs.presentation == rhs.presentation
        }
    }

    private weak var collection: ChatFeedCollectionView?
    private var dataSource: ChatLayoutDiffableDataSource<Int, RowID>?
    private var rows: [RowID: Row] = [:]
    private var rowOrder: [RowID] = []
    private var messagePositions: [String: Int] = [:]
    private var render: ((Item, Int) -> AnyView)?
    private var runningTasks = 0
    private var contentPadding: CGFloat = 0
    private var pinNumber = 0
    private var updateInFlight = false
    private var pendingUpdate: (() -> Void)?
    private var geometryPending = false
    private var dragInProgress = false
    private var requestedRow: (id: String, anchor: UnitPoint)?
    private var onDrag: (() -> Void)?
    private var onReplyTopLock: (() -> Void)?
    private var feed: FeedCache?
    private var following: Binding<Bool>?
    private var atBottom: Binding<Bool>?
    private var seenBottom: Binding<Bool>?

    func attach(_ collection: ChatFeedCollectionView) {
        self.collection = collection
        collection.delegate = self
        collection.onLayout = { [weak self] in self?.scheduleGeometryUpdate() }
        dataSource = ChatLayoutDiffableDataSource(collectionView: collection) { [weak self] collection, indexPath, id in
            let cell = collection.dequeueReusableCell(withReuseIdentifier: ChatFeedCell.reuseIdentifier, for: indexPath)
            guard let self, let row = self.rows[id] else { return cell }
            cell.contentConfiguration = UIHostingConfiguration {
                Group {
                    if let item = row.item {
                        self.render?(item, row.index)
                    } else {
                        RunningTasksLine(count: self.runningTasks)
                    }
                }
                .padding(.horizontal, self.contentPadding)
                .fixedSize(horizontal: false, vertical: true)
                .scaleEffect(x: 1, y: -1)
            }
            .margins(.all, 0)
            .minSize(width: 0, height: 0)
            cell.backgroundConfiguration = .clear()
            return cell
        }
    }

    func update<RowView: View>(_ view: ChatFeedList<RowView>) {
        feed = view.feed
        following = view.$following
        atBottom = view.$atBottom
        seenBottom = view.$seenBottom
        onDrag = view.onDrag
        onReplyTopLock = view.onReplyTopLock
        view.feed.chatList = self
        view.feed.scrollToBottom = { [weak self] in self?.scrollToNewest(animated: false) }
        view.feed.scrollToY = { [weak self] in self?.scrollToContentY($0) }
        view.feed.scrollToId = { [weak self] in self?.scrollTo(id: $0, anchor: $1) }
        pendingUpdate = { [weak self] in self?.apply(view) }
        if !updateInFlight {
            scheduleGeometryUpdate()
        }
    }

    private func apply<RowView: View>(_ view: ChatFeedList<RowView>) {
        guard let collection, let dataSource else { return }
        let layout = collection.chatLayout
        let pinChanged = view.pin.n != pinNumber
        pinNumber = view.pin.n
        let shouldFollow = (pinChanged || view.following) && !dragInProgress && !view.feed.fingerDown
        layout.keepContentOffsetAtBottomOnBatchUpdates = !shouldFollow
        render = { item, index in
            AnyView(view.row(item, index)
                .frame(maxWidth: view.maxWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading))
        }
        collection.backgroundColor = UIColor(view.background)

        // The collection's bottom edge is the reading edge after the flip.
        // ChatLayout compensates there as rows are inserted, removed or self-size.
        var nextRows: [RowID: Row] = [:]
        var nextOrder: [RowID] = []
        if view.runningTasks > 0 {
            nextOrder.append(.runningTasks)
            nextRows[.runningTasks] = Row(item: nil, index: 0, presentation: view.presentation)
        }
        var occurrences: [String: Int] = [:]
        var nextPositions: [String: Int] = [:]
        for index in view.items.indices.reversed() {
            let item = view.items[index]
            let occurrence = occurrences[item.id, default: 0]
            let id = RowID.message(item.id, occurrence: occurrence)
            occurrences[item.id] = occurrence + 1
            if occurrence == 0 { nextPositions[item.id] = nextOrder.count }
            nextOrder.append(id)
            nextRows[id] = Row(item: item, index: index, presentation: view.rowPresentation[index])
        }
        let refreshAll = contentPadding != view.contentPadding
        contentPadding = view.contentPadding
        let changed = nextOrder.filter { id in
            guard let old = rows[id] else { return false }
            return refreshAll || old != nextRows[id] || (id == .runningTasks && runningTasks != view.runningTasks)
        }

        if rowOrder == nextOrder && changed.isEmpty {
            rows = nextRows
            finishUpdate(pin: pinChanged && shouldFollow, animated: view.pin.animated)
            return
        }

        var snapshot = NSDiffableDataSourceSnapshot<Int, RowID>()
        snapshot.appendSections([0])
        snapshot.appendItems(nextOrder)
        snapshot.reconfigureItems(changed)
        updateInFlight = true
        dataSource.apply(snapshot, animatingDifferences: false, commitAlongsideUpdates: {
            self.rows = nextRows
            self.rowOrder = nextOrder
            self.messagePositions = nextPositions
            self.runningTasks = view.runningTasks
        }, completion: { [weak self] in
            guard let self else { return }
            self.updateInFlight = false
            self.finishUpdate(pin: pinChanged && shouldFollow, animated: view.pin.animated)
            self.scheduleGeometryUpdate()
        })
    }

    private func finishUpdate(pin: Bool, animated: Bool) {
        if let requestedRow, scrollToRow(id: requestedRow.id, anchor: requestedRow.anchor) {
            self.requestedRow = nil
        } else if pin && !dragInProgress && !(feed?.fingerDown ?? false) {
            scrollToNewest(animated: animated)
        }
        publishGeometry()
    }

    private func scheduleGeometryUpdate() {
        guard !geometryPending else { return }
        geometryPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.geometryPending = false
            if !self.updateInFlight, let apply = self.pendingUpdate {
                self.pendingUpdate = nil
                apply()
            }
            self.publishGeometry()
            self.updateBottomFlags()
            if !self.updateInFlight { self.checkForLongReply() }
        }
    }

    private var newestOffset: CGFloat { -(collection?.adjustedContentInset.top ?? 0) }

    func scrollToNewest(animated: Bool) {
        guard let collection else { return }
        requestedRow = nil
        setFollowing(true)
        collection.setContentOffset(CGPoint(x: 0, y: newestOffset), animated: animated)
        publishGeometry()
        updateBottomFlags()
    }

    func scrollTo(id: String, anchor: UnitPoint) {
        setFollowing(false)
        requestedRow = scrollToRow(id: id, anchor: anchor) ? nil : (id, anchor)
    }

    private func scrollToRow(id: String, anchor: UnitPoint) -> Bool {
        guard let collection,
              let index = messagePositions[id],
              collection.bounds.height > 0 else { return false }
        let path = IndexPath(item: index, section: 0)
        collection.layoutIfNeeded()
        // UIKit brings the estimated row on screen. Once measured, align its actual frame.
        collection.scrollToItem(at: path, at: anchor.y == 0 ? .bottom : .centeredVertically, animated: false)
        collection.layoutIfNeeded()
        guard let frame = collection.layoutAttributesForItem(at: path)?.frame else { return false }
        let viewport = collection.chatLayout.visibleBounds
        setOffset(frame.maxY - viewport.height + anchor.y * (viewport.height - frame.height)
            - collection.adjustedContentInset.top)
        publishGeometry()
        return true
    }

    func scrollNearNewest(gap: CGFloat) {
        setFollowing(false)
        setOffset(newestOffset + gap)
    }

    private func scrollToContentY(_ y: CGFloat) {
        guard let collection else { return }
        setOffset(collection.contentSize.height - collection.bounds.height - y)
    }

    private func setOffset(_ y: CGFloat) {
        guard let collection else { return }
        let oldestOffset = max(newestOffset, collection.contentSize.height - collection.bounds.height + collection.adjustedContentInset.bottom)
        collection.setContentOffset(CGPoint(x: 0, y: min(max(y, newestOffset), oldestOffset)), animated: false)
    }

    func publishGeometry() {
        guard let collection, let feed else { return }
        let height = collection.contentSize.height
        let viewportHeight = collection.bounds.height
        // FeedCache uses top-down coordinates for both platforms.
        let viewportTop = height - collection.bounds.maxY
        feed.offY = viewportTop
        feed.insetTop = collection.adjustedContentInset.bottom
        feed.insetBottom = collection.adjustedContentInset.top
        feed.contentH = height
        feed.containerH = viewportHeight
        feed.viewportH = viewportHeight
        feed.gap = max(0, collection.contentOffset.y - newestOffset)
        feed.rowFrames.removeAll(keepingCapacity: true)
        feed.qaY.removeAll(keepingCapacity: true)
        for path in collection.indexPathsForVisibleItems {
            guard rowOrder.indices.contains(path.item),
                  case .message(let id, let occurrence) = rowOrder[path.item], occurrence == 0,
                  let frame = collection.layoutAttributesForItem(at: path)?.frame else { continue }
            let top = height - frame.maxY
            feed.rowFrames[id] = (top, top + frame.height)
            feed.qaY[id] = top - viewportTop
        }
        feed.capture()
    }

    private func updateBottomFlags() {
        guard let feed, collection?.bounds.height ?? 0 > 0 else { return }
        let newest = feed.gap <= 2
        if newest != atBottom?.wrappedValue { atBottom?.wrappedValue = newest }
        if newest && seenBottom?.wrappedValue == false { seenBottom?.wrappedValue = true }
    }

    func checkForLongReply() {
        guard let feed, let collection, !updateInFlight, following?.wrappedValue == true, !dragInProgress,
              let trigger = feed.followLockTriggerId,
              let frame = rowFrame(for: trigger),
              frame.maxY > newestOffset + collection.bounds.height + 8 else { return }
        let preferred = feed.followLockId ?? trigger
        let id = rowFrame(for: preferred).map { $0.maxY - frame.maxY < collection.bounds.height * 0.55 } == true ? preferred : trigger
        scrollTo(id: id, anchor: .top)
        onReplyTopLock?()
    }

    private func rowFrame(for id: String) -> CGRect? {
        guard let collection, let index = messagePositions[id] else { return nil }
        return collection.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame
    }

    private func setFollowing(_ value: Bool) {
        if following?.wrappedValue != value { following?.wrappedValue = value }
        feed?.follow = value
        collection?.chatLayout.keepContentOffsetAtBottomOnBatchUpdates = !value
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        scheduleGeometryUpdate()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        dragInProgress = true
        requestedRow = nil
        feed?.fingerDown = true
        setFollowing(false)
        onDrag?()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settle() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        settle()
    }

    private func settle() {
        dragInProgress = false
        feed?.fingerDown = false
        publishGeometry()
        setFollowing((feed?.gap ?? .infinity) <= 2)
        updateBottomFlags()
    }
}

@MainActor
final class ChatFeedCollectionView: UICollectionView {
    var onLayout: (() -> Void)?
    var chatLayout: CollectionViewChatLayout { collectionViewLayout as! CollectionViewChatLayout }

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

private final class ChatFeedCell: UICollectionViewCell {
    static let reuseIdentifier = "chat-feed-cell"

    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        let size = contentView.systemLayoutSizeFitting(
            CGSize(width: attributes.size.width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        attributes.size.height = ceil(size.height)
        return attributes
    }
}

struct ChatFeedRowPresentation: Equatable {
    var showOriginal: Bool
    var claude: Bool
    var backgroundTasks: Set<String>
    var continues = false
    var endsRun = true
    var showSender = false
}

struct ChatFeedList<Row: View>: UIViewRepresentable {
    let items: [Item]
    let spacing: CGFloat
    let contentPadding: CGFloat
    let maxWidth: CGFloat
    let runningTasks: Int
    let pin: PinRequest
    let background: Color
    let presentation: ChatFeedRowPresentation
    let rowPresentation: [ChatFeedRowPresentation]
    @Binding var following: Bool
    @Binding var atBottom: Bool
    @Binding var seenBottom: Bool
    let feed: FeedCache
    let onDrag: () -> Void
    let onReplyTopLock: () -> Void
    @ViewBuilder let row: (Item, Int) -> Row

    func makeCoordinator() -> ChatFeedController { ChatFeedController() }

    func makeUIView(context: Context) -> ChatFeedCollectionView {
        let layout = CollectionViewChatLayout()
        layout.settings.interItemSpacing = spacing
        layout.settings.additionalInsets = UIEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        layout.supportSelfSizingInvalidation = true
        let collection = ChatFeedCollectionView(frame: .zero, collectionViewLayout: layout)
        collection.register(ChatFeedCell.self, forCellWithReuseIdentifier: ChatFeedCell.reuseIdentifier)
        collection.keyboardDismissMode = .interactive
        collection.contentInsetAdjustmentBehavior = .never
        collection.alwaysBounceVertical = true
        collection.transform = CGAffineTransform(scaleX: 1, y: -1)
        context.coordinator.attach(collection)
        return collection
    }

    func updateUIView(_ collection: ChatFeedCollectionView, context: Context) {
        if collection.chatLayout.settings.interItemSpacing != spacing {
            collection.chatLayout.settings.interItemSpacing = spacing
        }
        context.coordinator.update(self)
    }
}
#endif
