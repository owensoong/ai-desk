import SwiftUI
import AppKit

// Use the property wrapper directly on CLT-only Macs without the SwiftUI macro plugin.
private typealias ViewState<Value> = SwiftUI.State<Value>

// MARK: - Shell

@MainActor
struct DesktopView: View {
    @ObservedObject var model: DeskModel
    @ViewState private var creating = false
    @ViewState private var settingsVisible = false
    @ViewState private var guideVisible = false
    @ViewState private var isDropping = false
    private var overview: Bool { model.overview && model.items.count > 1 }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 218).background(Palette.sidebar)
            Divider()
            VStack(spacing: 0) {
                toolbar
                Divider()
                if !model.message.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "info.circle.fill").foregroundStyle(Palette.blue)
                        Text(model.message).font(.callout).lineLimit(3).help(model.message).textSelection(.enabled)
                        Spacer(minLength: 0)
                        ToolButton("关闭提示", "xmark", action: model.clearMessage)
                    }
                    .padding(.horizontal, 22).padding(.vertical, 5)
                    .background(Palette.blue.opacity(0.08))
                }
                if overview {
                    Overview(model: model)
                } else if !creating, let item = model.selected {
                    WorkView(model: model, item: item).id(item.id)
                } else {
                    Creator(model: model, guideVisible: $guideVisible) { creating = false }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.page)
        }
        .tint(Palette.blue)
        .onChange(of: model.items.count) { _, count in
            if count < 2, model.overview { model.overview = false }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                ZStack {
                    CursorShape().fill(Palette.green)
                    CursorShape().fill(Palette.blue).rotationEffect(.degrees(180))
                }.frame(width: 30, height: 30)
                Text("AI Desk").font(.system(size: 21, weight: .bold)).tracking(-0.6)
                Spacer()
            }.padding(.horizontal, 20).frame(height: 71)
            VStack(spacing: 7) {
                Button {
                    model.overview = false
                    creating = true
                } label: {
                    Label("新建工作区", systemImage: "plus").frame(maxWidth: .infinity)
                }.buttonStyle(DeskButtonStyle(.primary))
                Button(action: ChromeSetup.open) {
                    Label("连接 Chrome", systemImage: "globe").frame(maxWidth: .infinity)
                }.buttonStyle(DeskButtonStyle(.outline))
                    .help("安装本机助手，保留 Chrome 当前页的登录和草稿")
                Button {
                    creating = false
                    model.chooseNative()
                } label: {
                    Label("选择本机窗口", systemImage: "macwindow").frame(maxWidth: .infinity)
                }.buttonStyle(DeskButtonStyle(.quiet))
                    .help("选择一个已打开的「文本编辑」窗口")
                dropArea
            }.padding(.horizontal, 14)
            HStack {
                Text("工作区").fontWeight(.medium)
                Spacer()
                Text("\(model.items.count)").monospacedDigit()
            }
            .font(.callout).foregroundStyle(.secondary)
            .padding(.horizontal, 21).padding(.top, 24).padding(.bottom, 10)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(model.items) { item in
                            SidebarRow(item: item, selected: !overview && !creating && item.id == model.selectedID,
                                       allPaused: model.paused) {
                                creating = false
                                model.select(item)
                            }.id(item.id)
                        }
                        if model.items.isEmpty {
                            Text("还没有打开的工作区")
                                .foregroundStyle(.secondary).font(.callout)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 11).padding(.top, 8)
                        }
                    }.padding(.horizontal, 10)
                }.onChange(of: model.selectedID) { _, id in
                    if let id, !overview {
                        proxy.scrollTo(id)
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider().padding(.horizontal, 15)
            HStack(spacing: 4) {
                Button { guideVisible.toggle() } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "questionmark.circle").font(.system(size: 17))
                        VStack(alignment: .leading, spacing: 3) {
                            Text("连接 AI").fontWeight(.medium)
                            Text(model.clients.isEmpty ? "Codex / Claude Code" : model.clients.joined(separator: " · "))
                                .font(.caption).lineLimit(1).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }.padding(6).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("查看接入方法和本次连接过的客户端")
                .popover(isPresented: $guideVisible, arrowEdge: .trailing) { ConnectGuide(model: model) }
                ToolButton("工作区设置", "gearshape") { settingsVisible.toggle() }
                    .popover(isPresented: $settingsVisible) {
                        VStack(alignment: .leading, spacing: 13) {
                            Text("工作区设置").font(.headline)
                            Toggle("显示 AI 指针", isOn: $model.showPointer).toggleStyle(.switch)
                            Text("仅在工作区里标记 AI 最近操作的位置，不会移动你的鼠标。")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }.padding(18).frame(width: 275)
                    }
            }.padding(.horizontal, 12).padding(.vertical, 12)
        }
    }

    private var dropArea: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.to.line").font(.system(size: 15))
            Text("拖入网址、.txt 文件\n或「文本编辑」图标")
                .font(.caption).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(isDropping ? Palette.blue : Color.secondary)
        .frame(maxWidth: .infinity).padding(.vertical, 10)
        .background(Palette.blue.opacity(isDropping ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(isDropping ? Palette.blue : Color.secondary.opacity(0.35),
                          style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard urls.count == 1, let url = urls.first else {
                model.message = "请一次拖入一个网址、.txt 文件或「文本编辑」应用图标。"
                return false
            }
            creating = false
            model.acceptDrop(url: url)
            return true
        } isTargeted: { isDropping = $0 }
        .help("拖入链接只打开网址，不会接管 Safari 或 Chrome 的标签页。")
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            if overview {
                Text("工作区总览").font(.headline)
            } else if !creating, let item = model.selected {
                SelectedTitle(item: item)
            } else {
                Text("新建工作区").font(.headline)
            }
            Spacer(minLength: 4)
            if model.items.count > 1 {
                Button {
                    creating = false
                    model.overview.toggle()
                } label: {
                    Label(overview ? "返回单窗" : "总览", systemImage: overview ? "rectangle" : "square.grid.2x2")
                }.buttonStyle(DeskButtonStyle(overview ? .outline : .quiet, compact: true)).fixedSize()
                    .help("并排查看工作区。点击其中一个窗口可以返回单窗。")
            }
            Button(action: model.togglePauseAll) {
                Label(model.paused ? "解除全部暂停" : "暂停全部",
                      systemImage: model.paused ? "play.circle.fill" : "pause.circle")
            }.buttonStyle(DeskButtonStyle(model.paused ? .primary : .quiet, compact: true)).fixedSize()
                .help("切换所有工作区的 AI 操作权限，手动接管的窗口仍由你控制")
            Divider().frame(height: 17)
            Button(action: model.toggleFullscreen) {
                Label(model.isFullScreen ? "退出全屏" : "独立桌面",
                      systemImage: model.isFullScreen ? "arrow.down.forward.and.arrow.up.backward" : "arrow.up.left.and.arrow.down.right")
            }.buttonStyle(DeskButtonStyle(.quiet, compact: true)).fixedSize()
                .help("用 macOS 全屏空间单独查看 AI Desk，不另建系统账号")
        }.lineLimit(1).padding(.horizontal, 21).frame(height: 53)
    }
}

