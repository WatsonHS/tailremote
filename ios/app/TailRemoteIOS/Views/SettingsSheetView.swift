import SwiftUI

struct SessionSettingsSheet: View {
    @ObservedObject var client: TailBridgeClient
    let displays: [DisplayInfo]
    @Binding var selectedDisplayID: String
    let onApplyAndReconnect: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if !displays.isEmpty {
                    Section("显示器") {
                        Picker("目标显示器", selection: $selectedDisplayID) {
                            ForEach(displays) { d in
                                Text("\(d.name) (\(d.resolutionLabel))").tag(d.id)
                            }
                        }
                    }
                }

                Section("画面与编码（重连生效）") {
                    Picker("目标帧率", selection: $client.preferences.fps) {
                        Text("30 FPS").tag(30)
                        Text("60 FPS").tag(60)
                        Text("120 FPS").tag(120)
                    }
                    Picker("视频编码", selection: $client.preferences.codec) {
                        ForEach(CodecPreference.allCases) { codec in
                            Text(codec.title).tag(codec)
                        }
                    }
                    Picker("画面分辨率", selection: $client.preferences.resolution) {
                        ForEach(ResolutionPreset.allCases) { res in
                            Text(res.title).tag(res)
                        }
                    }
                    Picker("码率上限", selection: $client.preferences.bitrateCap) {
                        ForEach(BitrateCapPreset.allCases) { cap in
                            Text(cap.title).tag(cap)
                        }
                    }
                    .disabled(client.preferences.dataSaver)
                    Toggle("省流模式（限制 3 Mbps）", isOn: $client.preferences.dataSaver)
                    Toggle("传输音频（Opus）", isOn: $client.preferences.audioEnabled)
                }

                Section {
                    Toggle("UDP 打洞绕过代理直出", isOn: $client.preferences.directUDPBypassProxy)
                    Picker("无线链路策略", selection: $client.preferences.linkPolicy) {
                        ForEach(NetworkLinkPolicy.allCases) { p in
                            Text(p.title).tag(p)
                        }
                    }
                    .disabled(!client.preferences.directUDPBypassProxy)
                } header: {
                    Text("网络与链路优选（即时生效）")
                } footer: {
                    Text("智能优选会在 Wi-Fi 中转/卡顿时应用内自动切到 5G 直出（不关系统 Wi-Fi）；若主机在海外希望走代理请关闭「UDP 直出」。")
                }

                Section("触控与显示（即时生效）") {
                    Picker("操作方式", selection: $client.preferences.touchMode) {
                        ForEach(TouchInputMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    VStack(alignment: .leading) {
                        HStack {
                            Text("触控板灵敏度")
                            Spacer()
                            Text(String(format: "%.1fx", client.preferences.trackpadSensitivity))
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $client.preferences.trackpadSensitivity, in: 0.5...2.5, step: 0.1)
                    }

                    Toggle("自然滚动方向", isOn: $client.preferences.naturalScroll)
                    Toggle("顶部显示帧率/码率 HUD", isOn: $client.preferences.showStatsHUD)
                    Toggle("iPhone Duo 半折自动笔记本模式", isOn: $client.preferences.autoDuoLaptopMode)
                }

                Section {
                    Button {
                        onApplyAndReconnect()
                    } label: {
                        Label("应用画面设置并重新连接", systemImage: "arrow.triangle.2.circlepath")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .navigationTitle("串流设置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
