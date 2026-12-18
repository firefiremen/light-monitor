// 轻监测 LightMonitor v1.2
// 原生 macOS 菜单栏监测工具：CPU / 内存 / 网络 / 磁盘 + 一键清理内存缓存。
// 无第三方依赖、无网络访问、无常驻特权助手。清理内存走系统自带 purge，
// 管理员密码只由 macOS 系统弹窗收取，本程序看不到、也不保存。

import AppKit
import Darwin
import Foundation
import ServiceManagement

// MARK: - 数据模型

struct Snapshot {
    var cpuPercent: Double = 0
    var chipTemp: Double? = nil    // CPU 簇传感器最高温 °C
    var gpuTemp: Double? = nil
    var ssdTemp: Double? = nil
    var batteryTemp: Double? = nil
    var memoryUsed: UInt64 = 0
    var memoryTotal: UInt64 = 0
    var appMemory: UInt64 = 0
    var wiredMemory: UInt64 = 0
    var compressedMemory: UInt64 = 0
    var cachedFiles: UInt64 = 0
    var freeMemory: UInt64 = 0
    var swapUsed: UInt64 = 0
    var swapTotal: UInt64 = 0
    var pressureText: String = "—"
    var diskUsed: UInt64 = 0
    var diskTotal: UInt64 = 0
    var downloadRate: Double = 0 // bytes/s
    var uploadRate: Double = 0   // bytes/s

    var memoryPercent: Double {
        guard memoryTotal > 0 else { return 0 }
        return Double(memoryUsed) / Double(memoryTotal) * 100
    }
    var diskPercent: Double {
        guard diskTotal > 0 else { return 0 }
        return Double(diskUsed) / Double(diskTotal) * 100
    }
}

// MARK: - 温度读取（IOHIDEventSystem，运行时解析私有符号，失败则降级为不显示）
//
// Apple 芯片把温度传感器暴露为 HID 服务（PrimaryUsagePage 0xff00 / PrimaryUsage 5），
// 普通用户进程可读，不需要管理员密码或特权助手。符号不在公开头文件里，
// 因此用 dlopen/dlsym 运行时解析：将来 macOS 改了接口，最坏只是温度不显示，程序照常启动。

final class TemperatureReader {
    private typealias ClientCreate = @convention(c) (UnsafeRawPointer?) -> UnsafeMutableRawPointer?
    private typealias SetMatching = @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?) -> Void
    private typealias CopyServices = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    private typealias CopyProperty = @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?) -> UnsafeMutableRawPointer?
    private typealias CopyEvent = @convention(c) (UnsafeMutableRawPointer?, Int64, Int32, Int64) -> UnsafeMutableRawPointer?
    private typealias GetFloat = @convention(c) (UnsafeMutableRawPointer?, UInt32) -> Double

    private var client: UnsafeMutableRawPointer?
    private var services: CFArray?
    private var entries: [(name: String, service: UnsafeMutableRawPointer)] = []
    private let copyEvent: CopyEvent
    private let getFloat: GetFloat

    init?() {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) else {
            return nil
        }
        func symbol<T>(_ name: String, as type: T.Type) -> T? {
            guard let pointer = dlsym(handle, name) else { return nil }
            return unsafeBitCast(pointer, to: T.self)
        }
        guard let create = symbol("IOHIDEventSystemClientCreate", as: ClientCreate.self),
              let setMatching = symbol("IOHIDEventSystemClientSetMatching", as: SetMatching.self),
              let copyServices = symbol("IOHIDEventSystemClientCopyServices", as: CopyServices.self),
              let copyProperty = symbol("IOHIDServiceClientCopyProperty", as: CopyProperty.self),
              let copyEvent = symbol("IOHIDServiceClientCopyEvent", as: CopyEvent.self),
              let getFloat = symbol("IOHIDEventGetFloatValue", as: GetFloat.self),
              let client = create(nil) else {
            return nil
        }
        self.copyEvent = copyEvent
        self.getFloat = getFloat
        self.client = client
        let matching = ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as NSDictionary
        setMatching(client, Unmanaged.passUnretained(matching).toOpaque())
        guard let servicesPointer = copyServices(client) else { return nil }
        let services = Unmanaged<CFArray>.fromOpaque(servicesPointer).takeRetainedValue()
        self.services = services
        let productKey = Unmanaged.passUnretained("Product" as NSString).toOpaque()
        for index in 0..<CFArrayGetCount(services) {
            guard let raw = CFArrayGetValueAtIndex(services, index) else { continue }
            let service = UnsafeMutableRawPointer(mutating: raw)
            var name = "Sensor \(index)"
            if let namePointer = copyProperty(service, productKey) {
                let value = Unmanaged<AnyObject>.fromOpaque(namePointer).takeRetainedValue()
                if let text = value as? String { name = text }
            }
            entries.append((name: name, service: service))
        }
        if entries.isEmpty { return nil }
    }

    /// 返回 [(传感器名, 摄氏度)]，已过滤明显异常值。
    func read() -> [(name: String, celsius: Double)] {
        var result: [(name: String, celsius: Double)] = []
        for entry in entries {
            // 事件类型 15 = 温度，字段 15 << 16
            guard let event = copyEvent(entry.service, 15, 0, 0) else { continue }
            let value = getFloat(event, UInt32(15 << 16))
            Unmanaged<AnyObject>.fromOpaque(event).release()
            guard value.isFinite, value > 10, value < 125 else { continue }
            result.append((name: entry.name, celsius: value))
        }
        return result
    }
}