@MainActor
private struct SelectedTitle: View {
    @ObservedObject var item: DeskItem
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: glyph(item.kind)).foregroundStyle(Palette.blue)
            Text(name(item)).font(.headline).lineLimit(1).truncationMode(.middle).help(name(item))
            Text(modeLabel(item.mode)).font(.caption).foregroundStyle(.secondary).fixedSize()
        }
    }
}

@MainActor
private struct SidebarRow: View {
    @ObservedObject var item: DeskItem
    let selected: Bool
    let allPaused: Bool
    let action: () -> Void
    @ViewState private var hovered = false
    var body: some View {
        let manual = item.state == "manual"
        let halted = !manual && (allPaused || item.state == "paused")
        return Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Image(systemName: glyph(item.kind))
                        .foregroundStyle(selected ? Palette.blue : Color.secondary).frame(width: 16)
                    Text(name(item)).lineLimit(1).truncationMode(.middle).fontWeight(.medium)
                    Spacer(minLength: 0)
                }
                Text(modeLabel(item.mode) + (item.client.isEmpty ? "" : "  ·  " + item.client))
                    .font(.caption).lineLimit(1).foregroundStyle(.secondary)
                HStack(spacing: 5) {
                    Circle().fill(halted ? Palette.amber : manual ? Palette.green : Palette.blue).frame(width: 6, height: 6)
                    Text(!item.code.isEmpty ? "等待兑换" : manual ? "你在操作" : halted ? "已暂停" : "AI 操作中")
                        .font(.caption)
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 10)
            .background(selected ? Palette.blue.opacity(0.11) : Color.primary.opacity(hovered ? 0.055 : 0),
                        in: RoundedRectangle(cornerRadius: 11))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - New workspace

private enum StartMode: String, CaseIterable, Identifiable {
    case chrome, isolated, shared, resume
    var id: String { rawValue }
    var color: Color {
        switch self { case .chrome: return Palette.blue; case .isolated: return Color.indigo; case .shared: return Palette.green; case .resume: return Palette.amber }
    }
    var glyph: String {
        switch self { case .chrome: return "globe"; case .isolated: return "plus"; case .shared: return "person.fill"; case .resume: return "cursorarrow" }
    }
    var detail: String {
        switch self {
        case .chrome: return "保留当前草稿"
        case .isolated: return "从空白页开始"
        case .shared: return "内置浏览器登录"
        case .resume: return "继续已有工作区"
        }
    }
}

@MainActor
private struct Creator: View {
    @ObservedObject var model: DeskModel
    @Binding var guideVisible: Bool
    let opened: () -> Void
    @ViewState private var mode: StartMode = .chrome
    @ViewState private var chromeState = ChromeSetup.Status(message: "正在检查 Chrome 连接…")
    @ViewState private var checking = false
    @ViewState private var kind = "browser"
    @ViewState private var address = ""
    @ViewState private var target = ""
    private var browser: Bool { mode == .shared || kind == "browser" }
    private var available: [DeskItem] { model.items.filter { $0.state == "manual" } }
    private var chosen: DeskItem? { available.first { $0.id == target } ?? available.first }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("让 AI 在哪里工作？").font(.system(size: 28, weight: .bold))
                        Text("先选一种方式。你可以随时查看、暂停或接管。")
                            .font(.system(size: 14)).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 12) {
                        ForEach(StartMode.allCases) { option in
                            ModeCard(mode: option, selected: mode == option) { mode = option }
                        }
                    }
                    VStack(alignment: .leading, spacing: 15) {
                        if mode == .chrome { chromeForm } else if mode == .resume { resumeForm } else { newForm }
                    }
                    .padding(20).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.panel, in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.edge))
                    Button { guideVisible = true } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "lightbulb")
                            Text("也可以让 Codex 或 Claude Code 直接新建工作区")
                            Image(systemName: "chevron.right").font(.caption.bold())
                        }.foregroundStyle(.secondary)
                    }.buttonStyle(.plain)
                }
                .frame(maxWidth: 742)
                .padding(.horizontal, 28).padding(.vertical, 24)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .center)
            }
        }
    }

    @ViewBuilder private var chromeForm: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("从已登录的标签页继续").font(.headline)
                Text("在 Chrome 原页点 AI Desk 或按 ⌥ ⇧ Y。右键图标可选只读检查、智能填表或全权托管。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button(action: ChromeSetup.open) {
                Label("连接设置", systemImage: "puzzlepiece.extension")
            }.buttonStyle(DeskButtonStyle(.primary)).fixedSize()
        }
        if model.paused {
            Label("全局暂停已生效，所有 Chrome 交接均已暂停。点「解除全部暂停」后才能继续。", systemImage: "pause.circle.fill")
                .font(.callout.weight(.medium)).foregroundStyle(Palette.amber)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack(spacing: 12) {
            readiness("客户端接入", ready: !model.clients.isEmpty || chromeState.claimed > 0,
                      yes: "已接入", no: "待确认")
            readiness("本机助手", ready: chromeState.installed, yes: "已就绪", no: "待安装")
            readiness("扩展握手", ready: chromeState.linked, yes: "已握手", no: "待连接")
        }
        .padding(12).background(Palette.page, in: RoundedRectangle(cornerRadius: 10))
        Text("AI 虚拟指针在网页内显示操作，不移动你的鼠标。允许跨子域后，可在同一站点的子域间继续任务。")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 8) {
            Text(chromeState.message)
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("查看状态") { checkChrome(false) }.disabled(checking)
                .buttonStyle(DeskButtonStyle(.quiet, compact: true)).fixedSize()
            Button("结束全部交接") { checkChrome(true) }.disabled(checking)
                .buttonStyle(DeskButtonStyle(.outline, compact: true)).fixedSize()
        }
        HStack(spacing: 12) {
            CopyPrompt(text: "请在我交出的 Chrome 原页检查缺项和格式，只补我已提供的资料，保留已有内容，不要提交。", title: "复制示例指令")
            Spacer(minLength: 0)
            Button(action: ChromeSetup.reveal) {
                Label("显示扩展文件夹", systemImage: "folder")
            }.buttonStyle(DeskButtonStyle(.quiet, compact: true)).fixedSize()
        }
        .onAppear { if !Settings.testing && !checking { checkChrome(false) } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !Settings.testing && !checking { checkChrome(false) }
        }
    }

    private func readiness(_ title: String, ready: Bool?, yes: String, no: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: ready == true ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(ready == true ? Palette.green : Color.secondary)
            Text(title).fontWeight(.medium)
            Text(ready.map { $0 ? yes : no } ?? "未确认").foregroundStyle(.secondary)
        }.font(.callout).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func checkChrome(_ stop: Bool) {
        checking = true
        ChromeSetup.query(stop: stop) { result in
            chromeState = result
            checking = false
        }
    }

    @ViewBuilder private var newForm: some View {
        if mode == .isolated {
            HStack {
                Text("打开内容").font(.headline)
                Spacer()
                Picker("内容类型", selection: $kind) {
                    Label("浏览器", systemImage: "globe").tag("browser")
                    Label("纯文本", systemImage: "doc.plaintext").tag("note")
                }.labelsHidden().pickerStyle(.segmented).frame(width: 204)
            }
        } else {
            Text("先在 AI Desk 中打开网站并登录").font(.headline)
        }
        if browser {
            HStack(spacing: 9) {
                Image(systemName: "globe").foregroundStyle(.secondary)
                TextField("输入网址，留空打开内置示例", text: $address)
                    .textFieldStyle(.plain).onSubmit(create)
            }
            .padding(11).background(Palette.page, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Palette.edge))
        }
        HStack(spacing: 16) {
            Text(mode == .shared
                 ? "AI Desk 会保留登录。选「沿用登录另开」只授权当前站点，不会接管主浏览器的标签页。"
                 : browser ? "使用独立的临时浏览环境，不沿用 Safari 或 Chrome 的登录。打开后点「交给 AI」。"
                           : "AI 可以改写整份文稿。需要保留原文时，先点「另开副本」，再把副本交给 AI。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 5)
            Button(action: create) {
                Label(mode == .shared ? "打开登录窗口" : browser ? "打开独立窗口" : "新建文稿", systemImage: "plus")
            }.buttonStyle(DeskButtonStyle(.primary)).fixedSize()
        }
    }

    @ViewBuilder private var resumeForm: some View {
        Text("选择要继续的窗口").font(.headline)
        if let choice = chosen {
            HStack(spacing: 14) {
                Picker("可用窗口", selection: Binding(get: { choice.id }, set: { target = $0 })) {
                    ForEach(available) { item in Text(name(item)).tag(item.id) }
                }.labelsHidden().frame(maxWidth: .infinity)
                Button("查看并授权") {
                    model.select(choice)
                    opened()
                }.buttonStyle(DeskButtonStyle(.primary))
            }
        }
        HStack(spacing: 14) {
            Text("支持 Mac「文本编辑」的后台窗口，改动会写入原文稿。要使用 Chrome 原页，请点「连接 Chrome」。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("选择本机窗口") {
                opened()
                model.chooseNative()
            }.buttonStyle(DeskButtonStyle(chosen == nil ? .primary : .outline)).fixedSize()
        }
    }

    private func create() {
        let prior = model.selectedID
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty && text != "desk:home" && !text.contains("://") { text = "https://" + text }
        model.newWindow(kind: browser ? "browser" : "note", shared: mode == .shared,
                        url: !browser || text.isEmpty ? "desk:home" : text)
        if model.selectedID != prior { opened() }
    }
}

