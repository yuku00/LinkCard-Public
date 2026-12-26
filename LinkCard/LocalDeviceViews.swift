// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import UniformTypeIdentifiers


private struct TagEditor: View {
    @ObservedObject var ble: PCRBluetooth
    @ObservedObject var library: LocalCardLibrary
    let snapshot: TagSnapshot
    @State private var draft = ""
    @State private var kind = 0
    @State private var phone = ""
    @State private var address = ""
    @State private var site = ""
    @State private var person = ""
    private var record: TagRecord {
        if kind == 1 { return .url(site) }
        if kind == 2 { return .contact(name: person, phone: phone, email: address) }
        return .text(draft)
    }
    private var summary: String? {
        switch snapshot.record {
        case .text(let value)?: return value
        case .url(let value)?: return value
        case .contact(let name,let phone,let email)?: return [name,phone,email].filter { !$0.isEmpty }.joined(separator:"\n")
        case nil: return nil
        }
    }
    private var model: String { [144:"NTAG213",496:"NTAG215",872:"NTAG216"][snapshot.area.count] ?? "Type 2" }
    @ViewBuilder private var inputs: some View {
        Picker("记录格式", selection:$kind) {
            Text("文本").tag(0); Text("网址").tag(1); Text("名片").tag(2)
        }.pickerStyle(.segmented)
        if kind == 1 {
            TextField("https://example.com",text:$site).keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never).textFieldStyle(.roundedBorder)
        } else if kind == 2 {
            Group {
                TextField("姓名",text:$person)
                TextField("电话（可选）",text:$phone).keyboardType(.phonePad)
                TextField("邮箱（可选）",text:$address).keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
            }.textFieldStyle(.roundedBorder)
        }
    }
    @State private var name = ""
    @State private var feedback = ""
    @State private var confirm = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(model) 容量候选 · \(snapshot.area.count) 字节").font(.headline)
            if let value = summary {
                Text(value).textSelection(.enabled).lineLimit(8)
            } else if snapshot.writable { Text("空白标签") }
            else { Text("只读或包含其他记录。可保存用户区原始数据。") }
            TextField("卡包文件名", text: $name).textFieldStyle(.roundedBorder)
            HStack {
                Button("保存用户区") { save(Data(snapshot.area), ext: "bin") }
                if let text = summary, !text.isEmpty {
                    Button("保存文本") { save(Data(text.utf8), ext: "txt") }
                }
            }.buttonStyle(.bordered)
            if snapshot.writable {
                inputs
                if kind == 0 {
                TextField("写入新的 NDEF 文本", text: $draft, axis: .vertical)
                    .lineLimit(2...6).textFieldStyle(.roundedBorder)
                Menu("从卡包选取文本") {
                    ForEach(library.cards.filter { $0.fileExtension == "txt" }) { file in
                        Button(file.name) {
                            guard file.size <= snapshot.area.count,
                                  let bytes = try? library.verifiedData(file),
                                  let text = String(data: bytes, encoding: .utf8), snapshot.encoded(text) != nil else {
                                draft = ""; feedback = "文件过长、损坏或不是 UTF-8 文本。"; return
                            }
                            draft = text; feedback = ""
                        }
                    }
                }.disabled(!library.cards.contains { $0.fileExtension == "txt" })
                }
                if let tlv = record.tlv {
                    Text("含记录头 \(tlv.count) / \(snapshot.area.count) 字节").font(.caption)
                    if tlv.count > snapshot.area.count { Text("内容超出可用容量").foregroundStyle(.red) }
                } else { Text("请填写有效内容。网址限 HTTP 或 HTTPS，名片需姓名。过长的记录无法写入。").font(.caption) }
                Button("写入并回读校验") { confirm = true }
                    .buttonStyle(.borderedProminent).disabled(ble.busy || snapshot.encoded(record: record) == nil)
                    .confirmationDialog("覆盖当前标签的用户区？", isPresented: $confirm, titleVisibility: .visible) {
                        Button("确认覆盖", role: .destructive) { ble.writeRecord(record, to: snapshot) }
                        Button("取消", role: .cancel) {}
                    } message: { Text("仅用于自己的 NTAG213、215 或 216。旧内容会被覆盖，中断可能造成数据丢失。请先保存，保持单张标签静止。") }
            }
            if !feedback.isEmpty { Text(feedback).font(.footnote) }
        }.onAppear { switch snapshot.record {
            case .text(let value)?: draft = value
            case .url(let value)?: kind = 1; site = value
            case .contact(let n, let p, let e)?: kind = 2; person = n; phone = p; address = e
            case nil: break
            }
            name = "标签-" + String(Int(Date().timeIntervalSince1970)) }
        .bleModalActivity("device.write", active: confirm)
    }
    private func save(_ data: Data, ext: String) {
        do { try library.storeCopy(data, name: name, ext: ext); feedback = "已存入卡包 · \(name).\(ext)" }
        catch { feedback = error.localizedDescription }
    }
}

