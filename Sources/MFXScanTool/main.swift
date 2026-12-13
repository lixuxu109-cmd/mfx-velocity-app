import Foundation
import CoreBluetooth

// MFXScanTool — 最小可用 BLE 探针工具（硬件联调用）。
//
// 协议无关：发现设备的完整 GATT 树，订阅所有 notify 特征，把收到的
// 原始通知 payload 以带时间戳的十六进制行打到 stdout 并落盘。
// 抓到的字节就是协议逆向的输入（见 REVERSE_ENGINEERING.md）。
//
// 用法：
//   swift run MFXScanTool                        # 扫描 8 秒，打印设备表
//   swift run MFXScanTool --connect 0            # 连接表中 0 号设备，dump 帧 30 秒
//   swift run MFXScanTool --connect MFX --duration 60 --out cap.bin

final class Probe: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    enum Phase { case idle, scanning, connecting, discovering, capturing, finished }

    private var central: CBCentralManager!
    private(set) var peripherals: [CBPeripheral] = []

    private var target: CBPeripheral?
    private var pendingServices = 0
    private var notifyTotal = 0
    private var subscribedCount = 0
    private var readableChars: [CBCharacteristic] = []  // 可读特征，抓帧期间周期性重读
    private var writableChars: [CBCharacteristic] = []  // 可写特征全集（含不可读的）
    private var captureHandle: FileHandle?
    private var captureURL: URL?
    private var frames = 0
    private var bytesWritten = 0
    private var phase: Phase = .idle
    private var timers: [Timer] = []

    private let scanSeconds: Double
    private let connectArg: String?
    private let captureSeconds: Double
    private let pollInterval: Double
    private let writeSpec: String?
    private let outPath: String

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    init(scanSeconds: Double, connectArg: String?, captureSeconds: Double, pollInterval: Double, writeSpec: String?, outPath: String) {
        self.scanSeconds = scanSeconds
        self.connectArg = connectArg
        self.captureSeconds = captureSeconds
        self.pollInterval = pollInterval
        self.writeSpec = writeSpec
        self.outPath = outPath
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: lifecycle

    func start() {
        switch central.state {
        case .poweredOn:
            beginScan()
        case .unauthorized:
            print("❌ 蓝牙权限未授权：请到 系统设置 > 隐私与安全性 > 蓝牙 允许终端/此工具。")
            exit(1)
        case .unsupported, .resetting:
            print("❌ 蓝牙不可用（状态: \(central.state.rawValue)）。")
            exit(1)
        default:
            // .unknown / .poweredOff：等 poweredOn，10 秒超时
            schedule(10) { [weak self] in
                guard let self, self.phase == .idle else { return }
                print("❌ 等待蓝牙开机超时（状态: \(self.central.state.rawValue)）。")
                exit(1)
            }
        }
    }

    private func beginScan() {
        phase = .scanning
        print("🔍 扫描外设 \(Int(scanSeconds)) 秒（请确保 MFX 设备开机并在范围内）…")
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        schedule(scanSeconds) { [weak self] in self?.stopScan() }
    }

    private func stopScan() {
        guard phase == .scanning else { return }
        central.stopScan()
        print("""
        📋 发现 \(self.peripherals.count) 个外设：

        #  名称                          设备 UUID
        \(table())
        """)
        if let connectArg {
            pickTarget(connectArg)
        } else {
            print("👋 未指定 --connect，仅扫描结束。")
            exit(0)
        }
    }

    private func pickTarget(_ arg: String) {
        if let index = Int(arg), peripherals.indices.contains(index) {
            target = peripherals[index]
        } else if let match = peripherals.first(where: {
            ($0.name ?? "").localizedCaseInsensitiveContains(arg)
        }) {
            target = match
        } else {
            print("❌ --connect \(arg)：没有匹配的设备（看上面的表）。")
            exit(1)
        }
        print("🎯 连接：\(displayName(target!))")
        central.connect(target!, options: nil)
        phase = .connecting
    }

    private func beginCapture() {
        phase = .capturing
        do {
            captureURL = URL(fileURLWithPath: outPath)
            if !FileManager.default.fileExists(atPath: outPath) {
                FileManager.default.createFile(atPath: outPath, contents: nil)
            }
            captureHandle = try FileHandle(forWritingTo: captureURL!)
        } catch {
            print("❌ 无法创建抓帧文件 \(outPath)：\(error.localizedDescription)")
            exit(1)
        }
        print("📥 订阅完成，开始抓帧 \(Int(captureSeconds)) 秒 → \(outPath)（Ctrl+C 提前结束）")
        // 激活写：连接后按序写入候选命令（推测官方 App 靠写命令激活数据流）
        if let spec = writeSpec, let peripheral = target {
            let writePairs = spec.split(separator: ",").compactMap { pair -> (CBCharacteristic, Data)? in
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { return nil }
                let data = Data(kv[1].unicodeScalars.compactMap { UInt8(String($0), radix: 16) })
                let short = String(kv[0]).uppercased()
                guard let char = writableChars.first(where: {
                    $0.uuid.uuidString.uppercased().hasPrefix(short)
                }) ?? readableChars.first(where: {
                    $0.uuid.uuidString.uppercased().hasPrefix("9949" + short)
                }) else {
                    print("⚠️ --write：找不到特征 \(short)，跳过。")
                    return nil
                }
                return (char, data)
            }
            var delay: Double = 0
            for (char, data) in writePairs {
                let hex = data.map { String(format: "%02x", $0) }.joined()
                schedule(delay) {
                    print("✍️ [\(Int(Date().timeIntervalSince1970))] 写入 \(char.uuid) ← \(hex)")
                    peripheral.writeValue(data, for: char, type: .withResponse)
                }
                delay += 4
            }
        }
        schedule(captureSeconds) { [weak self] in self?.finishCapture() }
        // read 轮询模式：每 pollInterval 秒重读所有可读特征
        if !readableChars.isEmpty {
            let poll = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
                guard let self, let peripheral = self.target, peripheral.state == .connected else { return }
                for char in self.readableChars { peripheral.readValue(for: char) }
            }
            timers.append(poll)
            // 心跳：每 5 秒报一次活着的抓帧进度
            let hb = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                guard let self, self.phase == .capturing else { return }
                print("⏱ \(Self.timeFormatter.string(from: Date())) 抓帧中… 已 \(self.frames) 帧 / \(self.bytesWritten) 字节")
            }
            timers.append(hb)
        }
    }

    private func finishCapture() {
        guard phase == .capturing else { return }
        phase = .finished
        captureHandle?.closeFile()
        print("""
        ✅ 结束：共 \(frames) 帧 / \(bytesWritten) 字节，文件：\(outPath)
        下一步：把该文件喂给协议逆向（REVERSE_ENGINEERING.md 步骤 5）。
        """)
        exit(0)
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn && phase == .idle {
            start()
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        guard !peripherals.contains(where: { $0.identifier == peripheral.identifier }) else { return }
        peripherals.append(peripheral)
        print("   + \(displayName(peripheral))  \(peripheral.identifier.uuidString)  \(RSSI.intValue) dBm")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        print("📶 已连接 \(displayName(peripheral))，发现服务…")
        phase = .discovering
        peripheral.delegate = self
        pendingServices = 1
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        bail("连接失败：\(error?.localizedDescription ?? "未知错误")")
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        if phase == .capturing || phase == .discovering {
            bail("设备断开连接：\(error?.localizedDescription ?? "未知原因")")
        }
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error { bail("发现服务失败：\(error.localizedDescription)") }
        guard let services = peripheral.services, !services.isEmpty else {
            // CoreBluetooth 有时在回调返回后才填充 peripheral.services；
            // 短暂等待后重试，避免在此提前退出错过整个 GATT 树。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let services = peripheral.services, !services.isEmpty else {
                    self?.bail("设备没有任何服务。")
                    return
                }
                self?.startCharacteristicDiscovery(peripheral, services: services)
            }
            return
        }
        startCharacteristicDiscovery(peripheral, services: services)
    }

    private func startCharacteristicDiscovery(_ peripheral: CBPeripheral,
                                              services: [CBService]) {
        pendingServices = services.count
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        if let error { print("⚠️ 服务 \(service.uuid) 特征发现失败：\(error.localizedDescription)") }
        let chars = service.characteristics ?? []
        print("""
        🧩 服务 \(service.uuid)（\(chars.count) 个特征）：
        \(characteristicTable(chars))
        """)
        var notifyChars: [CBCharacteristic] = []
        var readChars: [CBCharacteristic] = []
        for char in chars where char.properties.contains(.read) { readChars.append(char) }
        for char in chars where char.properties.contains(.notify) ||
            char.properties.contains(.indicate) { notifyChars.append(char) }
        writableChars.append(contentsOf: chars.filter {
            $0.properties.contains(.write) || $0.properties.contains(.writeWithoutResponse)
        })
        readableChars.append(contentsOf: readChars)
        // 立即读一次所有可读特征（数据可能走 read 而非 notify）
        for char in readChars { peripheral.readValue(for: char) }
        if notifyChars.isEmpty && readChars.isEmpty {
            print("⚠️ 该服务既无 notify 也无可读特征。")
            pendingServices -= 1
            if pendingServices == 0 { bail("没有任何 notify 或可读特征，无法抓帧。") }
            return;
        }
        if notifyChars.isEmpty {
            print("ℹ️ 该服务无可 notify 特征，依赖 read 轮询（已读一次）。")
        }
        notifyTotal += notifyChars.count
        for char in notifyChars {
            peripheral.setNotifyValue(true, for: char)
        }
        pendingServices -= 1
        if pendingServices == 0 && phase == .discovering {
            if notifyTotal > 0 {
                // 订阅确认在 didUpdateNotificationStateFor 里到达
            } else if !readableChars.isEmpty {
                beginCapture()  // 无 notify：靠 read 轮询
            } else {
                bail("没有任何 notify 或可读特征，无法抓帧。")
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error {
            print("⚠️ 写入 \(characteristic.uuid) 失败：\(error.localizedDescription)")
        } else {
            print("✍️✅ 写入确认 \(characteristic.uuid)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error {
            print("⚠️ 订阅 \(characteristic.uuid) 失败：\(error.localizedDescription)")
            notifyTotal -= 1
        } else if characteristic.isNotifying {
            subscribedCount += 1
        }
        if subscribedCount == notifyTotal && notifyTotal > 0 && phase == .discovering {
            beginCapture()
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error {
            print("⚠️ \(characteristic.uuid) 通知出错：\(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value, !data.isEmpty else { return }
        frames += 1
        if let handle = captureHandle {
            do {
                try handle.write(contentsOf: data)
                bytesWritten += data.count
            } catch {
                print("⚠️ 写入抓帧文件失败：\(error.localizedDescription)")
            }
        }
        print("\(Self.timeFormatter.string(from: Date())) \(characteristic.uuid) len=\(data.count)  \(hex(data))")
    }

    // MARK: helpers

    private func displayName(_ p: CBPeripheral) -> String {
        p.name ?? p.identifier.uuidString
    }

    private func table() -> String {
        peripherals.enumerated().map { index, p in
            // 注意：不要 String(format: "%s", someSwiftString) —— Swift String
            // 会被桥接成 NSString 对象指针，%s 按 C 指针解引用会段错误。
            let name = String(displayName(p).prefix(28))
                .padding(toLength: 28, withPad: " ", startingAt: 0)
            let uuid = p.identifier.uuidString
                .padding(toLength: 36, withPad: " ", startingAt: 0)
            return "\(index)  \(name)  \(uuid)"
        }.joined(separator: "\n")
    }

    private func characteristicTable(_ chars: [CBCharacteristic]) -> String {
        chars.map { char in
            let props = char.properties
            var flags: [String] = []
            if props.contains(.read) { flags.append("R") }
            if props.contains(.write) { flags.append("W") }
            if props.contains(.notify) { flags.append("N") }
            if props.contains(.indicate) { flags.append("I") }
            return "   \(char.uuid)  [\(flags.joined(separator: ","))]"
        }.joined(separator: "\n")
    }

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }
            .chunked(into: 8)
            .map { $0.joined(separator: " ") }
            .joined(separator: "  ")
    }

    private func schedule(_ seconds: Double, _ action: @escaping () -> Void) {
        timers.append(Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in action() })
    }

    private func bail(_ message: String) -> Never {
        print("❌ \(message)")
        exit(1)
    }
}

extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}

// MARK: - CLI

private func parseArgs() -> (scan: Double, connect: String?, duration: Double, poll: Double, write: String?, out: String) {
    // 注意：本机 Swift 6.4 运行时 ArraySlice 的整数下标（s[i]）会越界崩溃，
    // 必须先物化成 Array 再按下标访问。
    let args = Array(CommandLine.arguments.dropFirst())
    var pairs: [(String, String)] = []
    var i = 0
    while i < args.count {
        if args[i].hasPrefix("--") && i + 1 < args.count {
            pairs.append((args[i], args[i + 1]))
            i += 2
        } else {
            i += 1
        }
    }
    let dict = Dictionary(uniqueKeysWithValues: pairs)
    let now = Date()
    let f = DateFormatter()
    f.dateFormat = "yyyyMMdd_HHmmss"
    let stamp = f.string(from: now)
    return (
        scan: Double(dict["--scan"] ?? "8") ?? 8,
        connect: dict["--connect"],
        duration: Double(dict["--duration"] ?? "30") ?? 30,
        poll: Double(dict["--poll"] ?? "2") ?? 2,
        write: dict["--write"],
        out: dict["--out"] ?? "mfx_capture_\(stamp).bin"
    )
}

let (scan, connect, duration, poll, write, out) = parseArgs()
let probe = Probe(scanSeconds: scan, connectArg: connect, captureSeconds: duration, pollInterval: poll, writeSpec: write, outPath: out)
probe.start()
RunLoop.main.run()
