import DeskFuseAppSupport
import DeskFuseCore
import Foundation

@MainActor
final class SharedFileShelf {
    private final class Link {
        let session: DevicesPeerSession
        let binding: ControlBinding
        var advertised: Bool?
        var peerParticipates = false
        var revision: UInt64 = 0
        var pendingReveal = false
        var pendingAnchor: ShelfAnchor?
        var sent: Set<UUID> = []
        var preparing: Set<UUID> = []
        var queue: Task<Void, Never>?

        init(_ session: DevicesPeerSession, binding: ControlBinding) {
            self.session = session
            self.binding = binding
        }
    }

    private struct Item {
        let id = UUID()
        let url: URL
        let source: Link?
        let remoteID: UUID?
    }

    private weak var model: DevicesModel?
    private var shelf: FileShelfController? { model?.runtime?.fileShelf }
    private var links: [DeviceID: Link] = [:]
    private var items: [Item] = []

    init(model: DevicesModel) { self.model = model }

    func bind(_ shelf: FileShelfController) {
        shelf.onReveal = { [weak self] anchor in self?.reveal(anchor: anchor) }
        shelf.onLocalClose = { [weak self] in self?.hide() }
        shelf.onLocalAdd = { [weak self] urls in self?.add(urls) }
        shelf.onLocalRemove = { [weak self] urls in self?.remove(urls) }
        add(shelf.shelf.urls)
    }

    private func link(for session: DevicesPeerSession) -> Link? {
        guard session.sharedShelfAvailable, let binding = session.mainSnapshot?.binding else { return nil }
        if let existing = links[session.id] {
            if existing.session === session, existing.binding == binding { return existing }
            disconnect(existing)
        }
        let link = Link(session, binding: binding)
        links[session.id] = link
        return link
    }

    private func permits(_ link: Link) -> Bool {
        link.advertised == true && link.peerParticipates && model?.isShelfParticipant(link.session) == true
            && link.session.mainSnapshot?.binding == link.binding
    }

    func allows(_ session: DevicesPeerSession) -> Bool {
        guard let link = links[session.id], link.session === session else { return false }
        return permits(link)
    }

    func reconcile() {
        guard let model else { return }
        for link in Array(links.values) where !model.sessions.contains(where: { $0 === link.session })
            || !link.session.sharedShelfAvailable || link.session.mainSnapshot?.binding != link.binding {
            disconnect(link)
        }
        for session in model.sessions {
            guard let link = link(for: session) else { continue }
            let included = model.isShelfParticipant(session)
            guard link.advertised != included else { continue }
            link.advertised = included
            Task { [weak self, weak link] in
                guard let self, let link, links[session.id] === link, link.advertised == included else { return }
                do { try await session.sendShelfParticipation(included) }
                catch { if link.advertised == included { link.advertised = nil } }
            }
            if permits(link) { populate(link) } else { clear(link) }
        }
    }

    private func reveal(anchor: ShelfAnchor? = nil, except origin: Link? = nil) {
        reconcile()
        for link in links.values where link !== origin && link.advertised == true {
            guard permits(link) else {
                link.pendingReveal = true
                link.pendingAnchor = anchor
                continue
            }
            sendReveal(link, anchor: anchor)
        }
    }

    private func sendReveal(_ link: Link, anchor: ShelfAnchor?) {
        Task { [weak self] in
            guard self?.permits(link) == true else { return }
            try? await link.session.showSharedShelf(anchor: anchor)
        }
    }

    private func hide(except origin: Link? = nil) {
        reconcile()
        for link in links.values where link !== origin && link.advertised == true {
            link.pendingReveal = false
            link.pendingAnchor = nil
            guard permits(link) else { continue }
            Task { [weak self] in
                guard self?.permits(link) == true else { return }
                try? await link.session.hideSharedShelf()
            }
        }
    }

    private func add(_ urls: [URL]) {
        for url in urls where !items.contains(where: { $0.url == url }) {
            let item = Item(url: url, source: nil, remoteID: nil)
            items.append(item)
            for link in links.values where permits(link) { offer(item, to: link) }
        }
    }

    private func populate(_ link: Link) {
        if link.pendingReveal {
            let anchor = link.pendingAnchor
            link.pendingReveal = false
            link.pendingAnchor = nil
            sendReveal(link, anchor: anchor)
        }
        for item in items where item.source !== link { offer(item, to: link) }
    }