private struct ModeCard: View {
    let mode: StartMode
    let selected: Bool
    let action: () -> Void
    @ViewState private var hovered = false
    var body: some View {
        let color = mode.color
        return Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .top) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6).fill(color.opacity(0.21))
                            .frame(width: 44, height: 31).rotationEffect(.degrees(-11)).offset(x: -4, y: -1)
                        RoundedRectangle(cornerRadius: 6).fill(color).frame(width: 43, height: 31)
                            .overlay {
                                Image(systemName: mode.glyph)
                                    .font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
                            }
                            .rotationEffect(.degrees(6)).offset(x: 3, y: 3)
                    }.frame(width: 56, height: 44)
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 16)).foregroundStyle(selected ? color : Color.secondary.opacity(0.4))
                }.padding(.bottom, 7)
                Text(modeLabel(mode.rawValue)).font(.system(size: 16, weight: .semibold))
                Text(mode.detail).font(.callout).foregroundStyle(.secondary)
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).fill(color.opacity(selected ? 0.045 : 0)))
            .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(selected ? color : hovered ? color.opacity(0.50) : Palette.edge,
                                                                    lineWidth: selected ? 1.6 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Read-only overview

@MainActor
private struct Overview: View {
    @ObservedObject var model: DeskModel
    @ViewState private var page = 0
    private var lastPage: Int { max(0, model.items.count - 1) / 4 }
    private var current: Int { min(page, lastPage) }
    private var visible: [DeskItem] { Array(model.items.dropFirst(current * 4).prefix(4)) }

    var body: some View {
        VStack(spacing: 11) {
            HStack(spacing: 9) {
                Label("只读预览 · 点击窗口返回单窗，之后可接管", systemImage: "eye")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                if lastPage > 0 {
                    ToolButton("上一页", "chevron.left") { page = max(0, current - 1) }
                        .disabled(current == 0)
                    Text("\(current + 1) / \(lastPage + 1)").font(.callout).monospacedDigit()
                    ToolButton("下一页", "chevron.right") { page = min(lastPage, current + 1) }
                        .disabled(current == lastPage)
                }
            }.frame(height: 29)
            GeometryReader { geometry in
                let group = visible
                let gap: CGFloat = 12
                let columns = group.count > 1 ? 2 : 1
                let rows = group.count > 2 ? 2 : 1
                let width = max(1, (geometry.size.width + gap) / CGFloat(columns) - gap)
                let height = max(1, (geometry.size.height + gap) / CGFloat(rows) - gap)
                ZStack(alignment: .topLeading) {
                    ForEach(Array(group.enumerated()), id: \.element.id) { index, item in
                        OverviewTile(model: model, item: item)
                            .frame(width: width, height: height)
                            .offset(x: CGFloat(index % columns) * (width + gap),
                                    y: CGFloat(index / columns) * (height + gap))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(16)
        .onAppear {
            if let i = model.items.firstIndex(where: { $0.id == model.selectedID }) { page = i / 4 }
        }
        .onChange(of: lastPage) { _, last in page = min(page, last) }
    }
}

@MainActor
private struct OverviewTile: View {
    @ObservedObject var model: DeskModel
    @ObservedObject var item: DeskItem
    @ViewState private var hover = false
    private var manual: Bool { item.state == "manual" }
    private var paused: Bool { !manual && (model.paused || item.state == "paused") }
    private var state: String {
        if !item.code.isEmpty { return "等待授权" }
        if manual { return "手动" }
        if paused { return "已暂停" }
        return item.client.isEmpty ? "AI 操作中" : item.client
    }

    var body: some View {
        VStack(spacing: 0) {
            Button { model.select(item) } label: {
                HStack(spacing: 7) {
                    Image(systemName: glyph(item.kind)).foregroundStyle(.secondary)
                    Text(name(item)).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 2)
                    Circle().fill(paused ? Palette.amber : manual ? Palette.green : Palette.blue)
                        .frame(width: 6, height: 6)
                    Text(state).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).frame(maxWidth: 92, alignment: .leading).fixedSize(horizontal: true, vertical: false)
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12).frame(height: 36).contentShape(Rectangle())
            }.buttonStyle(.plain).help("打开「\(name(item))」")
            Divider()
            Surface(content: item.content, manual: false) { model.select(item) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(true)
                .overlay {
                    if !manual, model.showPointer, let point = item.point {
                        Pointer(point: point, paused: paused).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
        }
        .background(Palette.panel)
        .clipShape(RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13)
            .strokeBorder(hover ? Palette.blue : Palette.edge, lineWidth: hover ? 1.5 : 1).allowsHitTesting(false))
        .onHover { hover = $0 }
    }
}

// MARK: - Live workspace

@MainActor
private struct WorkView: View {
    @ObservedObject var model: DeskModel
    @ObservedObject var item: DeskItem
    @ViewState private var showHistory = false
    @ViewState private var ending = false

    private var manual: Bool { item.state == "manual" }
    private var halted: Bool { !manual && (item.state == "paused" || model.paused) }
    private var status: String {
        if manual { return "你在操作" }
        if halted { return model.paused ? "已全部暂停" : "AI 已暂停" }
        return item.client.isEmpty ? "AI 操作中" : item.client + " 操作中"
    }
    var body: some View {
        VStack(spacing: 14) {
            if !item.code.isEmpty { GrantBar(model: model, item: item).id(item.code) }
            VStack(spacing: 0) {
                contentToolbar
                Divider()
                Surface(content: item.content, manual: manual && (item.code.isEmpty || item.grantShared)) {
                    if !manual { model.claim(item) } else { model.cancelGrant(item) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if !manual, model.showPointer, let point = item.point {
                        Pointer(point: point, paused: halted)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            }
            .background(Palette.panel)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Palette.edge).allowsHitTesting(false))
            controls
        }.padding(18)
    }

    @ViewBuilder private var contentToolbar: some View {
        if item.kind == "browser" {
            AddressBar(model: model, item: item)
        } else {
            HStack(spacing: 12) {
                if item.kind == "note" {
                    Label("纯文本文稿", systemImage: "doc.plaintext")
                    Spacer()
                    Button { model.noteFile(item, save: false) } label: {
                        Label("打开", systemImage: "folder")
                    }.buttonStyle(DeskButtonStyle(.quiet, compact: true)).disabled(!manual || !item.code.isEmpty)
                    if manual {
                        Button { model.cloneNote(item) } label: {
                            Label("另开副本", systemImage: "doc.on.doc")
                        }.buttonStyle(DeskButtonStyle(.quiet, compact: true))
                            .disabled(!item.code.isEmpty)
                            .help("在新工作区打开副本，授权之前 AI 无法读取它")
                    }
                    Button { model.noteFile(item, save: true) } label: {
                        Label("另存为", systemImage: "square.and.arrow.down")
                    }.buttonStyle(DeskButtonStyle(.quiet, compact: true)).disabled(!manual)
                } else {
                    Label("本机窗口预览", systemImage: "macwindow")
                    Spacer()
                    Text(manual ? "请在「文本编辑」中编辑" : "仅在「文本编辑」不活跃时操作")
                        .foregroundStyle(.secondary).font(.callout)
                    if manual {
                        Button { model.cloneNote(item) } label: {
                            Label("另开副本", systemImage: "doc.on.doc")
                        }.buttonStyle(DeskButtonStyle(.quiet, compact: true))
                            .disabled(!item.code.isEmpty)
                            .help("将原文读取到 AI Desk 的纯文本副本，不修改原文稿")
                    }
                }
            }.padding(.horizontal, 16).frame(height: 43)
        }
    }

    private var controls: some View {
        HStack(spacing: 9) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Circle().fill(halted ? Palette.amber : manual ? Palette.green : Palette.blue).frame(width: 7, height: 7)
                    Text(status).fontWeight(.semibold).lineLimit(1)
                }
                Text(secondaryStatus).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail).help(secondaryStatus)
            }.frame(maxWidth: .infinity, alignment: .leading)
            ToolButton("最近操作", "clock.arrow.circlepath") { showHistory.toggle() }
                .popover(isPresented: $showHistory) { history }
            if manual && item.code.isEmpty {
                if item.kind == "browser" {
                    Button("沿用登录另开") { model.grant(item, shared: true) }
                        .buttonStyle(DeskButtonStyle(.outline))
                        .help("只允许 AI 在同一环境中另开当前站点，共享登录状态")
                        .disabled(model.paused || item.loading)
                }
                Button { model.grant(item, shared: false) } label: {
                    Label("交给 AI", systemImage: "cursorarrow")
                }.buttonStyle(DeskButtonStyle(.primary))
                    .help("为当前内容生成一次性接手口令，兑换后 AI 就能在这里操作")
                    .disabled(model.paused || item.loading)
            } else if !manual {
                Button { model.togglePause(item) } label: {
                    Label(item.state == "paused" ? "继续" : "暂停",
                          systemImage: item.state == "paused" ? "play.fill" : "pause.fill")
                }.buttonStyle(DeskButtonStyle(.outline)).disabled(model.paused)
                Button { model.claim(item) } label: {
                    Label("接管", systemImage: "hand.raised")
                }.buttonStyle(DeskButtonStyle(.primary))
                    .help("立即停止 AI 操作。再次交给 AI 需要新口令")
            }
            Button("结束") {
                if item.note?.dirty == true { model.close(item) } else { ending = true }
            }
                .buttonStyle(DeskButtonStyle(.quiet))
                .popover(isPresented: $ending) { closeConfirmation }
        }.frame(minHeight: 42)
    }

    private var secondaryStatus: String {
        if !item.code.isEmpty { return item.grantShared ? "原窗口仍由你使用" : "点内容即可撤销授权" }
        if manual {
            if model.paused { return "解除全部暂停后可交给 AI" }
            if item.kind == "native" { return "交给 AI 后可改写原窗口的文字" }
            if item.kind == "note" { return "AI 可改写文稿，建议先另开副本" }
            return "交给 AI 时需新口令"
        }
        if !item.lastAction.isEmpty { return item.lastAction }
        return "点窗口即可接管"
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("最近操作").font(.headline)
            if item.history.isEmpty {
                Text("暂无操作记录").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(item.history.enumerated()), id: \.offset) { _, text in
                            Text(text).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }.frame(height: min(264, CGFloat(item.history.count) * 40))
            }
        }.padding(18).frame(width: 310, alignment: .leading)
    }

    private var closeConfirmation: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("结束这个工作区？").font(.headline)
            Text(item.kind == "native" ? "停止接入，保留本机原窗口。" : "窗口将关闭。请先保存还需要的内容。")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { ending = false }
                Button("结束", role: .destructive) {
                    ending = false
                    model.close(item)
                }
            }
        }.padding(18).frame(width: 284)
    }
}

