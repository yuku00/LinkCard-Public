// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import UIKit
import SwiftUI
@testable import LinkCard

final class FrameCodecTests: XCTestCase {
    func testSendPreparationBothBranchesShareGuardsSnapshotAndSingleDispatch() {
        for confirms in [true, false] {
            var request = SendRequestState()
            var frame = Data(repeating: 0x5A, count: 5000)
            XCTAssertNil(request.prepare(frame: nil, busy: false, loading: false, previewPending: false, requiresConfirmation: confirms))
            XCTAssertNil(request.prepare(frame: Data(count: 4999), busy: false, loading: false, previewPending: false, requiresConfirmation: confirms))
            for flags in [(true, false, false), (false, true, false), (false, false, true)] {
                XCTAssertNil(request.prepare(frame: frame, busy: flags.0, loading: flags.1, previewPending: flags.2, requiresConfirmation: confirms))
            }
            XCTAssertEqual(request.prepare(frame: frame, busy: false, loading: false, previewPending: false, requiresConfirmation: confirms), confirms ? .confirm : .send)
            frame[0] = 0
            XCTAssertNil(request.prepare(frame: frame, busy: false, loading: false, previewPending: false, requiresConfirmation: confirms))
            let snapshot = request.takeFrame(busy: false, loading: false, previewPending: false)
            XCTAssertEqual(snapshot?.first, 0x5A, "Dispatch uses the click-time frame, not a newer render")
            XCTAssertEqual(snapshot?.count, 5000)
            XCTAssertTrue(request.dispatched)
            XCTAssertNil(request.takeFrame(busy: false, loading: false, previewPending: false), "One intent dispatches only once")
            XCTAssertNil(request.prepare(frame: frame, busy: false, loading: false, previewPending: false, requiresConfirmation: confirms))
            request.finish()
            XCTAssertNotNil(request.prepare(frame: frame, busy: false, loading: false, previewPending: false, requiresConfirmation: confirms))
            request.cancel()
            XCTAssertNil(request.takeFrame(busy: false, loading: false, previewPending: false), "Cancel never dispatches")
        }
    }
    func testSendRechecksReadinessAndConfirmationPreferencePersists() {
        for flags in [(true, false, false), (false, true, false), (false, false, true)] {
            var request = SendRequestState()
            XCTAssertEqual(request.prepare(frame: Data(count: 5000), busy: false, loading: false, previewPending: false, requiresConfirmation: true), .confirm)
            XCTAssertNil(request.takeFrame(busy: flags.0, loading: flags.1, previewPending: flags.2))
            XCTAssertFalse(request.dispatched)
        }
        let name = "SendPreferenceTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let preference = AppStorage(wrappedValue: true, "nfc.confirmBeforeSend.v1", store: defaults)
        XCTAssertTrue(preference.wrappedValue)
        preference.wrappedValue = false
        XCTAssertFalse(AppStorage(wrappedValue: true, "nfc.confirmBeforeSend.v1", store: defaults).wrappedValue)
    }
    func testPhotoDitherFlagChangesRealRenderedFrame() throws {
        let source = CardRenderer.canvas { context in
            UIColor(white: 0.5, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        }
        let smooth = try CardRenderer.render(source, threshold: 120, dither: true)
        let hard = try CardRenderer.render(source, threshold: 120, dither: false)
        XCTAssertNotEqual(smooth.frame, hard.frame, "Photo toggle must change pixels, not just switch appearance")
        XCTAssertEqual(smooth.frame.count, 5000)
        XCTAssertEqual(hard.frame.count, 5000)
    }
    func testWhiteAndBlack() throws {
        XCTAssertEqual(try FrameCodec.encode([UInt8](repeating: 255, count: 40000)), Data(repeating: 255, count: 5000))
        XCTAssertEqual(try FrameCodec.encode([UInt8](repeating: 0, count: 40000)), Data(repeating: 0, count: 5000))
    }
    func testUpperLeftWhite() throws {
        var pixels = [UInt8](repeating: 0, count: 40000); pixels[0] = 255
        var expected = Data(repeating: 0, count: 5000); expected[4975] = 0x80
        XCTAssertEqual(try FrameCodec.encode(pixels), expected)
    }
    func testUpperLeftBlack() throws {
        var pixels = [UInt8](repeating: 255, count: 40000); pixels[0] = 0
        var expected = Data(repeating: 255, count: 5000); expected[4975] = 0x7F
        XCTAssertEqual(try FrameCodec.encode(pixels), expected)
    }
    func testLowerRightAndBitOrder() throws {
        var pixels = [UInt8](repeating: 0, count: 40000); pixels[39999] = 255
        var expected = Data(repeating: 0, count: 5000); expected[24] = 1
        XCTAssertEqual(try FrameCodec.encode(pixels), expected)
        pixels[39800..<39808] = [255, 0, 255, 0, 0, 255, 0, 255][...]
        XCTAssertEqual(try FrameCodec.encode(pixels)[0], 0xA5)
    }
    func testPacketsAndInvalidInput() throws {
        let data = Data(repeating: 0x5A, count: 5000)
        let parts = try FrameCodec.packets(data)
        XCTAssertEqual(parts.count, 25)
        XCTAssertTrue(parts.allSatisfy { $0.count == 201 && $0.first == 0xC7 })
        XCTAssertEqual(parts.reduce(Data()) { $0 + $1.dropFirst() }, data)
        XCTAssertThrowsError(try FrameCodec.encode([]))
        XCTAssertThrowsError(try FrameCodec.packets(Data(repeating: 0, count: 4999)))
    }
    func testMailboxWritableMask() {
        let status = MailboxStatus(raw: 0xF7)
        XCTAssertTrue(status.enabled); XCTAssertTrue(status.rfPending)
        XCTAssertTrue(status.hostPending); XCTAssertTrue(status.missed)
        XCTAssertEqual(MailboxStatus.disable, Data([0x0D, 0]))
        XCTAssertEqual(MailboxStatus.enable, Data([0x0D, 1]))
    }
    func testRasterOrientationMatchesPreview() throws {
        let source = CardRenderer.canvas { context in
            UIColor.black.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let result = try CardRenderer.render(source, threshold: 120, dither: false)
        var expected = Data(repeating: 255, count: 5000); expected[4975] = 0x7F
        XCTAssertEqual(result.frame, expected, "UIKit→灰度→预览→协议方向必须一致")
    }
    func testGeneratedTestsAndQR() throws {
        XCTAssertEqual(try CardRenderer.render(CardRenderer.test(0), threshold: 120, dither: false).frame, Data(repeating: 0, count: 5000))
        XCTAssertEqual(try CardRenderer.render(CardRenderer.test(1), threshold: 120, dither: false).frame, Data(repeating: 255, count: 5000))
        XCTAssertThrowsError(try CardRenderer.qr(""))
        let image = try CardRenderer.qr("Link-Card")
        XCTAssertEqual(image.size, CGSize(width: 200, height: 200))
    }
}

final class MistBlurStoreTests: XCTestCase {
    private func withDefaults(_ test: (UserDefaults) -> Void) {
        let name = "MistBlurStoreTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        test(defaults)
    }
    func testThreeChannelsMigrationAndRecreation() {
        withDefaults { defaults in
            defaults.set(23.0, forKey: "appearance.blur")
            defaults.set(0.55, forKey: "appearance.veil")
            defaults.set(45.0, forKey: "appearance.cardBlur.global.v1")
            defaults.set(["workbench.base": 62.0, "create.preview": 0.0], forKey: "appearance.cardBlur.overrides.v1")
            let store = MistBlurStore(defaults: defaults)
            XCTAssertEqual(store.global, 45)
            XCTAssertEqual(store.workbench, 62)
            XCTAssertEqual(store.strength(for: "create.preview"), 45)
            store.setGlobal(30); store.setWorkbench(80)
            defaults.set(["workbench.base": 0.0], forKey: "appearance.cardBlur.overrides.v1")
            let restored = MistBlurStore(defaults: defaults)
            XCTAssertEqual(restored.global, 30)
            XCTAssertEqual(restored.workbench, 80)
            XCTAssertEqual(restored.strength(channel: .controls), 30)
            XCTAssertEqual(restored.strength(channel: .workbench), 80)
            XCTAssertEqual(defaults.double(forKey: "appearance.blur"), 23)
            XCTAssertEqual(defaults.double(forKey: "appearance.veil"), 0.55)
        }
    }
    func testPartiallyMigratedPreferencesAreNotOverwritten() {
        withDefaults { defaults in
            defaults.set(17.0, forKey: "appearance.blur.controls.v2")
            defaults.set(29.0, forKey: "appearance.blur.workbench.v2")
            defaults.set(9.0, forKey: "appearance.blur")
            let store = MistBlurStore(defaults: defaults)
            XCTAssertEqual(store.global, 17)
            XCTAssertEqual(store.workbench, 29)
            XCTAssertEqual(store.sidebar, 17)
            XCTAssertEqual(defaults.double(forKey: "appearance.blur"), 9)
        }
    }
    func testSidebarCopiesControlsOnceAndPreservesAllOtherPreferences() {
        withDefaults { defaults in
            defaults.set(true, forKey: "appearance.blur.migrated.v2")
            defaults.set("50", forKey: "appearance.blur.controls.v2")
            defaults.set(83.0, forKey: "appearance.blur.workbench.v2")
            defaults.set(19.0, forKey: "appearance.blur")
            defaults.set(["keep": "unchanged"], forKey: "appearance.cardBlur.overrides.v1")
            let store = MistBlurStore(defaults: defaults)
            XCTAssertEqual(store.sidebar, 50)
            XCTAssertEqual(defaults.double(forKey: "appearance.blur.sidebar.v1"), 50)
            store.setGlobal(0)
            XCTAssertEqual(store.sidebar, 50)
            store.setSidebar(100)
            XCTAssertEqual(store.global, 0)
            let restored = MistBlurStore(defaults: defaults)
            XCTAssertEqual(restored.sidebar, 100)
            XCTAssertEqual(restored.strength(channel: .sidebar), 100)
            XCTAssertEqual(restored.workbench, 83)
            XCTAssertEqual(defaults.double(forKey: "appearance.blur"), 19)
            XCTAssertEqual(defaults.dictionary(forKey: "appearance.cardBlur.overrides.v1") as? [String: String], ["keep": "unchanged"])
        }
    }
    func testExistingSidebarZeroIsNeverRemigratedAndStrengthsClamp() {
        withDefaults { defaults in
            defaults.set(true, forKey: "appearance.blur.migrated.v2")
            defaults.set(100.0, forKey: "appearance.blur.controls.v2")
            defaults.set(0.0, forKey: "appearance.blur.sidebar.v1")
            let store = MistBlurStore(defaults: defaults)
            XCTAssertEqual(store.sidebar, 0)
            for value in [0.0, 50, 100] {
                store.setSidebar(value)
                XCTAssertEqual(MistBlurStore(defaults: defaults).sidebar, value)
                XCTAssertEqual(store.global, 100)
            }
            store.setSidebar(-1); XCTAssertEqual(store.sidebar, 0)
            store.setSidebar(101); XCTAssertEqual(store.sidebar, 100)
            store.setSidebar(.nan); XCTAssertEqual(store.sidebar, 70)
        }
    }
    func testArgumentDomainNumericStringsAreNotSilentlyDefaulted() {
        withDefaults { defaults in
            defaults.set(true, forKey: "appearance.blur.migrated.v2")
            for value in ["0", "50", "100"] {
                defaults.set(value, forKey: "appearance.blur.controls.v2")
                defaults.set("0", forKey: "appearance.blur.workbench.v2")
                let store = MistBlurStore(defaults: defaults)
                XCTAssertEqual(store.global, Double(value)!)
                XCTAssertEqual(store.workbench, 0)
            }
            defaults.set("not-a-number", forKey: "appearance.blur.controls.v2")
            XCTAssertEqual(MistBlurStore(defaults: defaults).global, 70)
        }
    }
    func testClampingAndNoPerCardOverride() {
        withDefaults { defaults in
            let store = MistBlurStore(defaults: defaults)
            store.setGlobal(-5); XCTAssertEqual(store.global, 0)
            store.setGlobal(120); XCTAssertEqual(store.global, 100)
            store.setGlobal(.nan); XCTAssertEqual(store.global, 70)
            store.setWorkbench(-1); XCTAssertEqual(store.workbench, 0)
            store.setWorkbench(.infinity); XCTAssertEqual(store.workbench, 70)
            let id = UUID(uuidString: "BEA88787-2B01-452B-9900-7647CD108356")!
            XCTAssertEqual(MistCardTarget.library(id), "library.card.bea88787-2b01-452b-9900-7647cd108356")
            XCTAssertEqual(store.strength(for: MistCardTarget.library(id)), store.global)
        }
    }

}

// UIKit runtime regression candidates; require an iOS test host (not run offline).
final class MistEffectLifecycleTests: XCTestCase {
    @MainActor func testStationaryMaterialAndVisualTintAcrossStrengths() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        let view = MistEffectView(effect: nil)
        view.frame = window.bounds
        window.addSubview(view)
        view.setIntensity(50)
        let material = view.effect
        XCTAssertNotNil(material)
        let tint = view.contentView.subviews.first!
        let half = tint.backgroundColor!.cgColor.alpha
        for value in [1.0, 50, 70, 99, 100] {
            view.setIntensity(value)
            XCTAssertTrue(view.effect === material, "Changing visual strength must not rebuild an effect or start an animator")
            XCTAssertEqual(view.alpha, 1)
            XCTAssertEqual(view.superview?.alpha, 1)
            XCTAssertFalse(view.isUserInteractionEnabled)
            XCTAssertTrue((view.layer.animationKeys() ?? []).isEmpty)
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            XCTAssertTrue(view.effect === material, "Foreground needs no effect interpolation")
        }
        XCTAssertGreaterThan(tint.backgroundColor!.cgColor.alpha, half)
        view.setIntensity(0)
        XCTAssertNil(view.effect)
        XCTAssertEqual(tint.backgroundColor!.cgColor.alpha, 0)
        view.removeFromSuperview()
    }
    @MainActor func testUnchangedIntensityAndLayoutDoNotRebuild() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        let view = MistEffectView(effect: nil)
        window.addSubview(view)
        for value in [70.0, 100.0, 0.0] {
            view.setIntensity(value)
            let before = view.rebuildCount
            for _ in 0..<200 {
                view.setIntensity(value)
                view.setNeedsLayout(); view.layoutIfNeeded()
            }
            XCTAssertEqual(view.rebuildCount, before, "Unchanged strength/layout must not rebuild")
            print("PERF unchanged-intensity=\(value) updates=200 rebuilds=\(view.rebuildCount - before)")
        }
        view.removeFromSuperview()
    }
    @MainActor func testEndpointsDetachReattachAndRepeatedStop() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        let view = MistEffectView(effect: nil)
        window.addSubview(view)
        for _ in 0..<100 {
            for value in [0.0, 1, 50, 99, 100, 70, 0] {
                view.setIntensity(value)
                if value == 0 { XCTAssertNil(view.effect) }
            }
            view.setIntensity(100)
            XCTAssertNotNil(view.effect)
            view.removeFromSuperview()
            XCTAssertNil(view.effect)
            window.addSubview(view)
            XCTAssertNotNil(view.effect)
            view.stopEffect()
            view.stopEffect()
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            XCTAssertNil(view.effect, "Dismantled effect must not reactivate")
        }
        view.removeFromSuperview()
    }

    @MainActor func testTraitChangesAndForegroundWithPartialIntensity() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        let parent = UIViewController()
        let child = UIViewController()
        window.rootViewController = parent
        parent.addChild(child)
        parent.view.addSubview(child.view)
        child.didMove(toParent: parent)
        let effect = MistEffectView(effect: nil)
        child.view.addSubview(effect)
        // A rootViewController assignment alone does not attach its view to a
        // hidden UIWindow. Production intentionally defers effects off-window.
        print("Mist fixture before mounting: effect.window is nil = \(effect.window == nil)")
        window.makeKeyAndVisible()
        parent.view.frame = window.bounds
        child.view.frame = parent.view.bounds
        effect.frame = child.view.bounds
        window.layoutIfNeeded()
        XCTAssertTrue(effect.window === window, "Trait test must exercise an attached effect")
        XCTAssertFalse(effect.bounds.isEmpty)
        defer {
            effect.stopEffect()
            effect.removeFromSuperview()
            window.isHidden = true
            window.rootViewController = nil
        }
        for _ in 0..<100 {
            for contrast in [UIAccessibilityContrast.high, .normal] {
                for style in [UIUserInterfaceStyle.dark, .light] {
                    effect.setIntensity(70)
                    parent.setOverrideTraitCollection(UITraitCollection(traitsFrom: [
                        UITraitCollection(accessibilityContrast: contrast),
                        UITraitCollection(userInterfaceStyle: style)
                    ]), forChild: child)
                    child.view.layoutIfNeeded()
                    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
                    effect.setIntensity(0)
                    XCTAssertNil(effect.effect)
                    effect.setIntensity(100)
                    XCTAssertNotNil(effect.effect)
                }
            }
        }
    }

    @MainActor func testNonFiniteInputsAndRelease() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        weak var released: MistEffectView?
        autoreleasepool {
            let view = MistEffectView(effect: nil)
            released = view
            window.addSubview(view)
            for value in [Double.nan, Double.infinity, -Double.infinity, -1, 101, 70] {
                view.setIntensity(value)
            }
            view.stopEffect()
            view.removeFromSuperview()
        }
        XCTAssertNil(released)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    }
}

