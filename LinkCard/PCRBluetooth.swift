// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CoreBluetooth
import Combine

final class PCRBluetooth: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    struct Device: Identifiable {
        let peripheral: CBPeripheral
        var name: String
        var rssi: Int
        var advertisedServices: [String]
        var id: UUID { peripheral.identifier }
        var maskedID: String { "••••" + id.uuidString.suffix(4) }
        var label: String {
            let raw = name.isEmpty ? (peripheral.name ?? "") : name
            let clean = String(String.UnicodeScalarView(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })).trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? "未广播名称的设备" : String(clean.prefix(100))
        }
        var matchedServices: [String] {
            advertisedServices.filter { value in DeviceAdapters.pcrChannels.contains { BLEProfile.sameUUID(value, $0[0]) } }
        }
        // Discovery hint only: never used by canQuery or command routing.
        var isCandidate: Bool { name.uppercased().hasPrefix("PCR") || !matchedServices.isEmpty }
        var candidateReason: String {
            let reason = [name.uppercased().hasPrefix("PCR") ? "PCR 名称前缀" : "", matchedServices.isEmpty ? "" : "服务 " + matchedServices.joined(separator: ", ")].filter { !$0.isEmpty }.joined(separator: " · ")
            return reason.isEmpty ? "未匹配广播线索" : reason
        }
    }
    enum DisconnectReason: String {
        case user = "用户断开"
        case background = "退到后台"
        case bluetooth = "蓝牙不可用"
        case service = "服务错误"
        case timeout = "操作超时"
        case remote = "设备掉线"
    }
    @Published private(set) var lastDisconnectReason: DisconnectReason?
    @Published private(set) var devices = [Device]()
    @Published private(set) var status = "点击扫描，查找附近的自有设备。"
    @Published private(set) var scanning = false
    @Published private(set) var connected = false
    @Published private(set) var busy = false
    @Published private(set) var active = false
    @Published private(set) var ready = false
    @Published private(set) var canQuery = false
    @Published private(set) var canReadDeviceInformation = false
    @Published private(set) var readingDeviceInformation = false
    @Published private(set) var identifying = false
    @Published private(set) var identifiedCard: PN532Card?
    @Published private(set) var identifyMessage = "仅识别 ISO 14443A；尚未寻卡。"
    @Published private(set) var tagSnapshot: TagSnapshot?
    private var transfer: TagTransfer?
    private var exchanging = false
    private var identifyStep: NFCProIdentify.Step?
    private var identifyExchange: PN532Exchange?
    private var identifyReply: [UInt8]?
    private var identifyGeneration = 0
    private var identifyWait: DispatchWorkItem?
    private var identifySettling = false
    private var identifyChannel = [String]()
    private var boundService: CBService?
    @Published private(set) var channelAdmissionFailure: String?
    var selectedProfileName: String { connectionProfile.name }
    var channelSummary: String {
        guard identifyChannel.count == 3 else { return "实际通道：service 未绑定 · write 未绑定 · notify 未绑定" }
        return "实际通道：service \(identifyChannel[0]) · write \(identifyChannel[1])（\(writeType == .withResponse ? "写" : "无响应写")） · notify \(identifyChannel[2])（\(rx?.isNotifying == true ? "已订阅" : "未订阅")）"
    }
    /// Recheck the actual discovered objects, not profile strings or advertised UUIDs.
    private var actualFF00ChannelIsValid: Bool {
        guard let service = boundService, let write = tx, let notify = rx,
              peripheral?.services?.contains(where: { $0 === service }) == true,
              service.characteristics?.contains(where: { $0 === write }) == true,
              service.characteristics?.contains(where: { $0 === notify }) == true,
              write !== notify, notify.isNotifying,
              BLEProfile.sameUUID(service.uuid.uuidString, "FF00"),
              BLEProfile.sameUUID(write.uuid.uuidString, "FF02"),
              BLEProfile.sameUUID(notify.uuid.uuidString, "FF01"),
              write.properties.contains(.write) || write.properties.contains(.writeWithoutResponse),
              notify.properties.contains(.notify) || notify.properties.contains(.indicate) else { return false }
        return identifyChannel.map(BLEProfile.canonicalUUID) == ["FF00", "FF02", "FF01"].map(BLEProfile.canonicalUUID)
    }
    private var pendingCard: PN532Card?
    @Published private(set) var identifyPhase = "idle"
    @Published private(set) var identifyFailurePhase: String?
    /// Pure readiness explanation for UI; no I/O, identifiers or protocol bytes.
    var identifyUnavailableReason: String? {
        if busy { return identifying ? "正在识别，请等待本次结果或取消。" : "设备正忙，请等待当前操作完成后再识别。" }
        if closing { return "连接正在结束，请重新连接后识别。" }
        if !connected { return "请先连接已记住的设备或选择新设备。" }
        if let failure = channelAdmissionFailure { return failure }
        if !ready { return "连接尚未就绪，请等待服务发现和通知订阅完成。" }
        if connectionProfile != .builtin { return "当前配置：\(connectionProfile.name)。识别需要内置 PCR 配置；请先断开，在蓝牙设置选择内置配置重新连接。不会自动改写你的配置或试探协议。" }
        if !PCRRoute.isNFCPro(selected?.name ?? "") { return "当前型号未准入；仅支持精确匹配的 PCR-NFCPRO / TD5322A，不向其他型号试探。" }
        if !actualFF00ChannelIsValid { return "FF00 准入失败：需要同一实际 FF00 服务中的 FF02 可写特征和 FF01 通知/指示特征，并完成订阅；不切换协议试探。" }
        if let model = deviceInformation["2A24"], model != "TD5322A" { return "标准型号信息未确认 TD5322A；识别已停止，请检查设备型号。" }
        return nil
    }
    var canIdentify: Bool {
        identifyUnavailableReason == nil && NFCProIdentify.permits(
            name: selected?.name ?? "", builtinProfile: connectionProfile == .builtin,
            channel: identifyChannel, model: deviceInformation["2A24"])
    }
    private static let preferencesWriteWarning = "蓝牙设置未能保存；未应用本次修改，自动恢复已暂停。请重试保存，不要清除应用数据。"
    var preferencesRestoreMessage: String? { preferences.restorationWarning ?? (preferencesWriteFailed ? Self.preferencesWriteWarning : nil) }
    /// UUID-keyed, display-only values. Never persisted or logged.
    @Published private(set) var deviceInformation = [String: String]()
    var modelExplanation: String {
        if active && connectionProfile.adapterID == "connect-only" { return "当前配置为仅连接模式；可发现服务和订阅配置通知，不发送版本或其他业务命令。" }
        return PCRRoute.explanation(for: selected?.name ?? "")
    }
    private var informationCharacteristics = [CBCharacteristic]()
    private var informationQueue = [CBCharacteristic]()
    private var pendingInformation: CBCharacteristic?
    @Published private(set) var services = [String]()
    @Published private(set) var result = "尚未读取版本"
    @Published private(set) var selected: Device?
    @Published private(set) var writeLimit = 0
    private var discoveryPublishedAt: [UUID: TimeInterval] = [:]
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var tx: CBCharacteristic?
    private var rx: CBCharacteristic?
    private var pendingServices = 0
    private var deadline: DispatchWorkItem?
    private var scanRequested = false
    private var closing = false
    private var fragments = [Data]()
    private var awaitingWrite = false
    private var parser = PCRTextReply()
    private var writeType: CBCharacteristicWriteType = .withResponse
    private let preferencesStore: BLEPreferencesStore
    @Published private(set) var preferences: BLEPreferences
    private var preferencesWriteFailed = false
    init(preferencesStore: BLEPreferencesStore = BLEPreferencesStore()) {
        self.preferencesStore = preferencesStore
        preferences = preferencesStore.load()
        super.init()
        if let data = preferencesStore.readerLog(), let saved = try? JSONDecoder().decode(ReaderJournal.self, from: data), saved.items.count <= 200 { journal = saved }
    }
    @Published var connectionPrompt: Device?
    @Published private(set) var journal = ReaderJournal()
    @Published private(set) var journalError = false
    @Published private(set) var remaining = 0
    @Published private(set) var runHits = 0
    @Published private(set) var runCount = 0
    @Published var position: ReaderPosition = .other
    private var runID = UUID()
    private var currentSlot = ReaderPosition.other
    private var startTime: TimeInterval?
    private var runDelay = 1.0
    var repeatingPoll: Bool { remaining > 0 }
    func startPolls(count: Int, delay: Double) {
        guard foreground, canIdentify, !repeatingPoll, [10,20,50].contains(count), [1.0,2.0,5.0].contains(delay) else { return }
        runID = UUID(); runHits = 0; runCount = 0; runDelay = delay; remaining = count
        identifyCard()
    }
    func stopPolls() {
        guard repeatingPoll else { return }
        remaining = 0; runID = UUID()
    }
    private func schedulePoll() {
        guard repeatingPoll else { return }
        let expected = runID
        DispatchQueue.main.asyncAfter(deadline: .now() + runDelay) { [weak self] in
            guard let self = self, self.runID == expected, self.repeatingPoll else { return }
            guard self.foreground, self.canIdentify else { self.stopPolls(); return }
            self.identifyCard()
        }
    }
    private func logOperation(interruption: DisconnectReason? = nil) {
        guard let start = startTime else { return }; startTime = nil
        let action: ReaderAction = transfer == nil ? .scan : (transfer?.original == nil ? .read : .write)
        let result: ReaderResult
        if let reason = interruption {
            result = reason == .background || reason == .user ? .cancelled : .linkError
        } else if identifiedCard == nil { result = .absent }
        else if transfer != nil && tagSnapshot == nil { result = .rejected }
        else if action == .write && transfer?.changed == false { result = .unchanged }
        else { result = .success }
        if repeatingPoll {
            if interruption == nil {
                runCount += 1; if result == .success { runHits += 1 }; remaining -= 1
            } else { stopPolls() }
        }
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - start)
        journal.append(ReaderEntry(slot: currentSlot, action: action, result: result, milliseconds: Int(elapsed*1000)))
        persistHistory()
    }
    private func persistHistory() {
        guard let data = try? JSONEncoder().encode(journal) else { journalError = true; return }
        journalError = !preferencesStore.saveReaderLog(data)
    }
    func clearHistory() {
        journal = ReaderJournal(); runCount = 0; runHits = 0; persistHistory()
    }
    var readerCapability: String {
        DeviceAdapters.capability(connected: connected, ready: ready, ntag: identifying || canIdentify,
                                  version: canQuery, standard: canReadDeviceInformation || readingDeviceInformation).rawValue
    }
    private var foreground = false
    private var sessionSuppressed = false
    private var previousCentralState: CBManagerState?
    private var resumeAfterClosing = false
    /// A manual cancel is scoped to this cycle, not the app lifetime.
    private func beginDiscoveryCycle() {
        sessionSuppressed = false; attempts = 0; automaticTarget = nil
        automaticAttempt = false; retryAfterDisconnect = false
        retryWork?.cancel(); retryWork = nil
        resumeAfterClosing = active && closing
    }
    private var automaticAttempt = false
    private var attempts = 0
    private var retryWork: DispatchWorkItem?
    private var connectionProfile = BLEProfile.builtin
    private var retryAfterDisconnect = false
    private var automaticTarget: UUID?
    private var promptDismissalIsProgrammatic = false
    private var promptPresentationInFlight = false
    private var deferredConnectionPrompt: Device?
    private var deferredPromptIsManual = false
    private var presentationBlockers = Set<String>()
    private var presentationReleaseWork: [String: DispatchWorkItem] = [:]

    /// Shared root arbitration, driven only by explicit modal state transitions.
    /// The small release grace covers UIKit dismissal animations (Photos/file pickers
    /// do not expose SwiftUI onDismiss). New requests cancel the pending release.
    func setPresentationBlocker(_ key: String, active: Bool) {
        presentationReleaseWork.removeValue(forKey: key)?.cancel()
        if active {
            presentationBlockers.insert(key)
            if let prompt = connectionPrompt {
                deferredConnectionPrompt = prompt
                promptDismissalIsProgrammatic = true
                connectionPrompt = nil // Deferral is not user cancellation.
            }
        } else if presentationBlockers.contains(key) {
            let work = DispatchWorkItem { [weak self] in self?.finishPresentationBlocker(key) }
            presentationReleaseWork[key] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
        }
    }
    func finishPresentationBlocker(_ key: String) {
        presentationReleaseWork.removeValue(forKey: key)?.cancel()
        presentationBlockers.remove(key)
        flushDeferredConnectionPrompt()
    }
    private func queueConnectionPrompt(_ device: Device?, manual: Bool) {
        deferredConnectionPrompt = device; deferredPromptIsManual = manual
        flushDeferredConnectionPrompt()
    }
    private func flushDeferredConnectionPrompt() {
        guard presentationBlockers.isEmpty, !promptPresentationInFlight,
              foreground, central?.state == .poweredOn, !active,
              let pending = deferredConnectionPrompt else { return }
        // Re-resolve current scan results and saved UUIDs at presentation time.
        guard let current = devices.first(where: { $0.id == pending.id }),
              !preferences.trusted.contains(where: { $0.id == current.id }),
              deferredPromptIsManual || (!sessionSuppressed && preferences.showDiscoveryPrompt && isCandidate(current)) else {
            deferredConnectionPrompt = nil; return
        }
        deferredConnectionPrompt = nil
        promptDismissalIsProgrammatic = false
        connectionPrompt = current
    }
    func connectionPromptDidAppear() { promptPresentationInFlight = true }
    private func dismissConnectionPrompt() {
        deferredConnectionPrompt = nil
        promptDismissalIsProgrammatic = true
        connectionPrompt = nil
    }
    func connectionPromptDidDisappear() {
        promptPresentationInFlight = false
        if !promptDismissalIsProgrammatic { cancelConnectionPrompt() }
        flushDeferredConnectionPrompt()
    }

    func setForeground(_ value: Bool) {
        guard foreground != value else { return }
        foreground = value
        if !value { stopPolls() }
        if value {
            beginDiscoveryCycle()
            if let warning = preferences.restorationWarning { status = warning; return }
            if preferences.autoScan { scanAutomatically() }
        } else {
            retryWork?.cancel(); retryWork = nil; retryAfterDisconnect = false; dismissConnectionPrompt()
            if active || scanning || scanRequested {
                stopScan()
                disconnect("已退到后台，扫描与连接已停止。", reason: .background, suppressSession: false)
            }
        }
    }
    func enterDeviceFlow() {
        if foreground && preferences.autoScan && !sessionSuppressed && !active && !scanning { scanAutomatically() }
    }
    private func preferenceChangeAllowed() -> Bool {
        guard let warning = preferences.restorationWarning else { return true }
        status = warning; return false
    }
    /// Commit consent only after the real store accepts and reads back the draft.
    /// Failed edits remain retryable but cannot authorize a later automatic cycle.
    private func updatePreferences(_ edit: (inout BLEPreferences) -> Void) -> Bool {
        guard preferenceChangeAllowed() else { return false }
        var draft = preferences
        edit(&draft)
        guard preferencesStore.save(draft) else {
            preferencesWriteFailed = true; sessionSuppressed = true
            stopScan(); retryWork?.cancel(); retryWork = nil; retryAfterDisconnect = false
            status = Self.preferencesWriteWarning
            return false
        }
        preferencesWriteFailed = false
        preferences = draft
        return true
    }
    func setAutomaticScanning(_ value: Bool) {
        guard updatePreferences({ $0.autoScan = value }) else { return }
        if value {
            if scanning { sessionSuppressed = false; arbitrateDiscovery() }
            else { resumeDiscovery() }
        }
        else { stopScan(); retryWork?.cancel(); retryWork = nil; retryAfterDisconnect = false; dismissConnectionPrompt() }
    }
    func setDiscoveryPrompt(_ value: Bool) {
        guard updatePreferences({ $0.showDiscoveryPrompt = value }) else { return }
        if !value { dismissConnectionPrompt() }
    }
    func addProfile(_ profile: BLEProfile) -> String? {
        if let warning = preferences.restorationWarning { return warning }
        if let error = profile.validationError { return error }
        guard preferences.profiles.count < 33, !preferences.profiles.contains(where: { $0.id == profile.id }) else { return "配置已存在或达到 32 个自定义配置上限。" }
        guard updatePreferences({ $0.profiles.append(profile) }) else { return status }
        return nil
    }
    func removeProfile(_ id: UUID) {
        guard id != BLEProfile.builtin.id else { return }
        guard updatePreferences({
            $0.profiles.removeAll { $0.id == id }
            $0.trusted.removeAll { $0.profileID == id }
        }) else { return }
        if connectionProfile.id == id && active { disconnect("使用中的配置已移除，连接停止。") }
    }
    func forget(_ id: UUID) {
        guard updatePreferences({ $0.trusted.removeAll { $0.id == id } }) else { return }
        if selected?.id == id && active { disconnect("已忘记设备并断开。") }
    }
    func prioritize(_ id: UUID) {
        guard let index = preferences.trusted.firstIndex(where: { $0.id == id }) else { return }
        _ = updatePreferences { draft in
            let item = draft.trusted.remove(at: index); draft.trusted.insert(item, at: 0)
        }
    }
    func isCandidate(_ device: Device) -> Bool {
        preferences.profiles.contains { $0.matches(name: device.name, services: device.advertisedServices) }
    }
    func suggestedProfile(for device: Device) -> UUID {
        preferences.trusted.first(where: { $0.id == device.id })?.profileID ??
        preferences.profiles.first(where: { $0.matches(name: device.name, services: device.advertisedServices) })?.id ?? BLEProfile.builtin.id
    }
    private func connectTrusted(_ device: Device) -> Bool {
        guard let trust = preferences.trusted.first(where: { $0.id == device.id }),
              let profile = preferences.profiles.first(where: { $0.id == trust.profileID }),
              profile.validationError == nil else { return false }
        confirmConnection(device, profileID: profile.id, remember: true)
        return true
    }
    func requestConnection(_ device: Device) {
        guard foreground, !active else { return }
        if connectTrusted(device) { return }
        stopScan(); retryWork?.cancel(); retryWork = nil
        sessionSuppressed = true; queueConnectionPrompt(device, manual: true)
    }
    func cancelConnectionPrompt() {
        dismissConnectionPrompt(); sessionSuppressed = true; retryWork?.cancel(); retryWork = nil; retryAfterDisconnect = false; stopScan()
        status = "已取消本次发现；已记住设备仍保留，下次进入前台或蓝牙重新开启时按设置恢复。"
    }
    func confirmConnection(_ device: Device, profileID: UUID, remember: Bool) {
        guard foreground, !active, central?.state == .poweredOn,
              let profile = preferences.profiles.first(where: { $0.id == profileID }), profile.validationError == nil else {
            status = "连接尚不可用；请检查系统蓝牙、当前连接状态和所选配置。"; return
        }
        guard !remember || preferenceChangeAllowed() else { return }
        guard !remember || preferences.trusted.count < 100 || preferences.trusted.contains(where: { $0.id == device.id }) else {
            status = "已达 100 个信任设备上限，请先忘记不再使用的设备。"; return
        }
        if remember {
            let binding = BLETrust(id: device.id, profileID: profile.id)
            guard updatePreferences({ draft in
                if let index = draft.trusted.firstIndex(where: { $0.id == device.id }) { draft.trusted[index] = binding }
                else { draft.trusted.append(binding) }
            }) else { return }
        } else if preferences.restorationWarning == nil {
            // Explicitly turning Remember off revokes this UUID, unlike dismissing a sheet.
            guard updatePreferences({ $0.trusted.removeAll { $0.id == device.id } }) else { return }
        }
        // Keep the sheet and its error visible if persistence failed above.
        dismissConnectionPrompt(); sessionSuppressed = false; automaticAttempt = false; retryWork?.cancel(); retryWork = nil
        automaticAttempt = preferences.autoScan && preferences.trusted.contains { $0.id == device.id && $0.profileID == profile.id }
        if automaticAttempt { attempts = 1; automaticTarget = device.id }
        connectionProfile = profile; connect(device)
    }
    func resumeDiscovery() { sessionSuppressed = false; attempts = 0; scan() }
    private func scanAutomatically() {
        guard !preferencesWriteFailed, foreground, preferences.autoScan, !sessionSuppressed, attempts < 3, !active, !scanning, retryWork == nil else { return }
        // Never trigger the initial system permission dialog merely by opening the App.
        guard CBCentralManager.authorization == .allowedAlways else {
            status = "自动发现需要蓝牙授权；首次请点击扫描并允许系统权限。"; return
        }
        startScanRequest()
    }
    // Internal completion seam is exercised by the host coordinator tests; not a timer bypass in UI.
    func finishDiscovery() {
        guard scanning else { return } // A late scan deadline cannot cancel a connection deadline.
        stopScan()
        arbitrateDiscovery()
    }
    /// Invoked by each semantic discovery; never waits for unseen higher-priority UUIDs.
    func arbitrateDiscovery() {
        guard foreground, !sessionSuppressed, !active else { return }
        // A visible sheet owns selection until explicit choice/cancel. New broadcasts merge only.
        // A prompt blocked behind another modal has not been chosen yet; saved auto consent still wins.
        guard connectionPrompt == nil, !promptPresentationInFlight else { return }
        // Among already visible saved UUIDs, use persisted priority, never RSSI or name.
        if !preferencesWriteFailed, preferences.autoScan, attempts < 3,
           let trust = preferences.trusted.first(where: { saved in
               (automaticTarget == nil || automaticTarget == saved.id) && devices.contains { $0.id == saved.id }
           }),
           let device = devices.first(where: { $0.id == trust.id }),
           let profile = preferences.profiles.first(where: { $0.id == trust.profileID }), profile.validationError == nil {
            dismissConnectionPrompt(); connectionProfile = profile; automaticAttempt = true; attempts += 1
            automaticTarget = trust.id
            connect(device); return
        }
        // Keep the first deferred candidate stable while merging additional broadcasts.
        if deferredConnectionPrompt != nil { return }
        // Exhausted retries or autoScan off must not re-confirm an already saved UUID.
        if preferences.trusted.contains(where: { saved in devices.contains { $0.id == saved.id } }) {
            status = preferences.autoScan ? "已记住设备本轮连接已停止；点击扫描可重试。" : "发现已记住设备；自动连接已关闭，可手动连接。"
            return
        }
        if preferences.showDiscoveryPrompt {
            queueConnectionPrompt(devices.first(where: { device in
                isCandidate(device) && !preferences.trusted.contains { $0.id == device.id }
            }), manual: false)
        }
    }
    private func scheduleRetry() {
        guard automaticAttempt, attempts < 3, foreground, preferences.autoScan, !sessionSuppressed,
              central?.state == .poweredOn else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.retryWork = nil; self.scanAutomatically()
        }
        retryWork?.cancel(); retryWork = work
        status = "连接失败；仅在前台有限退避重试（最多 3 次连接），可取消。"
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(attempts * 2), execute: work)
    }
    func scan() {
        guard foreground, !active else { return }
        sessionSuppressed = false; attempts = 0; automaticTarget = nil; retryWork?.cancel(); retryWork = nil; dismissConnectionPrompt()
        startScanRequest()
    }
    private func startScanRequest() {
        guard foreground, !active else { return }
        devices = [] // Clear stale results even while waiting for permission/power.
        scanRequested = true
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        } else { beginScan() }
    }
    private func beginScan() {
        guard foreground, let central = central, central.state == .poweredOn, scanRequested else {
            if central?.state == .poweredOff { status = "系统蓝牙已关闭，请自行在系统设置中开启；App 无权替你开启。" }
            return
        }
        devices = []; discoveryPublishedAt = [:]; scanning = true; status = "正在前台扫描 · 发现后立即连接或提示，最长 12 秒"
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        arm(12) { [weak self] in self?.finishDiscovery() }
    }
    func stopScan() {
        let wasScanning = scanning
        scanRequested = false; central?.stopScan(); scanning = false
        if wasScanning { deadline?.cancel() }
        if !active { status = devices.isEmpty ? "未发现设备。请确认供电，并退出占用蓝牙的原小程序。" : "请选择你的设备；名称不是身份认证。" }
    }
    private func connect(_ device: Device) {
        guard foreground, !active, central?.state == .poweredOn else { return }
        stopScan(); selected = device; peripheral = device.peripheral
        peripheral?.delegate = self; closing = false; active = true
        deviceInformation = [:]; informationCharacteristics = []; informationQueue = []
        pendingInformation = nil; canReadDeviceInformation = false; readingDeviceInformation = false
        result = "尚未读取版本"; services = []; status = "正在连接…"
        boundService = nil; tx = nil; rx = nil; identifyChannel = []; channelAdmissionFailure = nil
        central?.connect(device.peripheral, options: nil)
        arm(15) { [weak self] in self?.connectionFailed("连接或服务发现超时，已停止。") }
    }
    private func connectionFailed(_ message: String) {
        retryAfterDisconnect = automaticAttempt && foreground && !sessionSuppressed
        disconnect(message, reason: .timeout, suppressSession: false)
    }
    func disconnect(_ message: String = "已手动断开；本轮不再自动重连。", reason: DisconnectReason = .user, suppressSession: Bool = true) {
        if identifying { logOperation(interruption: reason) }
        stopPolls()
        if suppressSession { sessionSuppressed = true; retryAfterDisconnect = false }
        resumeAfterClosing = false
        retryWork?.cancel(); retryWork = nil; dismissConnectionPrompt()
        deadline?.cancel(); scanRequested = false; scanning = false; central?.stopScan()
        if identifying {
            identifyFailurePhase = identifyPhase
            if identifyMessage.hasPrefix("正在") || identifyMessage.hasPrefix("本次") {
                identifyMessage = "识别已停止：" + message + " 迟到响应不会用于下一次。"
            }
            identifyPhase = reason == .user || reason == .background ? "cancelled" : "failed"
        }
        if transfer?.changed == true { identifyMessage = "写入中断，标签可能只写入了部分数据。请重新读取检查。" }
        tagSnapshot = nil; transfer = nil; exchanging = false
        identifying = false; identifyGeneration += 1; identifyWait?.cancel(); identifyWait = nil
        identifyStep = nil; identifyExchange = nil; identifyReply = nil; pendingCard = nil
        identifiedCard = nil; identifySettling = false; identifyChannel = []; boundService = nil
        busy = false; ready = false; canQuery = false; connected = false
        canReadDeviceInformation = false; readingDeviceInformation = false
        informationQueue = []; pendingInformation = nil; informationCharacteristics = []
        fragments = []; awaitingWrite = false; parser = PCRTextReply(); tx = nil; rx = nil
        lastDisconnectReason = reason
        status = message; closing = true
        if let peripheral = peripheral { central?.cancelPeripheralConnection(peripheral) }
        else { active = false }
    }
    /// User action only: four standard GATT reads, no business writes or protocol probes.
    func readDeviceInformation() {
        guard connected, canReadDeviceInformation, !busy, !closing else { return }
        busy = true; readingDeviceInformation = true; canReadDeviceInformation = false
        deviceInformation = Dictionary(uniqueKeysWithValues: PCRDeviceInformation.fields.map {
            ($0.uuid, "未提供可读特征")
        })
        informationQueue = informationCharacteristics
        for characteristic in informationQueue {
            deviceInformation[BLEProfile.displayUUID(characteristic.uuid.uuidString)] = "尚未读取"
        }
        readNextInformation()
    }
    private func readNextInformation() {
        guard readingDeviceInformation, !closing, let peripheral = peripheral else { return }
        guard !informationQueue.isEmpty else {
            finishQuery("设备信息已更新 · 保持连接")
            return
        }
        let characteristic = informationQueue.removeFirst()
        pendingInformation = characteristic
        deviceInformation[BLEProfile.displayUUID(characteristic.uuid.uuidString)] = "正在读取…"
        status = "正在读取标准设备信息；不发送业务命令。"
        arm(4) { [weak self] in
            guard let self = self else { return }
            if let pending = self.pendingInformation {
                self.deviceInformation[BLEProfile.displayUUID(pending.uuid.uuidString)] = "读取超时"
            }
            self.disconnect("标准设备信息读取超时，已断开；不重试、不切换协议。", reason: .timeout)
        }
        peripheral.readValue(for: characteristic)
    }
    /// Successful transactions clear only request state; GATT subscriptions stay alive.
    /// Timeouts still close the link, so late replies cannot leak into the next query.
    func finishQuery(_ message: String) {
        deadline?.cancel(); deadline = nil
        busy = false; readingDeviceInformation = false
        informationQueue = []; pendingInformation = nil
        fragments = []; awaitingWrite = false; parser = PCRTextReply()
        canReadDeviceInformation = connected && !closing && !informationCharacteristics.isEmpty
        status = message
    }
    func readVersion() {
        guard ready, canQuery, !busy, !closing, let peripheral = peripheral, let tx = tx else { return }
        // The only business write in this release. No flush, fallback or retry.
        let command = Data("PCRPANDA?\r\n".utf8)
        writeLimit = peripheral.maximumWriteValueLength(for: writeType)
        guard writeLimit > 0 else { disconnect("设备未提供有效写入上限。", reason: .service); return }
        parser = PCRTextReply(); busy = true; result = "正在等待版本响应…"
        fragments = stride(from: 0, to: command.count, by: writeLimit).map {
            command.subdata(in: $0..<min($0 + writeLimit, command.count))
        }
        arm(4) { [weak self] in self?.disconnect("版本查询超时，已断开；不重试、不切换协议。", reason: .timeout) }
        if tx.properties.contains(.write) { writeType = .withResponse }
        drain()
    }
    /// Explicit click only; never called by discovery, trust, version or connection callbacks.
    func identifyCard() { beginCardOperation(nil) }
    func readTag() { beginCardOperation(TagTransfer()) }
    func writeText(_ text: String, to snapshot: TagSnapshot) {
        writeRecord(.text(text), to: snapshot)
    }
    func writeRecord(_ record: TagRecord, to snapshot: TagSnapshot) {
        guard snapshot == tagSnapshot, let request = TagTransfer(snapshot: snapshot, record: record) else {
            identifyMessage = "内容无效、超出容量、标签只读或记录已失效，请重新读取。"; return
        }
        beginCardOperation(request)
    }
    private func beginCardOperation(_ request: TagTransfer?) {
        guard !busy else {
            if !identifying { identifyPhase = "blocked" }
            identifyMessage = identifyUnavailableReason ?? "设备正忙，请稍后再试。"
            status = identifyMessage
            return
        }
        guard canIdentify else {
            identifyPhase = "blocked"
            identifyMessage = identifyUnavailableReason ?? "当前设备未通过识别准入检查；不发送命令。"
            status = identifyMessage
            return
        }
        if request != nil { stopPolls() }
        currentSlot = position; startTime = ProcessInfo.processInfo.systemUptime
        tagSnapshot = nil; transfer = request; exchanging = false
        identifying = true; busy = true; identifiedCard = nil; pendingCard = nil
        identifyPhase = "starting"; identifyFailurePhase = nil
        identifyMessage = "正在启动识别：唤醒读卡通道…"
        status = identifyMessage
        identifyGeneration += 1; identifyStep = nil; identifyExchange = nil
        identifyReply = nil; identifySettling = false
        // Wake only, no embedded unvalidated vendor frame. After a quiet interval,
        // host ACK aborts any old command still pending across a BLE reconnection.
        sendIdentifyBytes(NFCProIdentify.wake)
    }
    func cancelIdentification() {
        guard identifying else { return }
        identifyMessage = "已取消本次寻卡；已断开以隔离迟到响应。重新连接后可再试。"
        disconnect("本次寻卡已取消，连接已隔离。")
    }
    private func sendIdentifyBytes(_ data: Data) {
        guard identifying, let peripheral = peripheral else { return }
        // 20-byte conservative BLE payload, also bounded by CoreBluetooth's actual limit.
        let limit = min(20, peripheral.maximumWriteValueLength(for: writeType))
        guard limit > 0 else { disconnect("设备未提供有效写入上限。", reason: .service); return }
        fragments = stride(from: 0, to: data.count, by: limit).map {
            data.subdata(in: $0..<min($0 + limit, data.count))
        }
        arm(identifyStep?.timeout ?? 2) { [weak self] in
            guard let self = self, self.identifying else { return }
            self.identifyMessage = self.exchanging ? "标签传输超时，请重新连接后再读取。" : self.identifyStep == .poll
                ? "寻卡等待超时，未取得有效结果；不能据此判定无卡。已断开，请重新连接。"
                : "读卡模式初始化或收尾超时；已停止并断开，不自动重试。"
            self.disconnect("寻卡事务超时，连接已隔离。", reason: .timeout)
        }
        drain()
    }
    private func sendIdentifyStep() {
        guard let step = identifyStep, identifying else { return }
        identifyExchange = PN532Exchange(command: step.command); identifyReply = nil
        switch step {
        case .sam: identifyPhase = "configuring"; identifyMessage = "正在配置易失性读卡模式…"
        case .retries: identifyPhase = "limiting"; identifyMessage = "正在设置有限寻卡次数…"
        case .poll: identifyPhase = "polling"; identifyMessage = "正在识别卡片…请将一张自有卡放在天线中心。"
        case .fieldOff: identifyPhase = "finishing"; identifyMessage = "正在关闭射频并确认本次结果…"
        }
        status = identifyMessage
        sendIdentifyBytes(step.packet)
    }
    private func identifyWritesDrained() {
        guard identifying, !awaitingWrite, fragments.isEmpty else { return }
        if identifyStep != nil { consumeIdentifyReply(); return }
        guard !identifySettling else { return }
        identifySettling = true
        let generation = identifyGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.identifying, self.identifyGeneration == generation else { return }
            self.identifyWait = nil
            if self.identifyExchange == nil {
                // Marker differentiates wake wait from abort wait; no response is parsed here.
                self.identifyExchange = PN532Exchange(command: 0)
                self.identifyPhase = "synchronizing"
                self.identifyMessage = "正在同步读卡通道，隔离旧响应…"
                self.status = self.identifyMessage
                self.identifySettling = false
                self.sendIdentifyBytes(NFCProIdentify.ack)
            } else {
                self.identifyStep = .sam; self.sendIdentifyStep()
            }
        }
        identifyWait = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }
    private func receiveIdentify(_ value: Data) {
        // Quarantine startup/abort notifications; no live command exists in this interval.
        guard identifyStep != nil, identifyExchange != nil else { return }
        do {
            if let reply = try identifyExchange?.feed(value) {
                identifyReply = reply; consumeIdentifyReply()
            }
        } catch { failIdentification() }
    }
    private func consumeIdentifyReply() {
        guard !awaitingWrite, fragments.isEmpty, let reply = identifyReply,
              let step = identifyStep, identifying else { return }
        identifyReply = nil
        do {
            if exchanging, var operation = transfer, let card = pendingCard {
                let more = operation.advance(reply, card: card)
                transfer = operation
                if more { sendTagCommand(operation); return }
                exchanging = false; identifyStep = .fieldOff; sendIdentifyStep(); return
            }
            if step == .poll { pendingCard = try PN532Card.parse(reply) }
            else if !reply.isEmpty { throw PN532Error.unexpected }
            switch step {
            case .sam: identifyStep = .retries
            case .retries: identifyStep = .poll
            case .poll:
                if let operation = transfer, let card = pendingCard,
                   card.sak == 0, card.uid.count == 7, card.uid.first == 4, card.atqa == [0,0x44],
                   operation.original == nil || operation.original?.card == card {
                    sendTagCommand(operation); return
                }
                identifyStep = .fieldOff
            case .fieldOff:
                identifiedCard = pendingCard; pendingCard = nil
                identifyMessage = identifiedCard == nil ? "未发现 ISO 14443A 卡片；可调整位置后再点一次。" : "识别完成 · 射频已关闭 · 保持蓝牙连接"
                if let operation = transfer, identifiedCard != nil {
                    tagSnapshot = operation.result
                    if operation.result == nil {
                        identifyMessage = (operation.failure ?? "标签不兼容或已更换，未写入。") + (operation.changed ? " 写入可能不完整，请重新读取。" : "")
                    } else if operation.original == nil { identifyMessage = "标签读取完成" }
                    else { identifyMessage = operation.changed ? "已写入并逐字节回读验证" : "内容相同，无需写入" }
                }
                identifyPhase = transfer != nil && tagSnapshot == nil ? "failed" : "completed"
                logOperation()
                transfer = nil
                identifying = false; identifyStep = nil; identifyExchange = nil
                finishQuery(identifyMessage)
                schedulePoll()
                return
            }
            sendIdentifyStep()
        } catch { failIdentification() }
    }
    private func sendTagCommand(_ operation: TagTransfer) {
        exchanging = true; identifyPhase = "tag"
        identifyMessage = operation.progress; status = identifyMessage
        let opcode: UInt8 = operation.checkingVersion ? 0x42 : 0x40
        identifyExchange = PN532Exchange(command: opcode)
        sendIdentifyBytes(NFCProIdentify.frame(opcode, operation.command))
    }
    private func failIdentification() {
        identifyMessage = "响应校验失败或设备拒绝命令；本次已停止并断开，不切换协议、不自动重发。"
        disconnect("寻卡响应异常，连接已隔离。", reason: .service)
    }
    private func drain() {
        guard busy, !closing, let peripheral = peripheral, let tx = tx else { return }
        if writeType == .withResponse {
            guard !awaitingWrite else { return }
            if !fragments.isEmpty {
                awaitingWrite = true
                peripheral.writeValue(fragments.removeFirst(), for: tx, type: .withResponse)
            }
        } else {
            while peripheral.canSendWriteWithoutResponse && !fragments.isEmpty {
                peripheral.writeValue(fragments.removeFirst(), for: tx, type: .withoutResponse)
            }
        }
        identifyWritesDrained()
    }
    private func arm(_ seconds: Double, _ action: @escaping () -> Void) {
        deadline?.cancel(); let work = DispatchWorkItem(block: action); deadline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let previousState = previousCentralState
        previousCentralState = central.state
        if central.state == .poweredOn {
            if previousState != .poweredOn { beginDiscoveryCycle() }
            if scanRequested { beginScan() } else { scanAutomatically() }
            return
        }
        retryAfterDisconnect = false
        let message: String
        switch central.state {
        case .unauthorized: message = "蓝牙权限未允许。请在系统设置 → 隐私与安全性 → 蓝牙中允许 Link-Card。"
        case .poweredOff: message = "蓝牙已关闭，扫描及连接停止。请自行在系统设置中开启；App 无权开启系统蓝牙。"
        case .unsupported: message = "此设备不支持蓝牙低功耗连接。"
        default: message = "蓝牙暂不可用，扫描及连接停止。"
        }
        disconnect(message, reason: .bluetooth, suppressSession: false)
        peripheral = nil; active = false
    }
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard scanning else { return }
        let previous = devices.first(where: { $0.id == peripheral.identifier })
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = advertisedName.flatMap { $0.isEmpty ? nil : $0 } ?? previous?.name ?? ""
        let uuids = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []) + (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
        let services = Array(Set((previous?.advertisedServices ?? []) + uuids.map { $0.uuidString })).sorted()
        let item = Device(peripheral: peripheral, name: name, rssi: RSSI.intValue, advertisedServices: services)
        let now = ProcessInfo.processInfo.systemUptime
        if let i = devices.firstIndex(where: { $0.id == item.id }) {
            let old = devices[i]
            // Names/services are discovery semantics: publish immediately. RSSI is display-only.
            let metadataChanged = old.name != item.name || old.advertisedServices != item.advertisedServices
            guard metadataChanged || (old.rssi != item.rssi && now - (discoveryPublishedAt[item.id] ?? 0) >= 0.3) else { return }
            devices[i] = item
            discoveryPublishedAt[item.id] = now
        } else if devices.count < 100 {
            devices.append(item)
            discoveryPublishedAt[item.id] = now
        }
        arbitrateDiscovery()
    }
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard foreground, self.peripheral === peripheral, !closing else { central.cancelPeripheralConnection(peripheral); return }
        connected = true; status = "已连接，正在发现服务（不发送业务命令）…"
        peripheral.discoverServices(nil)
    }
    private func resumeDiscoveryAfterClosing() {
        guard resumeAfterClosing else { return }
        resumeAfterClosing = false
        scanAutomatically()
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral === peripheral else { return }
        let retry = !closing && automaticAttempt
        if !closing { disconnect("连接失败，请检查设备供电或占用情况。", reason: .service, suppressSession: false) }
        self.peripheral = nil; active = false
        if retry || retryAfterDisconnect { retryAfterDisconnect = false; scheduleRetry() }
        resumeDiscoveryAfterClosing()
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral === peripheral else { return }
        let retry = (!closing && automaticAttempt && !busy) || retryAfterDisconnect
        if !closing { disconnect("设备掉线；当前请求已取消。", reason: .remote, suppressSession: busy) }
        self.peripheral = nil; active = false; retryAfterDisconnect = false
        if retry { scheduleRetry() }
        resumeDiscoveryAfterClosing()
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard self.peripheral === peripheral, !closing else { return }
        guard error == nil, let found = peripheral.services, !found.isEmpty else { disconnect("无法发现服务。", reason: .service); return }
        pendingServices = found.count
        for service in found { peripheral.discoverCharacteristics(nil, for: service) }
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard self.peripheral === peripheral, !closing else { return }
        guard error == nil else { disconnect("特征发现失败，已停止。", reason: .service); return }
        services.append("服务 " + service.uuid.uuidString)
        for c in service.characteristics ?? [] {
            let p = c.properties
            services.append("  \(c.uuid.uuidString) · \(p.contains(.write) ? "写 " : "")\(p.contains(.writeWithoutResponse) ? "无响应写 " : "")\(p.contains(.notify) ? "通知 " : "")\(p.contains(.indicate) ? "指示 " : "")\(p.contains(.read) ? "读" : "")")
        }
        pendingServices -= 1
        guard pendingServices == 0 else { return }
        if let informationService = peripheral.services?.first(where: { BLEProfile.sameUUID($0.uuid.uuidString, "180A") }) {
            informationCharacteristics = PCRDeviceInformation.fields.compactMap { field in
                informationService.characteristics?.first(where: {
                    BLEProfile.sameUUID($0.uuid.uuidString, field.uuid) && $0.properties.contains(.read)
                })
            }
        }
        let channels = connectionProfile == .builtin && PCRRoute.isNFCPro(selected?.name ?? "")
            ? [DeviceAdapters.pcrChannels[0]] : connectionProfile.channels
        var failures = [String]()
        for map in channels {
            guard let s = peripheral.services?.first(where: { BLEProfile.sameUUID($0.uuid.uuidString, map[0]) }) else {
                failures.append("缺少实际 service \(map[0])"); continue
            }
            guard let write = s.characteristics?.first(where: { BLEProfile.sameUUID($0.uuid.uuidString, map[1]) }) else {
                failures.append("service \(map[0]) 缺少 write \(map[1])"); continue
            }
            guard let notify = s.characteristics?.first(where: { BLEProfile.sameUUID($0.uuid.uuidString, map[2]) }) else {
                failures.append("service \(map[0]) 缺少 notify \(map[2])"); continue
            }
            guard write !== notify else { failures.append("写入和通知不能是同一特征"); continue }
            guard write.properties.contains(.write) || write.properties.contains(.writeWithoutResponse) else {
                failures.append("\(map[1]) 无写/无响应写属性"); continue
            }
            guard notify.properties.contains(.notify) || notify.properties.contains(.indicate) else {
                failures.append("\(map[2]) 无通知/指示属性"); continue
            }
            boundService = s; tx = write; rx = notify
            // Preserve actual UUID representations for diagnostics. Admission compares UUID semantics.
            identifyChannel = [s.uuid.uuidString, write.uuid.uuidString, notify.uuid.uuidString]
            channelAdmissionFailure = nil
            writeType = write.properties.contains(.write) ? .withResponse : .withoutResponse
            writeLimit = peripheral.maximumWriteValueLength(for: writeType)
            peripheral.setNotifyValue(true, for: notify)
            status = "正在订阅匹配通知；未发送业务命令。"
            return
        }
        channelAdmissionFailure = channels.isEmpty
            ? "当前配置仅连接，未指定写入/通知通道；如需识别，请先断开并在设置选择内置 PCR 配置。"
            : "通道准入失败：" + failures.joined(separator: "；") + "。仅核对实际 GATT，不切换协议或发送探测命令。"
        deadline?.cancel()
        if peripheral.services?.contains(where: { $0.uuid == CBUUID(string: "FE59") }) == true {
            disconnect("仅发现 DFU／未匹配业务通道：已停止并断开，不退出 DFU、不刷固件。", reason: .service)
        } else {
            canReadDeviceInformation = !informationCharacteristics.isEmpty
            status = canReadDeviceInformation ? "已连接 · 可读取设备信息" : "已连接 · 未提供可读设备信息"
        }
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral, characteristic === rx, !closing else { return }
        guard error == nil, characteristic.isNotifying else { disconnect("通知订阅失败，已停止。", reason: .service); return }
        deadline?.cancel(); ready = true
        canQuery = PCRRoute.allowsText(selected?.name ?? "")
            && DeviceAdapters.adapter(connectionProfile.adapterID)?.permitsVersion(advertisedName: selected?.name ?? "") == true
        canReadDeviceInformation = !informationCharacteristics.isEmpty
        status = canQuery ? "已连接 · 可读取版本" : "已连接 · 可读取设备信息"
    }
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral, characteristic === tx, busy, !closing else { return }
        guard error == nil else { disconnect("写入失败，已停止；不自动重试。", reason: .service); return }
        awaitingWrite = false; drain()
    }
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard self.peripheral === peripheral else { return }; drain()
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral, !closing else { return }
        if readingDeviceInformation {
            // Ignore all unsolicited notifications and non-current read callbacks.
            guard busy, characteristic === pendingInformation else { return }
            deadline?.cancel()
            deviceInformation[BLEProfile.displayUUID(characteristic.uuid.uuidString)] = error == nil
                ? PCRDeviceInformation.displayValue(characteristic.value)
                : "读取失败（未重试）"
            pendingInformation = nil
            readNextInformation()
            return
        }
        guard self.peripheral === peripheral, characteristic === rx, busy, !closing else { return }
        guard error == nil, let value = characteristic.value else { disconnect("通知接收失败。", reason: .service); return }
        if identifying { receiveIdentify(value); return }
        do {
            if let version = try parser.feed(value) {
                result = version
                finishQuery("版本已更新 · 保持连接")
            }
        } catch { disconnect("版本响应格式或状态异常，已断开；不切换协议。", reason: .service); result = "未取得有效版本" }
    }
}