struct PCRDeviceView: View {
    @ObservedObject var ble: PCRBluetooth
    @ObservedObject var library: LocalCardLibrary
    @State private var showLab = false
    @State private var confirmVersion = false
    @State private var showOthers = false
    @State private var copied = false
    @State private var blePreferences = false
    @State private var revealUID = false
    @State private var copiedUID = false
    private var candidates: [PCRBluetooth.Device] { ble.devices.filter { ble.isCandidate($0) } }
    private var others: [PCRBluetooth.Device] { ble.devices.filter { !ble.isCandidate($0) } }
    private var identifyBusyReason: String? {
        guard ble.busy && !ble.identifying else { return nil }
        return ble.readingDeviceInformation ? "正在读取设备信息，完成后可识别卡片。" : "设备正在处理另一项请求，完成或超时后可识别卡片。"
    }
    private var disabledReason: String? {
        if ble.identifying { return "正在识别卡片；请等待完成或取消本次识别。" }
        if ble.busy { return ble.readingDeviceInformation ? "正在读取设备信息…" : "正在等待版本响应，请等待完成；超时将自动断开。" }
        if !ble.connected { return "请先扫描并点选你自己的设备连接。" }
        if !ble.ready { return "等待服务发现与通知订阅；若仍未就绪，请展开高级诊断核对服务与特征。" }
        if !ble.canQuery { return "当前广播名不在已验证文本型号名单中。请复制名称与服务信息核对实物型号；仅有 FF00/FF01/FF02 不能证明协议，不发送版本命令。" }
        return nil
    }
    var body: some View {
        MistPage("设备", subtitle: "前台保持连接，按需读取。") {
            connectionCard
            if !ble.active {
                MistPanel(id: "device.list") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("优先候选").font(.headline)
                            Spacer()
                            Text("\(candidates.count) 台").font(.subheadline.monospacedDigit())
                        }
                        Text("选择自有设备；已信任设备可自动连接。")
                            .font(.footnote).foregroundStyle(MistStyle.secondary)
                        if candidates.isEmpty {
                            Label(ble.scanning ? "正在寻找候选设备…" : "还没有匹配的候选设备", systemImage: "dot.radiowaves.left.and.right")
                                .font(.subheadline).padding(.vertical, 8)
                        }
                        ForEach(candidates) { device in deviceRow(device) }
                        DisclosureGroup(isExpanded: $showOthers) {
                            VStack(alignment: .leading, spacing: 14) {
                                Text("有些真机不广播服务或名称，可在这里手动查找。请靠近实物核对，不凭信号强弱判断型号。")
                                    .font(.footnote).foregroundStyle(MistStyle.secondary)
                                if others.isEmpty { Text("暂无其他设备").font(.subheadline) }
                                ForEach(others) { device in deviceRow(device) }
                            }.padding(.top, 12)
                        } label: { Text("显示其他设备（\(others.count)）") }
                    }
                }
            }
            identificationCard
            MistPanel(id: "device.version") {
                VStack(alignment: .leading, spacing: 14) {
                    Label("设备信息与版本", systemImage: "info.circle").font(.headline)
                    standardDeviceInformation
                    if PCRRoute.allowsText(ble.selected?.name ?? "") {
                    Divider()
                    Text("文本协议版本查询").font(.subheadline.weight(.semibold))
                    Text(ble.result).font(.subheadline).textSelection(.enabled)
                    Button { confirmVersion = true } label: {
                        Label("读取一次版本", systemImage: "arrow.down.circle")
                            .frame(minHeight: 44)
                    }.buttonStyle(MistActionStyle()).tint(MistStyle.link).disabled(disabledReason != nil)
                    if let reason = disabledReason {
                        Label(reason, systemImage: "lock.shield").font(.footnote).foregroundStyle(MistStyle.secondary)
                    } else {
                        Text("读取成功后保持连接；超时会停止并断开。")
                            .font(.footnote).foregroundStyle(MistStyle.secondary)
                    }
                    }
                }
            }
            MistPanel(id: "device.diagnostics") {
                DisclosureGroup("高级 · 协议与服务") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(ble.modelExplanation)
                        Text("NFCPRO 的 180A 软件版本由蓝牙设备自报，不是 PN532 芯片版本；不适用 PCRPANDA? 文本查询。")
                        if let device = ble.selected {
                            Text("名称：" + device.label).textSelection(.enabled)
                            Text("广播线索：" + device.candidateReason)
                            if ble.writeLimit > 0 { Text("单次写入上限：\(ble.writeLimit) 字节") }
                            Button { copyDiagnostics(device) } label: {
                                Label(copied ? "已复制名称与服务" : "复制名称与服务属性", systemImage: "doc.on.doc")
                            }.frame(minHeight: 44)
                        }
                        if ble.services.isEmpty { Text("连接后显示服务；不自动读取特征值，不读取序列号。") }
                        ForEach(Array(ble.services.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced()).textSelection(.enabled)
                        }
                        Text("复制内容仅含设备名称、服务 UUID 与特征属性；不含完整 identifier、序列号值或设备响应。")
                        Text("FF00 通道与 PCR 名称都不是认证。仅精确匹配的 NFCPRO 可由你点击启用基础寻卡；未知型号不试探、不写卡、不刷固件。仅 DFU 时停止。")
                    }.font(.footnote).foregroundStyle(MistStyle.secondary).padding(.top, 14)
                }
            }
        }
        .buttonStyle(MistActionStyle())
        .confirmationDialog("确认自有设备与型号", isPresented: $confirmVersion, titleVisibility: .visible) {
            Button("已取下卡片，读取一次版本") { ble.readVersion() }
            Button("取消", role: .cancel) { }
        } message: {
            Text("请确认实物与显示的文本协议型号相符。名称可能被伪装；这不是认证。将只发 PCRPANDA?，不发空命令、不切换模式、不寻卡。")
        }
        .sheet(isPresented: $blePreferences) { BLEPreferencesView(ble: ble) }
        .bleModalActivity("device.settings", active: blePreferences)
        .bleModalActivity("device.version", active: confirmVersion)
        .sheet(isPresented: $showLab, onDismiss: { ble.stopPolls() }) { ReaderLab(ble: ble, library: library) }
        .bleModalActivity("device.lab", active: showLab)
        .onAppear { ble.enterDeviceFlow() }
        .onChange(of: ble.selected?.id) { _ in copied = false }
    }
    private var identificationCard: some View {
        MistPanel(id: "device.identification") {
            VStack(alignment: .leading, spacing: 12) {
                Label("基础寻卡", systemImage: "wave.3.right").font(.headline)
                Text("连接配置：" + ble.selectedProfileName).font(.caption).foregroundStyle(MistStyle.secondary)
                Text(ble.channelSummary).font(.caption.monospaced())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("device.channel.actual")
                if !ble.identifying, let reason = ble.identifyUnavailableReason {
                    Text(reason).font(.footnote).foregroundStyle(MistStyle.secondary)
                        .accessibilityIdentifier("device.channel.admission")
                }
                Text("“识别卡片”只识别 ISO 14443A。不读取保护扇区、不改 UID、不写卡、不破解或恢复密钥；不开云 API、不升级固件。")
                    .font(.footnote).foregroundStyle(MistStyle.secondary)
                Button {
                    revealUID = false
                    copiedUID = false
                    // Direct production action: no dialog, async dispatch or UI-only success state.
                    ble.identifyCard()
                } label: {
                    Label(ble.identifying ? "正在识别…" : "识别卡片", systemImage: "viewfinder")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }.disabled(ble.busy).accessibilityIdentifier("device.identify")
                HStack(alignment: .top, spacing: 8) {
                    if ble.identifying { ProgressView().accessibilityHidden(true) }
                    Text(ble.identifyMessage).font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.updatesFrequently)
                        .accessibilityIdentifier("device.identify.status")
                }
                if let reason = identifyBusyReason {
                    Text(reason).font(.footnote).foregroundStyle(MistStyle.secondary)
                        .accessibilityIdentifier("device.identify.disabledReason")
                }
                if ble.identifying {
                    Button("取消本次识别", role: .cancel) { ble.cancelIdentification() }
                        .frame(minHeight: 44).accessibilityIdentifier("device.identify.cancel")
                }
                if let card = ble.identifiedCard {
                    Text("UID · " + (revealUID ? card.uidHex : card.maskedUID)).font(.subheadline.monospaced())
                    HStack {
                        Button(revealUID ? "遮蔽 UID" : "显示 UID") { revealUID.toggle() }
                        Button(copiedUID ? "已复制 UID" : "复制 UID") {
                            UIPasteboard.general.setItems([["public.utf8-plain-text": card.uidHex]],
                                options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)])
                            copiedUID = true
                        }
                    }.frame(minHeight: 44)
                    Text("ATQA 0x" + card.atqaHex + " · SAK 0x" + card.sakHex).font(.subheadline.monospaced())
                    Text(card.candidate).font(.subheadline)
                    Text("类型仅为候选，不能据 SAK 判断可克隆或可写 UID。UID 仅本地显示，复制由你主动触发。")
                        .font(.footnote).foregroundStyle(MistStyle.secondary)
                }
                Button { showLab = true; revealUID = false; copiedUID = false } label: {
                    Label("连续寻卡、卡位与记录", systemImage: "waveform.path.ecg").frame(minHeight: 44)
                }.disabled(ble.busy).accessibilityIdentifier("device.lab")
                Text("当前记录位置 · " + ble.position.rawValue).font(.caption)
                tagControls

            }
        }
    }
    @ViewBuilder private var tagControls: some View {
                Text("NTAG213 / 215 / 216 · 仅在确认后覆盖单条记录。异常中断请重新读取。")
                Button("读取 NDEF 标签") { revealUID = false; copiedUID = false; ble.readTag() }.buttonStyle(.bordered).disabled(!ble.canIdentify).frame(minHeight: 44).accessibilityIdentifier("tag.read")
                if let image = ble.tagSnapshot {
                    if library.locked { Button("解锁卡包以保存或编辑") { library.authenticate() } }
                    else { TagEditor(ble: ble, library: library, snapshot: image) }
                }
                Text("读写期间请保持前台。")
                    .font(.caption).foregroundStyle(MistStyle.secondary)
    }
    private var standardDeviceInformation: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { ble.readDeviceInformation() } label: {
                Label(ble.readingDeviceInformation ? "正在读取…" : (ble.deviceInformation.isEmpty ? "读取设备信息" : "刷新设备信息"), systemImage: "arrow.clockwise")
                    .frame(minHeight: 44)
            }.buttonStyle(MistActionStyle()).tint(MistStyle.link)
                .disabled(!ble.canReadDeviceInformation || ble.busy)
                .accessibilityIdentifier("device.read")
            if !ble.deviceInformation.isEmpty {
                ForEach(PCRDeviceInformation.fields, id: \.uuid) { field in
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(field.label).foregroundStyle(MistStyle.secondary)
                            Spacer(minLength: 12)
                            Text(ble.deviceInformation[field.uuid] ?? "尚未读取")
                                .font(field.uuid == "2A28" ? .headline : .subheadline)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(field.label).foregroundStyle(MistStyle.secondary)
                            Text(ble.deviceInformation[field.uuid] ?? "尚未读取")
                        }
                    }.font(.subheadline).textSelection(.enabled)
                }
                Text("蓝牙设备自报 · 非 PN532 芯片版本")
                    .font(.caption).foregroundStyle(MistStyle.secondary)
            } else if !ble.connected {
                Text("连接后可读取型号、硬件、软件与厂商。")
                    .font(.footnote).foregroundStyle(MistStyle.secondary)
            } else if !ble.canReadDeviceInformation && !ble.busy {
                Text(ble.ready ? "设备未提供可读标准信息。" : "正在发现设备服务…")
                    .font(.footnote).foregroundStyle(MistStyle.secondary)
            }
        }
    }
    private var connectionCard: some View {
        MistPanel(id: "device.connection") {
            VStack(alignment: .leading, spacing: 12) {
                Label(ble.connected ? "蓝牙已连接" : (ble.active ? "正在连接" : "蓝牙未连接"), systemImage: ble.connected ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
                    .font(.headline).foregroundStyle(MistStyle.ink)
                if let device = ble.selected {
                    Text(device.label).font(.headline).textSelection(.enabled)
                        .accessibilityLabel("当前选择的设备名称：" + device.label)
                    Text("\(device.maskedID) · \(rssi(device))").font(.caption.monospacedDigit()).foregroundStyle(MistStyle.secondary)
                } else {
                    Text("连接你的 PCR 设备").font(.subheadline)
                }
                Text(ble.status).font(.subheadline).accessibilityAddTraits(.updatesFrequently)
                if let reason = ble.lastDisconnectReason, !ble.connected {
                    Label("上次断开：" + reason.rawValue, systemImage: "info.circle")
                        .font(.caption).foregroundStyle(MistStyle.secondary)
                }
                if ble.scanning || (ble.active && !ble.connected) { ProgressView() }
                if ble.active {
                    Button("取消并断开", role: .destructive) { ble.disconnect() }.frame(minHeight: 46)
                } else if ble.scanning {
                    Button("停止本次扫描") { ble.cancelConnectionPrompt() }.frame(minHeight: 46)
                } else {
                    Button { ble.scan() } label: {
                        Label("扫描附近设备", systemImage: "dot.radiowaves.left.and.right")
                            .frame(minHeight: 44)
                    }.buttonStyle(MistActionStyle()).tint(MistStyle.link)
                }
                Button("设备设置") { blePreferences = true }.frame(minHeight: 44)
                    .accessibilityIdentifier("device.settings")
                Text("前台跨页面保持连接，退到后台会停止。")
                    .font(.footnote).foregroundStyle(MistStyle.secondary)
            }
        }
    }
    private func rssi(_ device: PCRBluetooth.Device) -> String {
        device.rssi == 127 ? "信号不可用" : "RSSI \(device.rssi) dBm"
    }
    private func deviceRow(_ device: PCRBluetooth.Device) -> some View {
        Button { ble.requestConnection(device) } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "wave.3.right").font(.title3).padding(.top, 3)
                VStack(alignment: .leading, spacing: 5) {
                    Text(device.label).font(.headline).foregroundStyle(MistStyle.ink)
                    Text("\(device.maskedID) · \(rssi(device))").font(.caption.monospacedDigit())
                    Text(device.candidateReason + (device.isCandidate ? " · 候选，非认证" : " · 手动确认"))
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                }.foregroundStyle(MistStyle.secondary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).padding(.top, 5)
            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).padding(.vertical, 4).contentShape(Rectangle())
        }.buttonStyle(MistActionStyle()).accessibilityHint("连接并发现服务，不发送业务命令")
    }
    private func copyDiagnostics(_ device: PCRBluetooth.Device) {
        UIPasteboard.general.string = (["名称：" + device.label] + ble.services).joined(separator: "\n")
        copied = true
    }
}