// No radio access: exercise the real dismissal methods on a fresh coordinator.
final class BLEConnectionPresentationTests: XCTestCase {
    @MainActor func testNativePairingSheetWithSyntheticReaderOnly() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let root = UIViewController(); root.view.backgroundColor = .systemBackground
        window.rootViewController = root; window.makeKeyAndVisible()
        defer { root.dismiss(animated: false); window.isHidden = true }
        let card = BLEPairingCard(title: "演示读写器", state: "已发现", candidates: [],
                                 selectedID: .constant(nil), remember: .constant(false),
                                 enabled: true, result: nil, onConnect: {}, onClose: {})
        let host = UIHostingController(rootView: card)
        host.modalPresentationStyle = .pageSheet
        let sheet = try XCTUnwrap(host.sheetPresentationController)
        sheet.detents = [.custom(identifier: .init("pairing")) { _ in 420 }]
        sheet.preferredCornerRadius = 28
        sheet.prefersGrabberVisible = true
        root.present(host, animated: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        host.view.layoutIfNeeded()
        XCTAssertTrue(root.presentedViewController === host)
        XCTAssertGreaterThan(host.view.bounds.height, 300)
        XCTAssertLessThanOrEqual(host.view.bounds.height, 500)
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
        }
        XCTAssertEqual(image.size.width, 390)
        // Retained only inside the runner's private xcresult; public workflow exports no images.
        let attachment = XCTAttachment(image: image)
        attachment.name = "native-pairing-synthetic-reader-no-private-data"
        attachment.lifetime = .keepAlways; add(attachment)
    }
    @MainActor func testInteractiveDismissCancelsCurrentDiscovery() {
        let ble = PCRBluetooth()
        let trusted = ble.preferences.trusted.map { $0.id }
        ble.connectionPromptDidDisappear()
        XCTAssertEqual(ble.status, "已取消本次发现；已记住设备仍保留，下次进入前台或蓝牙重新开启时按设置恢复。")
        XCTAssertFalse(ble.scanning)
        XCTAssertEqual(ble.preferences.trusted.map { $0.id }, trusted)
    }

    @MainActor func testHidePromptDoesNotCancelOrRevokeTrust() {
        let ble = PCRBluetooth()
        let oldPrompt = ble.preferences.showDiscoveryPrompt
        let oldAuto = ble.preferences.autoScan
        let trusted = ble.preferences.trusted.map { $0.id }
        let status = ble.status
        defer { ble.setDiscoveryPrompt(oldPrompt) }
        ble.setDiscoveryPrompt(false)
        ble.connectionPromptDidDisappear()
        XCTAssertEqual(ble.status, status, "Programmatic hide must not invoke cancellation")
        XCTAssertEqual(ble.preferences.autoScan, oldAuto)
        XCTAssertEqual(ble.preferences.trusted.map { $0.id }, trusted)
        XCTAssertFalse(ble.preferences.showDiscoveryPrompt)
    }

    @MainActor func testBackgroundProgrammaticDismissDoesNotBecomeUserCancel() {
        let ble = PCRBluetooth()
        let oldAuto = ble.preferences.autoScan
        ble.setAutomaticScanning(false)
        defer { ble.setAutomaticScanning(oldAuto) }
        ble.setForeground(true)
        ble.setForeground(false)
        let status = ble.status
        ble.connectionPromptDidDisappear()
        XCTAssertEqual(ble.status, status)
        XCTAssertFalse(ble.active)
        XCTAssertFalse(ble.scanning)
    }
}

final class WorkbenchPresentationTests: XCTestCase {
    @MainActor func testProductionStowRestoreAndAdaptiveBounds() {
        XCTAssertEqual(WorkbenchState.availableHeight(proposed: 655, top: 100, bottomInset: 0, tabTop: 694), 594)
        XCTAssertEqual(WorkbenchState.availableHeight(proposed: 300, top: 100, bottomInset: 34, tabTop: 500), 266)
        XCTAssertEqual(WorkbenchState.availableHeight(proposed: 180, top: 100, bottomInset: 0, tabTop: nil), 180)
        XCTAssertEqual(WorkbenchState.availableHeight(proposed: 100, top: 500, bottomInset: 34, tabTop: 400), 0)
        let state = WorkbenchState()
        for expanded in [false, true] {
            state.expanded = expanded
            state.stow()
            XCTAssertFalse(state.stowed, "Legacy stow must remain reachable as compact")
            for tab in MainTab.allCases { state.tab = tab }
            state.tab = .create
            state.restore()
            XCTAssertFalse(state.stowed)
            XCTAssertFalse(state.expanded)
        }
        for width in [CGFloat(320), 375, 390, 768] {
            let side = WorkbenchState.previewSide(width: width)
            XCTAssertLessThanOrEqual(side, 230)
            XCTAssertLessThanOrEqual(side + 20, width * 0.68)
        }
        for height in [CGFloat(180), 360, 600] {
            for expanded in [false, true] {
                for accessibility in [false, true] {
                    for keyboard in [false, true] {
                        let actual = WorkbenchState.height(available: height, expanded: expanded, accessibility: accessibility, keyboard: keyboard)
                        XCTAssertGreaterThan(actual, 0)
                        XCTAssertLessThanOrEqual(actual, height)
                    }
                }
            }
        }
    }

