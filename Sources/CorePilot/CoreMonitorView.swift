import CorePilotShared
import SwiftUI

struct CoreMonitorView: View {
    @EnvironmentObject private var model: AppModel
    @State private var autoRefresh = false

    var body: some View {
        VStack(spacing: 0) {
            monitorHeader
            Divider()
            if model.privilegedHelper.isEnabled || !model.coreSamples.isEmpty {
                monitorContent
            } else {
                helperSetup
            }
        }
        .task(id: autoRefresh) {
            guard autoRefresh else { return }
            while !Task.isCancelled {
                await model.sampleCoreUsage()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .onAppear {
            model.privilegedHelper.refresh()
            Task { await model.privilegedHelper.verify() }
        }
    }

    private var monitorHeader: some View {
        PageHeader(
            "P 核 / E 核监控",
            subtitle: "显示最近一次采样周期内，各应用在性能核与能效核上的 CPU 时间占比。"
        ) {
            Toggle("自动刷新", isOn: $autoRefresh)
                .toggleStyle(.switch)
                .disabled(!model.privilegedHelper.isEnabled)
            Button {
                Task {
                    await model.sampleCoreUsage(
                        allowAdministratorFallback: !model.privilegedHelper.isEnabled
                    )
                }
            } label: {
                HStack(spacing: 6) {
                    ZStack {
                        Image(systemName: "waveform.path.ecg")
                            .opacity(model.isSamplingCores ? 0 : 1)
                        if model.isSamplingCores {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .frame(width: 16, height: 16)
                    Text(model.privilegedHelper.isEnabled ? "立即采样" : "管理员采样")
                }
                .frame(width: 112, height: 20)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isSamplingCores)
        }
    }

    private var helperSetup: some View {
        VStack(spacing: 18) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 52))
                .foregroundStyle(.blue)
            Text("启用高级监控").font(.title2.bold())
            Text("读取 P 核/E 核运行时间需要系统级采样权限。芯控会通过一次管理员授权安装功能受限的后台服务，只允许采样和调整当前登录用户的应用进程。")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 560)
            Text(model.privilegedHelper.statusTitle)
                .font(.headline)
            if let error = model.privilegedHelper.lastError {
                Text(error).font(.callout).foregroundStyle(.red).multilineTextAlignment(.center)
            }
            HStack {
                Button(model.privilegedHelper.actionTitle) {
                    Task { await model.installOrUpdateBackgroundService() }
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.privilegedHelper.isInstalling || model.isRuleOperationInProgress)
                Button("刷新状态") {
                    Task { await model.refreshBackgroundServiceStatus() }
                }
            }
            Button {
                Task { await model.sampleCoreUsage(allowAdministratorFallback: true) }
            } label: {
                Label("单次管理员授权采样", systemImage: "waveform.path.ecg")
                    .opacity(model.isSamplingCores ? 0 : 1)
                    .overlay {
                        if model.isSamplingCores { ProgressView().controlSize(.small) }
                    }
            }
            .buttonStyle(.bordered)
            .disabled(model.isSamplingCores)
            Text("开发版也可使用单次采样；每次采样都会显示 macOS 管理员授权窗口。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Label("建议先将应用放进“应用程序”文件夹。安装并同步规则后，即使退出芯控界面或重新开机，规则仍会持续生效。", systemImage: "info.circle")
                            .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(36)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var monitorContent: some View {
        Group {
            if model.coreSamples.isEmpty {
                VStack(spacing: 14) {
                    ContentUnavailableView(
                        "尚未采样",
                        systemImage: "cpu",
                        description: Text("点击“立即采样”获取运行中应用的核心类型占比。")
                    )
                    if let message = model.coreMonitorMessage {
                        Text(message).foregroundStyle(.red)
                    }
                }
            } else {
                HSplitView {
                    sampleList.frame(minWidth: 390, idealWidth: 460)
                    sampleDetail.frame(minWidth: 430)
                }
            }
        }
    }

    private var sortedSamples: [CoreUsageSample] {
        model.coreSamples.values.sorted { $0.totalCPUTimeNanoseconds > $1.totalCPUTimeNanoseconds }
    }

    private var sampleList: some View {
        VStack(spacing: 0) {
            ListColumnHeader {
                Text("应用")
                Spacer()
                Text("P 核").frame(width: 48, alignment: .trailing)
                Text("E 核").frame(width: 48, alignment: .trailing)
            }
            List(sortedSamples, selection: $model.selectedCorePID) { sample in
            let process = model.processes.first { $0.pid == sample.pid }
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(process?.name ?? sample.processName).fontWeight(.medium).lineLimit(1)
                    Spacer()
                    Text("PID \(sample.pid)").font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 0) {
                    Rectangle().fill(.orange).frame(width: max(2, sample.performancePercent * 2.5), height: 7)
                    Rectangle().fill(.green).frame(width: max(2, sample.efficiencyPercent * 2.5), height: 7)
                }
                .clipShape(Capsule())
                .frame(maxWidth: 250, alignment: .leading)
                HStack {
                    Label("P \(sample.performancePercent, specifier: "%.0f")%", systemImage: "bolt.fill")
                        .foregroundStyle(.orange)
                    Label("E \(sample.efficiencyPercent, specifier: "%.0f")%", systemImage: "leaf.fill")
                        .foregroundStyle(.green)
                }
                .font(.caption)
            }
            .padding(.vertical, 5)
            .tag(sample.pid)
            }
        }
    }

    @ViewBuilder
    private var sampleDetail: some View {
        if let pid = model.selectedCorePID, let sample = model.coreSamples[pid] {
            let process = model.processes.first { $0.pid == pid }
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(process?.name ?? sample.processName).font(.title2.bold())
                        Text("PID \(pid) · 采样于 \(sample.timestamp.formatted(date: .omitted, time: .standard))")
                            .foregroundStyle(.secondary)
                    }
                    CoreShareCard(title: "性能核（P 核）", percent: sample.performancePercent, color: .orange, symbol: "bolt.fill")
                    CoreShareCard(title: "能效核（E 核）", percent: sample.efficiencyPercent, color: .green, symbol: "leaf.fill")
                    LabeledContent("核心簇切换次数", value: "\(sample.clusterSwitches)")
                    LabeledContent("主要运行类型", value: dominantDescription(sample))
                    if !sample.hasMeaningfulActivity {
                        Label("该应用在采样期间活动较少，占比仅供参考。", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                    }
                    Text("应用线程可能在采样期间多次迁移。这里展示的是一段时间内的 CPU 时间分布，不是容易误导的瞬时核心编号。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(AppSpacing.page)
            }
        } else {
            ContentUnavailableView("请选择一个应用", systemImage: "cursorarrow.click.2")
        }
    }

    private func dominantDescription(_ sample: CoreUsageSample) -> String {
        guard sample.hasMeaningfulActivity else { return "活动不足" }
        if sample.performancePercent >= 70 { return "主要在性能核运行" }
        if sample.efficiencyPercent >= 70 { return "主要在能效核运行" }
        return "性能核与能效核混合运行"
    }
}

private struct CoreShareCard: View {
    let title: String
    let percent: Double
    let color: Color
    let symbol: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(title, systemImage: symbol).font(.headline)
                Spacer()
                Text("\(percent, specifier: "%.1f")%")
                    .font(.title2.bold()).monospacedDigit().foregroundStyle(color)
            }
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(color).frame(width: geometry.size.width * percent / 100)
                }
            }
            .frame(height: 12)
        }
        .padding(AppSpacing.card)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }
}
