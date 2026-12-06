import AppKit
import Foundation
import SQLite3

struct LTEState: Codable {
    let helperVersion: String
    let running: Bool
    let pids: [Int32]
    let utun: String
    let ipv4: String
    let ipv6: String
    let provider: String
    let signalBars: Int
    let signalDBm: Int?
    let signalKnown: Bool
    let apnMode: String
    let activeAPN: String
    let preferredAPN: String
    let connectionPhase: String
    let autoEnabled: Bool
    let wifi: Bool
    let ethernet: Bool
    let monitorsReady: Bool
    let primary: String
    let ipv6LTE: Bool
    let lastAction: String
    let lastError: String
    let timestamp: Double
}

struct VoCatESIMProfile {
    let iccid: String
    let aidHex: String
    let name: String
    let provider: String
    let enabled: Bool

    var displayTitle: String {
        let base = !name.isEmpty ? name : (!provider.isEmpty ? provider : "未命名 eSIM")
        let sub = (!provider.isEmpty && provider != base) ? " (\(provider))" : ""
        let tail = String(iccid.suffix(4))
        return "\(base)\(sub) · \(tail)"
    }
}

struct VoCatInfo {
    var deviceID: String = "usb-1199-9077"
    var carrier: String = ""
    var phone: String = ""
    var iccid: String = ""
    var phase: String = ""
    var regStatus: String = ""
    var smsReady: Bool = false
    var vowifiEnabled: Bool = false
    var flightMode: Bool = false
    var radioRegistered: Bool = false
    var networkMode: String = ""
    var modemRegText: String = ""
    var signalDBm: Int? = nil
    var online: Bool = false

    var signalBars: Int {
        guard let dbm = signalDBm else { return 0 }
        if dbm >= -85 { return 4 }
        if dbm >= -95 { return 3 }
        if dbm >= -105 { return 2 }
        return 1
    }
}

// MARK: - Signal Icon Helper

private func makeSignalImage(bars: Int, known: Bool, tint: NSColor = .labelColor, size: NSSize = NSSize(width: 17, height: 14)) -> NSImage {
    let active = max(0, min(4, bars))
    let image = NSImage(size: size, flipped: false) { _ in
        let scale = size.height / 14.0
        let heights: [CGFloat] = [3.0, 6.0, 9.0, 12.0].map { $0 * scale }
        let width: CGFloat = 2.6 * scale
        let gap: CGFloat = 1.4 * scale
        let startX: CGFloat = 0.8 * scale
        let baseline: CGFloat = 1.0 * scale

        for i in 0..<4 {
            let alpha: CGFloat
            if !known {
                alpha = 0.22
            } else if i < active {
                alpha = 1.0
            } else {
                alpha = 0.22
            }
            tint.withAlphaComponent(alpha).setFill()
            let x = startX + CGFloat(i) * (width + gap)
            let rect = NSRect(x: x, y: baseline, width: width, height: heights[i])
            NSBezierPath(roundedRect: rect, xRadius: 0.9 * scale, yRadius: 0.9 * scale).fill()
        }
        return true
    }
    image.isTemplate = false
    return image
}

// MARK: - Rounded Card Container

private final class CardView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.masksToBounds = true
        updateAppearance()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = isDark
            ? NSColor.white.withAlphaComponent(0.06).cgColor
            : NSColor.black.withAlphaComponent(0.04).cgColor
        layer?.borderColor = isDark
            ? NSColor.white.withAlphaComponent(0.09).cgColor
            : NSColor.black.withAlphaComponent(0.06).cgColor
        layer?.borderWidth = 0.7
    }
}

// MARK: - Popover Control Center ViewController

final class ControlCenterViewController: NSViewController {
    var onToggleVoWiFi: ((Bool) -> Void)?
    var onToggleCellularData: ((Bool) -> Void)?
    var onToggleRoaming: ((Bool) -> Void)?
    var onToggleFlightMode: ((Bool) -> Void)?
    var onSwitchESIM: ((VoCatESIMProfile) -> Void)?
    var onRefreshESIM: (() -> Void)?
    var onOpenVoCat: (() -> Void)?
    var onOpenLogs: (() -> Void)?
    var onQuit: (() -> Void)?

    private let signalView = NSImageView()
    private let carrierLabel = NSTextField(labelWithString: "蜂窝网络")
    private let phoneButton = NSButton(title: "未获取本机号码", target: nil, action: nil)
    private let badgeContainer = NSView()
    private let badgeLabel = NSTextField(labelWithString: "未连接")

    private let esimPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let esimRefreshBtn = NSButton(title: "刷新", target: nil, action: nil)
    private var esimProfiles: [VoCatESIMProfile] = []
    private var esimSwitching = false

    private let vowifiSwitch = NSSwitch()
    private let vowifiSub = NSTextField(labelWithString: "通过 Wi-Fi 接打电话与收发短信")

    private let dataSwitch = NSSwitch()
    private let dataSub = NSTextField(labelWithString: "EM7430 4G 流量上网")

    private let roamingSwitch = NSSwitch()
    private let roamingSub = NSTextField(labelWithString: "关闭时锁定 4G 流量，防止产生漫游费")

    private let flightSwitch = NSSwitch()
    private let flightSub = NSTextField(labelWithString: "关闭蜂窝射频（VoWiFi 仍可正常使用）")

    private let primaryVal = NSTextField(labelWithString: "—")
    private let signalVal = NSTextField(labelWithString: "—")
    private let ipv4Val = NSTextField(labelWithString: "—")
    private let apnVal = NSTextField(labelWithString: "自动 • 就绪")

    private let toastLabel = NSTextField(labelWithString: "")

    private var currentPhone: String = ""
    private var isUpdatingUI = false

