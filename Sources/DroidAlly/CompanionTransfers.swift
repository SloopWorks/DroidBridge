import AppKit
import CryptoKit
import Darwin
import UniformTypeIdentifiers
import DroidAllyCore

private actor CompanionTransferFile {
    private var handle: FileHandle?
    func metadata(_ url: URL) throws -> (Int64, String) {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let count = values.fileSize, count >= 0, count <= 52_428_800 else { throw CompanionBoundaryError("file_too_large", "Choose a regular file no larger than 50 MiB.") }
        let input = try FileHandle(forReadingFrom: url); defer { try? input.close() }
        var digest = SHA256(), total = 0
        while let bytes = try input.read(upToCount: 65_536), !bytes.isEmpty { try Task.checkCancellation(); digest.update(data: bytes); total += bytes.count; guard total <= 52_428_800 else { throw CompanionBoundaryError("file_changed", "The file grew beyond the transfer limit.") } }
        guard total == count else { throw CompanionBoundaryError("file_changed", "The file changed. Choose it again.") }
        return (Int64(total), digest.finalize().map { String(format: "%02x", $0) }.joined())
    }
    func openRead(_ url: URL) throws { handle = try FileHandle(forReadingFrom: url) }
    func openWrite(_ url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CompanionBoundaryError("file_unavailable", "Unable to stage the received file.") }
        handle = try FileHandle(forWritingTo: url)
    }
    func read() throws -> Data { try handle?.read(upToCount: 65_536) ?? Data() }
    func write(_ data: Data) throws { try handle?.write(contentsOf: data) }
    func close() { try? handle?.close(); handle = nil }
    func checkDestination(_ destination: URL) throws {
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw CompanionBoundaryError("destination_exists", "A file already exists at that destination. Choose a different name.") }
    }
    func publish(_ stage: URL, destination: URL) throws {
        try checkDestination(destination)
        try FileManager.default.moveItem(at: stage, to: destination)
        // Preserve the downloaded-file trust boundary. Content is never opened
        // or executed by reception, regardless of its reported extension/MIME.
        let value = "0081;\(String(Int(Date().timeIntervalSince1970), radix: 16));DroidAlly;"
        _ = value.withCString { setxattr(destination.path, "com.apple.quarantine", $0, strlen($0), 0, 0) }
    }
    func remove(_ url: URL) { try? FileManager.default.removeItem(at: url) }
}

@MainActor final class CompanionTransfers {
    private enum SendFailure: Error {
        case cleanupUnconfirmed(Error)
        case deliveryUnconfirmed
    }

    private struct DownloadReceipt: Sendable {
        let device: String
        let phoneName: String
        let trustID: String
        let id: String
        let bytes: Int64
        let hash: String
        let request = UUID()

        func confirm(using broker: CompanionBrokerIPCClient) async throws {
            let reply = try await broker.request(operation: "transfer_receipt", payload: [
                "device_id": .string(device), "transfer_id": .string(id), "accepted_bytes": .number(Double(bytes)),
                "sha256": .string(hash), "status": .string("downloaded")
            ], requestID: request)
            guard reply.data["transfer_id"]?.string.flatMap(UUID.init(uuidString:)) == UUID(uuidString: id),
                  reply.data["accepted_bytes"]?.number == Double(bytes), reply.data["status"]?.string == "downloaded" else {
                throw CompanionBoundaryError("transfer_receipt_mismatch", "The phone did not confirm this exact saved file.")
            }
        }
    }

    let broker: CompanionBrokerIPCClient
    private var task: Task<Void, Never>?
    private var pendingReceipt: DownloadReceipt?
    var confirmationPending: Bool { pendingReceipt != nil }
    private(set) var canCancel = false
    private(set) var running = false
    private(set) var savedDestination: URL?
    private(set) var message = "Files stay local to the paired phone and Mac. Maximum 50 MiB per file."
    var onChange: (() -> Void)?
    init(broker: CompanionBrokerIPCClient) { self.broker = broker }