private struct ExportedCard: Identifiable { let id = UUID(); let urls: [URL] }
struct LocalCardLibraryView: View {
    @ObservedObject var library: LocalCardLibrary
    @State private var importing = false
    @State private var renameCard: LocalCard?
    @State private var newName = ""
    @State private var deleteCard: LocalCard?
    @State private var shareCard: LocalCard?
    @State private var exported: ExportedCard?

    @State private var details: LocalCard?
    @State private var filter = ""
    @State private var group: String?
    @State private var favorites = false
    @State private var selecting = false
    @State private var chosen = Set<UUID>()
    @State private var vault = false
    @State private var restoring = false
    @State private var confirmBackup = false
    @State private var confirmBatch = false
    @State private var temporary = [URL]()
    private var shown: [LocalCard] { library.filtered(filter, category: group, favorites: favorites) }
    private var extraModal: Bool { vault || details != nil || restoring || confirmBackup || confirmBatch }
    private func shareFiles(whole: Bool) {
        var urls = [URL]()
        do {
            if whole { urls = [try library.backup(library.cards)] }
            else {
                let selected = library.cards.filter { chosen.contains($0.id) }
                guard !selected.isEmpty else { return }
                var used = Set<String>()
                for card in selected {
                    var url = try library.export(card); urls.append(url)
                    if !used.insert(url.lastPathComponent.lowercased()).inserted {
                        let unique = url.deletingLastPathComponent().appendingPathComponent(card.id.uuidString + "." + card.fileExtension)
                        try FileManager.default.moveItem(at: url, to: unique); url = unique; urls[urls.count-1] = url
                    }
                }
            }
            temporary = urls; exported = ExportedCard(urls: urls)
        } catch { for url in urls { LocalCardLibrary.removeExport(url) }; library.message = error.localizedDescription }
    }
    private var filters: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("搜索名称、分类、标签或备注", text: $filter).textFieldStyle(.roundedBorder)
            HStack {
                Menu {
                    Button("全部分类") { group = nil }
                    Button("未分类") { group = "" }
                    ForEach(Set(library.cards.compactMap(\.category)).filter { !$0.isEmpty }.sorted(), id: \.self) { value in
                        Button(value) { group = value }
                    }
                } label: { Label(group == "" ? "未分类" : (group ?? "全部分类"), systemImage: "folder").lineLimit(1) }
                Button { favorites.toggle() } label: { Image(systemName: favorites ? "star.fill" : "star") }
                    .accessibilityLabel(favorites ? "显示全部" : "仅看收藏")
                Spacer()
                Button(selecting ? "完成" : "多选") { selecting.toggle(); chosen.removeAll() }
            }.buttonStyle(.bordered)
            if selecting {
                HStack {
                    Button("全选当前") { chosen.formUnion(shown.map(\.id)) }
                    Button("清空") { chosen.removeAll() }
                    Button("导出 \(chosen.count) 份") { confirmBatch = true }.disabled(chosen.isEmpty)
                }.buttonStyle(.bordered)
            }
            if shown.isEmpty { Text("没有符合条件的卡片").font(.footnote) }
        }
    }
    private var security: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button(library.protection ? "关闭卡包锁" : "开启卡包锁") { library.authenticate(enable: !library.protection) }
                if library.protection { Button("立即锁定") { library.lock() } }
            }.buttonStyle(.bordered)
            Button("已知密钥管理") { vault = true }.buttonStyle(.bordered)
            if let notice = library.authNotice { Text(notice).font(.footnote) }
            Text("开启后退到后台会锁定卡包，未保存的编辑会关闭。使用 Face ID、Touch ID 或设备密码解锁。")
            HStack {
                Button("整库备份") { confirmBackup = true }.disabled(library.cards.isEmpty)
                Button("恢复备份") { restoring = true }
            }.buttonStyle(.bordered)
            Text("卡包不参与系统备份。卸载前请保存 JSON 到安全位置。恢复只添加新记录，重复项保留本地版本。")
        }.font(.footnote)
        .fileImporter(isPresented: $restoring, allowedContentTypes: [.json]) { result in
            do {
                let count = try library.restore(result.get())
                group = nil; filter = ""; favorites = false
                library.message = "已恢复 \(count) 份，未覆盖本地记录。"
            } catch { library.message = error.localizedDescription }
        }
        .confirmationDialog("备份含所有原始文件和备注，未加密，请仅存到可信位置。", isPresented: $confirmBackup, titleVisibility: .visible) {
            Button("创建并分享备份") { shareFiles(whole: true) }
        }
    }
    @ViewBuilder private func face(_ card: LocalCard) -> some View {
        if selecting {
            Button {
                if !chosen.insert(card.id).inserted { chosen.remove(card.id) }
            } label: {
                HStack { Image(systemName: chosen.contains(card.id) ? "checkmark.circle.fill" : "circle"); LibraryFace(card: card) }
            }.buttonStyle(.plain)
        } else {
            Button { details = card } label: { LibraryFace(card: card) }.buttonStyle(.plain)
        }
        if let tags = card.tags, !tags.isEmpty { Text(tags).font(.caption).foregroundStyle(MistStyle.link) }
        if let note = card.note, !note.isEmpty { Text(note).font(.footnote).lineLimit(3) }
    }

    @State private var inspection: CardInspection?
    private func inspect(_ card: LocalCard, compare: Bool) {
        do { inspection = CardInspection(card: card, data: try library.verifiedData(card), compare: compare) }
        catch { library.message = "读取失败或文件完整性检查未通过。" }
    }
    private var libraryPage: some View {
        MistPage("卡包", subtitle: "你的文件，安静留在本机。") {
            MistPanel(id: "library.import") {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Label("本地文件", systemImage: "tray.full").font(.headline)
                        Spacer()
                        Text("\(library.cards.count) 份").font(.subheadline.monospacedDigit())
                    }
                    Text("点卡面整理分类、标签和备注。多选可一次分享多份原始文件。")
                        .font(.subheadline).foregroundStyle(MistStyle.secondary)
                    Button { importing = true } label: {
                        Label("从文件导入", systemImage: "square.and.arrow.down")
                            .frame(minHeight: 44)
                    }.buttonStyle(MistActionStyle()).tint(MistStyle.link)
                    Text("bin / dump / txt · 每份不超过 2 MiB · 原样保存")
                        .font(.caption).foregroundStyle(MistStyle.secondary)
                    if !library.cards.isEmpty { filters }
                }
            }
            MistPanel(id: "library.protection") { DisclosureGroup("卡包锁与备份") { security.padding(.top, 8) } }
            if library.cards.isEmpty {
                MistPanel(id: "library.empty") {
                    VStack(alignment: .leading, spacing: 12) {
                        Image(systemName: "doc.badge.plus").font(.largeTitle).foregroundStyle(MistStyle.accent)
                        Text("从第一份备份开始").font(.title3.bold())
                        Text("点击上方导入，在「文件」中选择已有备份。未知格式会如实标注，不填零、不推断缺失块。")
                            .font(.subheadline).foregroundStyle(MistStyle.secondary)
                    }.padding(.vertical, 6)
                }
            }

            ForEach(shown) { card in
                MistPanel(id: MistCardTarget.library(card.id)) {
                    VStack(alignment: .leading, spacing: 14) {
                        face(card)
                        Text("\(card.fileExtension.uppercased()) · \(card.size) 字节")
                            .font(.subheadline.monospacedDigit()).foregroundStyle(MistStyle.secondary)
                        Text(card.format).font(.subheadline).foregroundStyle(MistStyle.secondary)
                        HStack(spacing: 16) {
                            Button("查看与编辑") { inspect(card, compare: false) }
                            Button("比较差异") { inspect(card, compare: true) }.disabled(library.cards.count < 2)
                        }.buttonStyle(MistActionStyle()).frame(minHeight: 44)
                        DisclosureGroup("文件详情与 SHA-256") {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("导入于 " + card.imported.formatted(date: .abbreviated, time: .shortened))
                                Text(card.sha256).font(.caption.monospaced()).textSelection(.enabled)
                            }.font(.footnote).padding(.top, 8)
                        }
                        if !selecting { ViewThatFits(in: .horizontal) {
                            HStack(spacing: 18) { cardActions(card) }
                            VStack(alignment: .leading, spacing: 8) { cardActions(card) }
                        }.buttonStyle(MistActionStyle()) }
                    }
                }
            }

        }
    }
    var body: some View {
        libraryPage
            .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .plainText], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    var added = 0
                    for url in urls {
                        let before = library.cards.count; library.importFile(url)
                        if library.cards.count > before { added += 1 }
                    }
                    if added > 0 { group = nil; filter = ""; favorites = false }
                    if urls.count > 1 { library.message = "已导入 \(added) 份，失败 \(urls.count-added) 份。" }
                case .failure: library.message = "导入未完成；没有修改文件。"
                }
            }
            .alert("重命名", isPresented: Binding(get: { renameCard != nil }, set: { if !$0 { renameCard = nil } })) {
                TextField("文件显示名称", text: $newName)
                Button("保存") { if let card = renameCard { library.rename(card, to: newName) }; renameCard = nil }
                Button("取消", role: .cancel) { renameCard = nil }
            } message: { Text("只修改卡包中的名称，不改文件内容与哈希。") }
            .confirmationDialog("删除这份本地文件？", isPresented: Binding(get: { deleteCard != nil }, set: { if !$0 { deleteCard = nil } }), titleVisibility: .visible) {
                Button("删除", role: .destructive) { if let card = deleteCard { library.delete(card) }; deleteCard = nil }
                Button("取消", role: .cancel) { deleteCard = nil }
            } message: { Text("删除不可撤销；不会删除最初从「文件」导入的原件。") }
            .confirmationDialog("导出可能包含敏感卡片内容", isPresented: Binding(get: { shareCard != nil }, set: { if !$0 { shareCard = nil } }), titleVisibility: .visible) {
                Button("确认并打开系统分享") {
                    if let card = shareCard {
                        do { let url = try library.export(card); temporary = [url]; exported = ExportedCard(urls: [url]) }
                        catch { library.message = "导出失败或文件完整性检查未通过。" }
                    }
                    shareCard = nil
                }
                Button("取消", role: .cancel) { shareCard = nil }
            } message: { Text("接收应用可能上传或保留文件；请只分享给可信位置。导出的是原始内容，不做脱敏。") }
            .alert("卡包提示", isPresented: Binding(get: { library.message != nil }, set: { if !$0 { library.message = nil } })) {
                Button("好") { library.message = nil }
            } message: { Text(library.message ?? "") }
            .sheet(item: $exported, onDismiss: { for url in temporary { LocalCardLibrary.removeExport(url) }; temporary = [] }) { item in
                CardShareSheet(urls: item.urls)
            }
            .sheet(item: $inspection) { item in
                NavigationStack {
                    Group {
                        if item.compare { CardComparison(library: library, item: item) }
                        else { CardEditor(library: library, item: item) }
                    }
                    .navigationTitle(item.compare ? "逐字节比较" : "原始内容")
                    .navigationBarTitleDisplayMode(.inline)
                    .privacySensitive()
                }
            }
            .sheet(isPresented: $vault) { KnownKeyVaultView() }
            .sheet(item: $details) { card in CardDetailsEditor(library: library, card: card) }
            .confirmationDialog("所选文件将按原始内容导出，请仅分享至可信位置。", isPresented: $confirmBatch, titleVisibility: .visible) {
                Button("确认批量导出") { shareFiles(whole: false) }
            }
            .bleModalActivity("library.modal", active: extraModal || importing || renameCard != nil || deleteCard != nil || shareCard != nil || exported != nil || library.message != nil || inspection != nil)
    }
    @ViewBuilder private func cardActions(_ card: LocalCard) -> some View {
        Button("改名") { newName = card.name; renameCard = card }.frame(minHeight: 44)
        Button("导出") { shareCard = card }.frame(minHeight: 44)
        Button("删除", role: .destructive) { deleteCard = card }.frame(minHeight: 44)
    }

}

