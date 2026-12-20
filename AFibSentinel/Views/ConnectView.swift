import SwiftUI

struct ConnectView: View {
    @Environment(PolarH10Client.self) private var ble
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if ble.pairedID != nil {
                    Section("Paired strap") {
                        StrapRow()
                        if ble.link != .connected {
                            Button("Connect") { ble.connectPaired() }
                        }
                        if let rssi = ble.rssi { LabeledContent("Signal", value: "\(rssi) dBm") }
                        LabeledContent("ECG stream", value: ble.ecgStreaming ? "On (130 Hz)" : "Off")
                        LabeledContent("Accelerometer", value: ble.accStreaming ? "On (\(PolarH10Client.accSampleRate) Hz)" : "Off")
                        Button("Forget this strap", role: .destructive) { ble.forget() }
                    }
                }
                Section {
                    if ble.discovered.isEmpty {
                        HStack {
                            if ble.isScanning { ProgressView() }
                            Text(ble.isScanning ? "Looking for heart rate straps…" : scanHint)
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(ble.discovered) { d in
                        Button {
                            ble.pair(d.id)
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(d.name)
                                    Text("\(d.rssi) dBm").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if d.id == ble.pairedID { Image(systemName: "checkmark").foregroundStyle(.green) }
                            }
                        }
                    }
                } header: {
                    Text("Nearby")
                } footer: {
                    Text("Wet the electrodes and wear the strap so it wakes up. The H10 accepts one app at a time: close Polar Beat, inner tape or ECG apps first.")
                }
            }
            .navigationTitle("Polar H10")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button(ble.isScanning ? "Stop" : "Scan") { ble.isScanning ? ble.stopScan() : ble.startScan() }
                        .disabled(ble.bluetoothState != .poweredOn)
                }
            }
            .onAppear { if ble.pairedID == nil { ble.startScan() } }
            .onDisappear { ble.stopScan() }
        }
    }

    private var scanHint: String {
        switch ble.bluetoothState {
        case .poweredOn: "Tap Scan."
        case .poweredOff: "Bluetooth is off. Turn it on in Control Center."
        case .unauthorized: "Bluetooth permission is off. Turn it on in Settings › AFib Sentinel."
        case .unsupported: "This device has no Bluetooth (the simulator doesn't)."
        default: "Waiting for Bluetooth…"
        }
    }
}
