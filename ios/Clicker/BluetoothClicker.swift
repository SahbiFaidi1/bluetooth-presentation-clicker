import CoreBluetooth
import Foundation

/// The phone acts as a Bluetooth LE peripheral. The Mac receiver connects to it,
/// subscribes to the command characteristic (each button press is a one-byte
/// notification) and writes its volume back to the status characteristic.
final class BluetoothClicker: NSObject, ObservableObject, CBPeripheralManagerDelegate {
    // Must match ClickerReceiver.swift on the Mac.
    static let serviceUUID = CBUUID(string: "8B4F1A60-5C3E-4E8B-9D2A-6F1C0B7E3A01")
    static let commandUUID = CBUUID(string: "8B4F1A61-5C3E-4E8B-9D2A-6F1C0B7E3A01")
    static let statusUUID = CBUUID(string: "8B4F1A62-5C3E-4E8B-9D2A-6F1C0B7E3A01")

    enum Command: UInt8 {
        case next = 1, prev, freeze, start, end, exit
        case playPause, volumeUp, volumeDown, mute
        case brightnessUp, brightnessDown
        case seek, back10, forward10      // seek: + position in thousandths (2 bytes)
        case zoomIn, zoomOut, zoomOff, pan // pan: + dx, dy (signed bytes, points)
    }

    struct Video: Equatable { var current: Int; var duration: Int }

    enum Status: Equatable {
        case starting, bluetoothOff, unauthorized, waiting, connected
    }

    @Published private(set) var status: Status = .starting
    /// The Mac's output volume 0–100, nil until the Mac reports it.
    @Published private(set) var macVolume: Int?
    @Published private(set) var macMuted = false
    /// The Mac's built-in screen brightness 0–100, nil if unknown or not available.
    @Published private(set) var macBrightness: Int?
    /// True while the big screen is frozen.
    @Published private(set) var macFrozen = false
    /// Zoom level of the big screen (1 = not zoomed).
    @Published private(set) var macZoom: Double = 1
    /// The video on the Mac's screen in front, if any: position and length in seconds.
    @Published private(set) var video: Video?

    private var manager: CBPeripheralManager!
    private var characteristic: CBMutableCharacteristic?
    private var subscribers = Set<UUID>()
    private var pending: [Data] = [] // sends that didn't fit in the radio queue yet

    override init() {
        super.init()
        manager = CBPeripheralManager(delegate: self, queue: .main)
    }

    func send(_ command: Command, _ args: [UInt8] = []) {
        guard let characteristic, status == .connected else { return }
        let data = Data([command.rawValue] + args)
        if !manager.updateValue(data, for: characteristic, onSubscribedCentrals: nil) {
            pending.append(data)
        }
    }

    // MARK: CBPeripheralManagerDelegate

    func peripheralManagerDidUpdateState(_ p: CBPeripheralManager) {
        switch p.state {
        case .poweredOn: publish()
        case .poweredOff: status = .bluetoothOff
        case .unauthorized: status = .unauthorized
        default: status = .starting
        }
    }

    private func publish() {
        // Encryption on reads makes the Mac and iPhone pair the first time they connect.
        let ch = CBMutableCharacteristic(type: Self.commandUUID,
                                         properties: [.read, .notify],
                                         value: nil,
                                         permissions: [.readEncryptionRequired])
        let statusCh = CBMutableCharacteristic(type: Self.statusUUID,
                                               properties: [.write, .writeWithoutResponse],
                                               value: nil,
                                               permissions: [.writeEncryptionRequired])
        let service = CBMutableService(type: Self.serviceUUID, primary: true)
        service.characteristics = [ch, statusCh]
        characteristic = ch
        manager.removeAllServices()
        manager.add(service)
        manager.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID],
            CBAdvertisementDataLocalNameKey: "Clicker",
        ])
        subscribers.removeAll()
        macVolume = nil
        status = .waiting
    }

    func peripheralManager(_ p: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        request.value = Data("clicker".utf8)
        p.respond(to: request, withResult: .success)
    }

    func peripheralManager(_ p: CBPeripheralManager, central: CBCentral,
                           didSubscribeTo ch: CBCharacteristic) {
        subscribers.insert(central.identifier)
        status = .connected
    }

    func peripheralManager(_ p: CBPeripheralManager, central: CBCentral,
                           didUnsubscribeFrom ch: CBCharacteristic) {
        subscribers.remove(central.identifier)
        if subscribers.isEmpty {
            status = .waiting
            macVolume = nil
            macBrightness = nil
            macFrozen = false
            macZoom = 1
            video = nil
        }
    }

    func peripheralManager(_ p: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for r in requests where r.characteristic.uuid == Self.statusUUID {
            guard let v = r.value, v.count >= 4 else { continue }
            macVolume = Int(v[0])
            macMuted = v[1] != 0
            macBrightness = v[2] == 255 ? nil : Int(v[2])
            macFrozen = v[3] != 0
            if v.count >= 10 {
                macZoom = Double(v[4]) / 10
                video = v[5] == 0 ? nil : Video(current: Int(v[6]) << 8 | Int(v[7]),
                                                duration: Int(v[8]) << 8 | Int(v[9]))
            }
        }
        if let first = requests.first { p.respond(to: first, withResult: .success) }
    }

    func peripheralManagerIsReady(toUpdateSubscribers p: CBPeripheralManager) {
        guard let characteristic else { return }
        while let data = pending.first,
              p.updateValue(data, for: characteristic, onSubscribedCentrals: nil) {
            pending.removeFirst()
        }
    }
}