@MainActor
private struct AddressBar: View {
    @ObservedObject var model: DeskModel
    @ObservedObject var item: DeskItem
    @ViewState private var address = ""
    @FocusState private var editing: Bool
    var body: some View {
        HStack(spacing: 4) {
            ToolButton("后退", "chevron.left") { model.history(item, op: "back") }
            ToolButton("前进", "chevron.right") { model.history(item, op: "forward") }
            ToolButton("重新载入", "arrow.clockwise") { model.history(item, op: "reload") }
            HStack(spacing: 8) {
                if item.loading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: item.url == "desk:home" ? "house" : "globe")
                        .font(.callout).foregroundStyle(.secondary)
                }
                TextField("网址", text: $address)
                    .textFieldStyle(.plain).focused($editing)
                    .onSubmit { model.navigate(item, url: address) }
                    .onAppear { address = item.url }
                    .onChange(of: item.url) { _, value in if !editing { address = value } }
                    .onExitCommand { address = item.url }
                Button { model.navigate(item, url: address) } label: {
                    Image(systemName: "arrow.right.circle.fill").foregroundStyle(.secondary)
                }.buttonStyle(.plain).accessibilityLabel("前往网址").help("前往网址")
            }
            .padding(.horizontal, 10).frame(height: 29)
            .background(Palette.page, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.edge))
            .padding(.leading, 5)
        }
        .disabled(item.state != "manual" || !item.code.isEmpty)
        .padding(.horizontal, 10).frame(height: 46)
    }
}

