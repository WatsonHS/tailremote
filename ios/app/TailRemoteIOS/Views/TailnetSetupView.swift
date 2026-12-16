import SafariServices
import SwiftUI

struct SafariSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let cfg = SFSafariViewController.Configuration()
        cfg.entersReaderIfAvailable = false
        let vc = SFSafariViewController(url: url, configuration: cfg)
        vc.preferredControlTintColor = .systemBlue
        return vc
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

struct TailnetSetupView: View {
    @ObservedObject var client: TailBridgeClient

    @State private var hostname: String = ""
    @State private var authKey: String = ""
    @State private var controlURL: String = ""
    @State private var showAdvanced: Bool = false
    @State private var isStarting: Bool = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color(uiColor: .systemGroupedBackground).ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 24) {
                        headerCard

                        actionCard

                        DisclosureGroup(isExpanded: $showAdvanced) {
                            VStack(spacing: 14) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("设备名称（Tailnet 节点名）")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    TextField("tailremote-ios", text: $hostname)
                                        .textFieldStyle(.roundedBorder)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                }

                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Auth Key（可选，tskey-auth-...）")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    SecureField("留空则使用浏览器登录", text: $authKey)
                                        .textFieldStyle(.roundedBorder)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                }

                                VStack(alignment: .leading, spacing: 6) {
                                    Text("自定义 Control URL（可选，支持 Headscale）")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    TextField("https://controlplane.tailscale.com", text: $controlURL)
                                        .textFieldStyle(.roundedBorder)
                                        .keyboardType(.URL)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                }

                                if !authKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Button {
                                        Task {
                                            isStarting = true
                                            await client.startNode(
                                                hostname: hostname,
                                                authKey: authKey,
                                                controlURL: controlURL
                                            )
                                            isStarting = false
                                        }
                                    } label: {
                                        Label("使用 Auth Key 登录", systemImage: "key.fill")
                                            .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(isStarting)
                                }
                            }
                            .padding(.top, 10)
                        } label: {
                            Label("高级选项（Auth Key / Headscale / 节点名）", systemImage: "slider.horizontal.3")
                                .font(.subheadline.weight(.medium))
                        }
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))

                        if let err = client.nodeStatus.error, !err.isEmpty {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                Text(err)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .padding()
                            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
                    .padding()
                }
            }
            .navigationTitle("TailRemote")
            .onAppear {
                if hostname.isEmpty {
                    hostname = client.savedHostname
                }
                if controlURL.isEmpty {
                    controlURL = client.savedControlURL
                }
            }
        }
    }

    private var headerCard: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.blue, Color.indigo],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 76, height: 76)
                Image(systemName: "display.and.arrow.down")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(.white)
            }

            Text("内置 Tailscale 远程桌面")
                .font(.title2.bold())

            Text("应用内独立运行用户态 Tailscale（tsnet），不占用 iOS 系统 VPN 槽位，与 Shadowrocket / Surge / Clash / Sing-box 等日常代理完全共存。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 8)

            HStack(spacing: 12) {
                featurePill(icon: "shield.lefthalf.filled", text: "不顶掉代理")
                featurePill(icon: "bolt.fill", text: "HEVC 硬解")
                featurePill(icon: "dot.radiowaves.left.and.right", text: "自动发现主机")
            }
            .padding(.top, 4)
        }
        .padding(.vertical, 20)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
    }

    private func featurePill(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
            Text(text)
                .font(.caption2.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.14), in: Capsule())
        .foregroundStyle(Color.accentColor)
    }

    private var actionCard: some View {
        VStack(spacing: 14) {
            HStack {
                Circle()
                    .fill(statusColor)
                    .frame(width: 10, height: 10)
                Text(statusText)
                    .font(.subheadline.weight(.medium))
                Spacer()
                if client.nodeStatus.state == "starting" || isStarting {
                    ProgressView()
                }
            }

            Button {
                Task {
                    isStarting = true
                    if client.nodeStatus.state == "stopped" || client.nodeStatus.state == "error" {
                        await client.startNode(hostname: hostname, authKey: nil, controlURL: controlURL)
                    }
                    await client.triggerInteractiveLogin()
                    isStarting = false
                }
            } label: {
                HStack {
                    Image(systemName: "person.badge.key.fill")
                    Text(client.nodeStatus.authURL != nil ? "重新打开 Tailscale 登录页" : "登录 Tailscale 账号")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(isStarting)

            if let authURL = client.nodeStatus.authURL, let url = URL(string: authURL) {
                Button {
                    client.authURLToPresent = url
                } label: {
                    Label("打开待完成的授权链接", systemImage: "safari")
                        .font(.footnote)
                }
            }
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var statusColor: Color {
        switch client.nodeStatus.state {
        case "running": return .green
        case "starting": return .yellow
        case "needs_login", "needs_machine_auth": return .blue
        case "error": return .red
        default: return .gray
        }
    }

    private var statusText: String {
        switch client.nodeStatus.state {
        case "running": return "已接入 Tailnet (\(client.nodeStatus.primaryIP))"
        case "starting": return "正在启动应用内 Tailscale 节点..."
        case "needs_login": return "等待浏览器完成 Tailscale 授权"
        case "needs_machine_auth": return "等待管理员在 Tailscale 后台批准此设备"
        case "error": return "启动出错"
        default: return "未连接"
        }
    }
}