    @MainActor func testProductionNavigationEnvironmentAndSnapshots() throws {
        let state = WorkbenchState()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: ContentView(workbench: state))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("workbench-snapshots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func settleAndCapture(_ name: String) throws {
            RunLoop.main.run(until: Date().addingTimeInterval(0.7))
            host.view.frame = window.bounds
            host.view.setNeedsLayout(); host.view.layoutIfNeeded()
            XCTAssertFalse(host.view.bounds.isEmpty)
            XCTAssertTrue(host.view.window === window)
            XCTAssertNotNil(window.windowScene)
            if state.tab == .create && !state.stowed {
                // Non-throwing checks let PNG export continue even when geometry is missing.
                XCTAssertNotNil(state.frames["panel"], "Actual workbench frame missing")
                XCTAssertNotNil(state.frames["tabs"], "Actual tab height missing")
                if let panel = state.frames["panel"], let tabs = state.frames["tabs"] {
                    XCTAssertGreaterThan(panel.height, 0)
                    XCTAssertGreaterThan(tabs.height, 44)
                    XCTAssertLessThanOrEqual(panel.maxY, tabs.minY + 1, "Tab bar must not cover editor")
                    print("LAYOUT \(name) panel=\(panel) tabs=\(tabs)")
                }
            }
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
            }
            let pixels = try XCTUnwrap(image.cgImage?.dataProvider?.data) as Data
            XCTAssertGreaterThan(Set(pixels).count, 32, "Reject blank/off-scene screenshots")
            let data = try XCTUnwrap(image.pngData())
            try data.write(to: folder.appendingPathComponent(name + ".png"))
            let attachment = XCTAttachment(image: image)
            attachment.name = name; attachment.lifetime = .keepAlways
            add(attachment)
        }
        try settleAndCapture("01-compact")
        state.expanded = true
        try settleAndCapture("02-expanded")
        let initialRenders = state.renderCount
        // Regression coverage: switch to Settings WITHOUT stowing the workbench.
        for expanded in [false, true] {
            state.expanded = expanded
            for _ in 0..<8 {
                state.tab = .settings
                RunLoop.main.run(until: Date().addingTimeInterval(0.12))
                host.view.layoutIfNeeded()
                state.tab = .create
                RunLoop.main.run(until: Date().addingTimeInterval(0.12))
                host.view.layoutIfNeeded()
            }
        }
        XCTAssertEqual(state.renderCount, initialRenders, "Tab changes must not rerender card pixels")
        print("PERF open-workbench-settings roundtrips=16 extra-card-renders=\(state.renderCount - initialRenders)")
        state.tab = .settings
        try settleAndCapture("02b-settings-from-open")
        state.tab = .create
        state.expanded = true
        state.stow()
        try settleAndCapture("03-stowed")
        for tab in [MainTab.settings, .library, .device, .create] {
            state.tab = tab
            try settleAndCapture("04-tab-\(tab.rawValue)")
        }
        state.restore()
        XCTAssertFalse(state.expanded, "Legacy restore remains compact and reachable")
        state.expanded = true
        try settleAndCapture("05-restored-expanded")
        host.rootView = ContentView(workbench: state)
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 568)
        try settleAndCapture("06-small-expanded")
        let accessible = UIHostingController(rootView: ContentView(workbench: state).environment(\.dynamicTypeSize, .accessibility3))
        window.rootViewController = accessible
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        accessible.view.layoutIfNeeded()
        XCTAssertFalse(accessible.view.bounds.isEmpty)
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("07-accessibility.png"))
        let panel = try XCTUnwrap(state.frames["panel"], "Accessibility panel missing")
        let tabs = try XCTUnwrap(state.frames["tabs"], "Accessibility tabs missing")
        XCTAssertGreaterThan(panel.height, 0)
        XCTAssertGreaterThan(tabs.height, 44)
        XCTAssertLessThanOrEqual(panel.maxY, tabs.minY + 1, "Tab bar must not cover accessibility editor")
        print("LAYOUT 07-accessibility panel=\(panel) tabs=\(tabs)")
    }
}

/// Runs production state/Shape and hosts the actual SwiftUI root in a simulator.
/// These are real hierarchy captures, not HTML renders or touch-driven XCUITest.
final class FusionPresentationTests: XCTestCase {
    func testVerticalDragUsesFrozenMetricsClampsAndReverses() {
        let size = CGSize(width: 390, height: 750)
        let sample = FusionWorkbenchDrag(origin: 1, travel: 300, size: size,
            keyboard: false, accessibility: false, translation: CGSize(width: 0, height: -30))
        XCTAssertEqual(sample.progress, 1.1, accuracy: 0.001)
        XCTAssertEqual(sample.tracking(CGSize(width: 0, height: -900)).progress, 2)
        XCTAssertEqual(sample.tracking(CGSize(width: 0, height: -900)),
                       sample.tracking(CGSize(width: 0, height: -1000)),
                       "Clamped duplicate samples must not rewrite transient state")
        XCTAssertEqual(sample.tracking(CGSize(width: 0, height: 90)).progress, 1)
        XCTAssertFalse(sample.expanded(predictedTranslation: 90))
        XCTAssertTrue(sample.expanded(predictedTranslation: -240))
        XCTAssertTrue(sample.matches(size: size, keyboard: false, accessibility: false))
        XCTAssertFalse(sample.matches(size: size, keyboard: true, accessibility: false))
        XCTAssertFalse(sample.matches(size: CGSize(width: 750, height: 390), keyboard: false, accessibility: false))
        let horizontal = FusionWorkbenchDrag(origin: 1, travel: 300, size: size,
            keyboard: false, accessibility: false, translation: CGSize(width: 40, height: 4))
        XCTAssertFalse(horizontal.vertical)
        XCTAssertEqual(horizontal.tracking(CGSize(width: 40, height: -400)).progress, 1)
    }
    @MainActor func testProductionConfigurationDedupAndLatestAction() {
        var tapped = 0
        let button = UIButton(type: .system)
        let coordinator = FusionButton.Coordinator({ tapped = -1 })
        button.addTarget(coordinator, action: #selector(FusionButton.Coordinator.tap), for: .touchUpInside)
        for index in 0..<200 {
            FusionButton(title: "设置", symbol: "gearshape", id: "test.config", action: { tapped = index })
                .configure(button, coordinator: coordinator, pointSize: 17)
        }
        XCTAssertEqual(coordinator.configurationCommitCount, 1)
        button.sendActions(for: .touchUpInside)
        XCTAssertEqual(tapped, 199)
        FusionButton(title: "新设置", symbol: "gearshape", id: "test.config", action: {})
            .configure(button, coordinator: coordinator, pointSize: 17)
        XCTAssertEqual(coordinator.configurationCommitCount, 2)
        FusionButton(title: "新设置", symbol: "gearshape", id: "test.config", selected: true, action: {})
            .configure(button, coordinator: coordinator, pointSize: 20)
        XCTAssertEqual(coordinator.configurationCommitCount, 3)
        print("CONFIGURATION 200 identical updates = 1 commit; latest action=199; changed visuals reinstall")
    }
    @MainActor func testDisplayLinkStopsOnInactiveAndBackgroundWithoutDisappear() {
        let progress = FusionProgress()
        progress.setSceneActive(true)
        progress.move(to: 2)
        XCTAssertTrue(progress.isRunning)
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertFalse(progress.isRunning)
        let before = progress.tickCount
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        progress.move(to: 1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(progress.tickCount - before, 0)
        XCTAssertEqual(progress.value, 1)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertFalse(progress.isRunning)
        XCTAssertEqual(progress.value, 1)
        weak var released: FusionProgress?
        autoreleasepool {
            let temporary = FusionProgress(); released = temporary
            temporary.setSceneActive(true); temporary.move(to: 2)
        }
        XCTAssertNil(released, "Display target must not retain its owner")
        print("BACKGROUND display callbacks=0; foreground final intent restored; owner released")
    }
    @MainActor func testProductionDrawerGeometryAndDragReversal() {
        for width in [CGFloat(320), 360, 390, 430, 768] {
            let drawer = FusionState.drawerWidth(width)
            XCTAssertEqual(drawer, min(280, width * 0.65))
            XCTAssertLessThanOrEqual(drawer, width)
            let state = FusionState()
            state.drawer = drawer * 0.4
            state.drag(translation: 24, predicted: 40, width: drawer, y: 300)
            XCTAssertEqual(state.drawer, drawer * 0.4 + 24, accuracy: 0.01)
            XCTAssertGreaterThan(state.bend, 0)
            state.drag(translation: -32, predicted: -80, width: drawer, y: 310)
            XCTAssertEqual(state.drawer, drawer * 0.4 - 32, accuracy: 0.01)
            XCTAssertLessThan(state.bend, 0)
            state.finish(predictedDelta: -90, width: drawer)
            XCTAssertEqual(state.drawer, 0); XCTAssertEqual(state.bend, 0); XCTAssertNil(state.dragOrigin)
            let shape = FusionDrawerShape(bend: 0, touchY: 300).path(in: CGRect(x: 0, y: 0, width: drawer, height: 700))
            XCTAssertEqual(shape.boundingRect.width, drawer, accuracy: 0.01)
            XCTAssertFalse(shape.contains(CGPoint(x: drawer - 1, y: 300)), "Rest edge has a broad inward curve")
            XCTAssertTrue(shape.contains(CGPoint(x: drawer - 20, y: 300)))
        }
    }
    @MainActor func testContinuousProductionGeometryAndNotch() {
        for size in [CGSize(width: 320, height: 440), CGSize(width: 390, height: 750), CGSize(width: 430, height: 820)] {
            for step in 0...100 {
                let g = FusionWorkbenchGeometry(size: size, progress: 1 + CGFloat(step) / 100)
                XCTAssertEqual(g.panel.minX, 0)
                XCTAssertEqual(g.panel.width, size.width)
                XCTAssertEqual(g.panel.maxY, size.height, accuracy: 0.01)
                XCTAssertEqual(g.avatar.midY, g.panel.minY, accuracy: 0.01)
                XCTAssertGreaterThanOrEqual(g.handle.width, 44)
                XCTAssertGreaterThanOrEqual(g.handle.height, 44)
                XCTAssertFalse(g.avatar.intersects(g.handle))
                XCTAssertLessThanOrEqual(g.header.maxY, g.content.minY)
                XCTAssertLessThanOrEqual(g.content.maxY, g.tabs.minY + 0.01)
                XCTAssertLessThanOrEqual(g.tabs.maxY, size.height)
                XCTAssertGreaterThan(g.content.height, 0)
            }
            let width = FusionState.drawerWidth(size.width)
            let state = FusionState()
            state.drag(translation: 70, predicted: 70, width: width, y: 240)
            XCTAssertGreaterThan(state.bend, 0, "Slow drag must bend without prediction")
            let shape = FusionDrawerShape(bend: state.bend, touchY: 240, trailingSpace: 40)
                .path(in: CGRect(x: 0, y: 0, width: width + 40, height: size.height))
            XCTAssertTrue(shape.contains(CGPoint(x: width - 2, y: 240)), "Slow drag changes the actual curved boundary")
            XCTAssertGreaterThanOrEqual(shape.boundingRect.maxX, width)
            XCTAssertLessThanOrEqual(shape.boundingRect.maxX, width + 40)
        }
        let notch = FusionNotch().path(in: CGRect(x: 0, y: 0, width: 320, height: 300))
        XCTAssertFalse(notch.contains(CGPoint(x: 160, y: 12), eoFill: true))
        XCTAssertTrue(notch.contains(CGPoint(x: 160, y: 40), eoFill: true))
        XCTAssertTrue(notch.contains(CGPoint(x: 80, y: 12), eoFill: true))
    }
    @MainActor func testFusionNativeScreensAndSmallSafeGeometry() throws {
        let workbench = WorkbenchState(); let fusion = FusionState()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: AnyView(ContentView(workbench: workbench, fusion: fusion).environment(\.scenePhase, .active)))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("workbench-snapshots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func capture(_ name: String) throws {
            RunLoop.main.run(until: Date().addingTimeInterval(0.65))
            host.view.frame = window.bounds; host.view.setNeedsLayout(); host.view.layoutIfNeeded()
            let toolbar = try XCTUnwrap(workbench.frames["fusion.toolbar"])
            XCTAssertNil(workbench.frames["fusion.modes"], "Removed mode switch must not reserve layout")
            let panel = try XCTUnwrap(workbench.frames["panel"])
            let tabs = try XCTUnwrap(workbench.frames["tabs"])
            let avatar = try XCTUnwrap(workbench.frames["avatar"])
            let handle = try XCTUnwrap(workbench.frames["handle"])
            XCTAssertFalse(avatar.intersects(handle), "Avatar must never cover the handle")
            XCTAssertEqual(avatar.width, avatar.height, accuracy: 0.1)
            XCTAssertLessThanOrEqual(toolbar.maxY, avatar.minY, "Floating header must not overlap the avatar")
            XCTAssertGreaterThanOrEqual(handle.width, 44)
            XCTAssertGreaterThanOrEqual(handle.height, 44)
            XCTAssertLessThanOrEqual(panel.maxY, tabs.minY + 1)
            XCTAssertGreaterThan(panel.height, 0)
            if workbench.tab == .create {
                for key in ["create.column", "create.preview.row", "create.caption"] {
                    let frame = try XCTUnwrap(workbench.frames[key])
                    XCTAssertGreaterThanOrEqual(frame.minX, panel.minX - 1, "\(name): \(key) spills left")
                    XCTAssertLessThanOrEqual(frame.maxX, panel.maxX + 1, "\(name): \(key) spills right")
                    XCTAssertEqual(frame.midX, panel.midX, accuracy: 1, "\(name): readable column must remain centered")
                    print("CREATE-CONTENT \(name) \(key)=\(frame)")
                }
            }
            XCTAssertGreaterThanOrEqual(tabs.height, 44)
            XCTAssertGreaterThanOrEqual(tabs.minX, 0)
            XCTAssertLessThanOrEqual(tabs.maxX, window.bounds.width + 1)
            XCTAssertLessThanOrEqual(tabs.maxY, window.bounds.height - window.safeAreaInsets.bottom + 1)
            // SwiftUI tab labels are not UILabels: production GeometryReader probes
            // measure the actual image/text layout before the outer clipping boundary.
            for tab in [MainTab.create, .device, .library] {
                let prefix = "tab.\(tab.rawValue)"
                let buttonFrame = try XCTUnwrap(workbench.frames[prefix + ".button"])
                let iconFrame = try XCTUnwrap(workbench.frames[prefix + ".icon"])
                let titleFrame = try XCTUnwrap(workbench.frames[prefix + ".title"])
                XCTAssertTrue(tabs.insetBy(dx: -1, dy: -1).contains(buttonFrame), "\(name): tab exceeds allocated bar \(tab)")
                for frame in [iconFrame, titleFrame] {
                    XCTAssertFalse(frame.isEmpty, "\(name): missing tab content \(tab)")
                    XCTAssertTrue(buttonFrame.insetBy(dx: -1, dy: -1).contains(frame), "\(name): clipped tab content \(tab) \(frame) outside \(buttonFrame)")
                }
                XCTAssertFalse(iconFrame.insetBy(dx: 1, dy: 1).intersects(titleFrame), "\(name): tab title overlaps symbol \(tab)")
                XCTAssertLessThanOrEqual(iconFrame.height, 32, "\(name): oversized tab symbol \(tab)")
                print("TAB-CONTENT \(name) \(tab) button=\(buttonFrame) icon=\(iconFrame) title=\(titleFrame)")
            }
            // Validate rendered UIKit contents, not just the representable's outer frame.
            for id in ["fusion.menu", "fusion.settings"] {
                let button = try XCTUnwrap(findButton(window, id), "Missing production button \(id)")
                button.layoutIfNeeded()
                let allowed = button.bounds.insetBy(dx: -1, dy: -1)
                if let image = button.imageView, image.image != nil {
                    let frame = image.convert(image.bounds, to: button)
                    XCTAssertFalse(frame.isEmpty, "\(name): empty symbol \(id)")
                    XCTAssertTrue(allowed.contains(frame), "\(name): symbol \(id) \(frame) exceeds \(button.bounds)")
                    XCTAssertLessThanOrEqual(frame.width, 32, "\(name): SF Symbol inflated \(id)")
                    XCTAssertLessThanOrEqual(frame.height, 32, "\(name): SF Symbol inflated \(id)")
                }
                if id == "fusion.menu" { continue } // Icon-only, full 44pt target.
                let label = try XCTUnwrap(button.titleLabel, "Missing title label \(id)")
                let frame = label.convert(label.bounds, to: button)
                XCTAssertFalse(frame.isEmpty, "\(name): empty title \(id)")
                XCTAssertTrue(allowed.contains(frame), "\(name): title \(id) \(frame) exceeds \(button.bounds)")
                let fitted = label.sizeThatFits(CGSize(width: frame.width, height: .greatestFiniteMagnitude))
                XCTAssertLessThanOrEqual(fitted.height, frame.height + 1, "\(name): truncated title height \(id)")
                XCTAssertLessThanOrEqual(fitted.width, frame.width + 1, "\(name): truncated title width \(id)")
                if let image = button.imageView, image.image != nil {
                    XCTAssertFalse(frame.insetBy(dx: 1, dy: 1).intersects(image.convert(image.bounds, to: button)), "\(name): overlapping title and symbol \(id)")
                }
                print("BUTTON-CONTENT \(name) \(id) button=\(button.bounds) image=\(String(describing: button.imageView?.frame)) title=\(frame)")
            }
            print("FUSION \(name) toolbar=\(toolbar) panel=\(panel) tabs=\(tabs) safe=\(window.safeAreaInsets)")
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
            }
            let pixels = try XCTUnwrap(image.cgImage?.dataProvider?.data) as Data
            XCTAssertGreaterThan(Set(pixels).count, 32)
            try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
            let attachment = XCTAttachment(image: image); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        }
        func findButton(_ view: UIView, _ id: String) -> UIButton? {
            if let b = view as? UIButton, b.accessibilityIdentifier == id { return b }
            for child in view.subviews { if let b = findButton(child, id) { return b } }
            return nil
        }
        func tap(_ id: String) throws {
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            window.layoutIfNeeded()
            let button = try XCTUnwrap(findButton(window, id), "Missing production button \(id)")
            let center = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: window)
            let hit = try XCTUnwrap(window.hitTest(center, with: nil), "No hit at \(center)")
            XCTAssertTrue(hit === button || hit.isDescendant(of: button), "Transparent overlay intercepted \(id): \(hit)")
            guard hit === button || hit.isDescendant(of: button) else { return }
            button.sendActions(for: .touchUpInside)
            RunLoop.main.run(until: Date().addingTimeInterval(0.75))
            print("HITTEST production UIControl \(id) center=\(center) -> \(hit)")
        }
        try capture("fusion-01-home")
        XCTAssertFalse(workbench.expanded)
        try tap("workbench.handle"); XCTAssertTrue(workbench.expanded)
        try capture("fusion-02-expanded")
        try tap("fusion.menu"); XCTAssertTrue(fusion.drawerOwner?.targetOpen == true)
        try capture("fusion-03-sidebar")
        try tap("fusion.close"); XCTAssertTrue(fusion.drawerOwner?.targetOpen == false)
        try capture("fusion-04-expanded")
        try tap("fusion.settings"); XCTAssertEqual(workbench.tab, .settings)
        try capture("fusion-05-settings")
        try tap("workbench.handle"); XCTAssertFalse(workbench.expanded, "Settings must not force open")
        try capture("fusion-05b-settings-compact")
        try tap("workbench.handle"); XCTAssertTrue(workbench.expanded)
        workbench.tab = .create
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 568)
        try capture("fusion-06-small-expanded")
        try tap("workbench.handle"); XCTAssertFalse(workbench.expanded)
        try capture("fusion-07-small-home")
        host.rootView = AnyView(ContentView(workbench: workbench, fusion: fusion).environment(\.dynamicTypeSize, .accessibility5).environment(\.scenePhase, .active))
        try tap("workbench.handle"); XCTAssertTrue(workbench.expanded)
        try capture("fusion-09-small-accessibility")
        try tap("workbench.handle"); XCTAssertFalse(workbench.expanded, "Accessibility size must not force open")
        try capture("fusion-10-accessibility-compact")
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        try capture("fusion-11-390-accessibility-compact")
        try tap("workbench.handle"); XCTAssertTrue(workbench.expanded)
        try capture("fusion-12-390-accessibility-expanded")
        for _ in 0..<5 {
            try tap("workbench.handle"); XCTAssertFalse(workbench.expanded)
            try tap("workbench.handle"); XCTAssertTrue(workbench.expanded)
            try tap("fusion.menu"); XCTAssertTrue(fusion.drawerOwner?.targetOpen == true)
            try tap("fusion.close"); XCTAssertTrue(fusion.drawerOwner?.targetOpen == false)
            try tap("fusion.settings"); XCTAssertEqual(workbench.tab, .settings)
            workbench.tab = .create
        }
        print("REPEAT 5 workbench/sidebar/settings cycles; host cleanup follows")

    }
}