// Keep AppKit's own event routing for manual work. In AI mode the containing view
// absorbs the initial press and scroll so neither is forwarded to the live document.
@MainActor
private struct Surface: NSViewRepresentable {
    let content: NSView
    let manual: Bool
    let claim: () -> Void

    final class Box: NSView, DeskFocusBoundary {
        var blocksInput: Bool { !manual }
        var manual = false {
            didSet { if manual != oldValue { watchFocus() } }
        }
        var claim: (() -> Void)?
        weak var hosted: NSView?
        private var focusObservation: NSKeyValueObservation?

        // Hit testing alone doesn't prevent Tab, reverse Tab or a webpage from
        // placing the insertion point inside a read-only tile. Observe only the
        // hosting window and only while this subtree is not interactive.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            watchFocus()
        }
        private func watchFocus() {
            focusObservation?.invalidate()
            focusObservation = nil
            guard !manual, let window else { return }
            clearReadOnlyFocus()
            focusObservation = window.observe(\.firstResponder, options: []) { [weak self] _, _ in
                // Don't re-enter AppKit while it is changing the first responder.
                DispatchQueue.main.async { [weak self] in self?.clearReadOnlyFocus() }
            }
        }
        private func clearReadOnlyFocus() {
            guard !manual, let window, let view = hosted, view.superview === self,
                  let focus = window.firstResponder as? NSView,
                  focus === view || focus.isDescendant(of: view) else { return }
            window.makeFirstResponder(nil)
        }
        override var canBecomeKeyView: Bool { false }
        override var acceptsFirstResponder: Bool { false }
        override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool {
            manual && super.validateProposedFirstResponder(responder, for: event)
        }

