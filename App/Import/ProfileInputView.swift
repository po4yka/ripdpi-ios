import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import VisionKit

struct ProfileInputView: View {
    let onInput: (Data) -> Void
    @State private var link = ""
    @State private var showFiles = false
    @State private var showCamera = false
    @State private var photo: PhotosPickerItem?
    @State private var error: ProfileInput.Failure?
    @State private var pending: Task<Void, Never>?
    @State private var cameraResult: Result<Data, ProfileInput.Failure>?

    var body: some View {
        Form {
            Section {
                SecureField("Profile or subscription link", text: $link)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .accessibilityIdentifier("importLink")
                Button("Use link") { receive { try ProfileInput.text([link]) } }
                    .disabled(link.isEmpty).accessibilityIdentifier("useLink")
            }
            Section {
                PasteButton(payloadType: String.self) { items in
                    receive { try ProfileInput.text(items) }
                }
                .accessibilityIdentifier("pasteProfiles")
                Button("Choose file", systemImage: "doc") { showFiles = true }
                    .accessibilityIdentifier("profileFile")
            } footer: {
                Text("Paste a SOCKS5 or Trojan link, a profile list or an HTTPS subscription URL. Files can be TXT, JSON or CONF, up to 512 KiB.")
            }
            Section {
                Button("Scan QR code", systemImage: "qrcode.viewfinder") {
                    receive {
                        guard DataScannerViewController.isSupported,
                              await AVCaptureDevice.requestAccess(for: .video),
                              DataScannerViewController.isAvailable else { throw ProfileInput.Failure.camera }
                        try Task.checkCancellation()
                        showCamera = true
                        return nil
                    }
                }
                .accessibilityIdentifier("profileCamera")
                PhotosPicker(selection: $photo, matching: .images) {
                    Label("Choose QR image", systemImage: "photo")
                }
                .accessibilityIdentifier("profilePhoto")
            } footer: {
                Text("RIPDPI reads the QR code on this iPhone. It contacts a subscription server only after you confirm.")
            }
            if pending != nil { ProgressView("Reading profile data…") }
            if let error {
                Text(error.localizedDescription)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("profileInputError")
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .disabled(pending != nil)
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [
            .plainText, .json, UTType(filenameExtension: "conf") ?? .data
        ]) { result in
            switch result {
            case .success(let file): receive { try await ProfileInput.readFile(file) }
            case .failure: error = .file
            }
        }
        .onChange(of: photo) {
            guard let photo else { return }
            self.photo = nil
            receive {
                guard let value = try? await photo.loadTransferable(type: ProfileInput.Photo.self) else {
                    throw ProfileInput.Failure.qr
                }
                return value.data
            }
        }
        .sheet(isPresented: $showCamera, onDismiss: {
            defer { cameraResult = nil }
            switch cameraResult {
            case .success(let data): onInput(data)
            case .failure(let issue): error = issue
            case nil: break
            }
        }) {
            ZStack(alignment: .topTrailing) {
                ProfileScanner { result in
                    guard showCamera else { return }
                    cameraResult = result
                    showCamera = false
                }
                Button("Cancel") { showCamera = false }
                    .buttonStyle(.borderedProminent)
                    .padding()
            }
        }
        .onDisappear {
            pending?.cancel()
            pending = nil
            photo = nil
            cameraResult = nil
        }
    }

    private func receive(_ read: @escaping @MainActor () async throws -> Data?) {
        guard pending == nil else { return }
        error = nil
        pending = Task { @MainActor in
            do {
                let data = try await read()
                guard !Task.isCancelled else { return }
                pending = nil
                if let data {
                    link = ""
                    onInput(data)
                }
            } catch {
                guard !Task.isCancelled else { return }
                pending = nil
                self.error = error as? ProfileInput.Failure ?? .file
            }
        }
    }
}

private struct ProfileScanner: UIViewControllerRepresentable {
    let finish: (Result<Data, ProfileInput.Failure>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                isHighFrameRateTrackingEnabled: false, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        do { try scanner.startScanning() }
        catch { Task { @MainActor in finish(.failure(.camera)) } }
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.delegate = nil
        scanner.stopScanning()
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let finish: (Result<Data, ProfileInput.Failure>) -> Void

        init(finish: @escaping (Result<Data, ProfileInput.Failure>) -> Void) { self.finish = finish }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            guard case let .barcode(code) = items.first else { return }
            scanner.stopScanning()
            guard let value = code.payloadStringValue, let data = try? ProfileInput.text([value]) else {
                return finish(.failure(.qr))
            }
            finish(.success(data))
        }

        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            finish(.failure(.camera))
        }
    }
}