// NFC Forum Type 2, single NDEF TLV at page 4. NXP UM0701-02 §7.3.8.
// No raw file writes. A write transaction must match a previous read in full.
enum TagRecord: Equatable {
    case text(String)
    case url(String)
    case contact(name: String, phone: String, email: String)

    private static let prefixes = ["", "http://www.", "https://www.", "http://", "https://"]
    private static func validURL(_ value: String) -> Bool {
        guard value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !value.contains("\\"), let parts = URLComponents(string: value),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.url != nil, (1...65535).contains(parts.port ?? 80) else { return false }
        return host.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
    }

    // vCard 3.0 subset. Never silently discard additional properties on edit.
    private static func validFields(_ name: String, _ phone: String, _ email: String) -> Bool {
        guard !name.isEmpty, [name, phone, email].allSatisfy({
            $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) &&
            $0.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
        }), phone.isEmpty || (phone.contains(where: { $0.isNumber }) &&
            phone.allSatisfy { "0123456789+ ()-.".contains($0) }) else { return false }
        if email.isEmpty { return true }
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty } &&
            !email.contains(where: { $0.isWhitespace || "\\,;:".contains($0) })
    }
    private static func escaped(_ name: String) -> String {
        name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ";", with: "\\;").replacingOccurrences(of: ",", with: "\\,")
    }
    private static func folded(_ line: String) -> String {
        var out = "", width = 0
        for scalar in line.unicodeScalars {
            let n = scalar.utf8.count
            if width + n > 75 { out += "\r\n "; width = 1 }
            out.unicodeScalars.append(scalar); width += n
        }
        return out + "\r\n"
    }
    private static func parseContact(_ value: String) -> TagRecord? {
        let unfolded = value.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n ", with: "").replacingOccurrences(of: "\n\t", with: "")
        var lines = unfolded.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        guard lines.count >= 4, lines[0].uppercased() == "BEGIN:VCARD", lines[1].uppercased() == "VERSION:3.0",
              lines.last?.uppercased() == "END:VCARD" else { return nil }
        var fields = [String:String]()
        for line in lines.dropFirst(2).dropLast() {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            var key = line[..<colon].uppercased()
            if key == "TEL;TYPE=CELL" { key = "TEL" }
            if key == "EMAIL;TYPE=INTERNET" { key = "EMAIL" }
            guard ["FN","N","TEL","EMAIL"].contains(key), fields[key] == nil else { return nil }
            fields[key] = String(line[line.index(after: colon)...])
        }
        guard let fn = fields["FN"], fields["N"] == nil || fields["N"] == fn + ";;;;" || fields["N"] == ";;;;" else { return nil }
        var name = "", escape = false
        for scalar in fn.unicodeScalars {
            if !escape && scalar == "\\" { escape = true; continue }
            if escape && scalar != "\\" && scalar != "," && scalar != ";" { return nil }
            name.unicodeScalars.append(scalar); escape = false
        }
        let phone = fields["TEL"] ?? "", email = fields["EMAIL"] ?? ""
        guard !escape, validFields(name, phone, email) else { return nil }
        return .contact(name: name, phone: phone, email: email)
    }

    static func decode(_ bytes: ArraySlice<UInt8>) -> TagRecord? {
        let data = Array(bytes)
        guard data.count >= 4, [0xD1,0xC1,0xD2,0xC2].contains(data[0]) else { return nil }
        let start = data[0] & 0x10 != 0 ? 3 : 6
        let body = start + Int(data[1])
        guard body < data.count else { return nil }
        let size = data[2..<start].reduce(0) { $0 * 256 + Int($1) }
        guard size == data.count - body else { return nil }
        let type = data[start..<body]
        if data[0] & 0x0F == 2 {
            guard let mime = String(bytes: type, encoding: .ascii)?.lowercased(),
                  ["text/vcard","text/x-vcard"].contains(mime),
                  let value = String(bytes: data[body...], encoding: .utf8) else { return nil }
            return parseContact(value)
        }
        guard type.count == 1 else { return nil }
        let code = Int(data[body]), rest = data.dropFirst(body + 1)
        switch data[start] {
        case 0x54:
            guard code < 64, code <= rest.count,
                  rest.prefix(code).allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  let text = String(bytes: rest.dropFirst(code), encoding: .utf8) else { return nil }
            return .text(text)
        case 0x55:
            guard prefixes.indices.contains(code), let suffix = String(bytes: rest, encoding: .utf8) else { return nil }
            let value = prefixes[code] + suffix
            return validURL(value) ? .url(value) : nil
        default: return nil
        }
    }
    var tlv: [UInt8]? {
        let type: [UInt8], payload: [UInt8], tnf: UInt8
        switch self {
        case .text(let value):
            guard !value.isEmpty, value.utf8.count <= 872 else { return nil }
            tnf = 1; type = [0x54]; payload = [2,122,104] + Array(value.utf8)
        case .url(let value):
            guard value.utf8.count <= 884, Self.validURL(value) else { return nil }
            let code = Self.prefixes.indices.dropFirst().first { value.hasPrefix(Self.prefixes[$0]) } ?? 0
            tnf = 1; type = [0x55]; payload = [UInt8(code)] + Array(value.utf8.dropFirst(Self.prefixes[code].utf8.count))
        case let .contact(name, phone, email):
            guard [name,phone,email].allSatisfy({ $0.utf8.count <= 872 }), Self.validFields(name, phone, email) else { return nil }
            let fn = Self.escaped(name)
            var lines = ["BEGIN:VCARD", "VERSION:3.0", "FN:" + fn, "N:" + fn + ";;;;"]
            if !phone.isEmpty { lines.append("TEL:" + phone) }
            if !email.isEmpty { lines.append("EMAIL:" + email) }
            lines.append("END:VCARD")
            tnf = 2; type = Array("text/vcard".utf8); payload = Array(lines.map(Self.folded).joined().utf8)
        }
        let n = payload.count, length = UInt8(type.count)
        guard n <= 872 else { return nil }
        var record: [UInt8] = n <= 255 ? [0xD0 | tnf,length,UInt8(n)] : [0xC0 | tnf,length,0,0,UInt8(n>>8),UInt8(truncatingIfNeeded:n)]
        record += type; record += payload
        let size = record.count
        let header: [UInt8] = size < 255 ? [3,UInt8(size)] : [3,255,UInt8(size>>8),UInt8(truncatingIfNeeded:size)]
        return header + record
    }
}