private struct CardShareSheet: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) { }
}

private struct CardInspection: Identifiable {
    let card: LocalCard
    let data: Data
    let compare: Bool
    var id: UUID { card.id }
}

private struct CardNavigator: View {
    let index: Int
    let count: Int
    let unit: String
    let go: (Int) -> Void
    @State private var jump = ""
    @FocusState private var focused: Bool
    var body: some View {
        HStack {
            Button("上一" + unit) { go(index - 1) }.disabled(index == 0)
            Spacer()
            Text("\(index + 1) / \(count)").monospacedDigit()
            Spacer()
            Button("下一" + unit) { go(index + 1) }.disabled(index + 1 >= count)
        }.buttonStyle(.borderless)
        if count > 2 {
            HStack {
                TextField("输入序号 1–\(count)", text: $jump).keyboardType(.numberPad).focused($focused)
                Button("跳转") {
                    if let n = Int(jump), (1...count).contains(n) {
                        focused = false
                        jump = ""
                        go(n - 1)
                    }
                }.disabled(!(1...count).contains(Int(jump) ?? 0))
            }.buttonStyle(.borderless)
        }
    }
}

private struct CardEditor: View {
    let library: LocalCardLibrary
    let item: CardInspection
    @Environment(\.dismiss) private var dismiss
    @State private var data: Data
    @State private var name: String
    @State private var utf8: Bool
    @State private var page = 0
    @State private var draft = ""
    @State private var editing = false
    @State private var changed = false
    @State private var discard = false
    @State private var issue: String?