// These tests drive the production recognizer target, UIKit hitTest tree and real
// CADisplayLink. The recognizer input is injected; it is not a physical touch/FPS claim.
private final class DrawerInputPan: UIPanGestureRecognizer {
    var inputState: UIGestureRecognizer.State = .possible
    var inputPoint = CGPoint(x: 8, y: 320)
    var inputX: CGFloat = 0
    var inputVelocity: CGFloat = 200
    var fingers = 1
    override var state: UIGestureRecognizer.State { get { inputState } set { inputState = newValue } }
    override var numberOfTouches: Int { fingers }
    override func translation(in view: UIView?) -> CGPoint { CGPoint(x: inputX, y: 0) }
    override func location(in view: UIView?) -> CGPoint { inputPoint }
    override func velocity(in view: UIView?) -> CGPoint { CGPoint(x: inputVelocity, y: 0) }
}

extension FusionPresentationTests {
    @MainActor func testNativeDrawerThreeStagesReversalAndRealFrameIsolation() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene); window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let fusion = FusionState(), workbench = WorkbenchState()
        let host = UIHostingController(rootView: ContentView(workbench: workbench, fusion: fusion).environment(\.scenePhase, .active))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { fusion.drawerOwner?.shutdown(); window.isHidden = true; window.rootViewController = nil }
        func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

        wait(0.8); host.view.layoutIfNeeded()
        let owner = try XCTUnwrap(fusion.drawerOwner)
        func waitForDrawer() {
            let limit = Date().addingTimeInterval(3)
            repeat { wait(0.02) } while owner.isRunning && Date() < limit
            XCTAssertFalse(owner.isRunning)
        }
        XCTAssertTrue(owner.sceneActive, "Production bridge must receive the active host scene")
        let w = owner.width; XCTAssertEqual(w, min(280, owner.view.bounds.width * 0.65), accuracy: 0.01)
        let pan = DrawerInputPan()
        func input(_ state: UIGestureRecognizer.State, _ x: CGFloat, y: CGFloat = 320) {
            pan.inputState = state; pan.inputX = x; pan.inputPoint = CGPoint(x: 8 + x, y: y)
            owner.handlePan(pan)
        }
        func capture(_ name: String) throws {
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("workbench-snapshots")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            try XCTUnwrap(image.pngData()).write(to: dir.appendingPathComponent(name + ".png"))
            let attachment = XCTAttachment(image: image); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        }
        input(.began, 0); input(.changed, w * 0.49)
        XCTAssertEqual(owner.q, w * 0.49, accuracy: 0.01); XCTAssertEqual(owner.phase, .manual)
        try capture("fluid-01-manual-49")
        input(.ended, w * 0.49); waitForDrawer()
        XCTAssertEqual(owner.phase, .closed); XCTAssertEqual(owner.q, 0)
        // Touch y uses the full drawer coordinate space, including top and bottom.
        for y in [CGFloat(70), owner.view.bounds.height / 2, owner.view.bounds.height - 70] {
            input(.began, 0, y: y); input(.changed, w * 0.4, y: y)
            XCTAssertEqual(owner.outline[4].y, y, accuracy: 0.01)
            XCTAssertEqual(owner.outline[4].x + owner.q - w, owner.q, accuracy: 0.01)
            input(.cancelled, w * 0.4, y: y); waitForDrawer()
        }
        input(.began, 0); input(.changed, w * 0.51)
        XCTAssertEqual(owner.phase, .position); XCTAssertTrue(owner.targetOpen)
        wait(0.05)
        XCTAssertEqual(owner.phase, .position)
        try capture("fluid-02-auto")
        input(.ended, w * 0.51)
        XCTAssertTrue(owner.targetOpen, "UP after automatic takeover must be consumed")
        let rootCount = fusion.rootBodyCount, configs = FusionButton.Coordinator.totalConfigurationCommits
        let rebuilds = owner.blur.rebuildCount, menuUpdates = owner.menuUpdateCount, frames = owner.frameCount
        let deadline = Date().addingTimeInterval(1)
        while owner.phase == .position && Date() < deadline { wait(0.005) }
        XCTAssertEqual(owner.phase, .shape); XCTAssertEqual(owner.q, w, accuracy: 0.01)
        let initialShape = owner.outline
        wait(0.14)
        XCTAssertEqual(owner.phase, .shape); XCTAssertEqual(owner.q, w, accuracy: 0.01)
        XCTAssertNotEqual(owner.outline, initialShape)
        XCTAssertLessThan(owner.outline[4].x, w, "Shape has a real reverse overshoot peak")
        try capture("fluid-03-return-peak")
        waitForDrawer(); XCTAssertEqual(owner.phase, .open); XCTAssertFalse(owner.isRunning)
        XCTAssertGreaterThan(owner.frameCount - frames, 3)
        XCTAssertEqual(owner.blur.rebuildCount, rebuilds)
        XCTAssertEqual(owner.menuUpdateCount, menuUpdates)
        XCTAssertEqual(FusionButton.Coordinator.totalConfigurationCommits, configs)
        XCTAssertEqual(fusion.rootBodyCount, rootCount)
        print("DRAWER actual frames=\(owner.frameCount-frames) blur rebuild delta=\(owner.blur.rebuildCount-rebuilds) menu update delta=\(owner.menuUpdateCount-menuUpdates) root body delta=\(fusion.rootBodyCount-rootCount) button config delta=\(FusionButton.Coordinator.totalConfigurationCommits-configs)")
        try capture("fluid-04-open")
        owner.request(open: false); wait(0.06)
        let actualQ = owner.q, actualShape = owner.outline, oldGeneration = owner.generation
        input(.began, 0)
        XCTAssertEqual(owner.q, actualQ); XCTAssertEqual(owner.outline, actualShape)
        owner.advance(CACurrentMediaTime() + 4, generation: oldGeneration)
        XCTAssertEqual(owner.q, actualQ, "Cancelled callbacks cannot overwrite a new gesture")
        input(.changed, 8)
        XCTAssertEqual(owner.q, min(w, actualQ + 8), accuracy: 0.01)
        pan.fingers = 2; input(.changed, 80)
        XCTAssertEqual(owner.q, min(w, actualQ + 8), accuracy: 0.01)
        input(.cancelled, 80)
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertFalse(owner.isRunning)
        let stopped = owner.frameCount; owner.request(open: true); wait(0.08)
        XCTAssertEqual(owner.frameCount, stopped)
        owner.setActive(true); XCTAssertFalse(owner.isRunning)
        // Real hierarchy: outside the visible drawer is not swallowed by the overlay.
        let outside = CGPoint(x: owner.view.bounds.maxX - 2, y: 400)
        XCTAssertNil(owner.view.hitTest(outside, with: nil))
    }

    @MainActor func testNativeDrawerOwnerReleaseAndRotation() {
        weak var weakOwner: DrawerRenderOwner?
        autoreleasepool {
            let owner = DrawerRenderOwner(); weakOwner = owner
            owner.loadViewIfNeeded(); owner.view.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
            owner.viewDidLayoutSubviews(); owner.request(open: true)
            XCTAssertTrue(owner.isRunning)
            owner.view.frame.size = CGSize(width: 600, height: 390); owner.viewDidLayoutSubviews()
            XCTAssertFalse(owner.isRunning); XCTAssertEqual(owner.q, 280)
            owner.request(open: false); XCTAssertTrue(owner.isRunning)
        }
        XCTAssertNil(weakOwner, "Display link and notification callbacks must not retain production owner")
    }
}

