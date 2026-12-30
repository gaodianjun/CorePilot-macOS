import AppKit
import SwiftUI

struct InstalledApplicationsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.isLoadingApplications && model.installedApplications.isEmpty {
                ProgressView("正在获取本机应用…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                applicationList
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: AppSpacing.section) {
            PageHeader(
                "本机应用",
                subtitle: "已发现 \(model.installedApplications.count) 个应用；运行中应用显示 CPU、内存和实际 NI。"
            ) {
                if model.isLoadingApplications { ProgressView().controlSize(.small) }
                Button {
                    Task { await model.loadInstalledApplications() }
                } label: {
                    Label("重新扫描", systemImage: "arrow.clockwise")
                }
            }
            .padding(.horizontal, -AppSpacing.page)
            .padding(.vertical, -AppSpacing.section)

            HStack(spacing: 10) {
                Text("一键配置：").font(.headline)
                batchButton(.efficiency, color: .green)
                batchButton(.automatic, color: .blue)
                Spacer()
                Text("已选择 \(model.selectedApplicationIDs.count) 个")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: AppSpacing.row) {
                ServiceStatusBadge(status: model.backgroundServiceStatus)

                Button(
                    model.privilegedHelper.isEnabled && !model.areRulesSynced
                        ? "重新同步规则"
                        : model.privilegedHelper.actionTitle
                ) {
                    if model.privilegedHelper.isEnabled && !model.areRulesSynced {
                        Task { await model.refreshBackgroundServiceStatus() }
                    } else {
                        Task { await model.installOrUpdateBackgroundService() }
                    }
                }
                .disabled(model.privilegedHelper.isInstalling || model.isRuleOperationInProgress)

                Spacer()
                Text("退出界面后由低占用后台服务继续执行")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(AppSpacing.row)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
        }
        .padding(AppSpacing.page)
        .onAppear {
            model.launchAtLogin.refresh()
            Task { await model.refreshBackgroundServiceStatus() }
        }
    }

    private func batchButton(_ mode: SchedulingMode, color: Color) -> some View {
        Button {
            Task { await model.configureSelectedApplications(mode) }
        } label: {
            Label(mode.shortTitle, systemImage: mode.symbol)
        }
        .buttonStyle(.bordered)
        .tint(color)
        .disabled(model.selectedApplicationIDs.isEmpty || model.isRuleOperationInProgress)
        .help("将选中的应用一键设为“\(mode.title)”")
    }

    private var applicationList: some View {
        VStack(spacing: 0) {
            ListColumnHeader {
                Text("应用")
                Spacer()
                Text("CPU / 内存 / NI").frame(width: 125, alignment: .trailing)
                Text("运行方式").frame(width: 78, alignment: .leading)
            }
            List(model.filteredInstalledApplications, selection: $model.selectedApplicationIDs) { app in
            HStack(spacing: 12) {
                applicationIcon(path: app.path)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(app.name).fontWeight(.medium)
                        if app.isRunning {
                            Text("运行中")
                                .font(.caption2.bold())
                                .foregroundStyle(.green)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.green.opacity(0.12), in: Capsule())
                        }
                    }
                    Text("\(app.bundleIdentifier) · 版本 \(app.version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if app.isRunning {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(String(format: "%.1f%% CPU", app.cpuPercent)).monospacedDigit()
                        Text("\(Int(app.memoryMB)) MB 内存")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("实际 NI \(app.niceDescription)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Label(app.mode.shortTitle, systemImage: app.mode.symbol)
                    .font(.callout)
                    .foregroundStyle(modeColor(app.mode))
                    .frame(width: 78, alignment: .leading)
            }
            .padding(.vertical, 5)
            .tag(app.id)
            .contextMenu {
                ForEach(SchedulingMode.allCases) { mode in
                    Button {
                        model.selectedApplicationIDs = [app.id]
                        Task { await model.configureSelectedApplications(mode) }
                    } label: {
                        Label("设为\(mode.title)", systemImage: mode.symbol)
                    }
                }
                Divider()
                Button("在访达中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: app.path)])
                }
            }
            }
            .searchable(text: $model.searchText, prompt: "搜索本机应用或应用标识")
            .overlay {
                if model.filteredInstalledApplications.isEmpty && !model.isLoadingApplications {
                    ContentUnavailableView.search(text: model.searchText)
                }
            }
        }
    }

    private func applicationIcon(path: String) -> some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: path))
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: 36, height: 36)
    }

    private func modeColor(_ mode: SchedulingMode) -> Color {
        switch mode {
        case .efficiency: .green
        case .backgroundPause: .orange
        case .automatic: .blue
        }
    }
}