        func mount(_ view: NSView, interactive: Bool) {
            guard hosted !== view else { return }
            detach()
            // The same document can move between two SwiftUI trees in a single update.
            // Only release focus belonging to that document when entering read-only mode.
            if !interactive, let focus = view.window?.firstResponder as? NSView,
               focus === view || focus.isDescendant(of: view) {
                view.window?.makeFirstResponder(nil)
            }
            view.removeFromSuperview()
            hosted = view
            view.autoresizingMask = [.width, .height]
            view.frame = bounds
            addSubview(view)
        }
        func detach() {
            if let view = hosted, view.superview === self { view.removeFromSuperview() }
            hosted = nil
        }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !manual }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            manual && super.performKeyEquivalent(with: event)
        }
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let hit = super.hitTest(point) else { return nil }
            return manual ? hit : self
        }
        override func mouseDown(with event: NSEvent) { if !manual { claim?() } }
        override func rightMouseDown(with event: NSEvent) { if !manual { claim?() } }
        override func otherMouseDown(with event: NSEvent) { if !manual { claim?() } }
        override func scrollWheel(with event: NSEvent) { if manual { super.scrollWheel(with: event) } }
    }
    func makeNSView(context: Context) -> Box {
        let box = Box(frame: content.frame)
        box.manual = manual
        box.mount(content, interactive: manual)
        return box
    }
    func updateNSView(_ box: Box, context: Context) {
        box.mount(content, interactive: manual)
        box.manual = manual
        box.claim = claim
    }
    static func dismantleNSView(_ box: Box, coordinator: ()) {
        box.claim = nil
        box.detach()
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Box, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 440, height: 300))
    }
}