    init(library: LocalCardLibrary, item: CardInspection) {
        self.library = library
        self.item = item
        _data = State(initialValue: item.data)
        _name = State(initialValue: String(item.card.name.prefix(75)) + " 副本")
        _utf8 = State(initialValue: item.card.fileExtension == "txt" && String(data: item.data, encoding: .utf8) != nil)
    }
    private var pageCount: Int { (data.count - 1) / CardBytes.pageSize + 1 }
    private var range: Range<Int> { CardBytes.pageRange(data, page: page, utf8: utf8) }
    private var content: String {
        utf8 ? String(decoding: data[range], as: UTF8.self) : CardBytes.hex(data[range])
    }
    var body: some View {
        Form {
            Section {
                Text(item.card.name + "." + item.card.fileExtension).font(.headline)
                Text("\(data.count) 字节 · 偏移 \(range.lowerBound)–\(range.upperBound - 1)").font(.footnote)
                if item.card.fileExtension == "txt" && !editing {
                    Button(utf8 ? "查看十六进制" : "查看 UTF-8 文本") {
                        if !utf8 && String(data: data, encoding: .utf8) == nil {
                            issue = "不是有效 UTF-8，请使用十六进制查看与编辑。"
                        } else { utf8.toggle() }
                    }
                }
                CardNavigator(index: page, count: pageCount, unit: "页") { page = $0 }.disabled(editing)
            }
            if !editing { CardStructureView(data: data, card: item.card) }
            Section(utf8 ? "UTF-8 文本" : "十六进制 · 每两位表示一个字节") {
                if editing {
                    TextEditor(text: $draft).font(.body.monospaced()).frame(minHeight: 240)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .keyboardType(utf8 ? .default : .asciiCapable)
                    Button("应用本页修改，继续编辑其他页") { apply() }
                    Button("撤销本页输入", role: .cancel) { editing = false; draft = "" }
                } else {
                    Text(verbatim: content).font(.body.monospaced()).textSelection(.enabled)
                    Button("编辑本页") { draft = content; editing = true }
                }
            }
            Section {
                TextField("副本名称", text: $name)
                Button("另存副本") { save() }
            } footer: {
                Text("修改暂存在本页和已应用的草稿中。保存时保留原扩展名，不覆盖原文件。")
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .interactiveDismissDisabled(changed || editing)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { if changed || editing { discard = true } else { dismiss() } }
            }
        }
        .confirmationDialog("放弃未保存的修改？", isPresented: $discard, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) { }
        }
        .alert("无法完成操作", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
            Button("好") { issue = nil }
        } message: { Text(issue ?? "") }
    }

    private func edited() throws -> Data {
        guard editing else { return data }
        return try CardBytes.replacing(data, range: range, with: draft, utf8: utf8)
    }
    private func apply() {
        do {
            data = try edited()
            page = min(page, pageCount - 1)
            editing = false
            draft = ""
            changed = true
        } catch { issue = error.localizedDescription }
    }
    private func save() {
        do {
            try library.storeCopy(edited(), name: name, ext: item.card.fileExtension)
            dismiss()
        } catch let error as CardLibraryError { issue = error.localizedDescription }
        catch { issue = CardLibraryError.storage.localizedDescription }
    }
}

private struct CardComparison: View {
    let library: LocalCardLibrary
    let item: CardInspection
    @Environment(\.dismiss) private var dismiss
    @State private var target: LocalCard?
    @State private var other = Data()
    @State private var offsets: [Int]?
    @State private var index = 0
    @State private var failed = false
    var body: some View {
        Form {
            Section("按原始字节偏移比较，偏移从 0 开始") {
                Text("A · " + label(item.card))
                Menu {
                    ForEach(library.cards.filter { $0.id != item.id }) { card in
                        Button(label(card)) {
                            offsets = nil
                            index = 0
                            failed = false
                            target = card
                        }.disabled(card.id == target?.id && !failed)
                    }
                } label: { Text(target.map { "B · " + label($0) } ?? "选择另一份文件") }
            }
            if failed {
                Text("读取失败或文件完整性检查未通过。")
            } else if let offsets {
                if offsets.isEmpty { Text("两份文件逐字节相同。") }
                else { differences(offsets) }
            } else if target != nil { ProgressView("正在比较…") }
        }
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        .task(id: target?.id) {
            guard let target else { return }
            do {
                let a = item.data, b = try library.verifiedData(target)
                let result = await Task.detached(priority: .userInitiated) { CardBytes.differences(a, b) }.value
                guard !Task.isCancelled else { return }
                other = b
                offsets = result
            } catch { self.target = nil; failed = true }
        }
    }
    private func label(_ card: LocalCard) -> String {
        "\(card.name).\(card.fileExtension) · \(card.size) 字节 · \(card.sha256.prefix(8))"
    }
    private func byte(_ data: Data, _ i: Int) -> String {
        i < data.count ? String(format: "%02X", data[i]) : "—"
    }
    @ViewBuilder private func differences(_ positions: [Int]) -> some View {
        let offset = positions[index]
        let low = max(0, offset - 4)
        let high = min(max(item.data.count, other.count), offset + 5)
        Section("共 \(positions.count) 处差异") {
            CardNavigator(index: index, count: positions.count, unit: "处") { index = $0 }
            Text("当前偏移 \(offset) · " + String(format: "0x%06X", offset)).bold()
        }
        Section("十六进制偏移     A → B · — 表示缺失") {
            ForEach(low..<high, id: \.self) { i in
                let a = byte(item.data, i), b = byte(other, i)
                HStack {
                    Text(i == offset ? "▶" : " ")
                    Text(String(format: "%06X", i))
                    Spacer()
                    Text(a + (a == b ? " = " : " → ") + b)
                }.font(.body.monospaced()).foregroundColor(i == offset ? .accentColor : .primary)
            }
        }
    }
}

struct LibraryGate: View {
    @ObservedObject var library: LocalCardLibrary
    var body: some View {
        if library.locked {
            MistPage("卡包", subtitle: "已锁定") {
                MistPanel(id: "library.protection") {
                    VStack(spacing: 12) {
                        Label("本地卡包已锁定", systemImage: "lock.fill").font(.headline)
                        Button("验证身份并打开") { library.authenticate() }.buttonStyle(.borderedProminent)
                        if let notice = library.authNotice { Text(notice).font(.footnote) }
                    }.frame(maxWidth: .infinity)
                }
            }
        } else { LocalCardLibraryView(library: library) }
    }
}