    func send(_ source: URL, device: String) {
        begin(sending: true) { [weak self, broker] id, file, progress in
            let metadata = try await file.metadata(source)
            try Task.checkCancellation()
            let identity: [String: CompanionJSON] = ["device_id": .string(device), "transfer_id": .string(id)]
            var beginPayload = identity
            beginPayload["direction"] = .string("mac_to_phone")
            beginPayload["display_name"] = .string(String(source.lastPathComponent.prefix(255)))
            beginPayload["mime_type"] = .string(UTType(filenameExtension: source.pathExtension)?.preferredMIMEType ?? "application/octet-stream")
            beginPayload["size"] = .number(Double(metadata.0))
            beginPayload["sha256"] = .string(metadata.1)
            // Await admission even when the upload task is cancelled. Deleting
            // an ID before its in-flight begin can leave a remote partial.
            let admission = Task { [beginPayload] in
                try await broker.request(operation: "transfer_begin", payload: beginPayload)
            }
            var admitted = false
            do {
                _ = try await admission.value
                admitted = true
                try Task.checkCancellation()
                try await file.openRead(source)
                var total: Int64 = 0, index = 0
                while true {
                    try Task.checkCancellation()
                    let bytes = try await file.read()
                    if bytes.isEmpty { break }
                    guard total + Int64(bytes.count) <= metadata.0 else { throw CompanionBoundaryError("file_changed", "The selected file changed while sending.") }
                    var chunk = identity
                    chunk["index"] = .number(Double(index))
                    chunk["bytes"] = .string(bytes.base64EncodedString())
                    let receipt = try await broker.request(operation: "transfer_chunk", payload: chunk)
                    guard receipt.data["accepted_bytes"]?.number == Double(total + Int64(bytes.count)) else { throw CompanionBoundaryError("transfer_receipt_mismatch", "The phone did not confirm the expected received byte count.") }
                    try Task.checkCancellation()
                    total += Int64(bytes.count)
                    index += 1
                    await progress(total, metadata.0)
                }
                await file.close()
                guard total == metadata.0 else { throw CompanionBoundaryError("file_changed", "The selected file changed while sending.") }
                await self?.beginFinalTransfer("Verifying delivery on the phone…")
                try Task.checkCancellation()
            } catch {
                let failure = error
                let rejected = ["transfer_capacity", "transfer_byte_capacity", "transfer_history_capacity",
                                "transfer_conflict", "invalid_request"]
                if !admitted, let code = (failure as? CompanionBoundaryError)?.code, rejected.contains(code) {
                    throw failure
                }
                // Cleanup survives task cancellation and keeps the transfer
                // occupied until the exact phone request has finished.
                let cleanup = Task {
                    try await broker.request(operation: "transfer_cancel", payload: identity)
                }
                do {
                    let reply = try await cleanup.value
                    guard reply.data["status"]?.string == "cancelled" else { throw SendFailure.cleanupUnconfirmed(failure) }
                } catch let error as CompanionBoundaryError where admitted && error.code == "unknown_transfer" {
                    // The phone has already retired the exact partial.
                } catch {
                    throw SendFailure.cleanupUnconfirmed(failure)
                }
                throw failure
            }
            // Once commit is sent, a timeout or shutdown can follow delivery.
            // Preserve the phone copy and ask the user to inspect its inbox.
            do {
                let result = try await broker.request(operation: "transfer_commit", payload: identity)
                guard result.data["committed"]?.bool == true, result.data["accepted_bytes"]?.number == Double(metadata.0),
                      result.data["transfer_id"]?.string.flatMap(UUID.init(uuidString:)) == UUID(uuidString: id) else {
                    throw SendFailure.deliveryUnconfirmed
                }
            } catch {
                throw SendFailure.deliveryUnconfirmed
            }
            return "File received and verified on the phone. Open its Received Files screen to save it."
        }
    }
    func receive(_ metadata: [String: CompanionJSON], destination: URL, phone: CompanionDesktopDevice) {
        guard let trustID = phone.trustID, phone.paired, phone.connected else { return }
        guard let id = metadata["transfer_id"]?.string, UUID(uuidString: id) != nil,
              let size = metadata["size"]?.number, size.isFinite, size >= 0, size <= 52_428_800, size.rounded() == size,
              let hash = metadata["sha256"]?.string, hash.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { message = "This file’s details are incomplete. Share the file again from the phone."; onChange?(); return }
        let device = phone.id
        let receipt = DownloadReceipt(device: device, phoneName: phone.name, trustID: trustID, id: id, bytes: Int64(size), hash: hash)
        begin(id: id, sending: false) { [weak self, broker] id, file, progress in
            let stage = destination.deletingLastPathComponent().appendingPathComponent(".droidally-transfer-\(UUID().uuidString).partial")
            do {
                try await file.checkDestination(destination)
                try await file.openWrite(stage)
                var total = 0, index = 0
                while total < Int(size) {
                    try Task.checkCancellation()
                    let reply = try await broker.request(operation: "transfer_download", payload: ["device_id": .string(device), "transfer_id": .string(id), "index": .number(Double(index))])
                    guard let encoded = reply.data["bytes"]?.string, let bytes = Data(base64Encoded: encoded), !bytes.isEmpty, bytes.count <= 65_536, total + bytes.count <= Int(size) else { throw CompanionBoundaryError("invalid_chunk", "The received file chunk was invalid.") }
                    try await file.write(bytes); total += bytes.count; index += 1; await progress(Int64(total), Int64(size)); await Task.yield()
                }
                await file.close()
                let actual = try await file.metadata(stage)
                guard actual.0 == Int64(size), actual.1 == hash else { throw CompanionBoundaryError("file_integrity_failed", "The received file did not match its declared size and SHA-256. It was not saved.") }
                await self?.beginFinalTransfer("Saving and confirming the verified file…")
                try Task.checkCancellation(); try await file.publish(stage, destination: destination)
                await self?.didSave(destination)
                do {
                    try await receipt.confirm(using: broker)
                    return "File saved after size and SHA-256 verification; the phone confirmed completion. It was not opened."
                } catch {
                    return await self?.recordConfirmationFailure(error, receipt: receipt) ?? "File saved and verified locally."
                }
            } catch { await file.close(); await file.remove(stage); throw error }
        }
    }
    func revealSavedFile() {
        guard let destination = savedDestination, FileManager.default.fileExists(atPath: destination.path) else {
            savedDestination = nil
            message = "The saved file may have been moved or removed. Look in the folder you chose when saving it."
            onChange?()
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([destination])
    }
    private func beginFinalTransfer(_ status: String) {
        canCancel = false
        message = status
        onChange?()
    }
    private func didSave(_ destination: URL) { savedDestination = destination }
    private func recordConfirmationFailure(_ error: Error, receipt: DownloadReceipt) -> String {
        if let failure = error as? CompanionBoundaryError,
            ["unknown_transfer", "invalid_request", "invalid_transfer", "request_conflict", "trust_changed", "trust_superseded"].contains(failure.code) {
            pendingReceipt = nil
            return "File saved and verified on this Mac. The phone no longer accepts confirmation for this transfer."
        }
        pendingReceipt = receipt
        return "File saved and verified on this Mac. Phone confirmation is pending for \(receipt.phoneName). Reconnect that phone and choose Retry File Confirmation, or dismiss the confirmation to keep the file and continue."
    }
    func confirmationRetryHelp(for phone: CompanionDesktopDevice?) -> String? {
        guard let receipt = pendingReceipt else { return nil }
        guard let phone, phone.id == receipt.device else { return "Select \(receipt.phoneName) to confirm the saved file." }
        guard phone.paired, phone.trustID == receipt.trustID else { return "The original pairing changed. Dismiss the confirmation to keep the saved file and continue." }
        guard phone.connected else { return "Reconnect \(receipt.phoneName) before retrying the confirmation." }
        return nil
    }
    func retryConfirmation(for phone: CompanionDesktopDevice?) {
        guard task == nil, let receipt = pendingReceipt, confirmationRetryHelp(for: phone) == nil else { return }
        running = true; message = "Confirming the already saved file with the phone…"; onChange?()
        task = Task { [weak self, broker] in
            do {
                try await receipt.confirm(using: broker)
                self?.pendingReceipt = nil; self?.message = "The phone confirmed the previously saved file. No file was downloaded or opened again."
            } catch {
                if let self { message = recordConfirmationFailure(error, receipt: receipt) }
            }
            self?.running = false; self?.task = nil; self?.onChange?()
        }
    }
    func dismissConfirmation() {
        guard task == nil, pendingReceipt != nil else { return }
        pendingReceipt = nil
        message = "Dismissed the pending phone confirmation. Your verified file is still saved on this Mac."
        onChange?()
    }
    private func begin(id: String = UUID().uuidString.lowercased(), sending: Bool, action: @escaping @Sendable (String, CompanionTransferFile, @escaping @Sendable (Int64, Int64) async -> Void) async throws -> String) {
        guard task == nil, pendingReceipt == nil else { message = pendingReceipt != nil ? "Retry or dismiss the previous file confirmation before starting another transfer. The verified file is already saved on this Mac." : "Wait for the current transfer to finish."; onChange?(); return }
        running = true; message = "Preparing file…"; canCancel = true
        let file = CompanionTransferFile()
        task = Task { [weak self] in
            do {
                let owner = self
                let result = try await action(id, file) { count, total in await owner?.updateProgress(count, total: total) }
                self?.message = result
            } catch SendFailure.deliveryUnconfirmed {
                self?.message = "The phone didn’t confirm delivery. Check Received Files on the phone before sending this file again."
            } catch {
                let cause: Error
                let cleanupUnconfirmed: Bool
                if case let .cleanupUnconfirmed(underlying)? = error as? SendFailure {
                    cause = underlying
                    cleanupUnconfirmed = true
                } else {
                    cause = error
                    cleanupUnconfirmed = false
                }
                let message: String
                if Task.isCancelled || cause is CancellationError {
                    message = sending ? "Sending cancelled before delivery." : "Download cancelled. The shared file remains on the phone. Select Save File again to retry."
                } else {
                    switch (cause as? CompanionBoundaryError)?.code {
                    case "transfer_byte_capacity", "transfer_history_capacity":
                        message = "The phone’s transfer storage is full. On Android, cancel a transfer or remove a received copy you’ve already saved, then try again."
                    case "transfer_capacity":
                        message = "The phone is already handling two transfers. Wait for one to finish or cancel it on Android, then try again."
                    case "transfer_cancelled":
                        message = "The phone closed this transfer. Choose the file again to start a new transfer."
                    default: message = cause.localizedDescription
                    }
                }
                self?.message = cleanupUnconfirmed
                    ? message + " The phone didn’t confirm cleanup. Open Transfers on the phone and cancel any partial copy before trying again."
                    : message
            }
            await file.close()
            self?.running = false; self?.task = nil; self?.canCancel = false; self?.onChange?()
        }
        onChange?()
    }
    private func updateProgress(_ count: Int64, total: Int64) {
        guard canCancel else { return }
        message = "Transferring \(count) of \(total) bytes · \(total == 0 ? 100 : count * 100 / total)%"
        onChange?()
    }
    func cancel() {
        guard canCancel else { return }
        canCancel = false
        task?.cancel()
        message = "Cancelling the transfer…"
        onChange?()
    }
    func shutdown() {
        onChange = nil
        if canCancel { cancel() } else { task?.cancel() }
    }
}