// MARK: - 系统采样

final class Sampler {
    private lazy var temperatureReader = TemperatureReader()
    private var previousCPUTicks: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)?
    private var previousNetwork: (inBytes: UInt64, outBytes: UInt64, date: Date)?

    func sample() -> Snapshot {
        var snap = Snapshot()
        snap.cpuPercent = cpuPercent()
        fillTemperature(&snap)
        fillMemory(&snap)
        fillDisk(&snap)
        fillNetwork(&snap)
        return snap
    }

    private func cpuPercent() -> Double {
        var load = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &load) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, rebound, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        // cpu_ticks 顺序：user, system, idle, nice
        let current = (user: load.cpu_ticks.0, system: load.cpu_ticks.1,
                       idle: load.cpu_ticks.2, nice: load.cpu_ticks.3)
        defer { previousCPUTicks = current }
        guard let prev = previousCPUTicks else { return 0 }
        let user = Double(current.user &- prev.user)
        let system = Double(current.system &- prev.system)
        let idle = Double(current.idle &- prev.idle)
        let nice = Double(current.nice &- prev.nice)
        let total = user + system + idle + nice
        guard total > 0 else { return 0 }
        return min(100, max(0, (user + system + nice) / total * 100))
    }

    private func fillTemperature(_ snap: inout Snapshot) {
        guard let reader = temperatureReader else { return }
        var chip: [Double] = []
        var gpu: [Double] = []
        for sensor in reader.read() {
            let name = sensor.name
            if name.contains("tcal") { continue } // 校准参考值，恒定约 52°C，不是真实温度
            if name.contains("pACC") || name.contains("eACC") || name.contains("PMU tdie") {
                chip.append(sensor.celsius)
            } else if name.contains("GPU") {
                gpu.append(sensor.celsius)
            } else if name.contains("NAND") {
                snap.ssdTemp = sensor.celsius
            } else if name.lowercased().contains("battery") || name.contains("gas gauge") {
                snap.batteryTemp = sensor.celsius
            }
        }
        snap.chipTemp = chip.max()
        snap.gpuTemp = gpu.max()
    }

    private func fillMemory(_ snap: inout Snapshot) {
        snap.memoryTotal = ProcessInfo.processInfo.physicalMemory
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, rebound, &count)
            }
        }
        if kr == KERN_SUCCESS {
            let page = UInt64(max(1, sysconf(_SC_PAGESIZE)))
            let purgeable = UInt64(stats.purgeable_count)
            let internalPages = UInt64(stats.internal_page_count)
            let appPages = internalPages > purgeable ? internalPages - purgeable : internalPages
            snap.appMemory = appPages * page
            snap.wiredMemory = UInt64(stats.wire_count) * page
            snap.compressedMemory = UInt64(stats.compressor_page_count) * page
            // 与活动监视器口径接近：已用 = 应用内存 + 联动内存 + 已压缩
            snap.memoryUsed = snap.appMemory + snap.wiredMemory + snap.compressedMemory
            snap.cachedFiles = UInt64(stats.external_page_count) * page
            snap.freeMemory = UInt64(stats.free_count) * page
        }
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 {
            snap.swapUsed = usage.xsu_used
            snap.swapTotal = usage.xsu_total
        }
        var level: Int32 = 0
        var levelSize = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &levelSize, nil, 0) == 0 {
            switch level {
            case 1: snap.pressureText = "正常"
            case 2: snap.pressureText = "警告"
            case 4: snap.pressureText = "严重"
            default: snap.pressureText = "正常"
            }
        }
    }

    private func fillDisk(_ snap: inout Snapshot) {
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: "/") {
            let total = (attrs[.systemSize] as? NSNumber)?.uint64Value ?? 0
            let free = (attrs[.systemFreeSize] as? NSNumber)?.uint64Value ?? 0
            snap.diskTotal = total
            snap.diskUsed = total > free ? total - free : 0
        }
    }

    private func fillNetwork(_ snap: inout Snapshot) {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let start = first else { return }
        defer { freeifaddrs(start) }
        var inBytes: UInt64 = 0
        var outBytes: UInt64 = 0
        var seen = Set<String>()
        var pointer: UnsafeMutablePointer<ifaddrs>? = start
        while let current = pointer {
            let entry = current.pointee
            pointer = entry.ifa_next
            guard let address = entry.ifa_addr,
                  Int32(address.pointee.sa_family) == AF_LINK,
                  let dataPointer = entry.ifa_data else { continue }
            let name = String(cString: entry.ifa_name)
            // 跳过回环和虚拟隧道，避免和物理网卡重复计数
            if name == "lo0" || name.hasPrefix("utun") || name.hasPrefix("awdl")
                || name.hasPrefix("llw") || name.hasPrefix("bridge") { continue }
            if seen.contains(name) { continue }
            seen.insert(name)
            let data = dataPointer.assumingMemoryBound(to: if_data.self).pointee
            inBytes += UInt64(data.ifi_ibytes)
            outBytes += UInt64(data.ifi_obytes)
        }
        let now = Date()
        defer { previousNetwork = (inBytes, outBytes, now) }
        guard let prev = previousNetwork else { return }
        let seconds = now.timeIntervalSince(prev.date)
        guard seconds > 0.2 else { return }
        // if_data 计数是 32 位，溢出回绕时按回绕差值算；接口重置则记 0
        func delta(_ current: UInt64, _ previous: UInt64) -> Double {
            if current >= previous { return Double(current - previous) }
            let wrapped = current + (UInt64(UInt32.max) + 1) - previous
            return wrapped < 2_000_000_000 ? Double(wrapped) : 0
        }
        snap.downloadRate = delta(inBytes, prev.inBytes) / seconds
        snap.uploadRate = delta(outBytes, prev.outBytes) / seconds
    }
}