private struct Pointer: View {
    let point: CGPoint
    let paused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width, height = proxy.size.height
            let x = width * min(1, max(0, point.x)), y = height * min(1, max(0, point.y))
            let dx: CGFloat = x + 64 > width ? -1 : 1
            let dy: CGFloat = y + 50 > height ? -1 : 1
            let color = paused ? Palette.amber : Palette.blueFill
            ZStack(alignment: .topLeading) {
                Image(systemName: "cursorarrow").font(.system(size: 23, weight: .medium))
                    .foregroundStyle(color)
                    .shadow(color: .white, radius: 1.3)
                    .scaleEffect(x: dx, y: dy).position(x: x + 9 * dx, y: y + 11 * dy)
                Text("AI").font(.system(size: 11, weight: .bold, design: .rounded)).foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(color, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.9)))
                    .position(x: x + 34 * dx, y: y + 32 * dy)
            }
            .shadow(color: .black.opacity(0.14), radius: 3, y: 2)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: point)
        }.clipped()
    }
}

// MARK: - Explicit handoff

@MainActor
private struct GrantBar: View {
    @ObservedObject var model: DeskModel
    @ObservedObject var item: DeskItem

    private var prompt: String {
        let request = item.grantShared
            ? "{\"mode\":\"shared\",\"kind\":\"browser\",\"code\":\"\(item.code)\"}"
            : "{\"mode\":\"resume\",\"code\":\"\(item.code)\"}"
        let ask = item.grantShared
            ? "只在授权的当前站点另开窗口，使用同一登录，等我说明任务。"
            : "只接手我选定的窗口。先等我说明任务，再读取或修改内容。"
        return "请只用 ai-desk 的 desk_open 工具，参数 \(request)。\(ask)请勿操作前台鼠标或键盘。"
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text(item.grantShared ? "沿用登录另开" : "接手当前窗口").fontWeight(.semibold)
                    Text(item.code).font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Palette.blue).textSelection(.enabled)
                }
                if let site = item.grantSite, !site.isEmpty {
                    HStack(spacing: 6) {
                        Text("仅限站点").fixedSize()
                        Text(site).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(site)
                    }.font(.callout)
                } else if item.kind != "browser" {
                    Text("接手后，AI 可以读取并改写原文稿。")
                        .font(.callout).foregroundStyle(Palette.amber)
                }
                Text("一次性口令，5 分钟内有效。只把指令发给信任的 AI。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("撤销") { model.cancelGrant(item) }.buttonStyle(DeskButtonStyle(.quiet, compact: true))
            CopyPrompt(text: prompt, title: "复制授权指令")
        }.padding(14)
        .background(Palette.blue.opacity(0.075), in: RoundedRectangle(cornerRadius: 12))
    }
}

@MainActor
private struct ConnectGuide: View {
    @ObservedObject var model: DeskModel