    override func loadView() {
        let visual = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 336, height: 484))
        visual.material = .popover
        visual.blendingMode = .behindWindow
        visual.state = .active
        self.view = visual
        setupUI()
    }

    private func setupUI() {
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: view.topAnchor, constant: 14),
            root.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            root.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            root.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -14),
        ])

        // 1. Header Hero Card
        let headerCard = CardView()
        headerCard.translatesAutoresizingMaskIntoConstraints = false
        root.addArrangedSubview(headerCard)
        headerCard.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        signalView.translatesAutoresizingMaskIntoConstraints = false
        signalView.image = makeSignalImage(bars: 0, known: false, size: NSSize(width: 24, height: 20))
        headerCard.addSubview(signalView)

        carrierLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        carrierLabel.textColor = .labelColor
        carrierLabel.translatesAutoresizingMaskIntoConstraints = false
        headerCard.addSubview(carrierLabel)

        phoneButton.isBordered = false
        phoneButton.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        phoneButton.contentTintColor = .secondaryLabelColor
        phoneButton.target = self
        phoneButton.action = #selector(copyPhoneNumber)
        phoneButton.toolTip = "点击复制本机号码"
        phoneButton.translatesAutoresizingMaskIntoConstraints = false
        headerCard.addSubview(phoneButton)

        badgeContainer.wantsLayer = true
        badgeContainer.layer?.cornerRadius = 10
        badgeContainer.translatesAutoresizingMaskIntoConstraints = false
        headerCard.addSubview(badgeContainer)

        badgeLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.addSubview(badgeLabel)

        NSLayoutConstraint.activate([
            headerCard.heightAnchor.constraint(equalToConstant: 62),

            signalView.leadingAnchor.constraint(equalTo: headerCard.leadingAnchor, constant: 12),
            signalView.centerYAnchor.constraint(equalTo: headerCard.centerYAnchor),
            signalView.widthAnchor.constraint(equalToConstant: 26),
            signalView.heightAnchor.constraint(equalToConstant: 22),

            carrierLabel.leadingAnchor.constraint(equalTo: signalView.trailingAnchor, constant: 10),
            carrierLabel.topAnchor.constraint(equalTo: headerCard.topAnchor, constant: 11),

            phoneButton.leadingAnchor.constraint(equalTo: carrierLabel.leadingAnchor),
            phoneButton.topAnchor.constraint(equalTo: carrierLabel.bottomAnchor, constant: 2),

            badgeContainer.trailingAnchor.constraint(equalTo: headerCard.trailingAnchor, constant: -12),
            badgeContainer.centerYAnchor.constraint(equalTo: headerCard.centerYAnchor),

            badgeLabel.topAnchor.constraint(equalTo: badgeContainer.topAnchor, constant: 4),
            badgeLabel.bottomAnchor.constraint(equalTo: badgeContainer.bottomAnchor, constant: -4),
            badgeLabel.leadingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: 9),
            badgeLabel.trailingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: -9),
        ])

        // 1.5 eSIM Switcher Card
        let esimCard = CardView()
        esimCard.translatesAutoresizingMaskIntoConstraints = false
        root.addArrangedSubview(esimCard)
        esimCard.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        let esimIcon = NSImageView()
        esimIcon.translatesAutoresizingMaskIntoConstraints = false
        if let img = NSImage(systemSymbolName: "simcard.2.fill", accessibilityDescription: "eSIM") {
            esimIcon.image = img.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 18, weight: .regular))
            esimIcon.contentTintColor = .systemTeal
        }
        esimCard.addSubview(esimIcon)

        let esimLabel = NSTextField(labelWithString: "当前 eSIM")
        esimLabel.font = .systemFont(ofSize: 12, weight: .medium)
        esimLabel.textColor = .labelColor
        esimLabel.translatesAutoresizingMaskIntoConstraints = false
        esimCard.addSubview(esimLabel)

        esimPopup.controlSize = .small
        esimPopup.font = .systemFont(ofSize: 11.5)
        esimPopup.addItem(withTitle: "正在读取 eSIM…")
        esimPopup.isEnabled = false
        esimPopup.target = self
        esimPopup.action = #selector(esimSelected)
        esimPopup.translatesAutoresizingMaskIntoConstraints = false
        esimCard.addSubview(esimPopup)

        esimRefreshBtn.bezelStyle = .rounded
        esimRefreshBtn.controlSize = .small
        esimRefreshBtn.font = .systemFont(ofSize: 11)
        esimRefreshBtn.target = self
        esimRefreshBtn.action = #selector(esimRefreshClicked)
        esimRefreshBtn.translatesAutoresizingMaskIntoConstraints = false
        esimCard.addSubview(esimRefreshBtn)

        NSLayoutConstraint.activate([
            esimCard.heightAnchor.constraint(equalToConstant: 46),

            esimIcon.leadingAnchor.constraint(equalTo: esimCard.leadingAnchor, constant: 12),
            esimIcon.centerYAnchor.constraint(equalTo: esimCard.centerYAnchor),
            esimIcon.widthAnchor.constraint(equalToConstant: 22),
            esimIcon.heightAnchor.constraint(equalToConstant: 22),

            esimLabel.leadingAnchor.constraint(equalTo: esimIcon.trailingAnchor, constant: 8),
            esimLabel.centerYAnchor.constraint(equalTo: esimCard.centerYAnchor),

            esimPopup.leadingAnchor.constraint(equalTo: esimLabel.trailingAnchor, constant: 8),
            esimPopup.centerYAnchor.constraint(equalTo: esimCard.centerYAnchor),
            esimPopup.trailingAnchor.constraint(equalTo: esimRefreshBtn.leadingAnchor, constant: -6),

            esimRefreshBtn.trailingAnchor.constraint(equalTo: esimCard.trailingAnchor, constant: -10),
            esimRefreshBtn.centerYAnchor.constraint(equalTo: esimCard.centerYAnchor),
            esimRefreshBtn.widthAnchor.constraint(equalToConstant: 44),
        ])

        // 2. Switches Card
        let switchCard = CardView()
        switchCard.translatesAutoresizingMaskIntoConstraints = false
        root.addArrangedSubview(switchCard)
        switchCard.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        let swStack = NSStackView()
        swStack.orientation = .vertical
        swStack.spacing = 0
        swStack.translatesAutoresizingMaskIntoConstraints = false
        switchCard.addSubview(swStack)
        NSLayoutConstraint.activate([
            swStack.topAnchor.constraint(equalTo: switchCard.topAnchor, constant: 4),
            swStack.bottomAnchor.constraint(equalTo: switchCard.bottomAnchor, constant: -4),
            swStack.leadingAnchor.constraint(equalTo: switchCard.leadingAnchor, constant: 12),
            swStack.trailingAnchor.constraint(equalTo: switchCard.trailingAnchor, constant: -12),
        ])

        vowifiSwitch.target = self
        vowifiSwitch.action = #selector(vowifiChanged)
        dataSwitch.target = self
        dataSwitch.action = #selector(dataChanged)
        roamingSwitch.target = self
        roamingSwitch.action = #selector(roamingChanged)
        flightSwitch.target = self
        flightSwitch.action = #selector(flightChanged)

        swStack.addArrangedSubview(makeSwitchRow(
            symbol: "wifi.circle.fill",
            tint: .systemGreen,
            title: "Wi-Fi 通话 (VoWiFi)",
            subtitle: vowifiSub,
            toggle: vowifiSwitch
        ))
        swStack.addArrangedSubview(makeDivider())
        swStack.addArrangedSubview(makeSwitchRow(
            symbol: "antenna.radiowaves.left.and.right.circle.fill",
            tint: .systemBlue,
            title: "蜂窝数据（4G 上网）",
            subtitle: dataSub,
            toggle: dataSwitch
        ))
        swStack.addArrangedSubview(makeDivider())
        swStack.addArrangedSubview(makeSwitchRow(
            symbol: "globe.asia.australia.fill",
            tint: .systemOrange,
            title: "数据漫游",
            subtitle: roamingSub,
            toggle: roamingSwitch
        ))
        swStack.addArrangedSubview(makeDivider())
        swStack.addArrangedSubview(makeSwitchRow(
            symbol: "airplane.circle.fill",
            tint: .systemPurple,
            title: "飞行模式",
            subtitle: flightSub,
            toggle: flightSwitch
        ))

        for v in swStack.arrangedSubviews {
            v.widthAnchor.constraint(equalTo: swStack.widthAnchor).isActive = true
        }

        // 3. Info Grid Card
        let infoCard = CardView()
        infoCard.translatesAutoresizingMaskIntoConstraints = false
        root.addArrangedSubview(infoCard)
        infoCard.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        let grid = NSGridView(views: [
            [makeMetricCell(label: "主网络", valueField: primaryVal), makeMetricCell(label: "信号强度", valueField: signalVal)],
            [makeMetricCell(label: "蜂窝 IPv4", valueField: ipv4Val), makeMetricCell(label: "APN", valueField: apnVal)],
        ])
        grid.rowSpacing = 8
        grid.columnSpacing = 12
        grid.translatesAutoresizingMaskIntoConstraints = false
        infoCard.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: infoCard.topAnchor, constant: 10),
            grid.bottomAnchor.constraint(equalTo: infoCard.bottomAnchor, constant: -10),
            grid.leadingAnchor.constraint(equalTo: infoCard.leadingAnchor, constant: 12),
            grid.trailingAnchor.constraint(equalTo: infoCard.trailingAnchor, constant: -12),
        ])

        // Toast feedback line
        toastLabel.font = .systemFont(ofSize: 11, weight: .medium)
        toastLabel.textColor = .secondaryLabelColor
        toastLabel.isHidden = true
        root.addArrangedSubview(toastLabel)

        // 4. Footer Actions
        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.spacing = 8
        footer.translatesAutoresizingMaskIntoConstraints = false
        root.addArrangedSubview(footer)
        footer.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        let vocatBtn = NSButton(title: "打开 VoCat 控制台", target: self, action: #selector(openVoCatClicked))
        vocatBtn.bezelStyle = .rounded
        vocatBtn.keyEquivalent = "\r"
        vocatBtn.controlSize = .regular
        vocatBtn.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let logBtn = NSButton(title: "日志", target: self, action: #selector(openLogsClicked))
        logBtn.bezelStyle = .rounded

        let quitBtn = NSButton(title: "退出", target: self, action: #selector(quitClicked))
        quitBtn.bezelStyle = .rounded

        footer.addArrangedSubview(vocatBtn)
        footer.addArrangedSubview(logBtn)
        footer.addArrangedSubview(quitBtn)
    }

    private func makeSwitchRow(symbol: String, tint: NSColor, title: String, subtitle: NSTextField, toggle: NSSwitch) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: 44).isActive = true

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 20, weight: .regular)
            icon.image = img.withSymbolConfiguration(cfg)
            icon.contentTintColor = tint
        }
        row.addSubview(icon)

        let titleField = NSTextField(labelWithString: title)
        titleField.font = .systemFont(ofSize: 12.5, weight: .medium)
        titleField.textColor = .labelColor
        titleField.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(titleField)

        subtitle.font = .systemFont(ofSize: 10.5)
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(subtitle)

        toggle.controlSize = .small
        toggle.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(toggle)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 24),
            icon.heightAnchor.constraint(equalToConstant: 24),

            titleField.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 9),
            titleField.topAnchor.constraint(equalTo: row.topAnchor, constant: 6),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -8),

            subtitle.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            subtitle.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 1),
            subtitle.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -8),

            toggle.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            toggle.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    private func makeDivider() -> NSView {
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        return line
    }

    private func makeMetricCell(label: String, valueField: NSTextField) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1

        let k = NSTextField(labelWithString: label)
        k.font = .systemFont(ofSize: 10, weight: .medium)
        k.textColor = .tertiaryLabelColor

        valueField.font = .systemFont(ofSize: 12, weight: .medium)
        valueField.textColor = .labelColor
        valueField.lineBreakMode = .byTruncatingTail

        stack.addArrangedSubview(k)
        stack.addArrangedSubview(valueField)
        return stack
    }

    func showToast(_ message: String, isError: Bool = false) {
        toastLabel.stringValue = message
        toastLabel.textColor = isError ? .systemRed : .systemGreen
        toastLabel.isHidden = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            if self?.toastLabel.stringValue == message {
                self?.toastLabel.isHidden = true
            }
        }
    }

    func update(lte: LTEState?, vocat: VoCatInfo?, roamingAllowed: Bool, displayOp: String) {
        isUpdatingUI = true
        defer { isUpdatingUI = false }

        let vowifiReg = (vocat?.smsReady == true) || (vocat?.regStatus == "registered")
        let lteConnected = (lte?.connectionPhase == "connected")

        carrierLabel.stringValue = displayOp == "无运营商" ? "蜂窝网络" : displayOp

        let rawPhone = (vocat?.phone ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let isDummyPhone = rawPhone.allSatisfy { $0 == "0" || $0 == "+" }
        let phone = isDummyPhone ? "" : rawPhone
        currentPhone = phone
        if !phone.isEmpty {
            phoneButton.title = "☎ \(phone)"
            phoneButton.isEnabled = true
        } else if let iccid = vocat?.iccid, !iccid.isEmpty {
            let tail = String(iccid.suffix(6))
            phoneButton.title = "SIM 尾号 \(tail)（可在 VoCat 设置号码）"
            phoneButton.isEnabled = false
        } else {
            phoneButton.title = "未获取到本机号码"
            phoneButton.isEnabled = false
        }

        // Badge + Header signal icon
        let modemBars = vocat?.signalBars ?? 0
        let modemHasSig = (vocat?.signalDBm != nil)
        if vowifiReg {
            setBadge(text: "VoWiFi 在线", bg: NSColor.systemGreen.withAlphaComponent(0.18), fg: .systemGreen)
            signalView.image = makeSignalImage(bars: 4, known: true, tint: .systemGreen, size: NSSize(width: 24, height: 20))
        } else if lteConnected {
            let bars = modemHasSig ? modemBars : ((lte?.signalKnown == true && (lte?.signalBars ?? 0) > 0) ? (lte?.signalBars ?? 3) : 3)
            setBadge(text: "4G 已连接", bg: NSColor.systemBlue.withAlphaComponent(0.18), fg: .systemBlue)
            signalView.image = makeSignalImage(bars: bars, known: true, tint: .systemBlue, size: NSSize(width: 24, height: 20))
        } else if vocat?.phase == "tunnel_ready" || vocat?.phase == "access_ready" {
            setBadge(text: "VoWiFi 连接中", bg: NSColor.systemOrange.withAlphaComponent(0.18), fg: .systemOrange)
            signalView.image = makeSignalImage(bars: 2, known: true, tint: .systemOrange, size: NSSize(width: 24, height: 20))
        } else if vocat?.radioRegistered == true {
            let mode = (vocat?.networkMode.isEmpty == false) ? vocat!.networkMode : "4G"
            let roaming = (vocat?.modemRegText.lowercased().contains("roaming") == true)
            setBadge(text: roaming ? "\(mode) 漫游" : "\(mode) 已驻网", bg: NSColor.systemTeal.withAlphaComponent(0.18), fg: .systemTeal)
            signalView.image = makeSignalImage(bars: modemHasSig ? modemBars : 3, known: true, tint: .systemTeal, size: NSSize(width: 24, height: 20))
        } else {
            setBadge(text: "未连接", bg: NSColor.secondaryLabelColor.withAlphaComponent(0.14), fg: .secondaryLabelColor)
            signalView.image = makeSignalImage(bars: modemHasSig ? modemBars : (lte?.signalBars ?? 0), known: modemHasSig || (lte?.signalKnown ?? false), size: NSSize(width: 24, height: 20))
        }

        // Switches
        vowifiSwitch.state = (vocat?.vowifiEnabled == true) ? .on : .off
        vowifiSwitch.isEnabled = (vocat?.online == true)
        if vowifiReg {
            vowifiSub.stringValue = "已注册 • IMS 短信就绪"
        } else if vocat?.vowifiEnabled == true {
            vowifiSub.stringValue = "正在连接运营商 ePDG…"
        } else {
            vowifiSub.stringValue = "通过 Wi-Fi 接打电话与收发短信"
        }

        roamingSwitch.state = roamingAllowed ? .on : .off

        dataSwitch.state = (lte?.running == true) ? .on : .off
        dataSwitch.isEnabled = (lte != nil) && (roamingAllowed || lte?.running == true)
        if lte?.running == true {
            dataSub.stringValue = lte?.connectionPhase == "connected" ? "已连接（点击可立即断开）" : "正在拨号建立 4G 连接…"
        } else if !roamingAllowed {
            dataSub.stringValue = "已由漫游开关锁定（防误扣漫游费）"
        } else {
            dataSub.stringValue = "点击手动开启 EM7430 4G 上网"
        }

        flightSwitch.state = (vocat?.flightMode == true) ? .on : .off
        flightSwitch.isEnabled = (vocat?.online == true)

        // Info Grid
        if let st = lte {
            primaryVal.stringValue = st.monitorsReady ? localizedPrimaryName(st.primary) : "检测中…"
            ipv4Val.stringValue = (st.connectionPhase == "connected" && !st.ipv4.isEmpty) ? st.ipv4 : "—"
            apnVal.stringValue = !st.activeAPN.isEmpty ? st.activeAPN : (!st.preferredAPN.isEmpty ? st.preferredAPN : "自动 • 就绪")
        } else {
            primaryVal.stringValue = "Wi-Fi"
            ipv4Val.stringValue = "—"
            apnVal.stringValue = "—"
        }

        if let st = lte, st.signalKnown, let dbm = st.signalDBm {
            signalVal.stringValue = "\(dbm) dBm"
        } else if vowifiReg {
            signalVal.stringValue = "VoWiFi (Wi-Fi)"
        } else if let dbm = vocat?.signalDBm {
            signalVal.stringValue = "\(dbm) dBm"
        } else {
            signalVal.stringValue = "—"
        }
    }

    private func setBadge(text: String, bg: NSColor, fg: NSColor) {
        badgeLabel.stringValue = text
        badgeLabel.textColor = fg
        badgeContainer.layer?.backgroundColor = bg.cgColor
    }

    private func localizedPrimaryName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "ethernet": return "以太网"
        case "wi-fi", "wifi": return "Wi-Fi"
        case "ethernet + wi-fi", "wi-fi + ethernet": return "以太网 + Wi-Fi"
        case "cellular", "lte": return "蜂窝网络"
        case "none", "": return "无"
        default: return raw
        }
    }

    func updateESIMList(_ profiles: [VoCatESIMProfile], switching: Bool = false) {
        isUpdatingUI = true
        defer { isUpdatingUI = false }
        esimProfiles = profiles
        esimSwitching = switching
        esimPopup.removeAllItems()
        if switching {
            esimPopup.addItem(withTitle: "正在切换 eSIM…")
            esimPopup.isEnabled = false
            esimRefreshBtn.isEnabled = false
            return
        }
        esimRefreshBtn.isEnabled = true
        if profiles.isEmpty {
            esimPopup.addItem(withTitle: "未检测到 eSIM")
            esimPopup.isEnabled = false
            return
        }
        var activeIdx = 0
        for (i, p) in profiles.enumerated() {
            let prefix = p.enabled ? "● " : "   "
            esimPopup.addItem(withTitle: prefix + p.displayTitle)
            if p.enabled { activeIdx = i }
        }
        esimPopup.selectItem(at: activeIdx)
        esimPopup.isEnabled = true
    }

    @objc private func esimSelected() {
        if isUpdatingUI || esimSwitching { return }
        let idx = esimPopup.indexOfSelectedItem
        guard idx >= 0, idx < esimProfiles.count else { return }
        let selected = esimProfiles[idx]
        if selected.enabled { return }
        onSwitchESIM?(selected)
    }

    @objc private func esimRefreshClicked() {
        onRefreshESIM?()
    }

    @objc private func copyPhoneNumber() {
        guard !currentPhone.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(currentPhone, forType: .string)
        showToast("✓ 已复制号码：\(currentPhone)")
    }

    @objc private func vowifiChanged() {
        if isUpdatingUI { return }
        onToggleVoWiFi?(vowifiSwitch.state == .on)
    }

    @objc private func dataChanged() {
        if isUpdatingUI { return }
        onToggleCellularData?(dataSwitch.state == .on)
    }

    @objc private func roamingChanged() {
        if isUpdatingUI { return }
        onToggleRoaming?(roamingSwitch.state == .on)
    }

    @objc private func flightChanged() {
        if isUpdatingUI { return }
        onToggleFlightMode?(flightSwitch.state == .on)
    }

    @objc private func openVoCatClicked() { onOpenVoCat?() }
    @objc private func openLogsClicked() { onOpenLogs?() }
    @objc private func quitClicked() { onQuit?() }
}

