import AppKit
import XCTest
@testable import StacioApp

final class RDPSessionFormViewControllerTests: XCTestCase {
    @MainActor
    func testLoginSheetFocusAndLayoutRemainUsableWithLongDeviceList() throws {
        let devices = (1...15).map { id in
            RDPUSBDeviceInfo(vendorID: 0x1234, productID: 0x1234,
                productName: "USB-C 多功能扩展坞 · " + String(repeating: "Ethernet ", count: 7),
                category: .storage, locationID: UInt32(id), serialNumber: "disk-\(id)")
        }
        var prefill = RDPSessionFormPrefill(user: "Administrator")
        prefill.destination = "windows.example.com:3389"
        let form = RDPSessionFormViewController(prefill: prefill,
            usbDeviceEnumerator: StaticRDPUSBDeviceEnumerator(devices: devices)) { _ in }
        let window = NSWindow(contentViewController: form)
        defer { window.close() }
        window.isReleasedWhenClosed = false
        let root = form.view
        func control<T: NSView>(_ name: String, _ type: T.Type) throws -> T {
            try XCTUnwrap(rdpFormSubview(in: root, identifier: "Stacio.RDP." + name, as: type))
        }
        let password = try control("password", NSSecureTextField.self)
        let user = try control("user", NSTextField.self)
        let connect = try control("connect", NSButton.self)
        let cancel = try control("cancel", NSButton.self)
        let options = try control("options", NSButton.self)
        let scroll = try control("optionsScroll", NSScrollView.self)
        window.setContentSize(root.frame.size)
        root.layoutSubtreeIfNeeded()
        XCTAssertTrue(scroll.isHidden)
        XCTAssertLessThan(root.bounds.height, 280)
        XCTAssertEqual(user.convert(user.bounds, to: root).minX, password.convert(password.bounds, to: root).minX, accuracy: 1)
        XCTAssertEqual(connect.bezelStyle, .rounded)
        XCTAssertTrue(connect.isBordered)
        XCTAssertEqual(connect.keyEquivalent, "\r")
        XCTAssertEqual(cancel.keyEquivalent, "\u{1b}")
        XCTAssertGreaterThan(connect.frame.minX, cancel.frame.maxX)
        try captureRDPLayout(window, name: "login")
        password.stringValue = "fixture"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: password)
        options.performClick(nil)
        root.layoutSubtreeIfNeeded()
        XCTAssertFalse(scroll.isHidden)
        XCTAssertTrue(connect.isEnabled)
        let doc = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(doc.bounds.height, scroll.contentView.bounds.height)
        XCTAssertEqual(doc.bounds.width, scroll.contentView.bounds.width, accuracy: 1)
        let width = try control("width", NSTextField.self)
        let height = try control("height", NSTextField.self)
        XCTAssertEqual(width.frame.width, height.frame.width, accuracy: 1)
        XCTAssertGreaterThan(width.frame.width, 75)
        let domain = try control("domain", NSTextField.self)
        XCTAssertGreaterThan(domain.visibleRect.height, 20)
        try captureRDPLayout(window, name: "options")
        doc.scroll(NSPoint(x: 0, y: doc.bounds.height))
        root.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(connect.visibleRect.height, 20)
        XCTAssertGreaterThan(user.visibleRect.height, 20)
        try captureRDPLayout(window, name: "devices")
        width.stringValue = "8193"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: width)
        XCTAssertFalse(connect.isEnabled)
        width.stringValue = "1920"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: width)
        options.performClick(nil)
        XCTAssertTrue(scroll.isHidden)
        XCTAssertTrue(connect.isEnabled)
    }

    @MainActor
    func testOptionsDiscardOnlyTheOriginalPasswordWhenChangingAccount() throws {
        for field in ["user", "domain"] {
            var prefill = RDPSessionFormPrefill(user: "original", domain: "CORP")
            prefill.password = "saved"
            prefill.showsOptions = true
            let controller = RDPSessionFormViewController(prefill: prefill,
                usbDeviceEnumerator: StaticRDPUSBDeviceEnumerator(devices: [])) { _ in }
            let root = controller.view
            let account = try XCTUnwrap(rdpFormSubview(in: root, identifier: "Stacio.RDP." + field, as: NSTextField.self))
            let password = try XCTUnwrap(rdpFormSubview(in: root, identifier: "Stacio.RDP.password", as: NSSecureTextField.self))
            let connect = try XCTUnwrap(rdpFormSubview(in: root, identifier: "Stacio.RDP.connect", as: NSButton.self))
            XCTAssertTrue(connect.isEnabled)
            account.stringValue = "another"
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: account)
            XCTAssertTrue(password.stringValue.isEmpty)
            XCTAssertFalse(connect.isEnabled)
            password.stringValue = "new"
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: password)
            account.stringValue = "corrected"
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: account)
            XCTAssertTrue(connect.isEnabled)
        }
    }

    func testPrefillRestoresSavedRDPConnectionSettings() {
        let prefill = RDPSessionFormPrefill(
            user: "Administrator",
            configJSON: #"{"rdpDomain":" CORP ","rdpSecurity":"TLS","rdpIgnoreCert":true,"startupCommand":"whoami"}"#
        )

        XCTAssertEqual(
            prefill,
            RDPSessionFormPrefill(
                user: "Administrator",
                domain: "CORP",
                security: .tls,
                ignoreCert: true
            )
        )
    }

    func testFitWindowMigratesOnlyDefaultSizeAndHonorsExplicitFixedMode() throws {
        let previous = ["rdpWidth": 1280, "rdpHeight": 800]
        XCTAssertTrue(RDPDisplaySettings(config: previous).fitsWindow)
        XCTAssertFalse(RDPDisplaySettings(config: ["rdpWidth": 1920, "rdpHeight": 1080]).fitsWindow)
        let fixed = RDPDisplaySettings(config: ["rdpWidth": 1280, "rdpHeight": 800, "rdpFitsWindow": false])
        let json = try XCTUnwrap(fixed.updatingConfigJSON(nil))
        XCTAssertFalse(RDPSessionFormPrefill(user: "fixture", configJSON: json).display.fitsWindow)
        XCTAssertEqual(RDPDisplaySettings.fittedSize(CGSize(width: 1578, height: 1002), scale: 2),
                       CGSize(width: 3156, height: 2004))
        XCTAssertEqual(RDPDisplaySettings.fittedSize(CGSize(width: 5000, height: 2500), scale: 2),
                       CGSize(width: 8192, height: 4096))
        XCTAssertNil(RDPDisplaySettings.fittedSize(.zero, scale: 2))
    }

    func testDisplayPreferencesMergeIntoSavedConfigWithoutReplacingOtherSettings() throws {
        let settings = try XCTUnwrap(RDPDisplaySettings(width: 1920, height: 1080, quality: 4))
        let updatedJSON = try XCTUnwrap(settings.updatingConfigJSON(
            #"{"rdpDomain":"CORP","rdpSecurity":"TLS","rdpIgnoreCert":true,"startupCommand":"whoami"}"#
        ))
        let updated = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(updatedJSON.utf8)) as? [String: Any]
        )

        XCTAssertEqual(updated["rdpWidth"] as? Int, 1920)
        XCTAssertEqual(updated["rdpHeight"] as? Int, 1080)
        XCTAssertEqual(updated["rdpQuality"] as? Int, 4)
        XCTAssertEqual(updated["rdpDomain"] as? String, "CORP")
        XCTAssertEqual(updated["rdpSecurity"] as? String, "TLS")
        XCTAssertEqual(updated["rdpIgnoreCert"] as? Bool, true)
        XCTAssertEqual(updated["startupCommand"] as? String, "whoami")
        XCTAssertNil(updated["password"], "Display preferences must not persist credentials.")
    }

    func testDisplayPreferencesRefuseToOverwriteMalformedSavedConfig() {
        let settings = RDPDisplaySettings(width: 1440, height: 900, quality: 7)
        XCTAssertNil(settings?.updatingConfigJSON("not-json"))
        XCTAssertNil(RDPDisplaySettings(width: 0, height: 900, quality: 7))
    }

    func testPrefillRejectsLegacyOrMalformedSecurityWithoutEnablingIt() {
        XCTAssertEqual(
            RDPSessionFormPrefill(
                user: "admin",
                configJSON: #"{"rdpSecurity":"rdp","rdpIgnoreCert":true}"#
            ).security,
            .nla
        )
        XCTAssertEqual(
            RDPSessionFormPrefill(
                user: "admin",
                configJSON: #"{"rdpSecurity":"kerberos"}"#
            ).security,
            .nla
        )
        XCTAssertEqual(
            RDPSessionFormPrefill(user: "admin", configJSON: "not-json"),
            RDPSessionFormPrefill(user: "admin")
        )
    }

    func testUSBRegistryPropertiesMapToStableDeviceMetadata() throws {
        let device = try XCTUnwrap(
            IOKitRDPUSBDeviceEnumerator.deviceInfo(
                from: [
                    "idVendor": NSNumber(value: 0x0951),
                    "idProduct": NSNumber(value: 0x1666),
                    "USB Product Name": "Kingston DataTraveler",
                    "locationID": NSNumber(value: UInt32(0x1234_0000))
                ],
                interfaceClasses: [0x08]
            )
        )

        XCTAssertEqual(device.vendorID, 0x0951)
        XCTAssertEqual(device.productID, 0x1666)
        XCTAssertEqual(device.productName, "Kingston DataTraveler")
        XCTAssertEqual(device.category, .storage)
        XCTAssertEqual(device.locationID, 0x1234_0000)
    }

    func testFormResultCarriesOptionalDriveIntoOptionsAndLaunchArguments() {
        let result = RDPSessionFormResult(
            user: "Administrator",
            password: "secret",
            domain: "CORP",
            security: .nla,
            ignoreCert: false,
            width: 1440,
            height: 900,
            quality: 8,
            drive: "Shared:/tmp/rdp-share"
        )

        XCTAssertEqual(result.makeOptions(host: "rdp.example.test", port: 3389).drive, "Shared:/tmp/rdp-share")
        XCTAssertEqual(
            Array(result.makeAdapterArguments().suffix(2)),
            ["--drive", "Shared:/tmp/rdp-share"]
        )
    }

    @MainActor
    func testDriveFieldsSubmitOptionalRDPDRShare() throws {
        var submitted: RDPSessionFormResult?
        let controller = RDPSessionFormViewController { submitted = $0 }
        let rootView = controller.view

        let userField = try XCTUnwrap(
            rdpFormSubview(
                in: rootView,
                identifier: "Stacio.RDP.user",
                as: NSTextField.self
            )
        )
        let passwordField = try XCTUnwrap(
            rdpFormSubview(
                in: rootView,
                identifier: "Stacio.RDP.password",
                as: NSSecureTextField.self
            )
        )
        let driveNameField = try XCTUnwrap(
            rdpFormSubview(
                in: rootView,
                identifier: "Stacio.RDP.driveName",
                as: NSTextField.self
            )
        )
        let drivePathField = try XCTUnwrap(
            rdpFormSubview(
                in: rootView,
                identifier: "Stacio.RDP.drivePath",
                as: NSTextField.self
            )
        )
        let connectButton = try XCTUnwrap(
            rdpFormSubview(
                in: rootView,
                identifier: "Stacio.RDP.connect",
                as: NSButton.self
            )
        )

        userField.stringValue = "Administrator"
        passwordField.stringValue = "secret"
        let selected = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString) ", isDirectory: true)
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: selected) }
        drivePathField.stringValue = selected.path
        driveNameField.stringValue = "bad:name"
        _ = driveNameField.sendAction(driveNameField.action, to: driveNameField.target)
        XCTAssertFalse(connectButton.isEnabled)
        driveNameField.stringValue = "Shared"
        _ = drivePathField.sendAction(drivePathField.action, to: drivePathField.target)
        connectButton.performClick(nil as Any?)

        XCTAssertEqual(
            submitted?.drive,
            "Shared:\(selected.path)"
        )
        XCTAssertEqual(submitted?.makeAdapterArguments().last, "Shared:\(selected.path)")
    }

    @MainActor
    func testDriveSelectionMustSurviveUntilConnectEvenWhenRenamingShare() throws {
        var submitted: RDPSessionFormResult?
        let form = RDPSessionFormViewController { submitted = $0 }
        func control<T: NSView>(_ name: String, _ type: T.Type) throws -> T {
            try XCTUnwrap(rdpFormSubview(in: form.view, identifier: "Stacio.RDP." + name, as: type))
        }
        try control("user", NSTextField.self).stringValue = "user"
        try control("password", NSSecureTextField.self).stringValue = "password"
        let connect = try control("connect", NSButton.self)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("文档", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        form.selectDriveFolder(folder)
        try fm.moveItem(at: folder, to: root.appendingPathComponent("old"))
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        connect.performClick(nil)
        XCTAssertNil(submitted)
        submitted = nil
        form.selectDriveFolder(folder)
        try control("driveName", NSTextField.self).stringValue = "Documents"
        connect.performClick(nil)
        XCTAssertEqual(submitted?.drive, "Documents:\(folder.path)")
    }

    @MainActor
    func testSecurityPopupDoesNotOfferUnsupportedLegacyRDP() throws {
        let controller = RDPSessionFormViewController { _ in }
        let popup = try XCTUnwrap(
            rdpFormSubviews(in: controller.view, as: NSPopUpButton.self).first {
                $0.itemTitles.contains(RDPSecurityType.nla.displayName)
            }
        )

        XCTAssertEqual(popup.itemTitles, [
            RDPSecurityType.nla.displayName,
            RDPSecurityType.tls.displayName
        ])
    }

    @MainActor
    func testPresentedSheetRetainsItsActionsAndCanConnectWhileEditingThePassword() throws {
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 750),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer {
            if let sheet = parent.attachedSheet { parent.endSheet(sheet) }
            parent.close()
        }
        var results = [RDPSessionFormResult?]()
        autoreleasepool {
            RDPSessionFormViewController.present(on: parent, prefillUser: "desktop") { results.append($0) }
        }
        let sheet = try XCTUnwrap(parent.attachedSheet)
        let root = try XCTUnwrap(sheet.contentView)
        root.layoutSubtreeIfNeeded()
        let connect = try XCTUnwrap(rdpFormSubview(in: root, identifier: "Stacio.RDP.connect", as: NSButton.self))
        let password = try XCTUnwrap(rdpFormSubview(in: root, identifier: "Stacio.RDP.password", as: NSSecureTextField.self))
        XCTAssertTrue(sheet.initialFirstResponder === password)
        XCTAssertNotNil(connect.target)
        XCTAssertFalse(connect.isEnabled)
        XCTAssertTrue(password.visibleRect.height > 0, "The login fields must be visible when the sheet opens")
        password.stringValue = "fixture"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: password)
        XCTAssertTrue(connect.isEnabled)
        XCTAssertTrue(sheet.makeFirstResponder(password))
        try pressSheetKey("\r", code: 36, in: sheet)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.compactMap { $0 }.first?.user, "desktop")
    }

    @MainActor
    func testPresentedSheetCanCancelWithoutSubmittingOrCallingBackTwice() throws {
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 750),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer {
            if let sheet = parent.attachedSheet { parent.endSheet(sheet) }
            parent.close()
        }
        var calls = 0
        autoreleasepool {
            RDPSessionFormViewController.present(on: parent) { result in
                XCTAssertNil(result)
                calls += 1
            }
        }
        let sheet = try XCTUnwrap(parent.attachedSheet)
        try pressSheetKey("\u{1b}", code: 53, in: sheet)
        XCTAssertEqual(calls, 1)
        XCTAssertNil(parent.attachedSheet)
    }

    @MainActor
    private func pressSheetKey(_ key: String, code: UInt16, in sheet: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: sheet.windowNumber, context: nil, characters: key,
            charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
        if !sheet.performKeyEquivalent(with: event) {
            sheet.sendEvent(event)
        }
    }

    @MainActor
    func testUSBSelectionDisablesOnlyDuplicateDeviceIdentitiesAndClearsOnCertificateBypass() throws {
        func device(_ location: UInt32, _ serial: String, product: Int = 0x5678) -> RDPUSBDeviceInfo {
            RDPUSBDeviceInfo(vendorID: 0x1234, productID: product, productName: "External drive",
                             category: .storage, locationID: location, serialNumber: serial)
        }
        let devices = [device(1, "One"), device(2, "Two"), device(3, "two"),
                       device(4, "TWO", product: 0x5679), device(5, "Three")]
        let pane = RDPUSBRedirectCapabilityView(devices: devices)
        let switches = try devices.map { device in
            try XCTUnwrap(rdpFormSubview(in: pane, identifier: "Stacio.RDP.usbDevice.\(device.identifier)", as: NSButton.self))
        }
        XCTAssertEqual(switches.map(\.isEnabled), [true, false, false, true, true])
        XCTAssertNotEqual(switches[0].title, switches[4].title, "Same-model devices must be distinguishable")
        switches.forEach { $0.state = .on }
        XCTAssertEqual(pane.selectedDevices, [0, 3, 4].compactMap { devices[$0].redirectionSelection })
        pane.requireVerifiedCertificate(false)
        XCTAssertTrue(pane.selectedDevices.isEmpty)
        pane.requireVerifiedCertificate(true)
        XCTAssertTrue(switches.allSatisfy { $0.state == .off })
        XCTAssertEqual(switches.map(\.isEnabled), [true, false, false, true, true])
    }

    @MainActor
    func testUSBSelectionRequiresVerifiedCertificateAndUniqueSerial() throws {
        let devices = [
            RDPUSBDeviceInfo(
                vendorID: 0x0951,
                productID: 0x1666,
                productName: "Kingston DataTraveler",
                category: .storage,
                locationID: 1,
                serialNumber: "fixture-storage-1"
            ),
            RDPUSBDeviceInfo(
                vendorID: 0x046D,
                productID: 0xC534,
                productName: "USB Receiver",
                category: .hid,
                locationID: 2
            )
        ]
        var submitted: RDPSessionFormResult?
        let controller = RDPSessionFormViewController(
            prefill: RDPSessionFormPrefill(
                user: "Administrator",
                domain: "CORP",
                security: .tls,
                ignoreCert: true
            ),
            usbDeviceEnumerator: StaticRDPUSBDeviceEnumerator(devices: devices)
        ) { submitted = $0 }
        let root = controller.view

        XCTAssertNil(rdpFormSubview(in: root, identifier: "Stacio.RDP.usbExplanation", as: NSTextField.self))
        let options = try XCTUnwrap(rdpFormSubview(in: root, identifier: "Stacio.RDP.options", as: NSButton.self))
        options.performClick(nil)

        XCTAssertEqual(
            rdpFormSubview(in: root, identifier: "Stacio.RDP.user", as: NSTextField.self)?.stringValue,
            "Administrator"
        )
        XCTAssertEqual(
            rdpFormSubview(in: root, identifier: "Stacio.RDP.domain", as: NSTextField.self)?.stringValue,
            "CORP"
        )
        XCTAssertEqual(
            rdpFormSubview(in: root, identifier: "Stacio.RDP.security", as: NSPopUpButton.self)?.titleOfSelectedItem,
            RDPSecurityType.tls.displayName
        )
        XCTAssertEqual(
            rdpFormSubview(in: root, identifier: "Stacio.RDP.ignoreCert", as: NSSwitch.self)?.state,
            .on
        )

        let explanation = try XCTUnwrap(
            rdpFormSubview(
                in: root,
                identifier: "Stacio.RDP.usbExplanation",
                as: NSTextField.self
            )
        )
        XCTAssertEqual(explanation.stringValue, RDPUSBRedirectCapabilityView.certificateMessage)
        let deviceSwitches = rdpFormSubviews(in: root, as: NSButton.self).filter {
            $0.identifier?.rawValue.hasPrefix("Stacio.RDP.usbDevice.") == true
        }
        XCTAssertEqual(deviceSwitches.count, devices.count)
        XCTAssertTrue(deviceSwitches.allSatisfy { !$0.isEnabled && $0.state == .off })
        let ignoreCertificate = try XCTUnwrap(rdpFormSubview(in: root, identifier: "Stacio.RDP.ignoreCert", as: NSSwitch.self))
        ignoreCertificate.state = .off
        XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(ignoreCertificate.action), to: ignoreCertificate.target, from: ignoreCertificate))
        let storage = try XCTUnwrap(deviceSwitches.first { $0.isEnabled })
        XCTAssertEqual(deviceSwitches.filter { $0.isEnabled }.count, 1)
        storage.state = .on
        let password = try XCTUnwrap(rdpFormSubview(in: root, identifier: "Stacio.RDP.password", as: NSSecureTextField.self))
        password.stringValue = "test-password"
        let connect = try XCTUnwrap(rdpFormSubviews(in: root, as: NSButton.self).first { $0.title == "连接" })
        XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(connect.action), to: connect.target, from: connect))
        XCTAssertEqual(submitted?.usbDevices, devices[0].redirectionSelection.map { [$0] })
    }
}