struct TagSnapshot: Equatable {
    let card: PN532Card
    let header: [UInt8]
    let area: [UInt8]
    var writable: Bool {
        guard header.count == 16, header[15] == 0, header[10] == 0, header[11] == 0,
              header[12] == 0xE1, header[13] == 0x10, Int(header[14])*8 == area.count,
              [144,496,872].contains(area.count) else { return false }
        return area.allSatisfy { $0 == 0 } || (area.starts(with: [3,0,254]) && area.dropFirst(3).allSatisfy { $0 == 0 }) || record != nil
    }
    var text: String? {
        if case let .text(value)? = record { return value }
        return nil
    }
    var record: TagRecord? {
        guard area.count >= 4, area[0] == 3 else { return nil }
        let offset = area[1] == 255 ? 4 : 2
        let size = offset == 4 ? Int(area[2])*256 + Int(area[3]) : Int(area[1])
        let end = offset + size
        guard end <= area.count, offset == 2 || size >= 255 else { return nil }
        var rest = area.dropFirst(end)
        if rest.first == 254 { rest = rest.dropFirst() }
        guard rest.allSatisfy({ $0 == 0 }) else { return nil }
        return TagRecord.decode(area[offset..<end])
    }
    func encoded(_ string: String) -> [UInt8]? { encoded(record: .text(string)) }
    func encoded(record: TagRecord) -> [UInt8]? {
        guard writable, var bytes = record.tlv, bytes.count <= area.count else { return nil }
        if bytes.count < area.count { bytes.append(254) }
        return bytes + Array(repeating: 0, count: area.count - bytes.count)
    }
}