private extension LocalCard {
    var faceColor: Color {
        switch tint {
        case "青": return .teal
        case "绿": return .green
        case "橙": return .orange
        case "紫": return .purple
        case "粉": return .pink
        case "灰": return .gray
        default: return .blue
        }
    }
}
private struct LibraryFace: View {
    let card: LocalCard
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: card.symbol ?? "creditcard.fill").font(.title2)
                .foregroundStyle(card.faceColor).frame(width: 56, height: 42)
                .background(card.faceColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text(card.name).font(.headline).lineLimit(2)
                if let value = card.category, !value.isEmpty { Text(value).font(.caption) }
            }
            Spacer(minLength: 0)
            if card.pinned == true { Image(systemName: "pin.fill").accessibilityLabel("已置顶") }
            if card.favorite == true { Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel("已收藏") }
        }
    }
}
private struct CardDetailsEditor: View {
    let library: LocalCardLibrary
    @State var card: LocalCard
    @State private var issue = false
    @Environment(\.dismiss) private var dismiss
    private func field(_ key: WritableKeyPath<LocalCard,String?>, _ fallback: String = "") -> Binding<String> {
        Binding(get: { card[keyPath: key] ?? fallback }, set: { card[keyPath: key] = $0 })
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LibraryFace(card: card)
                    Picker("图标", selection: field(\.symbol,LocalCard.symbols[0])) {
                        ForEach(LocalCard.symbols,id: \.self) { icon in Image(systemName: icon).tag(icon) }
                    }
                    Picker("颜色", selection: field(\.tint,"蓝")) {
                        ForEach(LocalCard.colors,id: \.self) { value in Text(value).tag(value) }
                    }.pickerStyle(.segmented)
                }
                Section {
                    Toggle("收藏", isOn: Binding(get: { card.favorite == true }, set: { card.favorite = $0 }))
                    Toggle("置顶", isOn: Binding(get: { card.pinned == true }, set: { card.pinned = $0 }))
                    TextField("分类", text: field(\.category))
                    let categories = Set(library.cards.compactMap(\.category)).filter { !$0.isEmpty }.sorted()
                    if !categories.isEmpty {
                        Menu("选择已有分类") { ForEach(categories,id: \.self) { value in Button(value) { card.category = value } } }
                    }
                    TextField("标签，用空格分隔", text: field(\.tags))
                    TextField("备注", text: field(\.note), axis: .vertical).lineLimit(2...6)
                }
            }
            .navigationTitle("整理卡片").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        card.category = card.category?.trimmingCharacters(in: .whitespacesAndNewlines)
                        do { try library.organize(card); dismiss() } catch { issue = true }
                    }
                }
            }
            .alert("无法保存，请检查存储空间和输入长度", isPresented: $issue) { Button("好") {} } message: {
                Text("分类、标签、备注分别最多 120、512、4096 个 UTF-8 字节。")
            }
        }
    }
}

// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import Foundation

struct CardStructureView: View {
    let data: Data
    let card: LocalCard
    @State private var expanded = false
    @State private var rows = [String]()

    var body: some View {
        Section {
            DisclosureGroup("查看文件结构", isExpanded: $expanded) {
                if expanded {
                    VStack(alignment: .leading, spacing: 8) {
                        if rows.isEmpty { ProgressView() }
                        ForEach(rows, id: \.self) { row in
                            Text(verbatim: row).fixedSize(horizontal: false, vertical: true)
                        }
                    }.font(.footnote).task(id: data) {
                        rows = []
                        let input = data, ext = card.fileExtension
                        let result = await Task.detached(priority: .userInitiated) {
                            CardStructure.describe(input, ext: ext)
                        }.value
                        if !Task.isCancelled { rows = result }
                    }
                }
            }
        } footer: {
            Text("只读分析。长度仅提示可能的布局，不能确认卡型或完整性。编号和偏移从 0 起，范围含两端。")
        }
    }
}

enum CardStructure {
    static func describe(_ data: Data, ext: String) -> [String] {
        var rows = ["\(ext.uppercased()) · 原始 \(data.count) 字节"]
        guard !data.isEmpty, data.count <= LocalCardLibrary.limit else { return rows + ["文件为空或超过 2 MiB"] }
        var bytes = data
        if ext.lowercased() != "bin", let text = String(data: data, encoding: .utf8) {
            if let hex = try? CardBytes.parse(text), !hex.isEmpty {
                bytes = hex
                rows.append("十六进制文本候选 · 以下按解码后 \(hex.count) 字节计算")
            } else if ext.lowercased() == "txt" {
                return rows + ["UTF-8 文本 · 未识别完整十六进制字节"]
            }
        } else if ext.lowercased() == "txt" {
            rows.append("无效 UTF-8，按原始字节查看")
        }
        rows += layout(bytes.count)
        rows.append(ndef(Array(bytes)) ?? "未识别支持的 NDEF TLV")
        return rows
    }

    static func layout(_ n: Int) -> [String] {
        switch n {
        case 48, 64, 80, 128, 144, 164, 180, 192, 496, 504, 540, 572, 872, 888, 924:
            return ["页候选 · 每页 4 字节 · 页 0–\(n/4-1) · 偏移 0–\(n-1)"]
        case 320, 1024, 2048, 4096:
            let small = min(n, 2048)
            var lines = ["块候选 · 每块 16 字节 · 块 0–\(n/16-1)",
                         "扇区候选 0–\(small/64-1) · 每区 4 块 · 偏移 0–\(small-1)"]
            if n == 4096 { lines.append("扇区候选 32–39 · 每区 16 块 · 块 128–255 · 偏移 2048–4095") }
            return lines
        default: return ["长度未匹配常见布局"]
        }
    }

    // Accept a user area or a Type 2 image with a bounded capability container.
    static func ndef(_ b: [UInt8]) -> String? {
        var i = 0, end = b.count
        if end >= 16, b[12] == 0xE1, b[13] >> 4 == 1, b[14] > 0, 16 + Int(b[14])*8 <= end {
            i = 16
            end = i + Int(b[14])*8
        }
        while i < end {
            let start = i, tag = b[i]
            i += 1
            if tag == 0 { continue }
            guard [1, 2, 3, 0xFD].contains(tag), i < end else { return nil }
            var length = Int(b[i])
            i += 1
            if length == 255 {
                guard end-i >= 2 else { return nil }
                length = Int(b[i])*256 + Int(b[i+1])
                guard (255...65534).contains(length) else { return nil }
                i += 2
            }
            guard length <= end-i else { return nil }
            if tag == 3 {
                let label = "NDEF TLV 候选 · 偏移 \(start)–\(i+length-1) · 消息 \(length) 字节"
                if length == 0 { return label + "（空）" }
                guard let value = message(b, i, i+length) else { return nil }
                return label + "\n" + value
            }
            guard tag == 0xFD || length == 3 else { return nil }
            i += length
        }
        return nil
    }

    private static func message(_ b: [UInt8], _ start: Int, _ end: Int) -> String? {
        var i = start, count = 0, sample: String?
        while i < end {
            let h = b[i], tnf = h & 7
            guard (h & 128 != 0) == (i == start), h & 32 == 0, tnf <= 5, end-i >= 3 else { return nil }
            let types = Int(b[i+1]), width = h & 16 == 0 ? 4 : 1
            i += 2
            guard width <= end-i else { return nil }
            let size = b[i..<(i+width)].reduce(0) { $0*256 + Int($1) }
            i += width
            var ids = 0
            if h & 8 != 0 {
                guard i < end else { return nil }
                ids = Int(b[i])
                i += 1
            }
            guard types + ids + size <= end-i, (types == 0) == (tnf == 0 || tnf == 5),
                  tnf != 0 || (size == 0 && h & 8 == 0) else { return nil }
            let payload = i + types + ids
            if tnf == 1, types == 1, sample == nil {
                sample = preview(b[i], b[payload..<(payload+size)])
            }
            i = payload + size
            count += 1
            guard (h & 64 != 0) == (i == end) else { return nil }
        }
        return "\(count) 条记录 · " + (sample ?? "无可预览的 UTF-8 文本或 URI")
    }

    private static let prefixes = ["", "http://www.", "https://www.", "http://", "https://", "tel:", "mailto:",
        "ftp://anonymous:anonymous@", "ftp://ftp.", "ftps://", "sftp://", "smb://", "nfs://", "ftp://", "dav://",
        "news:", "telnet://", "imap:", "rtsp://", "urn:", "pop:", "sip:", "sips:", "tftp:", "btspp://", "btl2cap://",
        "btgoep://", "tcpobex://", "irdaobex://", "file://", "urn:epc:id:", "urn:epc:tag:", "urn:epc:pat:",
        "urn:epc:raw:", "urn:epc:", "urn:nfc:"]