// MARK: - 格式化

func formatBytes(_ bytes: UInt64) -> String {
    let gb = Double(bytes) / 1_073_741_824
    if gb >= 1 { return String(format: "%.2f GB", gb) }
    let mb = Double(bytes) / 1_048_576
    if mb >= 1 { return String(format: "%.0f MB", mb) }
    return String(format: "%.0f KB", Double(bytes) / 1024)
}

func formatRate(_ bytesPerSecond: Double) -> String {
    if bytesPerSecond >= 1_048_576 {
        return String(format: "%.1f MB/s", bytesPerSecond / 1_048_576)
    }
    if bytesPerSecond >= 1024 {
        return String(format: "%.0f KB/s", bytesPerSecond / 1024)
    }
    return "0 KB/s"
}

func formatUptime(_ seconds: TimeInterval) -> String {
    let days = Int(seconds) / 86_400
    let hours = (Int(seconds) % 86_400) / 3600
    let minutes = (Int(seconds) % 3600) / 60
    if days > 0 { return "\(days) 天 \(hours) 小时" }
    if hours > 0 { return "\(hours) 小时 \(minutes) 分" }
    return "\(minutes) 分钟"
}

// MARK: - 进度条

final class BarView: NSView {
    var fraction: Double = 0 { didSet { needsDisplay = true } }
    var barColor: NSColor = .systemBlue { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        let background = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        NSColor.separatorColor.withAlphaComponent(0.5).setFill()
        background.fill()
        let width = bounds.width * CGFloat(min(1, max(0, fraction)))
        guard width > 0 else { return }
        let fillRect = NSRect(x: 0, y: 0, width: max(width, bounds.height), height: bounds.height)
        let fill = NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius)
        barColor.setFill()
        fill.fill()
    }
}