private struct StaticRDPUSBDeviceEnumerator: RDPUSBDeviceEnumerating {
    let devices: [RDPUSBDeviceInfo]

    func enumerateDevices() -> [RDPUSBDeviceInfo] {
        devices
    }
}

@MainActor
func captureRDPLayout(_ window: NSWindow, name: String) throws {
    guard let directory = ProcessInfo.processInfo.environment["STACIO_RDP_LAYOUT_DIR"] else { return }
    let content = try XCTUnwrap(window.contentView)
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
        window.appearance = NSAppearance(named: appearance)
        content.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name)-\(appearance.rawValue).png"))
    }
}

private func rdpFormSubviews<T: NSView>(in root: NSView, as type: T.Type) -> [T] {
    var matches = root as? T == nil ? [] : [root as! T]
    for child in root.subviews {
        matches.append(contentsOf: rdpFormSubviews(in: child, as: type))
    }
    return matches
}

private func rdpFormSubview<T: NSView>(
    in root: NSView,
    identifier: String,
    as type: T.Type
) -> T? {
    if let matching = root as? T,
       matching.identifier?.rawValue == identifier
    {
        return matching
    }
    for child in root.subviews {
        if let matching = rdpFormSubview(in: child, identifier: identifier, as: type) {
            return matching
        }
    }
    return nil
}