    private static func preview(_ type: UInt8, _ p: ArraySlice<UInt8>) -> String? {
        guard let first = p.first else { return nil }
        let code = Int(first), value: String
        if type == 0x54, code < 64, code < p.count,
           p.dropFirst().prefix(code).allSatisfy({ (33...126).contains($0) }),
           let text = String(bytes: p.dropFirst(code+1), encoding: .utf8) {
            value = "UTF-8 文本 · " + text
        } else if type == 0x55, code < prefixes.count, p.count > 1,
                  let uri = String(bytes: p.dropFirst(), encoding: .utf8) {
            value = "URI · " + prefixes[code] + uri
        } else { return nil }
        return String(value.prefix(256)) + (value.count > 256 ? "…" : "")
    }
}

private struct ReaderLab: View {
    @ObservedObject var ble: PCRBluetooth
    @ObservedObject var library: LocalCardLibrary
    @State private var rounds = 10
    @State private var delay = 1.0
    @State private var confirm = false
    @State private var category: ReaderPosition?
    @AppStorage("reader.slot.left") private var left = ""
    @AppStorage("reader.slot.right") private var right = ""
    @Environment(\.dismiss) private var dismiss
    private func caption(_ item: ReaderEntry) -> String {
        "\(item.slot.rawValue) · \(item.action.rawValue) · \(item.result.rawValue)"
    }
    private var controls: some View {
        Section {
            Picker("卡位", selection: $ble.position) {
                ForEach(ReaderPosition.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).disabled(ble.busy || ble.repeatingPoll)
            if ble.position != .other {
                if library.locked { Text("解锁卡包后可关联本地文件") }
                else {
                    let binding = ble.position == .left ? $left : $right
                    Picker("关联文件", selection: binding) {
                        Text("未关联").tag("")
                        if !binding.wrappedValue.isEmpty && !library.cards.contains(where: { $0.id.uuidString == binding.wrappedValue }) { Text("文件已移除").tag(binding.wrappedValue) }
                        ForEach(library.cards) { card in Text(card.name).tag(card.id.uuidString) }
                    }.disabled(ble.repeatingPoll)
                }
            }
            Picker("轮数", selection: $rounds) { ForEach([10,20,50], id: \.self) { Text("\($0) 次").tag($0) } }.disabled(ble.repeatingPoll)
            Picker("轮间等待", selection: $delay) { ForEach([1.0,2,5],id: \.self) { Text("\(Int($0)) 秒").tag($0) } }.disabled(ble.repeatingPoll)
            if ble.repeatingPoll {
                Button("停止后续寻卡（剩余 \(ble.remaining) 次）") { ble.stopPolls() }
            } else {
                Button("开始连续寻卡") { ble.startPolls(count: rounds, delay: delay) }.disabled(!ble.canIdentify)
            }
            if ble.identifying { Button("中断当前操作并断开",role:.destructive) { ble.cancelIdentification() } }
            if ble.runCount > 0 { Text("本组命中 \(ble.runHits) / \(ble.runCount)").monospacedDigit() }
            Text(ble.identifyMessage).font(.footnote)
        } header: { Text("重复识别 ISO 14443A") } footer: {
            Text("手动拨动滚轮后选择对应卡位。关联文件仅作为标记。离开本页时结束后续轮次，当前轮完成后关闭射频。")
        }
    }
    private var stats: some View {
        Section {
            ForEach(ReaderPosition.allCases, id: \.self) { slot in
                let m = ble.journal.metrics(slot)
                let rate = m.count > 0 ? "\(m.hits * 100 / m.count)%" : "—"
                LabeledContent(slot.rawValue, value: "\(m.hits)/\(m.count) · \(rate) · 异常 \(m.errors)")
            }
        } header: { Text("寻卡命中率") } footer: { Text("按最近 200 条记录中的有效寻卡轮次统计，通信异常单列，取消不计。重复命中同一张卡也计数。") }
    }
    private var history: some View {
        Section("操作记录") {
            Picker("筛选", selection: $category) {
                Text("所有卡位").tag(nil as ReaderPosition?)
                ForEach(ReaderPosition.allCases,id: \.self) { Text($0.rawValue).tag(Optional($0)) }
            }
            if ble.journalError { Text("未能保存记录，请检查本机存储。") }
            ForEach(ble.journal.items.filter { category == nil || category == $0.slot }) { event in
                VStack(alignment: .leading, spacing: 4) {
                    Text(caption(event))
                    Text(event.time.formatted(date: .abbreviated, time: .standard) + " · \(event.milliseconds) ms").font(.caption).foregroundStyle(.secondary)
                }
            }
            Button("清空全部记录及统计", role: .destructive) { confirm = true }.disabled(ble.busy || ble.repeatingPoll || ble.journal.items.isEmpty)
        }
    }
    var body: some View {
        NavigationStack {
            Form {
                controls
                stats
                Section("通信诊断") {
                    LabeledContent("连接",value: ble.connected ? "已连接" : "未连接")
                    LabeledContent("适配能力",value:ble.readerCapability)
                    if let signal = ble.selected?.rssi, signal < 0 { LabeledContent("发现时信号",value:"\(signal) dBm") }
                    Text(ble.channelSummary).font(.caption.monospaced())
                    if let reason = ble.identifyUnavailableReason { Text(reason).font(.footnote) }
                    if let reason = ble.lastDisconnectReason { LabeledContent("上次断开",value:reason.rawValue) }
                    if let phase = ble.identifyFailurePhase { LabeledContent("中断阶段",value:phase) }
                }
                history
            }.navigationTitle("寻卡与诊断").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button("完成") { ble.stopPolls(); dismiss() } } }
            .confirmationDialog("清空所有卡位的记录？", isPresented: $confirm, titleVisibility: .visible) { Button("清空", role:.destructive) { ble.clearHistory() } }
        }.onDisappear { ble.stopPolls() }
    }
}

import Security
import LocalAuthentication

enum KnownKeyError: LocalizedError, Equatable {
    case name, hex, duplicate, full, corrupt, changed, signing, authentication, unavailable

    var errorDescription: String? {
        switch self {
        case .name: return "请输入 1 至 20 个字符的单行名称。"
        case .hex: return "密钥必须是 12 位十六进制数（6 字节）。"
        case .duplicate: return "已有同名密钥，请更换名称。"
        case .full: return "密钥库已满，最多保存 20 条。"
        case .corrupt: return "密钥库数据异常，已停止操作以保护原数据。"
        case .changed: return "密钥库已更改，请重新解锁后重试。"
        case .signing: return "当前签名缺少钥匙串访问权限。使用 TrollStore 或 ad-hoc 签名时，请检查应用标识和 keychain-access-groups 后重新签名。不会改用文件保存。"
        case .authentication: return "设备验证未完成或已失效。请确认已设置锁屏密码，再重新解锁。"
        case .unavailable: return "系统钥匙串不可用，请检查设备锁定状态及应用签名后重试。不会改用文件保存。"
        }
    }

    static func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecMissingEntitlement: throw KnownKeyError.signing
        case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed: throw KnownKeyError.authentication
        case errSecDuplicateItem, errSecItemNotFound: throw KnownKeyError.changed
        case errSecDecode: throw KnownKeyError.corrupt
        default: throw KnownKeyError.unavailable
        }
    }
}

struct KnownKeyRecord: Codable, Equatable {
    let id: UUID
    let name: String
    let key: Data

