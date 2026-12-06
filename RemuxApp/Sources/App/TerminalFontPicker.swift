import CoreText
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

enum TerminalFonts {
    @MainActor
    static func regular(_ family: String, size: CGFloat) -> UIFont {
        let descriptor = UIFontDescriptor(fontAttributes: [
            .family: family,
            .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.regular],
        ])
        return UIFont(descriptor: descriptor, size: size)
    }

    @MainActor
    static func families(monospacedOnly: Bool) -> [String] {
        UIFont.familyNames.filter { family in
            TerminalSettings.safeFontFamily(family) != nil &&
                (!monospacedOnly || regular(family, size: 14).fontDescriptor.symbolicTraits.contains(.traitMonoSpace))
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "TerminalFonts", directoryHint: .isDirectory)
    }

    private static func supports(_ url: URL) -> Bool {
        ["ttf", "otf"].contains(url.pathExtension.lowercased())
    }

    static func registerImportedFonts(in directory: URL? = nil) {
        let files = try? FileManager.default.contentsOfDirectory(
            at: directory ?? defaultDirectory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        )
        for file in files ?? [] where supports(file) {
            CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil)
        }
    }

    enum ImportError: LocalizedError {
        case unsupported, conflict, registration

        var errorDescription: String? {
            switch self {
            case .unsupported: "Choose a TrueType (.ttf) or OpenType (.otf) font with a valid family name."
            case .conflict: "A different font with the same internal name is already available."
            case .registration: "iOS couldn’t register this font."
            }
        }
    }

    @discardableResult
    static func importFile(_ url: URL, into directory: URL? = nil) throws -> String {
        guard supports(url) else { throw ImportError.unsupported }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        let descriptors = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor]
        guard let descriptor = descriptors?.first,
              let name = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String,
              let family = TerminalSettings.safeFontFamily(name) else { throw ImportError.unsupported }

        let directory = directory ?? defaultDirectory
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let file = directory.appending(path: digest + "." + url.pathExtension.lowercased())
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let exists = manager.fileExists(atPath: file.path)
        if !exists { try data.write(to: file, options: .atomic) }

        var error: Unmanaged<CFError>?
        guard CTFontManagerRegisterFontsForURL(file as CFURL, .process, &error) else {
            let code = error.map { CFErrorGetCode($0.takeRetainedValue()) }
            if exists && code == CTFontManagerError.alreadyRegistered.rawValue { return family }
            if !exists { try manager.removeItem(at: file) }
            if code == CTFontManagerError.duplicatedName.rawValue || code == CTFontManagerError.alreadyRegistered.rawValue {
                throw ImportError.conflict
            }
            throw ImportError.registration
        }
        return family
    }
}

struct TerminalFontPicker: View {
    @Binding var family: String?
    @Environment(\.dismiss) private var dismiss
    @State private var allFonts = false
    @State private var search = ""
    @State private var presentsImporter = false
    @State private var isImporting = false
    @State private var errorText: String?
    @State private var names: [String] = []

    var body: some View {
        List {
            Section {
                selectionRow("Ghostty Default", family: nil)
                if isImporting {
                    ProgressView("Importing font…")
                } else {
                    Button("Import Font…", systemImage: "square.and.arrow.down") { presentsImporter = true }
                }
                Toggle("Show all fonts", isOn: $allFonts)
            }
            Section {
                ForEach(names.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }, id: \.self) { name in
                    selectionRow(name, family: name)
                }
            }
        }
        .disabled(isImporting)
        .libraryHomeGroupedScrollBackground()
        .navigationTitle("Font Family")
        .searchable(text: $search)
        .task(id: allFonts) {
            var available = TerminalFonts.families(monospacedOnly: !allFonts)
            if let family, !available.contains(family) { available.insert(family, at: 0) }
            names = available
        }
        .fileImporter(isPresented: $presentsImporter, allowedContentTypes: [
            UTType(filenameExtension: "ttf") ?? .font,
            UTType(filenameExtension: "otf") ?? .font,
        ]) { result in
            Task { @MainActor in
                do {
                    let url = try result.get()
                    isImporting = true
                    defer { isImporting = false }
                    family = try await Task.detached(priority: .userInitiated) {
                        try TerminalFonts.importFile(url)
                    }.value
                    dismiss()
                } catch let error as CocoaError where error.code == .userCancelled {
                    return
                } catch {
                    errorText = error.localizedDescription
                }
            }
        }
        .alert("Couldn’t import font", isPresented: Binding(
            get: { errorText != nil }, set: { if !$0 { errorText = nil } }
        )) {
            Button("OK") { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
    }

    private func selectionRow(_ title: String, family value: String?) -> some View {
        Button {
            family = value
            dismiss()
        } label: {
            HStack {
                Text(title)
                    .font(value.map { .custom(TerminalFonts.regular($0, size: 17).fontName, size: 17, relativeTo: .body) } ?? .body)
                Spacer()
                if family == value { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
        }
        .accessibilityAddTraits(family == value ? .isSelected : [])
        .accessibilityIdentifier("settings.font.family." + (value ?? "default"))
    }
}