    private func offer(_ item: Item, to link: Link) {
        guard link.sent.insert(item.id).inserted else { return }
        let revision = link.revision
        let previous = link.queue
        link.queue = Task { [weak self, weak link] in
            await previous?.value
            guard let self, let link, !Task.isCancelled, permits(link), link.revision == revision, link.sent.contains(item.id) else { return }
            do {
                try await link.session.offerSharedShelf(itemID: item.id, url: item.url)
            } catch {
                DFLog.warning("shelf", "\(link.session.logTag) offer failed errorType=\(type(of: error))")
                if link.revision == revision, link.sent.remove(item.id) != nil, permits(link) {
                    shelf?.report("“\(item.url.lastPathComponent)”未能同步到\(link.session.peer.name)。请移除后重新拖入。")
                }
            }
        }
    }

    private func remove(_ urls: [URL]) {
        let removed = Set(urls)
        for item in items where removed.contains(item.url) { discard(item, consume: true) }
    }

    private func discard(_ item: Item, consume: Bool) {
        items.removeAll { $0.id == item.id }
        shelf?.removeRemote([item.url])
        if consume, let source = item.source, let id = item.remoteID, permits(source) {
            Task { [weak self] in
                guard self?.permits(source) == true else { return }
                try? await source.session.consumeSharedShelf(itemID: id)
            }
        }
        for link in links.values where link.sent.remove(item.id) != nil {
            Task { [weak self] in
                guard self?.permits(link) == true else { return }
                try? await link.session.withdrawSharedShelf(itemID: item.id)
            }
        }
    }

    private func clear(_ link: Link) {
        link.revision &+= 1
        link.pendingReveal = false
        link.pendingAnchor = nil
        link.queue?.cancel(); link.queue = nil
        for item in items where item.source === link { discard(item, consume: false) }
        link.sent.removeAll()
        link.preparing.removeAll()
        updatePreparing()
    }

    private func disconnect(_ link: Link) {
        links.removeValue(forKey: link.session.id)
        clear(link)
    }

    private func updatePreparing() { shelf?.setPreparing(links.values.reduce(0) { $0 + $1.preparing.count }) }

    func receive(_ event: PeerShelfEvent, from session: DevicesPeerSession) {
        if case .closed = event {
            if let link = links[session.id], link.session === session { disconnect(link) }
            return
        }
        guard let link = link(for: session) else { return }
        if case let .participation(enabled) = event {
            guard link.peerParticipates != enabled else { return }
            link.peerParticipates = enabled
            if permits(link) { populate(link) } else { clear(link) }
            return
        }
        guard permits(link), let runtime = model?.runtime else { return }
        switch event {
        case let .show(anchor):
            shelf?.show(runtime: runtime, anchor: anchor)
            reveal(anchor: anchor, except: link)
        case .hide:
            shelf?.hideRemote()
            hide(except: link)
        case let .offered(id, _):
            link.preparing.insert(id); updatePreparing()
        case let .ready(id, url):
            link.preparing.remove(id); updatePreparing()
            guard !items.contains(where: { $0.source === link && $0.remoteID == id }) else { return }
            let item = Item(url: url.standardizedFileURL, source: link, remoteID: id)
            items.append(item)
            shelf?.addRemote([item.url])
            for other in links.values where other !== link && permits(other) { offer(item, to: other) }
        case let .failed(id, message):
            DFLog.warning("shelf", "\(session.logTag) receive failed")
            link.preparing.remove(id); updatePreparing()
            link.sent.remove(id)
            shelf?.report(message)
        case let .withdrawn(id):
            link.preparing.remove(id); updatePreparing()
            if let item = items.first(where: { $0.source === link && $0.remoteID == id }) { discard(item, consume: false) }
        case let .consumed(id):
            if link.sent.remove(id) != nil, let item = items.first(where: { $0.id == id }) { discard(item, consume: true) }
        case .participation, .closed: break
        }
    }
}

extension DevicesModel {
    func allowIncomingShelf(_ session: DevicesPeerSession) -> Bool { sharedShelf.allows(session) }
    func receiveShelf(_ event: PeerShelfEvent, from session: DevicesPeerSession) { sharedShelf.receive(event, from: session) }

    func isShelfParticipant(_ session: DevicesPeerSession) -> Bool {
        guard !stopping, let runtime, runtime.preferences.isFeatureEnabled(.input), runtime.preferences.fileShelfAvailable,
              session.inputAvailable, let environment = inputEnvironment, !environment.pendingTransition,
              environment.sameDeskPeers.contains(session.id.fingerprint) else { return false }
        switch environment.roleState {
        case .activeController:
            return isPeerIncludedInScreenLayout(session.id.fingerprint) && !environment.peerReceiverPaused.contains(session.id.fingerprint)
        case let .controlled(controller): return session.id.fingerprint == controller
        default: return false
        }
    }
}