struct TagTransfer {
    let original: TagSnapshot?
    let replacement: [UInt8]?
    private(set) var header = [UInt8]()
    private(set) var area = [UInt8]()
    private(set) var capacity = 0
    private(set) var writes = [(Int,[UInt8])]()
    private(set) var verifying = false
    private(set) var changed = false
    private(set) var result: TagSnapshot?
    private(set) var failure: String?
    private(set) var command: [UInt8] = [1, 0x30, 0]
    init() { original = nil; replacement = nil }
    init?(snapshot: TagSnapshot, text: String) {
        self.init(snapshot: snapshot, record: .text(text))
    }
    init?(snapshot: TagSnapshot, record: TagRecord) {
        guard let bytes = snapshot.encoded(record: record) else { return nil }
        original = snapshot; replacement = bytes
    }
    var progress: String {
        if !writes.isEmpty { return "正在写入，剩余 \(writes.count) 页，请勿移卡。" }
        return (verifying ? "正在回读校验" : "正在读取标签") + " · \(area.count) / \(capacity) 字节"
    }
    mutating func advance(_ reply: [UInt8], card: PN532Card) -> Bool {
        guard reply.first == 0 else { failure = "标签拒绝操作或已移开。"; return false }
        if !writes.isEmpty {
            guard reply == [0] else { failure = "写入应答异常。"; return false }
            writes.removeFirst()
            if !writes.isEmpty { return nextWrite() }
            verifying = true; area = []; header = []; command = [1,0x30,0]; return true
        }
        if checkingVersion {
            checkingVersion = false
            let code: UInt8 = capacity == 144 ? 15 : (capacity == 496 ? 17 : 19)
            guard reply == [0,0,4,4,2,1,0,code,3] else { failure = "型号与容量不一致，未写入。"; return false }
            command = [1,0x30,capacity == 144 ? 38 : (capacity == 496 ? 128 : 224)]
            checkingLocks = true; return true
        }
        guard reply.count == 17 else { failure = "读取长度异常。"; return false }
        let bytes = Array(reply.dropFirst())
        if checkingLocks, let target = replacement {
            checkingLocks = false
            // Last two user pages, dynamic locks and CFG0 only. Reject mirroring and authentication.
            guard bytes[8...10].allSatisfy({ $0 == 0 }), bytes[12] & 0xC0 == 0, bytes[15] == 255 else { failure = "存在锁定位、镜像或访问保护，未写入。"; return false }
            return plan(target)
        }
        if header.isEmpty {
            guard card.sak == 0, card.uid.count == 7, card.uid.first == 4, card.atqa == [0,0x44],
                  Array(bytes[0...2]) + Array(bytes[4...7]) == card.uid,
                  bytes[12] == 0xE1, bytes[13] == 0x10, [0x12,0x3E,0x6D].contains(bytes[14]),
                  [0,15].contains(bytes[15]), original == nil || original?.header == bytes else {
                failure = "标签已更换或容量、访问条件不兼容。"; return false
            }
            header = bytes; capacity = Int(bytes[14]) * 8
        } else {
            // Last 16-byte read may overlap the previous one. Never cross the declared area.
            area += bytes.suffix(min(16, capacity - area.count))
        }
        if area.count < capacity {
            command = [1,0x30,UInt8(4 + min(area.count,capacity - 16)/4)]; return true
        }
        let current = TagSnapshot(card: card, header: header, area: area)
        guard let target = replacement else { result = current; return false }
        if verifying {
            if area == target { result = current } else { failure = "回读内容不一致。" }
            return false
        }
        guard current == original, current.writable, target.count == capacity else {
            failure = "目标或内容已改变，未写入。请重新读取。"; return false
        }
        if area == target { result = current; return false }
        // NTAG21x GET_VERSION via InCommunicateThru before the model-specific lock page.
        command = [0x60]; checkingVersion = true; return true
    }
    private(set) var checkingVersion = false
    private var checkingLocks = false
    private mutating func plan(_ target: [UInt8]) -> Bool {
        // Expose an empty NDEF until the payload is in place. Commit the length last.
        writes.append((4,[3,0,254,0]))
        for i in stride(from: 4, to: capacity, by: 4) where area[i..<i+4] != target[i..<i+4] {
            writes.append((4+i/4, Array(target[i..<i+4])))
        }
        writes.append((4,Array(target.prefix(4))))
        return nextWrite()
    }
    private mutating func nextWrite() -> Bool {
        let (page, value) = writes[0]
        changed = true; command = [1,0xA2,UInt8(page)] + value; return true
    }
}