// MARK: - 主界面

/// 卡片容器：圆角 14、细描边、语义底色，深浅色自动适配。
final class CardView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.borderWidth = 1
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }
    private func updateColors() {
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }
}


final class AppDelegate: NSObject, NSApplicationDelegate {
    private let sampler = Sampler()
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var timer: Timer?
    private var tickCount = 0
    private var latest = Snapshot()
    private var isPurging = false
    private var isLoadingTop = false

    private var cpuValueLabel: NSTextField!
    private var cpuBar: BarView!
    private var tempDetailLabel: NSTextField!
    private var chipTempLabel: NSTextField!
    private var thermalPillLabel: NSTextField!
    private var thermalPillView: NSView!
    private var memoryValueLabel: NSTextField!
    private var memoryBar: BarView!
    private var memoryDetailLabel: NSTextField!
    private var networkLabel: NSTextField!
    private var diskValueLabel: NSTextField!
    private var diskBar: BarView!
    private var systemLabel: NSTextField!
    private var topLabel: NSTextField!
    private var statusLabel: NSTextField!
    private var purgeButton: NSButton!
    private var loginButton: NSButton!

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        buildPopover()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.title = "CPU --%  MEM --%"
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            button.target = self
            button.action = #selector(togglePopover(_:))
        }
        refresh()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    // MARK: 界面搭建（固定布局，340 × 692）

    private func makeLabel(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                           color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        return label
    }

    private func buildPopover() {
        // 设计令牌（参照 Apple DESIGN.md：单一强调色、无装饰渐变、8pt 间距阶梯、圆角 14）
        let width: CGFloat = 360
        let height: CGFloat = 720
        let margin: CGFloat = 16
        let inner = width - margin * 2
        let pad: CGFloat = 14

        let content = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        var y = height - margin
        func place(_ view: NSView, _ viewHeight: CGFloat, gap: CGFloat = 12) {
            y -= viewHeight
            view.frame = NSRect(x: margin, y: y, width: inner, height: viewHeight)
            content.addSubview(view)
            y -= gap
        }
        func inCard(_ card: NSView, _ view: NSView, x: CGFloat, top: CGFloat, w: CGFloat, h: CGFloat) {
            view.frame = NSRect(x: x, y: card.bounds.height - top - h, width: w, height: h)
            card.addSubview(view)
        }
        func icon(_ symbol: String, tint: NSColor = .systemTeal) -> NSImageView {
            let view = NSImageView()
            view.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            view.contentTintColor = tint
            view.imageScaling = .scaleProportionallyUpOrDown
            return view
        }
        func sectionLabel(_ text: String) -> NSTextField {
            makeLabel(text, size: 11, weight: .semibold, color: .secondaryLabelColor)
        }
        func bigNumber(_ text: String, size: CGFloat = 26) -> NSTextField {
            let label = makeLabel(text, size: size, weight: .semibold)
            label.font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
            return label
        }

        // 头部：图标 + 标题 + 热状态胶囊
        let header = NSView()
        place(header, 46)
        let iconBox = NSView(frame: NSRect(x: 0, y: 3, width: 40, height: 40))
        iconBox.wantsLayer = true
        iconBox.layer?.backgroundColor = NSColor.systemTeal.cgColor
        iconBox.layer?.cornerRadius = 11
        header.addSubview(iconBox)
        let headerIcon = icon("speedometer", tint: .white)
        headerIcon.frame = NSRect(x: 8, y: 8, width: 24, height: 24)
        iconBox.addSubview(headerIcon)
        let titleLabel = makeLabel("轻监测", size: 17, weight: .bold)
        titleLabel.frame = NSRect(x: 52, y: 24, width: 160, height: 22)
        header.addSubview(titleLabel)
        let subtitleLabel = makeLabel("菜单栏系统监测 · Designed by 火火", size: 11, color: .secondaryLabelColor)
        subtitleLabel.frame = NSRect(x: 52, y: 6, width: 220, height: 16)
        header.addSubview(subtitleLabel)
        let pill = NSView(frame: NSRect(x: inner - 92, y: 11, width: 92, height: 24))
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 12
        pill.layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.15).cgColor
        header.addSubview(pill)
        thermalPillLabel = makeLabel("● 热状态正常", size: 11, weight: .medium, color: .systemGreen)
        thermalPillLabel.alignment = .center
        thermalPillLabel.frame = NSRect(x: 0, y: 4, width: 92, height: 16)
        pill.addSubview(thermalPillLabel)
        thermalPillView = pill

        // CPU + 温度卡
        let cpuCard = CardView()
        place(cpuCard, 114)
        inCard(cpuCard, icon("cpu"), x: pad, top: 12, w: 16, h: 16)
        inCard(cpuCard, sectionLabel("CPU 使用率"), x: pad + 22, top: 12, w: 120, h: 16)
        let chipTitle = sectionLabel("芯片温度")
        chipTitle.alignment = .right
        inCard(cpuCard, chipTitle, x: inner - pad - 120, top: 12, w: 120, h: 16)
        cpuValueLabel = bigNumber("--%")
        inCard(cpuCard, cpuValueLabel, x: pad, top: 34, w: 150, h: 34)
        chipTempLabel = bigNumber("--°C")
        chipTempLabel.alignment = .right
        inCard(cpuCard, chipTempLabel, x: inner - pad - 150, top: 34, w: 150, h: 34)
        cpuBar = BarView()
        cpuBar.barColor = .systemTeal
        inCard(cpuCard, cpuBar, x: pad, top: 76, w: inner - pad * 2, h: 8)
        tempDetailLabel = makeLabel("温度读取中…", size: 11, color: .secondaryLabelColor)
        inCard(cpuCard, tempDetailLabel, x: pad, top: 90, w: inner - pad * 2, h: 16)

        // 内存卡
        let memoryCard = CardView()
        place(memoryCard, 196)
        inCard(memoryCard, icon("memorychip"), x: pad, top: 12, w: 16, h: 16)
        inCard(memoryCard, sectionLabel("内存使用率"), x: pad + 22, top: 12, w: 120, h: 16)
        let memoryHint = sectionLabel("应用 + 联动 + 已压缩")
        memoryHint.alignment = .right
        inCard(memoryCard, memoryHint, x: inner - pad - 150, top: 12, w: 150, h: 16)
        memoryValueLabel = bigNumber("--%", size: 22)
        inCard(memoryCard, memoryValueLabel, x: pad, top: 34, w: inner - pad * 2, h: 34)
        memoryBar = BarView()
        memoryBar.barColor = .systemGreen
        inCard(memoryCard, memoryBar, x: pad, top: 76, w: inner - pad * 2, h: 8)
        memoryDetailLabel = makeLabel("", size: 11.5, color: .secondaryLabelColor)
        memoryDetailLabel.maximumNumberOfLines = 2
        memoryDetailLabel.lineBreakMode = .byWordWrapping
        inCard(memoryCard, memoryDetailLabel, x: pad, top: 90, w: inner - pad * 2, h: 32)
        purgeButton = NSButton(title: "清理内存（释放缓存文件）", target: self, action: #selector(purgeMemory))
        purgeButton.bezelStyle = .rounded
        purgeButton.controlSize = .large
        purgeButton.bezelColor = .systemTeal
        purgeButton.contentTintColor = .white
        purgeButton.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        inCard(memoryCard, purgeButton, x: pad, top: 128, w: inner - pad * 2, h: 34)
        statusLabel = makeLabel("清理只释放文件缓存，不强杀应用；会弹系统管理员密码框。",
                                size: 10.5, color: .secondaryLabelColor)
        statusLabel.maximumNumberOfLines = 2
        statusLabel.lineBreakMode = .byWordWrapping
        inCard(memoryCard, statusLabel, x: pad, top: 166, w: inner - pad * 2, h: 26)

        // 网络 + 磁盘并排小卡
        let rowWidth = (inner - 12) / 2
        let networkCard = CardView()
        networkCard.frame = NSRect(x: margin, y: y - 88, width: rowWidth, height: 88)
        content.addSubview(networkCard)
        let diskCard = CardView()
        diskCard.frame = NSRect(x: margin + rowWidth + 12, y: y - 88, width: rowWidth, height: 88)
        content.addSubview(diskCard)
        y -= 88 + 12

        inCard(networkCard, icon("arrow.up.arrow.down"), x: pad, top: 12, w: 16, h: 16)
        inCard(networkCard, sectionLabel("网络"), x: pad + 22, top: 12, w: 80, h: 16)
        networkLabel = makeLabel("↓ --\n↑ --", size: 13, weight: .medium)
        networkLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        networkLabel.maximumNumberOfLines = 2
        inCard(networkCard, networkLabel, x: pad, top: 34, w: rowWidth - pad * 2, h: 42)

        inCard(diskCard, icon("internaldrive"), x: pad, top: 12, w: 16, h: 16)
        inCard(diskCard, sectionLabel("磁盘"), x: pad + 22, top: 12, w: 80, h: 16)
        diskValueLabel = makeLabel("--", size: 13, weight: .medium)
        diskValueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        diskValueLabel.maximumNumberOfLines = 2
        diskValueLabel.lineBreakMode = .byWordWrapping
        inCard(diskCard, diskValueLabel, x: pad, top: 34, w: rowWidth - pad * 2, h: 32)
        diskBar = BarView()
        diskBar.barColor = .systemGray
        inCard(diskCard, diskBar, x: pad, top: 70, w: rowWidth - pad * 2, h: 8)

        // 进程卡
        let processCard = CardView()
        place(processCard, 116)
        inCard(processCard, icon("list.bullet"), x: pad, top: 12, w: 16, h: 16)
        inCard(processCard, sectionLabel("占用内存最高的进程（同名合并）"), x: pad + 22, top: 12, w: 240, h: 16)
        topLabel = makeLabel("打开面板后读取…", size: 11.5, color: .secondaryLabelColor)
        topLabel.maximumNumberOfLines = 5
        topLabel.lineBreakMode = .byTruncatingTail
        topLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        inCard(processCard, topLabel, x: pad, top: 34, w: inner - pad * 2, h: 74)

        systemLabel = makeLabel("", size: 11, color: .secondaryLabelColor)
        systemLabel.alignment = .center
        place(systemLabel, 16, gap: 10)

        // 底部三按钮一行
        let buttonWidth = (inner - 16) / 3
        let activityButton = NSButton(title: "活动监视器", target: self, action: #selector(openActivityMonitor))
        loginButton = NSButton(title: "开机自启", target: self, action: #selector(toggleLoginItem))
        let quitButton = NSButton(title: "退出", target: self, action: #selector(quit))
        let bottomButtons: [NSButton] = [activityButton, loginButton, quitButton]
        for (index, button) in bottomButtons.enumerated() {
            button.bezelStyle = .rounded
            button.frame = NSRect(x: margin + CGFloat(index) * (buttonWidth + 8),
                                  y: y - 28, width: buttonWidth, height: 28)
            content.addSubview(button)
        }

        let controller = NSViewController()
        controller.view = content
        popover = NSPopover()
        popover.contentViewController = controller
        popover.contentSize = NSSize(width: width, height: height)
        popover.behavior = .transient
        popover.animates = true
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            refresh()
            loadTopProcesses()
            updateLoginButton()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    // MARK: 刷新

    private func refresh() {
        latest = sampler.sample()
        tickCount += 1
        let cpu = Int(latest.cpuPercent.rounded())
        let mem = Int(latest.memoryPercent.rounded())
        if let button = statusItem.button {
            var text = "CPU \(cpu)%  MEM \(mem)%"
            if let chip = latest.chipTemp {
                text = "CPU \(cpu)% \(Int(chip.rounded()))°C  MEM \(mem)%"
            }
            let attributed = NSMutableAttributedString(
                string: text,
                attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)])
            let fullRange = NSRange(location: 0, length: (text as NSString).length)
            if mem >= 88 || cpu >= 90 || (latest.chipTemp ?? 0) >= 95 {
                attributed.addAttribute(.foregroundColor, value: NSColor.systemRed, range: fullRange)
            } else if mem >= 80 || (latest.chipTemp ?? 0) >= 85 {
                attributed.addAttribute(.foregroundColor, value: NSColor.systemOrange, range: fullRange)
            }
            button.attributedTitle = attributed
        }
        cpuValueLabel.stringValue = "\(cpu)%"
        if let chip = latest.chipTemp {
            chipTempLabel.stringValue = "\(Int(chip.rounded()))°C"
            chipTempLabel.textColor = chip >= 95 ? .systemRed : (chip >= 85 ? .systemOrange : .labelColor)
        } else {
            chipTempLabel.stringValue = "—"
            chipTempLabel.textColor = .secondaryLabelColor
        }
        var tempParts: [String] = []
        if let gpu = latest.gpuTemp { tempParts.append("GPU \(Int(gpu.rounded()))°C") }
        if let ssd = latest.ssdTemp { tempParts.append("SSD \(Int(ssd.rounded()))°C") }
        if let battery = latest.batteryTemp { tempParts.append("电池 \(Int(battery.rounded()))°C") }
        tempDetailLabel.stringValue = tempParts.isEmpty
            ? "未读到温度传感器（热状态见面板底部）"
            : tempParts.joined(separator: " · ")
        cpuBar.fraction = latest.cpuPercent / 100
        cpuBar.barColor = latest.cpuPercent >= 90 ? .systemRed
            : (latest.cpuPercent >= 70 ? .systemOrange : .systemTeal)
        memoryValueLabel.stringValue =
            "\(mem)%   \(formatBytes(latest.memoryUsed)) / \(formatBytes(latest.memoryTotal))"
        memoryBar.fraction = latest.memoryPercent / 100
        memoryBar.barColor = latest.memoryPercent >= 88 ? .systemRed
            : (latest.memoryPercent >= 80 ? .systemOrange : .systemGreen)
        memoryDetailLabel.stringValue =
            "应用 \(formatBytes(latest.appMemory)) · 联动 \(formatBytes(latest.wiredMemory)) · 已压缩 \(formatBytes(latest.compressedMemory))\n"
            + "缓存 \(formatBytes(latest.cachedFiles)) · 空闲 \(formatBytes(latest.freeMemory)) · 压力 \(latest.pressureText) · 交换 \(formatBytes(latest.swapUsed))"
        networkLabel.stringValue =
            "↓ \(formatRate(latest.downloadRate))\n↑ \(formatRate(latest.uploadRate))"
        diskValueLabel.stringValue =
            "\(Int(latest.diskPercent.rounded()))% · \(formatBytes(latest.diskUsed)) / \(formatBytes(latest.diskTotal))"
        diskBar.fraction = latest.diskPercent / 100
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "正常"
        case .fair: thermal = "偏热"
        case .serious: thermal = "较热"
        case .critical: thermal = "过热"
        @unknown default: thermal = "—"
        }
        let thermalColor: NSColor = thermal == "正常" ? .systemGreen
            : (thermal == "偏热" ? .systemOrange : .systemRed)
        thermalPillLabel.stringValue = "● 热状态\(thermal)"
        thermalPillLabel.textColor = thermalColor
        thermalPillView.layer?.backgroundColor = thermalColor.withAlphaComponent(0.15).cgColor
        systemLabel.stringValue =
            "已运行 \(formatUptime(ProcessInfo.processInfo.systemUptime)) · 每 2 秒刷新 · 无网络 · 无特权助手"
        if popover.isShown && tickCount % 3 == 0 {
            loadTopProcesses()
        }
    }

    private func loadTopProcesses() {
        if isLoadingTop { return }
        isLoadingTop = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let text = Self.topProcessesText()
            DispatchQueue.main.async {
                self?.isLoadingTop = false
                self?.topLabel.stringValue = text
            }
        }
    }

    private static func topProcessesText() -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "rss=,pcpu=,comm="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return "读取进程失败"
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let output = String(data: data, encoding: .utf8) else { return "读取进程失败" }
        var totals: [String: (rssKB: Int64, cpu: Double)] = [:]
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, let rss = Int64(parts[0]), let cpu = Double(parts[1]) else { continue }
            var name = (String(parts[2]) as NSString).lastPathComponent
            if let helperRange = name.range(of: " Helper") {
                name = String(name[..<helperRange.lowerBound])
            }
            if name.isEmpty || name == "ps" { continue }
            var entry = totals[name] ?? (0, 0)
            entry.rssKB += rss
            entry.cpu += cpu
            totals[name] = entry
        }
        let top = totals.sorted { $0.value.rssKB > $1.value.rssKB }.prefix(5)
        if top.isEmpty { return "暂无数据" }
        return top.map { item in
            let bytes = UInt64(max(0, item.value.rssKB)) * 1024
            return "\(item.key)  \(formatBytes(bytes)) · CPU \(String(format: "%.1f", item.value.cpu))%"
        }.joined(separator: "\n")
    }

    // MARK: 清理内存

    @objc private func purgeMemory() {
        if isPurging { return }
        isPurging = true
        purgeButton.isEnabled = false
        purgeButton.title = "清理中…"
        let cachedBefore = latest.cachedFiles
        statusLabel.stringValue = "正在清理，系统弹窗里输入管理员密码（本工具看不到密码）。"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e",
                "do shell script \"/bin/sync; /usr/sbin/purge\" with administrator privileges"]
            let errorPipe = Pipe()
            process.standardOutput = Pipe()
            process.standardError = errorPipe
            var failure: String?
            do {
                try process.run()
                let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if process.terminationStatus != 0 {
                    failure = String(data: errorData, encoding: .utf8) ?? "未知错误"
                }
            } catch {
                failure = error.localizedDescription
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isPurging = false
                self.purgeButton.isEnabled = true
                self.purgeButton.title = "清理内存（释放缓存文件）"
                if let failure {
                    if failure.contains("-128") || failure.lowercased().contains("cancel") {
                        self.statusLabel.stringValue = "已取消，未清理。"
                    } else {
                        let firstLine = failure.split(separator: "\n").first.map(String.init) ?? failure
                        self.statusLabel.stringValue = "清理失败：\(firstLine)"
                    }
                    return
                }
                self.refresh()
                let cachedAfter = self.latest.cachedFiles
                if cachedBefore > cachedAfter {
                    let freed = cachedBefore - cachedAfter
                    self.statusLabel.stringValue =
                        "清理完成：缓存文件减少 \(formatBytes(freed))，现在 \(formatBytes(cachedAfter))。缓存会按需重建，属正常。"
                } else {
                    self.statusLabel.stringValue =
                        "清理完成：缓存变化不明显（现在 \(formatBytes(cachedAfter))）。应用内存不会被强行释放。"
                }
                self.loadTopProcesses()
            }
        }
    }

    // MARK: 其他按钮

    @objc private func openActivityMonitor() {
        NSWorkspace.shared.open(
            URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
    }

    private func updateLoginButton() {
        let enabled = SMAppService.mainApp.status == .enabled
        loginButton.title = enabled ? "自启：开" : "自启：关"
    }

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                statusLabel.stringValue = "已关闭开机自启。"
            } else {
                try SMAppService.mainApp.register()
                statusLabel.stringValue = "已开启开机自启。"
            }
        } catch {
            statusLabel.stringValue = "开机自启设置失败：\(error.localizedDescription)"
        }
        updateLoginButton()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