    private let example = "请使用 ai-desk 的 desk_open 工具，参数 {\"mode\":\"isolated\",\"kind\":\"browser\",\"url\":\"desk:home\"}。使用 desk_read 查看内置页面并概括内容，不要操作我的前台。"
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("让 AI 试一试").font(.title3.bold())
            step("1", "在已配置 AI Desk 的 Codex 或 Claude Code 里新开对话。")
            step("2", "发送示例指令，让 AI 在独立窗口查看本地示例。任务会出现在左侧。")
            CopyPrompt(text: example, title: "复制示例指令")
            Divider()
            Text("使用已有内容").font(.headline)
            Text("打开工作区后，点「交给 AI」让它接手。要保留原窗口，点「沿用登录另开」，只授权当前站点。复制授权指令，发到你信任的对话。")
            Text("要接手 Chrome 原页，点左侧「连接 Chrome」。首次设置后，直接在原页点扩展图标。")
            Text("内置工作区交还时需要重新授权。Chrome 原页再点一次图标即可继续。")
            Divider()
            Text(model.clients.isEmpty ? "本次还没有收到 AI 的请求" : "本次已使用过的客户端")
                .font(.callout).foregroundStyle(.secondary)
            if !model.clients.isEmpty { Text(model.clients.joined(separator: " · ")).lineLimit(2) }
        }
        .font(.body).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        .padding(21).frame(width: 347)
    }

    private func step(_ number: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number).font(.caption.bold()).foregroundStyle(Palette.blue)
                .frame(width: 19, height: 19).background(Palette.blue.opacity(0.12), in: Circle())
            Text(text)
        }
    }
}

private struct CopyPrompt: View {
    let text: String
    let title: String
    @ViewState private var receipt = ""
    var body: some View {
        Button {
            let board = NSPasteboard.general
            board.clearContents()
            receipt = board.setString(text, forType: .string) ? "已复制" : "复制失败"
        } label: {
            Label(receipt.isEmpty ? title : receipt,
                  systemImage: receipt == "已复制" ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(DeskButtonStyle(.primary, compact: true)).fixedSize()
        .task(id: receipt) {
            guard !receipt.isEmpty else { return }
            do {
                try await Task.sleep(for: .seconds(2))
                receipt = ""
            } catch {}
        }
    }
}

// MARK: - Common visuals

private enum Palette {
    static let page = color(0xf7f8f6, 0x1b1d20)
    static let panel = color(0xffffff, 0x272a2e)
    static let sidebar = color(0xeff1ee, 0x222427)
    static let blue = color(0x225bda, 0x82afff)
    static let blueFill = color(0x245de3, 0x2967e2)
    static let green = color(0x118563, 0x55cda4)
    static let amber = color(0xc27531, 0xf2b477)
    static let edge = Color.primary.opacity(0.10)

    private static func color(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let code = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(code >> 16 & 255) / 255,
                           green: CGFloat(code >> 8 & 255) / 255,
                           blue: CGFloat(code & 255) / 255, alpha: 1)
        })
    }
}

private struct CursorShape: Shape {
    func path(in rect: CGRect) -> Path {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }
        var path = Path()
        path.move(to: p(0.02, 0.13))
        path.addQuadCurve(to: p(0.13, 0.02), control: p(-0.03, -0.03))
        path.addLine(to: p(0.64, 0.18))
        path.addQuadCurve(to: p(0.64, 0.28), control: p(0.75, 0.23))
        path.addLine(to: p(0.42, 0.36))
        path.addQuadCurve(to: p(0.36, 0.42), control: p(0.376, 0.376))
        path.addLine(to: p(0.28, 0.64))
        path.addQuadCurve(to: p(0.18, 0.64), control: p(0.23, 0.75))
        path.closeSubpath()
        return path
    }
}

private struct DeskButtonStyle: ButtonStyle {
    enum Variant { case primary, outline, quiet }
    let variant: Variant
    let compact: Bool
    @Environment(\.isEnabled) private var enabled
    init(_ variant: Variant, compact: Bool = false) { self.variant = variant; self.compact = compact }
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 12.5 : 13.5, weight: variant == .quiet ? .regular : .medium))
            .foregroundStyle(variant == .primary ? .white : Color.primary)
            .padding(.horizontal, compact ? 9 : 13)
            .frame(height: compact ? 29 : 36)
            .background(variant == .primary ? Palette.blueFill : variant == .outline ? Palette.panel : Color.clear,
                        in: RoundedRectangle(cornerRadius: compact ? 7 : 9))
            .overlay {
                if variant == .outline {
                    RoundedRectangle(cornerRadius: compact ? 7 : 9).strokeBorder(Palette.edge)
                }
            }
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.44 : configuration.isPressed ? 0.66 : 1)
    }
}

private struct ToolButton: View {
    let title: String
    let symbol: String
    let action: () -> Void
    @ViewState private var hover = false
    init(_ title: String, _ symbol: String, action: @escaping () -> Void) {
        self.title = title; self.symbol = symbol; self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 14)).frame(width: 29, height: 29)
                .background(Color.primary.opacity(hover ? 0.065 : 0), in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hover = $0 }
            .accessibilityLabel(title).help(title)
    }
}

private func glyph(_ kind: String) -> String {
    switch kind { case "browser": return "globe"; case "note": return "doc.plaintext"; default: return "macwindow" }
}
private func modeLabel(_ mode: String) -> String {
    switch mode { case "chrome": return "Chrome 原页"; case "shared": return "沿用登录"; case "resume": return "接手原窗"; default: return "独立分身" }
}
@MainActor
private func name(_ item: DeskItem) -> String {
    (item.title.isEmpty ? "未命名窗口" : item.title) + item.suffix
}
