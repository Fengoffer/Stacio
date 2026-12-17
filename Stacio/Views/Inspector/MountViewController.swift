import AppKit

final class MountViewController: NSViewController {
    private let context: TunnelLiveSessionContext
    private let storeKey: String
    private let runner = SSHDirectoryMountRunner.shared
    private var profiles: [SSHDirectoryMount] = []
    private var state: SSHDirectoryMountRunner.State?
    private var busy = false

    private let selection = NSPopUpButton()
    private let direction = NSSegmentedControl(labels: ["远端 → Mac", "Mac → 远端"], trackingMode: .selectOne, target: nil, action: nil)
    private let local = NSTextField()
    private let remote = NSTextField()
    private let endpoint = NSTextField()
    private let readOnly = NSButton(checkboxWithTitle: "只读", target: nil, action: nil)
    private let reconnect = NSButton(checkboxWithTitle: "连接中断后自动恢复", target: nil, action: nil)
    private let instructions = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private lazy var mount = NSButton(title: "挂载", target: self, action: #selector(start))
    private lazy var unmount = NSButton(title: "卸载", target: self, action: #selector(stop))
    private lazy var reveal = NSButton(title: "在 Finder 中显示", target: self, action: #selector(showInFinder))
    private lazy var remove = NSButton(title: "移除配置", target: self, action: #selector(removeProfile))
    private lazy var endpointRow = row("Mac SFTP", endpoint)

    init(context: TunnelLiveSessionContext, sessionIdentifier: String) {
        self.context = context
        self.storeKey = "stacio.sshfs.profiles.\(sessionIdentifier)"
        super.init(nibName: nil, bundle: nil)
        if let data = UserDefaults.standard.data(forKey: storeKey) {
            profiles = (try? JSONDecoder().decode([SSHDirectoryMount].self, from: data)) ?? []
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView()
        let title = NSTextField(labelWithString: "SSHFS 目录挂载")
        title.font = .systemFont(ofSize: NSFont.systemFontSize + 3, weight: .semibold)
        let host = NSTextField(labelWithString: "\(context.config.username)@\(context.config.host):\(context.config.port)")
        host.textColor = .secondaryLabelColor
        selection.target = self
        selection.action = #selector(selectionChanged)
        direction.target = self
        direction.action = #selector(updateControls)
        local.placeholderString = "~/Documents/Remote"
        remote.placeholderString = "/srv/shared"
        endpoint.placeholderString = "user@mac.local"
        instructions.textColor = .secondaryLabelColor
        let refresh = NSButton(title: "刷新状态", target: self, action: #selector(refreshStatus))
        let done = NSButton(title: "完成", target: self, action: #selector(closeSheet))
        done.keyEquivalent = "\u{1b}"
        let actions = NSStackView(views: [mount, unmount, reveal, refresh, remove, done])
        actions.spacing = 6
        let stack = NSStackView(views: [title, host, row("配置", selection), row("方向", direction),
                                       row("Mac 目录", local), row("远端目录", remote), endpointRow,
                                       NSStackView(views: [readOnly, reconnect]), instructions, status, actions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 11
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -20),
            stack.widthAnchor.constraint(greaterThanOrEqualToConstant: 520),
            instructions.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        reloadMenu(select: profiles.first?.id)
    }

    private func row(_ title: String, _ control: NSView) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.widthAnchor.constraint(equalToConstant: 70).isActive = true
        control.widthAnchor.constraint(greaterThanOrEqualToConstant: 320).isActive = true
        let stack = NSStackView(views: [label, control])
        stack.spacing = 8
        return stack
    }

    private var profile: SSHDirectoryMount? {
        let index = selection.indexOfSelectedItem - 1
        return profiles.indices.contains(index) ? profiles[index] : nil
    }

    private func reloadMenu(select id: UUID?, refresh: Bool = true) {
        selection.removeAllItems()
        selection.addItem(withTitle: "新建挂载…")
        for entry in profiles {
            let item = NSMenuItem(title: "\(entry.direction == .remoteToMac ? "远端 → Mac" : "Mac → 远端")：\(entry.mountPath)", action: nil, keyEquivalent: "")
            selection.menu?.addItem(item)
        }
        selection.selectItem(at: profiles.firstIndex { $0.id == id }.map { $0 + 1 } ?? 0)
        applySelection(refresh: refresh)
    }

    @objc private func selectionChanged() {
        applySelection(refresh: true)
    }

    private func applySelection(refresh: Bool) {
        let entry = profile
        direction.selectedSegment = entry?.direction.rawValue ?? 0
        local.stringValue = entry?.localPath ?? ""
        remote.stringValue = entry?.remotePath ?? ""
        endpoint.stringValue = entry?.macEndpoint ?? ""
        readOnly.state = entry?.readOnly == false ? .off : .on
        reconnect.state = entry?.reconnect == false ? .off : .on
        state = nil
        status.stringValue = ""
        updateControls()
        if refresh && entry != nil { refreshStatus() }
    }

    @objc private func updateControls() {
        let reverse = direction.selectedSegment == 1
        endpointRow.isHidden = !reverse
        instructions.stringValue = reverse
            ? "远端需要 Linux 和 sshfs。请在 Mac 上开启远程登录，并在远端账户中预先配置 Mac 的 SSH 密钥登录和主机信任。"
            : "Mac 上需要安装 macFUSE 和 SSHFS；远端需要启用 SFTP。"
        let editable = profile == nil && !busy
        direction.isEnabled = editable
        [local, remote, endpoint, readOnly, reconnect].forEach { $0.isEnabled = editable }
        selection.isEnabled = !busy
        mount.isEnabled = !busy && (profile == nil || state == .inactive)
        unmount.isEnabled = !busy && state == .mounted
        reveal.isEnabled = !busy && !reverse && state == .mounted
        remove.isEnabled = !busy && profile != nil && (state == .inactive || state == .occupied)
    }

    @objc private func refreshStatus() {
        guard let profile, !busy else { return }
        perform(message: "正在检查挂载…") { runner, context in
            try runner.state(profile, context: context)
        }
    }

    @objc private func start() {
        guard !busy else { return }
        do {
            let entry = try (profile ?? SSHDirectoryMount(
                direction: .init(rawValue: direction.selectedSegment) ?? .remoteToMac,
                remotePath: remote.stringValue, localPath: local.stringValue, macEndpoint: endpoint.stringValue,
                readOnly: readOnly.state == .on, reconnect: reconnect.state == .on
            )).validated()
            // Keep the profile even if SSH drops before reporting the result,
            // so refresh and unmount can still find the same mount ID.
            if profile == nil {
                profiles.append(entry)
                persist()
                reloadMenu(select: entry.id, refresh: false)
            }
            perform(message: "正在挂载…") { runner, context in
                try runner.mount(entry, context: context)
                return .mounted
            }
        } catch { show(error) }
    }

    @objc private func stop() {
        guard let profile, !busy else { return }
        perform(message: "正在卸载…") { runner, context in
            try runner.unmount(profile, context: context)
            return .inactive
        }
    }

    @objc private func showInFinder() {
        guard let profile, profile.direction == .remoteToMac, state == .mounted else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: profile.localPath, isDirectory: true))
    }

    @objc private func removeProfile() {
        guard let profile, !busy, state == .inactive || state == .occupied else { return }
        profiles.removeAll { $0.id == profile.id }
        persist()
        reloadMenu(select: nil)
    }

    @objc private func closeSheet() {
        guard !busy, let sheet = view.window else { return }
        sheet.sheetParent?.endSheet(sheet)
    }

    private func perform(
        message: String,
        operation: @escaping (SSHDirectoryMountRunner, TunnelLiveSessionContext) throws -> SSHDirectoryMountRunner.State
    ) {
        busy = true
        status.textColor = .secondaryLabelColor
        status.stringValue = message
        updateControls()
        runner.queue.async { [context, runner] in
            let result = Result { try operation(runner, context) }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .success(let state):
                    self.state = state
                    switch state {
                    case .inactive: self.status.stringValue = "未挂载"
                    case .mounted: self.status.stringValue = "已挂载"
                    case .occupied: self.status.stringValue = "挂载点已被其他磁盘或挂载占用"
                    }
                case .failure(let error):
                    self.state = nil
                    self.show(error)
                }
                self.updateControls()
            }
        }
    }

    private func show(_ error: Error) {
        status.textColor = .systemRed
        status.stringValue = error.localizedDescription
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(profiles) { UserDefaults.standard.set(data, forKey: storeKey) }
    }

    static func present(on parent: NSWindow, context: TunnelLiveSessionContext, sessionIdentifier: String) {
        let controller = MountViewController(context: context, sessionIdentifier: sessionIdentifier)
        let sheet = NSWindow(contentViewController: controller)
        sheet.styleMask = [.titled]
        parent.beginSheet(sheet)
    }
}