// MARK: - AppDelegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let commandsDir = "/Library/Application Support/CellularLTE/Commands"
    private let statePath = "/Library/Application Support/CellularLTE/state.json"
    private let engineLogPath = "/Library/Application Support/CellularLTE/engine.log"
    private let vocatDBPath: String = {
        if let env = ProcessInfo.processInfo.environment["VOCAT_DATABASE_PATH"], !env.isEmpty { return env }
        let candidates = [
            "/Library/Application Support/VoCat/vocat.db",
            "/opt/vocat/data/vocat.db",
            NSHomeDirectory() + "/.vocat/vocat.db"
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0) } ?? candidates[0]
    }()
    private let vocatTokenPath: String = {
        if let env = ProcessInfo.processInfo.environment["VOCAT_TOKEN_PATH"], !env.isEmpty { return env }
        let candidates = [
            "/Library/Application Support/VoCat/menubar.token",
            "/opt/vocat/data/menubar.token",
            NSHomeDirectory() + "/.vocat/menubar.token"
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0) } ?? candidates[0]
    }()
    private let vocatBaseURL = "http://127.0.0.1:7575"
    private let roamingDefaultsKey = "CellularAllowRoamingData"

    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private let panelVC = ControlCenterViewController()
    private var timer: Timer?
    private var eventMonitor: Any?

    private var latestLTE: LTEState?
    private var latestVoCat: VoCatInfo?
    private var cachedESIMProfiles: [VoCatESIMProfile] = []
    private var esimLoadedOnce = false
    private var esimSwitching = false

    private var roamingAllowed: Bool {
        get { UserDefaults.standard.bool(forKey: roamingDefaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: roamingDefaultsKey) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.imagePosition = .imageLeft
            button.image = makeSignalImage(bars: 0, known: false)
            button.title = " 蜂窝网络"
            button.action = #selector(togglePopover)
            button.target = self
        }

        popover.contentViewController = panelVC
        popover.behavior = .transient
        popover.animates = true

        panelVC.onToggleVoWiFi = { [weak self] enabled in
            self?.callVoCatDeviceAction(path: "vowifi", enabled: enabled, label: "VoWiFi")
        }
        panelVC.onToggleFlightMode = { [weak self] enabled in
            self?.callVoCatDeviceAction(path: "flight-mode", enabled: enabled, label: "飞行模式")
        }
        panelVC.onSwitchESIM = { [weak self] profile in
            self?.switchVoCatESIM(profile)
        }
        panelVC.onRefreshESIM = { [weak self] in
            self?.fetchVoCatESIMProfiles(showFeedback: true)
        }
        panelVC.onToggleRoaming = { [weak self] allowed in
            guard let self = self else { return }
            self.roamingAllowed = allowed
            if !allowed {
                // 关闭漫游开关时确保关闭自动切换，防止后台自动拨号
                self.sendHelperCommand("AUTO_OFF")
                if self.latestLTE?.running == true {
                    self.sendHelperCommand("DISCONNECT")
                }
                self.panelVC.showToast("已关闭数据漫游，4G 流量已锁定")
            } else {
                self.panelVC.showToast("已允许数据漫游，可手动开启 4G 流量")
            }
            self.refreshStatus()
        }
        panelVC.onToggleCellularData = { [weak self] enabled in
            guard let self = self else { return }
            if enabled && !self.roamingAllowed {
                self.panelVC.showToast("请先打开「数据漫游」开关再启用 4G 流量", isError: true)
                self.refreshStatus()
                return
            }
            self.sendHelperCommand(enabled ? "CONNECT" : "DISCONNECT")
            self.panelVC.showToast(enabled ? "正在连接 4G 蜂窝数据…" : "已断开 4G 蜂窝数据")
        }
        panelVC.onOpenVoCat = { [weak self] in
            self?.popover.performClose(nil)
            if let url = URL(string: self?.vocatBaseURL ?? "http://127.0.0.1:7575") {
                NSWorkspace.shared.open(url)
            }
        }
        panelVC.onOpenLogs = { [weak self] in
            self?.popover.performClose(nil)
            guard let self = self else { return }
            NSWorkspace.shared.open(URL(fileURLWithPath: self.engineLogPath))
        }
        panelVC.onQuit = {
            NSApp.terminate(nil)
        }

        // 启动时如果漫游未开启且 helper 处于自动切换，自动关闭自动切换以防偷跑漫游费
        if !roamingAllowed {
            sendHelperCommand("AUTO_OFF")
        }

        refreshStatus()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            refreshStatus()
            fetchVoCatLiveDevice()
            if !esimSwitching {
                fetchVoCatESIMProfiles(showFeedback: false)
            }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func loadLTEState() -> LTEState? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: statePath)), !data.isEmpty,
              let state = try? JSONDecoder().decode(LTEState.self, from: data) else {
            return nil
        }
        if Date().timeIntervalSince1970 - state.timestamp > 8 {
            return nil
        }
        return state
    }

    private func loadVoCatInfo() -> VoCatInfo? {
        guard FileManager.default.fileExists(atPath: vocatDBPath) else { return nil }
        var db: OpaquePointer?
        if sqlite3_open_v2(vocatDBPath, &db, SQLITE_OPEN_READONLY, nil) != SQLITE_OK {
            if db != nil { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 150)

        var info = VoCatInfo()
        var found = false
        var stmt: OpaquePointer?

        let q1 = "SELECT device_id, iccid, phase, reg_status_text, sms_ready, local_phone, imscore_json, extra_json FROM vowifi_runtime ORDER BY updated_at DESC LIMIT 1"
        if sqlite3_prepare_v2(db, q1, -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW {
                found = true
                info.online = true
                if let c = sqlite3_column_text(stmt, 0) { info.deviceID = String(cString: c) }
                if let c = sqlite3_column_text(stmt, 1) { info.iccid = String(cString: c) }
                if let c = sqlite3_column_text(stmt, 2) { info.phase = String(cString: c) }
                if let c = sqlite3_column_text(stmt, 3) { info.regStatus = String(cString: c) }
                info.smsReady = sqlite3_column_int(stmt, 4) != 0
                if let c = sqlite3_column_text(stmt, 5) { info.phone = String(cString: c) }
                if info.phone.isEmpty, let c = sqlite3_column_text(stmt, 6) {
                    let ims = String(cString: c)
                    if let d = ims.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                       let num = obj["associated_number"] as? String, !num.isEmpty {
                        info.phone = num
                    }
                }
                if let c = sqlite3_column_text(stmt, 7) {
                    let extra = String(cString: c)
                    if let d = extra.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                        if let en = obj["enabled"] as? Bool { info.vowifiEnabled = en }
                        if let prof = obj["carrier_profile"] as? String {
                            info.carrier = friendlyCarrier(prof)
                        }
                    }
                }
            }
            sqlite3_finalize(stmt)
        }

        let q2 = "SELECT operator, native_spn, signal_dbm, flight_mode, phone_number FROM device_runtime ORDER BY updated_at DESC LIMIT 1"
        if sqlite3_prepare_v2(db, q2, -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW {
                found = true
                info.online = true
                let op = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                let spn = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                if !op.isEmpty { info.carrier = op }
                else if !spn.isEmpty { info.carrier = spn }
                if sqlite3_column_type(stmt, 2) != SQLITE_NULL {
                    let dbm = Int(sqlite3_column_int(stmt, 2))
                    if dbm < 0 && dbm > -140 { info.signalDBm = dbm }
                }
                info.flightMode = sqlite3_column_int(stmt, 3) != 0
                if info.phone.isEmpty, let c = sqlite3_column_text(stmt, 4) {
                    let p = String(cString: c)
                    if !p.isEmpty { info.phone = p }
                }
            }
            sqlite3_finalize(stmt)
        }

        // 兜底读自定义备注号码（card_policies）
        if info.phone.isEmpty && !info.iccid.isEmpty {
            let q3 = "SELECT custom_phone_number, airplane_enabled, vowifi_enabled FROM card_policies WHERE iccid = ? LIMIT 1"
            if sqlite3_prepare_v2(db, q3, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, info.iccid, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                if sqlite3_step(stmt) == SQLITE_ROW {
                    if let c = sqlite3_column_text(stmt, 0) {
                        let p = String(cString: c)
                        if !p.isEmpty { info.phone = p }
                    }
                    if sqlite3_column_int(stmt, 1) != 0 { info.flightMode = true }
                    if sqlite3_column_int(stmt, 2) != 0 { info.vowifiEnabled = true }
                }
                sqlite3_finalize(stmt)
            }
        }

        return found ? info : nil
    }

    private func friendlyCarrier(_ prof: String) -> String {
        let lower = prof.lowercased()
        if lower.contains("o2-de") { return "O2-DE" }
        if lower.contains("ctexcel") { return "CTExcel" }
        if lower.contains("yesss") { return "yesss!" }
        if lower.contains("a1") { return "A1" }
        var s = prof
        if s.hasPrefix("ipcc-") { s = String(s.dropFirst(5)) }
        return s.uppercased()
    }

    private func normalizedProvider(_ raw: String) -> String {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty || clean.lowercased() == "cellular" { return "无运营商" }
        return clean
    }

    private var liveVoCatCache: VoCatInfo?

    private func fetchVoCatLiveDevice() {
        guard let token = (try? String(contentsOfFile: vocatTokenPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else { return }
        guard let url = URL(string: "\(vocatBaseURL)/api/devices") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 5
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        URLSession.shared.dataTask(with: req) { [weak self] data, _, err in
            guard err == nil, let data = data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let d = root["data"] as? [String: Any],
                  let devs = d["devices"] as? [[String: Any]],
                  let dev = devs.first else { return }

            var info = VoCatInfo()
            info.online = true
            info.deviceID = (dev["id"] as? String) ?? "usb-1199-9077"
            info.vowifiEnabled = (dev["vowifi_enabled"] as? Bool) ?? false
            info.flightMode = (dev["flight_mode"] as? Bool) ?? false
            info.radioRegistered = (dev["radio_registered"] as? Bool) ?? false
            info.phone = (dev["local_phone"] as? String) ?? ""

            if let modem = dev["modem"] as? [String: Any] {
                if let op = modem["operator"] as? String, !op.isEmpty { info.carrier = op }
                else if let spn = modem["native_spn"] as? String, !spn.isEmpty { info.carrier = spn }
                if let iccid = modem["iccid"] as? String, !iccid.isEmpty { info.iccid = iccid }
                if let dbm = modem["signal_dbm"] as? Int, dbm < 0 && dbm > -140 { info.signalDBm = dbm }
                if let nm = modem["network_mode"] as? String { info.networkMode = nm }
                if let rt = modem["reg_status_text"] as? String { info.modemRegText = rt }
            }
            if let vr = dev["vowifi_runtime"] as? [String: Any] {
                info.phase = (vr["phase"] as? String) ?? ""
                info.regStatus = (vr["reg_status_text"] as? String) ?? ""
                info.smsReady = (vr["sms_ready"] as? Bool) ?? false
                if info.phone.isEmpty, let lp = vr["local_phone"] as? String, !lp.isEmpty {
                    info.phone = lp
                }
                if info.iccid.isEmpty, let iccid = vr["iccid"] as? String, !iccid.isEmpty {
                    info.iccid = iccid
                }
                if info.carrier.isEmpty, let prof = vr["carrier_profile"] as? String, !prof.isEmpty {
                    info.carrier = self?.friendlyCarrier(prof) ?? prof
                }
            }
            // 若还没拿到运营商名，用当前已启用的 eSIM 名称兜底
            if info.carrier.isEmpty, let activeESIM = self?.cachedESIMProfiles.first(where: { $0.enabled }) {
                info.carrier = !activeESIM.provider.isEmpty ? activeESIM.provider : activeESIM.name
            }

            DispatchQueue.main.async {
                self?.liveVoCatCache = info
                self?.applyStatus(lte: self?.loadLTEState(), vocat: info)
            }
        }.resume()
    }

    private func refreshStatus() {
        let lte = loadLTEState()
        let vocat = liveVoCatCache ?? loadVoCatInfo()
        applyStatus(lte: lte, vocat: vocat)
        fetchVoCatLiveDevice()
    }

    private func applyStatus(lte: LTEState?, vocat: VoCatInfo?) {
        latestLTE = lte
        latestVoCat = vocat

        let rawOp = normalizedProvider(lte?.provider ?? "")
        let displayOp: String
        if rawOp != "无运营商" {
            displayOp = rawOp
        } else if let vc = vocat, !vc.carrier.isEmpty {
            displayOp = vc.carrier
        } else {
            displayOp = "无运营商"
        }

        let vowifiReg = (vocat?.smsReady == true) || (vocat?.regStatus == "registered")
        if vowifiReg {
            let tag = displayOp == "无运营商" ? "VoWiFi" : "\(displayOp) · VoWiFi"
            statusItem.button?.title = " \(tag)"
            statusItem.button?.image = makeSignalImage(bars: 4, known: true)
        } else if lte?.connectionPhase == "connected" {
            let tag = displayOp == "无运营商" ? "4G 已连接" : "\(displayOp) · 4G"
            let bars: Int
            if let st = lte, st.signalKnown, st.signalBars > 0 {
                bars = st.signalBars
            } else if let vc = vocat, vc.signalDBm != nil {
                bars = vc.signalBars
            } else {
                bars = 3
            }
            statusItem.button?.title = " \(tag)"
            statusItem.button?.image = makeSignalImage(bars: bars, known: true)
        } else if vocat?.phase == "tunnel_ready" || vocat?.phase == "access_ready" {
            let tag = displayOp == "无运营商" ? "VoWiFi 连接中" : "\(displayOp) · 连接中"
            statusItem.button?.title = " \(tag)"
            statusItem.button?.image = makeSignalImage(bars: 2, known: true)
        } else if vocat?.radioRegistered == true {
            let mode = (vocat?.networkMode.isEmpty == false) ? vocat!.networkMode : "LTE"
            let tag = displayOp == "无运营商" ? mode : "\(displayOp) · \(mode)"
            statusItem.button?.title = " \(tag)"
            statusItem.button?.image = makeSignalImage(bars: vocat?.signalBars ?? 3, known: true)
        } else {
            let tag = displayOp == "无运营商" ? "蜂窝网络" : displayOp
            statusItem.button?.title = " \(tag)"
            statusItem.button?.image = makeSignalImage(bars: vocat?.signalBars ?? (lte?.signalBars ?? 0), known: (vocat?.signalDBm != nil) || (lte?.signalKnown ?? false))
        }

        panelVC.update(lte: lte, vocat: vocat, roamingAllowed: roamingAllowed, displayOp: displayOp)
    }

    private func sendHelperCommand(_ command: String) {
        guard FileManager.default.fileExists(atPath: commandsDir) else { return }
        let name = String(format: "%.0f", Date().timeIntervalSince1970 * 1000) + "-" + UUID().uuidString + ".command"
        let path = commandsDir + "/" + name
        try? (command + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func callVoCatDeviceAction(path: String, enabled: Bool, label: String) {
        guard let token = (try? String(contentsOfFile: vocatTokenPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            panelVC.showToast("缺少 VoCat API Token", isError: true)
            refreshStatus()
            return
        }
        let devID = latestVoCat?.deviceID ?? "usb-1199-9077"
        guard let url = URL(string: "\(vocatBaseURL)/api/devices/\(devID)/\(path)") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "PATCH"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["enabled": enabled])

        URLSession.shared.dataTask(with: req) { [weak self] _, resp, err in
            DispatchQueue.main.async {
                if let err = err {
                    self?.panelVC.showToast("✗ \(label)操作失败：\(err.localizedDescription)", isError: true)
                } else if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                    self?.panelVC.showToast("✗ \(label)请求被拒绝 (\(http.statusCode))", isError: true)
                } else {
                    self?.panelVC.showToast(enabled ? "✓ 已开启\(label)" : "✓ 已关闭\(label)")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    self?.refreshStatus()
                }
            }
        }.resume()
    }

    private func fetchVoCatESIMProfiles(showFeedback: Bool) {
        guard let token = (try? String(contentsOfFile: vocatTokenPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else { return }
        let devID = latestVoCat?.deviceID ?? "usb-1199-9077"
        guard let url = URL(string: "\(vocatBaseURL)/api/devices/\(devID)/esim/profiles") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 20
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        URLSession.shared.dataTask(with: req) { [weak self] data, _, err in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let err = err {
                    if showFeedback { self.panelVC.showToast("✗ 读取 eSIM 失败：\(err.localizedDescription)", isError: true) }
                    return
                }
                guard let data = data,
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let groups = root["data"] as? [[String: Any]] else {
                    if showFeedback { self.panelVC.showToast("✗ 未读取到 eSIM 列表", isError: true) }
                    return
                }
                var list: [VoCatESIMProfile] = []
                for g in groups {
                    let aidHex = (g["aidHex"] as? String) ?? ""
                    let profs = (g["profiles"] as? [[String: Any]]) ?? []
                    for p in profs {
                        let iccid = (p["iccid"] as? String) ?? ""
                        if iccid.isEmpty { continue }
                        let name = (p["name"] as? String) ?? ""
                        let provider = (p["serviceProviderName"] as? String) ?? ""
                        let state = (p["state"] as? Int) ?? 0
                        list.append(VoCatESIMProfile(iccid: iccid, aidHex: aidHex, name: name, provider: provider, enabled: state == 1))
                    }
                }
                self.cachedESIMProfiles = list
                self.esimLoadedOnce = true
                self.panelVC.updateESIMList(list, switching: false)
                if showFeedback {
                    self.panelVC.showToast("✓ 已刷新 \(list.count) 张 eSIM")
                }
            }
        }.resume()
    }

    private func switchVoCatESIM(_ profile: VoCatESIMProfile) {
        guard let token = (try? String(contentsOfFile: vocatTokenPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            panelVC.showToast("缺少 VoCat API Token", isError: true)
            return
        }
        esimSwitching = true
        panelVC.updateESIMList(cachedESIMProfiles, switching: true)
        panelVC.showToast("正在切换到 \(profile.displayTitle)，请稍候…")

        let devID = latestVoCat?.deviceID ?? "usb-1199-9077"
        guard let url = URL(string: "\(vocatBaseURL)/api/devices/\(devID)/esim/actions/switch") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "iccid": profile.iccid,
            "aidHex": profile.aidHex
        ])

        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.esimSwitching = false
                if let err = err {
                    self.panelVC.showToast("✗ 切卡失败：\(err.localizedDescription)", isError: true)
                    self.panelVC.updateESIMList(self.cachedESIMProfiles, switching: false)
                    return
                }
                if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                    var msg = "(\(http.statusCode))"
                    if let d = data, let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                       let e = j["error"] as? [String: Any], let m = e["message"] as? String {
                        msg = m
                    }
                    self.panelVC.showToast("✗ 切卡失败：\(msg)", isError: true)
                    self.panelVC.updateESIMList(self.cachedESIMProfiles, switching: false)
                    return
                }
                self.panelVC.showToast("✓ 已切换到 \(profile.displayTitle)")
                self.refreshStatus()
                self.fetchVoCatESIMProfiles(showFeedback: false)
            }
        }.resume()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