    static func validName(_ input: String) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...20).contains(name.count), name.utf8.count <= 80,
              name.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil
        else { throw KnownKeyError.name }
        return name
    }

    static func bytes(_ hex: String) throws -> Data {
        guard hex.utf8.count == 12, hex.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else { throw KnownKeyError.hex }
        var data = Data(), rest = hex[...]
        while !rest.isEmpty {
            guard let byte = UInt8(rest.prefix(2), radix: 16) else { throw KnownKeyError.hex }
            data.append(byte)
            rest = rest.dropFirst(2)
        }
        return data
    }

    static func decode(_ data: Data) throws -> [Self] {
        guard let records = try? JSONDecoder().decode([Self].self, from: data),
              (1...20).contains(records.count), Set(records.map(\.id)).count == records.count,
              Set(records.map(\.name)).count == records.count,
              records.allSatisfy({ $0.key.count == 6 && (try? validName($0.name)) == $0.name })
        else { throw KnownKeyError.corrupt }
        return records
    }

    enum Change {
        case save(UUID?, String, String)
        case remove(UUID)
    }

    static func applying(_ change: Change, to records: [Self]) throws -> [Self] {
        var result = records
        switch change {
        case let .remove(id):
            guard let i = result.firstIndex(where: { $0.id == id }) else { throw KnownKeyError.changed }
            result.remove(at: i)
        case let .save(id, input, hex):
            let name = try validName(input)
            guard !records.contains(where: { $0.id != id && $0.name == name }) else { throw KnownKeyError.duplicate }
            if let id {
                guard let i = result.firstIndex(where: { $0.id == id }) else { throw KnownKeyError.changed }
                let key = hex.isEmpty ? result[i].key : try bytes(hex)
                result[i] = Self(id: UUID(), name: name, key: key)
            } else {
                guard result.count < 20 else { throw KnownKeyError.full }
                result.append(Self(id: UUID(), name: name, key: try bytes(hex)))
            }
        }
        return result
    }
}

private struct KnownKeyLabel: Identifiable {
    let id: UUID
    let name: String
}

// Serialize read-modify-write across windows. Only labels leave the store.
private actor KnownKeyStore {
    static let shared = KnownKeyStore()

    func perform(_ change: KnownKeyRecord.Change?, context: LAContext) throws -> [KnownKeyLabel] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "LinkCard.KnownKeys.v1",
            kSecAttrAccount as String: "vault",
            kSecAttrSynchronizable as String: false,
            kSecUseAuthenticationContext as String: context
        ]
        var read = query
        read[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(read as CFDictionary, &value)
        var records: [KnownKeyRecord] = []
        if status != errSecItemNotFound {
            try KnownKeyError.check(status)
            guard let data = value as? Data else { throw KnownKeyError.corrupt }
            records = try KnownKeyRecord.decode(data)
        }
        if let change {
            records = try KnownKeyRecord.applying(change, to: records)
            try Task.checkCancellation()
            if records.isEmpty {
                try KnownKeyError.check(SecItemDelete(query as CFDictionary))
            } else {
                let data = try JSONEncoder().encode(records)
                guard data.count <= 4096 else { throw KnownKeyError.full }
                if status == errSecItemNotFound {
                    guard let acl = SecAccessControlCreateWithFlags(nil,
                        kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, nil)
                    else { throw KnownKeyError.unavailable }
                    var item = query
                    item[kSecAttrAccessControl as String] = acl
                    item[kSecValueData as String] = data
                    try KnownKeyError.check(SecItemAdd(item as CFDictionary, nil))
                } else {
                    let update = [kSecValueData as String: data]
                    try KnownKeyError.check(SecItemUpdate(query as CFDictionary, update as CFDictionary))
                }
            }
        }
        return records.map { KnownKeyLabel(id: $0.id, name: $0.name) }
    }
}

struct KnownKeyVaultView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var context: LAContext?
    @State private var work: Task<Void, Never>?
    @State private var labels: [KnownKeyLabel]?
    @State private var editing = false
    @State private var selected: UUID?
    @State private var name = ""
    @State private var hex = ""
    @State private var message = ""
    @State private var confirmDelete = false
    @FocusState private var naming: Bool

    var body: some View {
        NavigationStack {
            Form {
                if !message.isEmpty { Text(message).foregroundStyle(.red) }
                if let labels {
                    if editing { editor } else {
                        Section("我的已知密钥 · \(labels.count)/20") {
                            ForEach(labels) { row in
                                Button {
                                    selected = row.id
                                    name = row.name
                                    editing = true
                                } label: {
                                    Label(row.name, systemImage: "key.fill")
                                }
                            }
                            Button("添加密钥") { editing = true }
                                .disabled(labels.count >= 20)
                        }
                        Text("点选名称可修改或删除。已保存的密钥不会显示。")
                            .font(.footnote)
                        Button("立即锁定") { lock() }
                    }
                } else {
                    Button("验证身份并解锁") { run(nil) }
                    Text("仅保存自己卡片的已知密钥。名称与密钥仅存于本机系统钥匙串，不同步、不备份。移除锁屏密码会导致密钥丢失。")
                        .font(.footnote)
                }
                if work != nil { ProgressView() }
            }
            .disabled(work != nil)
            .privacySensitive()
            .opacity(phase == .active ? 1 : 0)
            .navigationTitle("本机密钥库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(editing ? "取消" : "关闭") {
                        if editing { resetEditor() } else { lock(); dismiss() }
                    }.disabled(work != nil && editing)
                }
            }
        }
        .onDisappear { lock() }
        .onChange(of: phase) { next in
            if next == .background || (next == .inactive && labels != nil) { lock() }
        }
    }

    private var editor: some View {
        Group {
            Section("名称") {
                TextField("卡片别名，请勿填写密钥", text: $name)
                    .autocorrectionDisabled().focused($naming)
                    .onSubmit { naming = false }
            }
            Section(selected == nil ? "输入 6 字节密钥" : "替换密钥，留空则保持原值") {
                HStack {
                    Text(String(repeating: "•", count: hex.count)).font(.body.monospaced())
                        .accessibilityHidden(true)
                    Spacer()
                    Text("\(hex.count)/12")
                    Button { if !hex.isEmpty { hex.removeLast() } } label: {
                        Image(systemName: "delete.left")
                    }.accessibilityLabel("退格")
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4)) {
                    ForEach(Array("0123456789ABCDEF"), id: \.self) { digit in
                        Button {
                            naming = false
                            if hex.count < 12 { hex.append(digit) }
                        } label: {
                            Text(String(digit)).font(.body.monospaced()).frame(maxWidth: .infinity, minHeight: 36)
                        }.buttonStyle(.bordered).disabled(hex.count == 12)
                    }
                }
            }
            Button("保存") {
                run(.save(selected, name, hex))
            }.disabled((try? KnownKeyRecord.validName(name)) == nil ||
                       !(hex.count == 12 || (selected != nil && hex.isEmpty)))
            if let selected {
                Button("删除密钥", role: .destructive) { confirmDelete = true }
                    .confirmationDialog("永久删除这条密钥？此操作无法撤销。", isPresented: $confirmDelete, titleVisibility: .visible) {
                        Button("确认删除", role: .destructive) { run(.remove(selected)) }
                        Button("取消", role: .cancel) {}
                    }
            }
        }
    }

    private func resetEditor() {
        naming = false
        editing = false
        selected = nil
        confirmDelete = false
        name = ""
        hex = ""
        message = ""
    }

    private func lock() {
        work?.cancel()
        work = nil
        context?.invalidate()
        context = nil
        labels = nil
        resetEditor()
    }

    private func run(_ change: KnownKeyRecord.Change?) {
        guard work == nil, phase == .active else { return }
        let session = context ?? LAContext()
        context = session
        message = ""
        work = Task { @MainActor in
            defer { if context === session { work = nil } }
            do {
                if change == nil {
                    guard (try? await session.evaluatePolicy(.deviceOwnerAuthentication,
                        localizedReason: "解锁本机卡片密钥库")) == true else { throw KnownKeyError.authentication }
                    session.interactionNotAllowed = true
                } else if labels == nil { throw KnownKeyError.authentication }
                try Task.checkCancellation()
                let result = try await KnownKeyStore.shared.perform(change, context: session)
                guard context === session, !Task.isCancelled else { return }
                labels = result
                resetEditor()
            } catch {
                guard context === session, !Task.isCancelled else { return }
                let failure = error as? KnownKeyError ?? .unavailable
                if ![.duplicate, .name, .hex, .full].contains(failure) { lock() }
                message = failure.localizedDescription
            }
        }
    }
}