extension FusionPresentationTests {
    @MainActor func testPreviewSceneGateDirtyResumeOnly() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene), workbench = WorkbenchState(), fusion = FusionState()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: ContentView(workbench: workbench, fusion: fusion).environment(\.scenePhase, .inactive))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(workbench.renderCount, 0, "Non-active scene must not enter the synchronous renderer")
        host.rootView = ContentView(workbench: workbench, fusion: fusion).environment(\.scenePhase, .active)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        host.rootView = ContentView(workbench: workbench, fusion: fusion).environment(\.scenePhase, .inactive)
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        XCTAssertEqual(workbench.renderCount, 0, "Waiting preview is cancelled on inactive")
        host.rootView = ContentView(workbench: workbench, fusion: fusion).environment(\.scenePhase, .active)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let limit = Date().addingTimeInterval(3)
        while workbench.renderCount == 0 && Date() < limit {
            RunLoop.main.run(until: Date().addingTimeInterval(0.025))
        }
        XCTAssertEqual(workbench.renderCount, 1, "Dirty preview resumes once")
        host.rootView = ContentView(workbench: workbench, fusion: fusion).environment(\.scenePhase, .background)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        host.rootView = ContentView(workbench: workbench, fusion: fusion).environment(\.scenePhase, .active)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(workbench.renderCount, 1, "Clean preview is not rerendered on activation")
    }
}

// Run on iOS 16.6: these use UIWindow hit testing, not an accessibility-only tap.
extension FusionPresentationTests {
    @MainActor func testDrawerPortalWindowHitsMasksAndSingleActions() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let fusion = FusionState(), workbench = WorkbenchState()
        let host = UIHostingController(rootView: ContentView(workbench: workbench, fusion: fusion).environment(\.scenePhase, .active))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { fusion.drawerOwner?.shutdown(); window.isHidden = true; window.rootViewController = nil }
        func wait(_ seconds: Double = 0.1) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)); window.layoutIfNeeded() }

        wait(0.8)
        let owner = try XCTUnwrap(fusion.drawerOwner)
        func waitForDrawer() {
            let limit = Date().addingTimeInterval(3)
            repeat { wait(0.02) } while owner.isRunning && Date() < limit
            XCTAssertFalse(owner.isRunning)
        }
        XCTAssertTrue(owner.parent === host)
        XCTAssertTrue(owner.view.superview === host.view)
        XCTAssertEqual(owner.view.convert(owner.view.bounds, to: window), window.bounds)
        XCTAssertNil(owner.surface.layer.mask, "An effect ancestor must not be masked")
        XCTAssertNotNil(owner.blur.mask)
        XCTAssertEqual(owner.blur.alpha, 1)
        XCTAssertEqual(owner.surface.alpha, 1)
        XCTAssertFalse(owner.pan.cancelsTouchesInView)
        XCTAssertTrue(owner.pan.view === host.view)
        if #available(iOS 16.4, *) { XCTAssertEqual(owner.menu.safeAreaRegions, .keyboard) }
        XCTAssertGreaterThanOrEqual(owner.menu.view.frame.minY, window.safeAreaInsets.top)
        XCTAssertLessThanOrEqual(owner.menu.view.frame.maxY, window.bounds.height - window.safeAreaInsets.bottom)
        func findButton(_ view: UIView, _ id: String) -> UIButton? {
            if let b = view as? UIButton, b.accessibilityIdentifier == id { return b }
            for child in view.subviews { if let b = findButton(child, id) { return b } }
            return nil
        }
        func tap(_ id: String, startsDrawerRequest: Bool = false) throws {
            let button = try XCTUnwrap(findButton(window, id))
            let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: window)
            let hit = try XCTUnwrap(window.hitTest(point, with: nil))
            XCTAssertTrue(hit === button || hit.isDescendant(of: button), "Hit intercepted: \(id): \(hit)")
            guard hit === button || hit.isDescendant(of: button) else { return }
            var actionCount = 0
            let observer = UIAction { _ in actionCount += 1 }
            button.addAction(observer, for: .touchUpInside)
            let generation = owner.generation
            button.sendActions(for: .touchUpInside)
            button.removeAction(observer, for: .touchUpInside)
            XCTAssertEqual(actionCount, 1)
            if startsDrawerRequest { XCTAssertEqual(owner.generation, generation + 1, "Production request must execute once") }
        }
        // Includes the old edge strip, not merely a far-right sample.
        for x in [CGFloat(1), 12, 23, 180, 389] {
            for y in [CGFloat(1), 120, 400, 843] {
                XCTAssertNil(owner.view.hitTest(CGPoint(x: x, y: y), with: nil))
            }
        }
        XCTAssertFalse(owner.view.accessibilityViewIsModal, "Closed drawer must not hide main content from AX")
        try tap("workbench.handle"); XCTAssertTrue(workbench.expanded); wait(0.6)
        try tap("fusion.menu", startsDrawerRequest: true); waitForDrawer()
        XCTAssertEqual(owner.phase, .open)
        XCTAssertTrue(owner.view.accessibilityViewIsModal, "Open drawer must isolate overlapping SwiftUI AX siblings")
        try tap("fusion.close", startsDrawerRequest: true); waitForDrawer()
        XCTAssertEqual(owner.phase, .closed)
        XCTAssertFalse(owner.view.accessibilityViewIsModal, "Closing restores the main content AX graph")
        try tap("fusion.settings"); XCTAssertEqual(workbench.tab, .settings); wait()
        // Drive production pan target. This is not an injected physical UITouch.
        let pan = DrawerInputPan()
        pan.inputState = .began; owner.handlePan(pan)
        pan.inputState = .changed; pan.inputX = owner.width * 0.4; owner.handlePan(pan)
        func checkVisiblePathHits() {
            let path = owner.maskLayer.path!
            for y in stride(from: CGFloat(2), to: owner.view.bounds.height, by: 37) {
                for x in stride(from: CGFloat(2), to: owner.view.bounds.width, by: 17) {
                    let point = CGPoint(x: x, y: y)
                    let inside = path.contains(owner.surface.convert(point, from: owner.view))
                    XCTAssertEqual(owner.view.hitTest(point, with: nil) != nil, inside)
                    let actual = window.hitTest(owner.view.convert(point, to: window), with: nil)
                    if let actual {
                        XCTAssertEqual(actual === owner.view || actual.isDescendant(of: owner.view), inside)
                    } else { XCTAssertFalse(inside) }
                }
            }
        }
        XCTAssertEqual(owner.phase, .manual); checkVisiblePathHits()
        owner.request(open: true); wait(0.05); checkVisiblePathHits()
        waitForDrawer(); checkVisiblePathHits()
        owner.request(open: false); wait(0.05); checkVisiblePathHits()
        waitForDrawer()
        XCTAssertNil(owner.view.hitTest(CGPoint(x: 8, y: 400), with: nil))
        XCTAssertFalse(owner.isRunning)
        // Reuse the existing three-stage/isolation and owner-release tests too.
    }
}

