import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var monitor: Monitor

    var body: some View {
        Form {
            Section("General") {
                Toggle("Launch at login", isOn: Binding(
                    get: { monitor.loginEnabled }, set: monitor.setLaunchAtLogin))
                if monitor.loginNeedsApproval {
                    Button("Approve in System Settings") { SMAppService.openSystemSettingsLoginItems() }
                }
                if let error = monitor.loginError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                Toggle("Open on hover", isOn: $monitor.preferences.hover)
                Picker("Menu bar indicator", selection: $monitor.preferences.indicator) {
                    ForEach(Indicator.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Panel refresh interval", selection: $monitor.preferences.interval) {
                    ForEach(Preferences.refreshIntervals, id: \.self) { seconds in
                        if seconds == 1 {
                            Text("1 second").tag(seconds)
                        } else {
                            Text("\(seconds.formatted(.number.precision(.fractionLength(0...1)))) seconds")
                                .tag(seconds)
                        }
                    }
                }
                Text("Process rankings and ping refresh about every two seconds at faster speeds.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Panel") {
                Picker("Appearance", selection: $monitor.preferences.appearance) {
                    ForEach(PanelAppearance.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Temperature units", selection: $monitor.preferences.temperature) {
                    ForEach(TemperatureUnit.allCases) { Text($0.rawValue).tag($0) }
                }
            }

            Section("Visible statistics") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(0..<3) { row in
                        HStack(spacing: 8) {
                            ForEach(Array(Statistic.allCases.dropFirst(row * 3).prefix(3))) { statistic in
                                Toggle(statistic == .temperature ? "Temperature" : statistic.title,
                                       isOn: Binding(
                                        get: { monitor.preferences.shows(statistic) },
                                        set: { visible in
                                            if visible { monitor.preferences.hidden.remove(statistic) }
                                            else { monitor.preferences.hidden.insert(statistic) }
                                        }))
                                .toggleStyle(.checkbox)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 390, minHeight: 415)
        .onAppear { monitor.refreshLoginState() }
    }
}
