import SwiftUI
import FrostCore

@MainActor
public struct FrostPanel: View {
    @ObservedObject private var model: FrostModel
    private let menuBar: Bool
    @FocusState private var typing: Bool

    public init(model: FrostModel, menuBar: Bool = false) {
        self.model = model
        self.menuBar = menuBar
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The link field is always there, so the next link can go in at any
            // time; in the window it shares the title bar with the traffic lights.
            addBar.padding(.leading, menuBar ? 0 : 58).padding(.bottom, 14)
            Divider()
            Group {
                if model.batch.items.isEmpty { emptyHint }
                else { QueueSection(model: model, compact: menuBar) }
            }.padding(.vertical, 14)
            Divider()
            settings.padding(.top, 9).padding(.bottom, 13)
                .disabled(model.batch.busy)
            if let note = model.notice {
                Text(note).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.bottom, 10)
            }
            action
            footer.padding(.top, 12)
        }
        .padding(.horizontal, menuBar ? 20 : 22)
        .padding(.top, menuBar ? 16 : 9)
        .padding(.bottom, 16)
        .frame(width: menuBar ? 384 : 412)
        .fixedSize(horizontal: false, vertical: true)
        .background { FrostSurface(menuBar: menuBar) }
        .onAppear { typing = true }
        .onDrop(of: [.url, .plainText], isTargeted: nil) { providers in
            drop(providers)
            return true
        }
        .tint(.blue)
    }

    private var addBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "link").font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Paste YouTube links", text: $model.text)
                    .textFieldStyle(.plain).font(.system(size: 14))
                    .focused($typing)
                    .autocorrectionDisabled()
                    .onSubmit { model.addFromField(); typing = true }
                    .accessibilityLabel("YouTube links")
                if model.text.isEmpty {
                    Button("Paste") { model.paste(); typing = true }
                        .help("Add the links on the clipboard")
                } else {
                    Button("Add") { model.addFromField(); typing = true }
                        .disabled(model.links.isEmpty)
                }
            }
            .buttonStyle(TextAction())
            .padding(.horizontal, 10).frame(height: 32)
            .background(Color.primary.opacity(0.07),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            more
        }
    }

    private var more: some View {
    Menu {
        if menuBar, let show = model.onShowWindow {
            Button("Open window") { show() }
            Divider()
        }
        if let login = model.onLoginChange {
            Toggle("Launch at login", isOn: Binding(get: { model.launchAtLogin },
                                                  set: { login($0) }))
        }
        if let update = model.onUpdate {
            Button("Update yt-dlp") { update() }.disabled(model.batch.busy)
        }
        if !model.scenarios.isEmpty {
            Menu("Demo states") {
                ForEach(model.scenarios.indices, id: \.self) { i in
                    Button(model.scenarios[i].name) { model.scenarios[i].action() }
                }
            }.disabled(model.batch.busy)
        }
        Divider()
        Button("Quit YT → Premiere") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    } label: {
        Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.secondary).frame(width: 28, height: 26)
            .contentShape(Rectangle())
    }
    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    .accessibilityLabel("More options")
    }

    private var emptyHint: some View {
        Text("Paste links above, or drop them anywhere on this panel.")
            .font(.callout).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Links dragged in from a browser or as text go straight into the list.
    private func drop(_ providers: [NSItemProvider]) {
        for provider in providers {
            if provider.canLoadObject(ofClass: NSURL.self) {
                _ = provider.loadObject(ofClass: NSURL.self) { item, _ in
                    guard let text = (item as? NSURL)?.absoluteString else { return }
                    Task { @MainActor in model.add(text) }
                }
            } else if provider.canLoadObject(ofClass: NSString.self) {
                _ = provider.loadObject(ofClass: NSString.self) { item, _ in
                    guard let text = item as? String else { return }
                    Task { @MainActor in model.add(text) }
                }
            }
        }
    }

    private var settings: some View {
        VStack(spacing: 0) {
            option("Quality") {
                selector(model.qualities, value: $model.options.quality, name: "Quality")
            }
            option("Prefer H.264") {
                Toggle("Prefer H.264", isOn: $model.options.preferH264)
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
            }.help("Prefer a compatible H.264 stream to skip re-encoding up to 1080p.")
            option("Browser cookies") {
                selector(["Off"] + model.browsers, value: $model.options.cookies, name: "Browser cookies")
            }
            option("Save to") {
                Button { model.chooseFolder() } label: {
                    HStack(spacing: 6) {
                        Text(model.options.folder.lastPathComponent)
                            .lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .medium))
                    }.frame(maxWidth: 214, alignment: .trailing)
                }
                .buttonStyle(TextAction()).help(model.options.folder.path)
                .accessibilityLabel("Save to \(model.options.folder.path)")
            }
        }
    }

    private func option<Control: View>(_ label: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 10) {
            Text(label).fontWeight(.medium).fixedSize()
            Spacer(minLength: 0)
            control()
        }.font(.system(size: 14)).frame(height: menuBar ? 32 : 33)
    }

    private func selector(_ values: [String], value: Binding<String>, name: String) -> some View {
        Menu {
            ForEach(values, id: \.self) { item in
                Button {
                    value.wrappedValue = item
                } label: {
                    if item == value.wrappedValue { Label(item, systemImage: "checkmark") }
                    else { Text(item) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(value.wrappedValue)
                Image(systemName: "chevron.down").font(.system(size: 11, weight: .medium))
            }.foregroundStyle(Color.primary.opacity(0.74)).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(Text(name)).accessibilityValue(Text(value.wrappedValue))
    }

    private var action: some View {
        let button = Button { model.submit() } label: {
            Text(model.primary).lineLimit(1).minimumScaleFactor(0.9)
                .frame(maxWidth: .infinity).overlay(alignment: .trailing) {
                    if !model.batch.busy && model.batch.paused.isEmpty {
                        HStack(spacing: 3) {
                            Image(systemName: "command")
                            Image(systemName: "return")
                        }.font(.system(size: 12)).opacity(0.83).padding(.trailing, 14)
                        .accessibilityHidden(true)
                    }
                }
        }.buttonStyle(MainAction(cancel: model.batch.busy)).disabled(!model.canSubmit)
        return Group {
            if model.batch.busy || !model.batch.paused.isEmpty { button }
            else { button.keyboardShortcut(.return, modifiers: .command) }
        }
    }

    private var footer: some View {
        HStack {
            Text(model.version.isEmpty ? "yt-dlp" : "yt-dlp \(model.version)")
                .foregroundStyle(.secondary)
            Spacer()
            if model.updateAvailable, let update = model.onUpdate {
                Button("Update") { update() }
                    .buttonStyle(TextAction()).disabled(model.batch.busy)
                    .help("Update yt-dlp")
            }
            if let author = model.authorLink {
                Button(author.label) { NSWorkspace.shared.open(author.url) }
                    .buttonStyle(TextAction())
                    .help(author.url.absoluteString)
            }
        }.font(.system(size: 12))
    }
}