// All card identifiers below are synthetic test vectors, never captured card data.
final class PN532IdentifyTests: XCTestCase {
    private func response(_ code: UInt8 = 0x4B, _ payload: [UInt8] = [0]) -> Data {
        let body: [UInt8] = [0xD5, code] + payload
        return Data([0, 0, 255, UInt8(body.count), UInt8(truncatingIfNeeded: -body.count)] + body + [UInt8(truncatingIfNeeded: -body.reduce(0, { $0 + Int($1) })), 0])
    }
    func testEveryNotificationSplitAndCoalescedACK() throws {
        let packet = NFCProIdentify.ack + response()
        for split in 0...packet.count {
            var parser = PN532Exchange(command: 0x4A)
            let first = try parser.feed(Data(packet.prefix(split)))
            if let first = first { XCTAssertEqual(first, [0]); XCTAssertEqual(split, packet.count) }
            else { XCTAssertEqual(try parser.feed(Data(packet.dropFirst(split))), [0]) }
        }
        var parser = PN532Exchange(command: 0x4A)
        var result: [UInt8]?
        for byte in packet { result = try parser.feed(Data([byte])) ?? result }
        XCTAssertEqual(result, [0])
    }
    func testStrictACKNAKChecksumsAndCorrelation() {
        let packet = NFCProIdentify.ack + response()
        for index in [0, 4, 5, 9, 10, 11, 12, packet.count - 2, packet.count - 1] {
            var corrupt = packet; corrupt[index] ^= 1
            var p = PN532Exchange(command: 0x4A)
            XCTAssertThrowsError(try p.feed(corrupt), "mutation at \(index)")
        }
        for invalid in [response(), Data([0,0,255,255,0,0]), NFCProIdentify.ack + response(0x15), NFCProIdentify.ack + NFCProIdentify.ack,
                        packet + Data([0]), packet + response(), Data(repeating: 0, count: 1025), Data([0,0,255,255,255,0])] {
            var p = PN532Exchange(command: 0x4A); XCTAssertThrowsError(try p.feed(invalid))
        }
        var p = PN532Exchange(command: 0x4A)
        XCTAssertThrowsError(try p.feed(NFCProIdentify.ack + Data([0,0,255,1,255,127,129,0])))
    }
    func testCardLengthsATSNoCardAndCandidates() throws {
        XCTAssertNil(try PN532Card.parse([0]))
        for length in [4, 7, 10] {
            let uid = Array(repeating: UInt8(0xA5), count: length)
            let card = try XCTUnwrap(PN532Card.parse([1,1,0,4,8,UInt8(length)] + uid))
            XCTAssertEqual(card.uid, uid); XCTAssertEqual(card.atqaHex, "0004")
            XCTAssertEqual(card.sakHex, "08"); XCTAssertFalse(card.maskedUID.contains("A5"))
            XCTAssertTrue(card.candidate.contains("候选"))
        }
        XCTAssertNotNil(try PN532Card.parse([1,1,0,4,0x20,4,0xA5,0xA5,0xA5,0xA5,2,0]))
        for bad: [UInt8] in [[0,0], [2], [1,1,0,4,8,3,1,2,3], [1,1,0,4,8,4],
                            [1,2,0,4,8,4,1,2,3,4], [1,1,0,4,0x20,4,1,2,3,4],
                            [1,1,0,4,8,4,1,2,3,4,0], [1,1,0,4,4,4,1,2,3,4]] {
            XCTAssertThrowsError(try PN532Card.parse(bad))
        }
    }
    func testCommandAllowlistAndModelBoundary() {
        XCTAssertEqual(NFCProIdentify.Step.sam.packet, Data([0,0,255,5,251,212,20,1,20,1,2,0]))
        XCTAssertEqual(NFCProIdentify.Step.poll.packet, Data([0,0,255,4,252,212,74,1,0,225,0]))
        XCTAssertEqual(NFCProIdentify.Step.allCases.count, 4)
        for name in ["PCR-NFCPRO", "PCR-NFCPRO(BLE)"] {
            XCTAssertTrue(NFCProIdentify.permits(name: name, builtinProfile: true, channel: ["FF00","FF02","FF01"], model: "TD5322A"))
        }
        for name in ["PCR-NFCPRO clone", "PCR532", "PcrGP_V2.0(BLE)", ""] {
            XCTAssertFalse(NFCProIdentify.permits(name: name, builtinProfile: true, channel: ["FF00","FF02","FF01"], model: nil))
        }
        XCTAssertFalse(NFCProIdentify.permits(name: "PCR-NFCPRO", builtinProfile: false, channel: ["FF00","FF02","FF01"], model: nil))
        XCTAssertFalse(NFCProIdentify.permits(name: "PCR-NFCPRO", builtinProfile: true, channel: ["FFE0","FFE1","FFE2"], model: nil))
        XCTAssertFalse(NFCProIdentify.permits(name: "PCR-NFCPRO", builtinProfile: true, channel: ["FF00","FF02","FF01"], model: "OTHER"))
    }
    func testCanonicalFF00GateStillRejectsOtherChannels() {
        for value in ["2A24", "00002a24", "00002a24-0000-1000-8000-00805f9b34fb"] {
            XCTAssertEqual(BLEProfile.displayUUID(value), "2A24")
        }
        for channel in [["FF00", "FF02", "FF01"],
                        ["FF00", "FF02", "FF01"].map(BLEProfile.canonicalUUID),
                        ["0000ff00", "0000ff02", "0000ff01"],
                        ["0000ff00-0000-1000-8000-00805f9b34fb", "FF02", "FF01"]] {
            XCTAssertTrue(NFCProIdentify.permits(name: "PCR-NFCPRO(BLE)", builtinProfile: true, channel: channel, model: "TD5322A"))
            XCTAssertFalse(NFCProIdentify.permits(name: "PCR-NFCPRO(BLE)", builtinProfile: false, channel: channel, model: "TD5322A"))
            XCTAssertFalse(NFCProIdentify.permits(name: "PCR-NFCPRO(BLE)", builtinProfile: true, channel: channel, model: "OTHER"))
        }
        for bad in [["FF00", "FF01", "FF02"], ["FF00", "FF02"], DeviceAdapters.pcrChannels[1],
                    ["0000FF00-0000-1000-8000-00805F9B34FA", "FF02", "FF01"]] {
            XCTAssertFalse(NFCProIdentify.permits(name: "PCR-NFCPRO", builtinProfile: true, channel: bad, model: nil))
        }
    }
    func testDisconnectedClickIsSafeAndNotFakeSuccess() {
        let b = PCRBluetooth(); b.identifyCard()
        XCTAssertFalse(b.identifying); XCTAssertFalse(b.busy); XCTAssertNil(b.identifiedCard)
        XCTAssertEqual(b.identifyMessage, "请先连接已记住的设备或选择新设备。")
        XCTAssertEqual(b.status, b.identifyMessage, "The disconnected guard must publish visible feedback")
        XCTAssertEqual(b.identifyPhase, "blocked")
        XCTAssertFalse(b.active); XCTAssertFalse(b.connected); XCTAssertFalse(b.canIdentify)
    }
}


final class TagTransferTests: XCTestCase {
    let tag = PN532Card(uid: [4,1,2,3,4,5,6], atqa: [0,68], sak: 0)
    func blank(_ capacity: Int) -> TagSnapshot {
        TagSnapshot(card: tag, header: [4,1,2,0,3,4,5,6,0,0,0,0,225,16,UInt8(capacity/8),0], area: Array(repeating: 0, count: capacity))
    }
    func testTextBoundaryAndReadOnly() throws {
        for size in [144,496,872] {
            let s = blank(size)
            for n in [1,135,247,248,252,253,482,858] {
                let text = String(repeating: "a", count: n)
                if let data = s.encoded(text) {
                    XCTAssertEqual(TagSnapshot(card: tag, header: s.header, area: data).text, text)
                    XCTAssertEqual(data.count,size)
                } else { XCTAssertGreaterThan(n + 14, size) }
            }
            XCTAssertNil(s.encoded(String(repeating: "卡",count:size)))
            var h = s.header; h[15] = 15
            XCTAssertNil(TagTransfer(snapshot: TagSnapshot(card:tag,header:h,area:s.area),text:"a"))
            var other = s.area; other[9] = 1
            XCTAssertFalse(TagSnapshot(card:tag,header:s.header,area:other).writable)
        }
    }
    func testReadWriteAndVerifyOrStop() throws {
        for size in [144,496,872] {
            for mode in 0...6 {
                let image = blank(size)
                var memory = image.header + image.area + Array(repeating: UInt8(0),count:64)
                let text = String(repeating: "字", count: (size-15)/3)
                var op = try XCTUnwrap(TagTransfer(snapshot:image,text:text))
                let lockPage = size == 144 ? 40 : (size == 496 ? 130 : 226)
                memory[lockPage*4+7] = mode == 6 ? 4 : 255
                if mode == 1 { memory[20] = 7 }
                var pages = [Int]()
                for _ in 0..<400 {
                    let c = op.command
                    var reply: [UInt8] = [0]
                    if op.checkingVersion {
                        let version: UInt8 = size == 144 ? 15 : (size == 496 ? 17 : 19)
                        reply += [0,4,4,2,1,0,mode == 2 ? 0 : version,3]
                    } else {
                        let page = Int(c[2]), i = page*4
                        if c[1] == 0x30 {
                            reply += memory[i..<i+16]
                            if mode == 3 && page == lockPage-2 { reply[9] = 1 }
                            if mode == 4 && op.verifying && page == 4 { reply[1] ^= 1 }
                        } else {
                            XCTAssertEqual(c[1],0xA2); XCTAssertGreaterThanOrEqual(page,4); XCTAssertLessThan(page,size/4+4)
                            pages.append(page)
                            if mode == 5 { reply = [1] } else { memory.replaceSubrange(i..<i+4,with:c.dropFirst(3)) }
                        }
                    }
                    if !op.advance(reply,card:tag) { break }
                }
                if mode == 0 {
                    XCTAssertEqual(op.result?.text,text); XCTAssertEqual(pages.first,4); XCTAssertEqual(pages.last,4)
                } else {
                    XCTAssertNil(op.result); XCTAssertNotNil(op.failure)
                    if mode <= 3 || mode == 6 { XCTAssertTrue(pages.isEmpty) }
                }
            }
        }
    }
}

// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import LinkCard

final class LocalCardTests: XCTestCase {
    func testCopiesAndTampering() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let library = LocalCardLibrary(root: root)
        let original = Data("A中文\n".utf8)
        try library.storeCopy(original, name: " A ", ext: "TXT")
        let card = try XCTUnwrap(library.cards.first)
        XCTAssertEqual(card.name, "A")
        XCTAssertEqual(card.fileExtension, "txt")
        for ext in ["txt", "bin", "dump"] {
            try library.storeCopy(Data([0, 255]), name: "A", ext: ext)
            let copy = try XCTUnwrap(library.cards.first)
            XCTAssertNotEqual(copy.id, card.id)
            XCTAssertEqual(try library.verifiedData(copy), Data([0, 255]))
        }
        XCTAssertThrowsError(try library.storeCopy(Data(), name: "B", ext: "txt"))
        XCTAssertThrowsError(try library.storeCopy(original, name: "../B", ext: "bin"))
        XCTAssertThrowsError(try library.storeCopy(original, name: "B", ext: "exe"))
        XCTAssertThrowsError(try library.storeCopy(Data(count: 2097153), name: "B", ext: "dump"))
        library.reload()
        XCTAssertEqual(library.cards.count, 4)
        XCTAssertEqual(try library.verifiedData(card), original)
        let payload = root.appendingPathComponent(card.id.uuidString).appendingPathComponent("payload")
        try Data(count: original.count).write(to: payload)
        XCTAssertThrowsError(try library.verifiedData(card))
        XCTAssertThrowsError(try library.export(card))
        try Data([1]).write(to: payload)
        XCTAssertThrowsError(try library.verifiedData(card))
    }

    func testOffsets() {
        let a = Data([0, 1, 255]), b = Data([1, 1, 0, 0])
        XCTAssertEqual(CardBytes.differences(a, b), [0, 2, 3])
        XCTAssertEqual(CardBytes.differences(b, a), [0, 2, 3])
        XCTAssertEqual(CardBytes.differences(a, a), [])
    }

    func testPageEditing() throws {
        let prefix = String(repeating: "a", count: CardBytes.pageSize - 1)
        let data = Data((prefix + "中").utf8)
        let first = CardBytes.pageRange(data, page: 0, utf8: true)
        let second = CardBytes.pageRange(data, page: 1, utf8: true)
        XCTAssertEqual(data[first], Data(prefix.utf8))
        XCTAssertEqual(String(data: data[second], encoding: .utf8), "中")
        XCTAssertEqual(try CardBytes.replacing(data, range: second, with: "文", utf8: true), Data((prefix + "文").utf8))
        XCTAssertEqual(try CardBytes.parse(CardBytes.hex(data[second])), data[second])
        XCTAssertEqual(try CardBytes.replacing(data, range: first, with: "0a FF", utf8: false), Data([10, 255]) + Data("中".utf8))
        for invalid in ["1", "0x11", "gF"] { XCTAssertThrowsError(try CardBytes.parse(invalid)) }
        XCTAssertThrowsError(try CardBytes.replacing(data, range: data.indices, with: "", utf8: true))
    }
}


import CryptoKit

final class BackupTests: XCTestCase {
    private let fm = FileManager.default
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var source: URL { base.appendingPathComponent("source") }
    private var target: URL { base.appendingPathComponent("target") }

    override func tearDownWithError() throws {
        if fm.fileExists(atPath: base.path) { try fm.removeItem(at: base) }
        try super.tearDownWithError()
    }

    private func sample() throws -> LocalCardLibrary {
        let library = LocalCardLibrary(root: source)
        try library.storeCopy(Data([0, 255]), name: "甲", ext: "bin")
        try library.storeCopy(Data([0, 255]), name: "乙", ext: "dump")
        return library
    }

    func testRoundTripAndRepeatKeepLocalEdits() throws {
        let library = try sample()
        var card = try XCTUnwrap(library.cards.first)
        card.category = "工作"
        card.note = "一行备注"
        card.tags = "测试"
        card.favorite = true
        card.pinned = true
        card.symbol = "heart.fill"
        card.tint = "蓝"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try library.organize(card)
        let url = try library.backup(library.cards)
        defer { LocalCardLibrary.removeExport(url) }
        XCTAssertEqual(url.pathExtension, "json")
        XCTAssertTrue(url.deletingLastPathComponent().lastPathComponent.hasPrefix("CardExport-"))
        let dest = LocalCardLibrary(root: target)
        XCTAssertEqual(try dest.restore(url), 2)
        let restored = try XCTUnwrap(dest.cards.first { $0.id == card.id })
        XCTAssertEqual(try encoder.encode(restored), try encoder.encode(card))
        XCTAssertEqual(try dest.verifiedData(restored), Data([0, 255]))
        dest.rename(restored, to: "本地改名")
        XCTAssertEqual(try dest.restore(url), 0)
        XCTAssertEqual(dest.cards.first { $0.id == card.id }?.name, "本地改名")
    }

    func testBackupRejectsIncompleteSelectionOrDamagedLibrary() throws {
        let library = try sample()
        let first = try XCTUnwrap(library.cards.first)
        XCTAssertThrowsError(try library.backup([first]))
        XCTAssertThrowsError(try library.backup([first, first]))
        let dir = source.appendingPathComponent(first.id.uuidString)
        try Data([1, 2]).write(to: dir.appendingPathComponent("payload"))
        XCTAssertThrowsError(try library.backup(library.cards))
        try fm.removeItem(at: dir.appendingPathComponent("metadata.json"))
        library.reload()
        XCTAssertEqual(library.cards.count, 1)
        XCTAssertThrowsError(try library.backup(library.cards))
    }

    func testCorruptionRejectedBeforeFirstWrite() throws {
        let library = try sample()
        let url = try library.backup(library.cards)
        defer { LocalCardLibrary.removeExport(url) }
        let dest = LocalCardLibrary(root: target)
        let original = try Data(contentsOf: url)
        var archive = try JSONDecoder().decode([String: String].self, from: original)
        let body = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(archive["body"])))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        archive["sha256"] = String(repeating: "0", count: 64)
        try encoder.encode(archive).write(to: url)
        XCTAssertThrowsError(try dest.restore(url))
        try original.dropLast().write(to: url)
        XCTAssertThrowsError(try dest.restore(url))

        // Keep the envelope checksum valid so the second record itself must fail validation.
        var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [[String: Any]])
        rows[1]["payload"] = Data([2, 3]).base64EncodedString()
        let bad = try JSONSerialization.data(withJSONObject: rows)
        archive["body"] = bad.base64EncodedString()
        archive["sha256"] = SHA256.hash(data: bad).map { String(format: "%02x", $0) }.joined()
        try encoder.encode(archive).write(to: url)
        XCTAssertThrowsError(try dest.restore(url, writeFile: { _, _ in XCTFail("不应写入") }))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    func testWriteFailureRollsBackOnlyNewDirectories() throws {
        let library = try sample()
        let url = try library.backup(library.cards)
        defer { LocalCardLibrary.removeExport(url) }
        let dest = LocalCardLibrary(root: target)
        try dest.storeCopy(Data([3]), name: "已有", ext: "bin")
        let old = try XCTUnwrap(dest.cards.first)
        var writes = 0
        XCTAssertThrowsError(try dest.restore(url, writeFile: { data, file in
            writes += 1
            if writes == 4 { throw CardLibraryError.storage }
            try data.write(to: file)
        }))
        XCTAssertEqual(writes, 4)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: target.path), [old.id.uuidString])
        XCTAssertEqual(dest.cards.map { $0.id }, [old.id])
        XCTAssertEqual(try dest.verifiedData(old), Data([3]))
        XCTAssertEqual(try dest.restore(url), 2)
    }

    func testSameIDConflictCancelsEntireRestore() throws {
        let library = try sample()
        let url = try library.backup(library.cards)
        defer { LocalCardLibrary.removeExport(url) }
        let dest = LocalCardLibrary(root: target)
        let id = try XCTUnwrap(library.cards.last?.id)
        let dir = target.appendingPathComponent(id.uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        let data = Data([4])
        let old = LocalCard(id: id, name: "已有", fileExtension: "bin", size: 1,
                            format: LocalCardLibrary.describe(data, ext: "bin"), imported: Date(),
                            sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        try data.write(to: dir.appendingPathComponent("payload"))
        try JSONEncoder().encode(old).write(to: dir.appendingPathComponent("metadata.json"))
        dest.reload()
        XCTAssertThrowsError(try dest.restore(url, writeFile: { _, _ in XCTFail("冲突前不应写入") }))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: target.path), [id.uuidString])
        XCTAssertEqual(try dest.verifiedData(old), data)
    }

    func testLockedLibraryRejectsBackupAndRestore() throws {
        let library = try sample()
        let url = try library.backup(library.cards)
        defer { LocalCardLibrary.removeExport(url) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: LocalCardLibrary.lockKey)
        let lockedSource = LocalCardLibrary(root: source, defaults: defaults)
        XCTAssertThrowsError(try lockedSource.backup(library.cards))
        let dest = LocalCardLibrary(root: target)
        let lockedTarget = LocalCardLibrary(root: target, defaults: defaults)
        XCTAssertThrowsError(try lockedTarget.restore(url))
        dest.reload()
        XCTAssertTrue(dest.cards.isEmpty)
    }

    func testOversizeExportAndRestore() throws {
        let library = LocalCardLibrary(root: source)
        let chunk = Data(repeating: 0, count: LocalCardLibrary.limit)
        for _ in 0..<4 { try library.storeCopy(chunk, name: "块", ext: "bin") }
        try library.storeCopy(Data([1]), name: "超限", ext: "bin")
        XCTAssertThrowsError(try library.backup(library.cards))
        let url = base.appendingPathComponent("large.json")
        try Data(repeating: 32, count: 16 * 1024 * 1024 + 1).write(to: url)
        let dest = LocalCardLibrary(root: target)
        XCTAssertThrowsError(try dest.restore(url)) { error in
            XCTAssertTrue(error.localizedDescription.contains("16 MiB"))
        }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
    }
}

// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import LinkCard

final class CardStructureTests: XCTestCase {
    private let text: [UInt8] = [3,10,0xD1,1,6,0x54,2,122,104,0xE4,0xB8,0xAD]

    func testInput() {
        let hex = Data("03 0a d1 01 06 54\n02 7A 68 E4 B8 AD".utf8)
        for ext in ["TXT", "dump"] {
            let rows = CardStructure.describe(hex, ext: ext)
            XCTAssertTrue(rows.joined().contains("解码后 12 字节"))
            XCTAssertTrue(rows.last?.hasSuffix("中") == true)
        }
        XCTAssertTrue(CardStructure.describe(Data(text), ext: "bin").last?.hasSuffix("中") == true)
        for string in ["", " \n", "ABC", "0G", "你好"] {
            XCTAssertFalse(CardStructure.describe(Data(string.utf8), ext: "txt").joined().contains("解码后"))
        }
    }

    func testLayout() {
        for n in [144, 496, 540, 572, 872, 924] {
            XCTAssertTrue(CardStructure.layout(n).joined().contains("页 0–\(n/4-1)"))
        }
        for n in [320, 1024, 2048, 4096] {
            XCTAssertTrue(CardStructure.layout(n).joined().contains("块 0–\(n/16-1)"))
            XCTAssertEqual(CardStructure.layout(n-1), CardStructure.layout(0))
        }
        let rows = CardStructure.layout(4096).joined()
        XCTAssertTrue(rows.contains("0–2047"))
        XCTAssertTrue(rows.contains("32–39 · 每区 16 块 · 块 128–255 · 偏移 2048–4095"))
    }

    func testContainerAndRecords() {
        var image = [UInt8](repeating: 0, count: 12)
        image += [0xE1,16,3,0,0,1,3,0,0,0]
        image += text + [254,0,0,0,0,0]
        XCTAssertTrue(CardStructure.ndef(image)?.contains("22–33") == true)
        image[14] = 2
        XCTAssertNil(CardStructure.ndef(image))
        let uri: [UInt8] = [3,11,0x90,0,0,0x59,1,2,1,0x55,0,4,97]
        XCTAssertTrue(CardStructure.ndef(uri)?.hasSuffix("2 条记录 · URI · https://a") == true)
        XCTAssertNotNil(CardStructure.ndef([3,0,254]))
    }

    func testLengths() {
        let long: [UInt8] = [3,255,1,7,0xC1,1,0,0,1,0,0x54,2,101,110] + Array(repeating: 97, count: 253)
        XCTAssertTrue(CardStructure.ndef(long)?.contains("263 字节") == true)
        for bytes in [text, long] {
            for n in bytes.indices { XCTAssertNil(CardStructure.ndef(Array(bytes.prefix(n)))) }
        }
        for bad: [UInt8] in [[254,3,0], [3,255,0,0], [3,6,0xC1,1,255,255,255,255],
                             [3,3,0xD9,1,0], [3,3,0x90,0,0], [3,3,0x70,0,0]] {
            XCTAssertNil(CardStructure.ndef(bad))
        }
        for (i, value) in [(6,63), (6,130), (11,255)] {
            var invalid = text
            invalid[i] = UInt8(value)
            XCTAssertTrue(CardStructure.ndef(invalid)?.contains("无可预览") == true)
        }
    }
}


final class OrganizationTests: XCTestCase {
    func testLegacyAndFiltering() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LocalCardLibrary(root: root)
        try library.storeCopy(Data([1]), name: "旧版", ext: "bin")
        var old = try XCTUnwrap(library.cards.first)
        let legacy = try JSONEncoder().encode(old)
        XCTAssertNil(try JSONDecoder().decode(LocalCard.self, from: legacy).category)
        try library.storeCopy(Data([2]), name: "新版", ext: "bin")
        old.pinned = true; old.tags = "蓝色"; old.category = "工作"; old.note = "常用"; old.favorite = true
        try library.organize(old); library.reload()
        XCTAssertEqual(library.filtered("",category:nil,favorites:false).first?.id,old.id)
        for q in ["蓝色","工作","常用"] { XCTAssertEqual(library.filtered(q,category:"工作",favorites:true).map(\.id),[old.id]) }
        XCTAssertEqual(library.filtered("",category:"",favorites:false).count,1)
        old.note = String(repeating:"x",count:4097)
        XCTAssertThrowsError(try library.organize(old))
        XCTAssertEqual(try library.verifiedData(old),Data([1]))
    }
    func testLockedDoesNotExposeOrMutateFiles() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName:suite); try? FileManager.default.removeItem(at:root) }
        let original = LocalCardLibrary(root:root)
        try original.storeCopy(Data([1]),name:"记录",ext:"txt")
        let card = try XCTUnwrap(original.cards.first)
        defaults.set(true,forKey:LocalCardLibrary.lockKey)
        let locked = LocalCardLibrary(root:root,defaults:defaults)
        locked.reload(); XCTAssertTrue(locked.cards.isEmpty)
        XCTAssertThrowsError(try locked.verifiedData(card))
        XCTAssertThrowsError(try locked.storeCopy(Data([2]),name:"新",ext:"bin"))
        locked.rename(card,to:"更改"); locked.delete(card); original.reload()
        XCTAssertEqual(original.cards.map(\.name),["记录"])
    }
}

// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import UIKit
@testable import LinkCard

final class PhotoEditorTests: XCTestCase {
    func testPanIsClampedInOutputCoordinates() {
        let wide = CGSize(width: 400, height: 200)
        var edit = PhotoEdit(zoom: 1, pan: CGSize(width: 800, height: -800))
        XCTAssertEqual(edit.placement(wide, fill: true, turns: 0).pan, CGSize(width: 100, height: 0))
        XCTAssertEqual(edit.placement(wide, fill: true, turns: 1).pan, CGSize(width: 0, height: -100))
        XCTAssertEqual(edit.placement(wide, fill: false, turns: 0).pan, CGSize(width: 0, height: -50))
        edit.zoom = 2
        XCTAssertEqual(edit.placement(wide, fill: true, turns: 0).pan, CGSize(width: 300, height: -100))
        edit.rotateCrop()
        XCTAssertEqual(edit.pan, CGSize(width: 800, height: 800))
        edit.caption = "保留"
        edit.resetCrop()
        XCTAssertEqual(edit, PhotoEdit(caption: "保留"))
    }

    @MainActor func testZoomPanAndRotationSelectSameSubject() throws {
        let image = CardRenderer.canvas { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 200))
        }
        var edit = PhotoEdit(zoom: 2, pan: CGSize(width: 100, height: 0))
        for turns in 0..<4 {
            let selected = CardRenderer.compose(image, fill: true, turns: turns, edit: edit)
            let card = try CardRenderer.render(selected, threshold: 120, dither: false)
            XCTAssertEqual(card.frame, Data(count: 5000))
            edit.rotateCrop()
        }
        edit.pan.width = -100
        let white = CardRenderer.compose(image, fill: true, turns: 0, edit: edit)
        XCTAssertEqual(try CardRenderer.render(white, threshold: 120, dither: false).frame,
                       Data(repeating: 255, count: 5000))
    }

    @MainActor func testCaptionLayoutAndSnapshot() throws {
        let photo = CardRenderer.test(1)
        func pixels(_ edit: PhotoEdit) throws -> Data {
            let image = CardRenderer.compose(photo, fill: true, turns: 0, edit: edit)
            return try CardRenderer.render(image, threshold: 120, dither: true).frame
        }
        var edit = PhotoEdit(caption: "Link", center: CGPoint(x: 40, y: 30))
        let original = try pixels(edit)
        XCTAssertNotEqual(original, try pixels(PhotoEdit()))
        var send = SendRequestState()
        XCTAssertEqual(send.prepare(frame: original, busy: false, loading: false, previewPending: false,
                                    requiresConfirmation: true), .confirm)
        edit.center = CGPoint(x: 135, y: 165)
        let moved = try pixels(edit)
        XCTAssertNotEqual(original, moved)
        edit.size = 32
        XCTAssertNotEqual(moved, try pixels(edit))
        XCTAssertEqual(send.takeFrame(busy: false, loading: false, previewPending: false), original)
    }

    @MainActor func testCameraPhotoNormalizesOrientationAndBounds() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let raw = UIGraphicsImageRenderer(size: CGSize(width: 2000, height: 500), format: format).image { _ in }
        let rotated = UIImage(cgImage: try XCTUnwrap(raw.cgImage), scale: 1, orientation: .right)
        let image = try CardRenderer.cameraPhoto(rotated)
        XCTAssertEqual(image.size, CGSize(width: 400, height: 1600))
        XCTAssertEqual(image.imageOrientation, .up)
        XCTAssertThrowsError(try CardRenderer.cameraPhoto(UIImage()))
    }
}


import Security

final class KnownKeyVaultTests: XCTestCase {
    func testSixBytesOnly() throws {
        XCTAssertEqual(try KnownKeyRecord.bytes("0001aBcDfeFF"), Data([0, 1, 171, 205, 254, 255]))
        for bad in ["", "00112233445", "0011223344556", "00112233445Z", "00 112233445", "００1122334455"] {
            XCTAssertThrowsError(try KnownKeyRecord.bytes(bad)) { XCTAssertEqual($0 as? KnownKeyError, .hex) }
        }
        for bad in [" \n", "a\nb", String(repeating: "卡", count: 21)] {
            XCTAssertThrowsError(try KnownKeyRecord.validName(bad)) { XCTAssertEqual($0 as? KnownKeyError, .name) }
        }
    }

    func testChangesWithoutKeychain() throws {
        typealias R = KnownKeyRecord
        let first = try R.applying(.save(nil, " 卡一 ", "001122334455"), to: [])
        XCTAssertEqual(first[0].name, "卡一")
        XCTAssertEqual(try R.decode(JSONEncoder().encode(first)), first)
        XCTAssertThrowsError(try R.applying(.save(nil, "卡一", "123456789ABC"), to: first)) {
            XCTAssertEqual($0 as? KnownKeyError, .duplicate)
        }
        let renamed = try R.applying(.save(first[0].id, "卡二", ""), to: first)
        XCTAssertEqual(renamed[0].key, first[0].key)
        XCTAssertThrowsError(try R.applying(.remove(first[0].id), to: renamed)) {
            XCTAssertEqual($0 as? KnownKeyError, .changed)
        }
        let replaced = try R.applying(.save(renamed[0].id, "卡二", "123456789ABC"), to: renamed)
        XCTAssertNotEqual(replaced[0].key, first[0].key)
        XCTAssertTrue(try R.applying(.remove(replaced[0].id), to: replaced).isEmpty)
    }

    func testMalformedDataIsNeverTreatedAsEmpty() throws {
        let bad = KnownKeyRecord(id: UUID(), name: "卡", key: Data(count: 5))
        for data in [Data(), Data("[]".utf8), try JSONEncoder().encode([bad])] {
            XCTAssertThrowsError(try KnownKeyRecord.decode(data)) { XCTAssertEqual($0 as? KnownKeyError, .corrupt) }
        }
    }

    func testStatusMapping() {
        XCTAssertNoThrow(try KnownKeyError.check(errSecSuccess))
        let cases: [(OSStatus, KnownKeyError)] = [
            (errSecMissingEntitlement, .signing), (errSecUserCanceled, .authentication),
            (errSecInteractionNotAllowed, .authentication), (errSecAuthFailed, .authentication),
            (errSecItemNotFound, .changed), (errSecDuplicateItem, .changed),
            (errSecDecode, .corrupt), (errSecParam, .unavailable)
        ]
        for (status, expected) in cases {
            XCTAssertThrowsError(try KnownKeyError.check(status)) { XCTAssertEqual($0 as? KnownKeyError, expected) }
        }
        XCTAssertTrue(KnownKeyError.signing.localizedDescription.contains("keychain-access-groups"))
    }
}


final class ReaderStudioTests: XCTestCase {
    private func tag(_ capacity: Int) -> TagSnapshot {
        let card = PN532Card(uid:[4,1,2,3,4,5,6],atqa:[0,68],sak:0)
        return TagSnapshot(card:card,header:[4,1,2,0,3,4,5,6,0,0,0,0,225,16,UInt8(capacity/8),0],area:Array(repeating:0,count:capacity))
    }
    func testRecordRoundTrips() throws {
        let cases: [TagRecord] = [.text("中文"),.url("https://www.example.org/path?q=1"),.url("http://example.com"),.contact(name:"名,字;",phone:"+86 123",email:"a@example.org"),.contact(name:String(repeating:"卡",count:45),phone:"",email:"")]
        for record in cases {
            let source = tag(872)
            let bytes = try XCTUnwrap(source.encoded(record:record))
            let decoded = TagSnapshot(card:source.card,header:source.header,area:bytes)
            XCTAssertEqual(decoded.record,record)
            XCTAssertTrue(decoded.writable)
            XCTAssertEqual(TagTransfer(snapshot:source,record:record)?.replacement,bytes)
            let unpadded = try XCTUnwrap(record.tlv)
            for i in unpadded.indices { XCTAssertNil(TagSnapshot(card:source.card,header:source.header,area:Array(unpadded.prefix(i))).record) }
        }
    }
    func testRecordRestrictions() throws {
        let source = tag(144)
        let rejected: [TagRecord] = [.url("javascript:void(0)"),.url("https://user:pass@example.com"),.contact(name:"X\r\nTEL:1",phone:"",email:""),.contact(name:"X",phone:"",email:"bad"),.contact(name:String(repeating:"X",count:100),phone:"",email:"")]
        for record in rejected { XCTAssertNil(TagTransfer(snapshot:source,record:record)) }
        var bad = try XCTUnwrap(source.encoded(record:.url("https://example.com")))
        bad[2] = 0x91
        XCTAssertFalse(TagSnapshot(card:source.card,header:source.header,area:bad).writable)
    }
    func testSlotsAndRetention() throws {
        var log = ReaderJournal()
        for _ in 0..<210 { log.append(ReaderEntry(slot:.other,action:.read,result:.success,milliseconds:100)) }
        for result: ReaderResult in [.success,.absent,.cancelled,.linkError] {
            log.append(ReaderEntry(slot:.left,action:.scan,result:result,milliseconds:100))
        }
        let decoded = try JSONDecoder().decode(ReaderJournal.self, from: JSONEncoder().encode(log))
        XCTAssertEqual(decoded.items.count,200)
        XCTAssertEqual(decoded.metrics(.left).hits,1); XCTAssertEqual(decoded.metrics(.left).count,2)
        XCTAssertEqual(decoded.metrics(.left).errors,1); XCTAssertEqual(decoded.metrics(.right).count,0)
        XCTAssertEqual(decoded.metrics(.other).count,0)
        XCTAssertEqual(DeviceAdapters.capability(connected:false,ready:true,ntag:true,version:true,standard:true),.offline)
        XCTAssertEqual(DeviceAdapters.capability(connected:true,ready:false,ntag:true,version:true,standard:true),.standard)
    }
    @MainActor func testExactHistoryFrameAndTemplate() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:folder) }
        let shelf = InkShelf(folder:folder)
        let frame = try CardRenderer.render(CardRenderer.test(3),threshold:120,dither:false).frame
        let image = try XCTUnwrap(InkItem.image(frame))
        XCTAssertEqual(try CardRenderer.render(CardRenderer.compose(image,fill:true,turns:0),threshold:120,dither:false).frame,frame)
        XCTAssertNil(InkItem.image(Data()))
        let item = InkItem(name:"自定义",template:true,frame:frame)
        let preset = InkPreset(source:2,value:"便签",fontSize:20,kind:3,style:0,date:Date(),photo:nil,edit:PhotoEdit(),turns:0,fill:true,threshold:120,dither:true)
        try shelf.add(item,preset:preset)
        for i in 0..<32 { try shelf.add(InkItem(name:String(i),template:false,frame:frame)) }
        let reload = InkShelf(folder:folder)
        XCTAssertEqual(reload.items.count,31)
        XCTAssertEqual(try reload.load(item).value,"便签")
        try reload.remove(item); XCTAssertThrowsError(try reload.load(item))
    }
}
