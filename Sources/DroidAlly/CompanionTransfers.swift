import AppKit
import CryptoKit
import Darwin
import UniformTypeIdentifiers
import DroidAllyCore

private actor CompanionTransferFile {
    private static let maximumBytes: Int64 = 52_428_800
    private var handle: FileHandle?
    private var stage: (url: URL, identity: stat)?
    private var verified: stat?

    func prepareUpload(_ url: URL) throws -> (Int64, String) {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CompanionBoundaryError("file_unavailable", "DroidAlly couldn’t read the selected file. Choose it again.") }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        let original = try fileStatus(input)
        let snapshot = try Self.temporarySnapshot()
        do {
            let metadata = try scan(input, original: original, copyTo: snapshot)
            try snapshot.seek(toOffset: 0)
            handle = snapshot
            return metadata
        } catch {
            try? snapshot.close()
            throw error
        }
    }

    private static func temporarySnapshot() throws -> FileHandle {
        var path = Array(FileManager.default.temporaryDirectory.appendingPathComponent("droidally-upload.XXXXXX").path.utf8CString)
        let fd = mkostemp(&path, O_CLOEXEC)
        guard fd >= 0 else { throw CompanionBoundaryError("file_unavailable", "DroidAlly couldn’t prepare a private file copy. Check available Mac storage and try again.") }
        guard unlink(path) == 0 else {
            Darwin.close(fd)
            throw CompanionBoundaryError("file_unavailable", "DroidAlly couldn’t secure the temporary file copy. Choose the file again to retry.")
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func fileStatus(_ file: FileHandle) throws -> stat {
        var status = stat()
        guard fstat(file.fileDescriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_size >= 0, status.st_size <= Self.maximumBytes else {
            throw CompanionBoundaryError("file_too_large", "Choose a regular file no larger than 50 MiB.")
        }
        return status
    }

    private func scan(_ file: FileHandle, original: stat, copyTo output: FileHandle? = nil) throws -> (Int64, String) {
        var digest = SHA256()
        var total: Int64 = 0
        try file.seek(toOffset: 0)
        while let bytes = try file.read(upToCount: 65_536), !bytes.isEmpty {
            try Task.checkCancellation()
            total += Int64(bytes.count)
            guard total <= Self.maximumBytes else { throw Self.fileChanged }
            try output?.write(contentsOf: bytes)
            digest.update(data: bytes)
        }
        guard total == original.st_size, Self.sameContents(original, try fileStatus(file)) else { throw Self.fileChanged }
        return (total, digest.finalize().map { String(format: "%02x", $0) }.joined())
    }

    private static var fileChanged: CompanionBoundaryError {
        CompanionBoundaryError("file_changed", "The file changed while DroidAlly was reading it. Choose the file again.")
    }

    private static func sameFile(_ left: stat, _ right: stat) -> Bool {
        left.st_dev == right.st_dev && left.st_ino == right.st_ino
    }

    private static func sameContents(_ left: stat, _ right: stat) -> Bool {
        sameData(left, right) &&
            left.st_ctimespec.tv_sec == right.st_ctimespec.tv_sec && left.st_ctimespec.tv_nsec == right.st_ctimespec.tv_nsec
    }

    private static func sameData(_ left: stat, _ right: stat) -> Bool {
        sameFile(left, right) && left.st_size == right.st_size &&
            left.st_mtimespec.tv_sec == right.st_mtimespec.tv_sec && left.st_mtimespec.tv_nsec == right.st_mtimespec.tv_nsec
    }

    func openWrite(_ url: URL) throws {
        let fd = open(url.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CompanionBoundaryError("file_unavailable", "DroidAlly couldn’t prepare the received file. Choose a writable folder and try again.") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let identity = try fileStatus(file)
        stage = (url, identity)
        handle = file
        verified = nil
    }

    func read() throws -> Data {
        guard let handle else { throw Self.fileChanged }
        return try handle.read(upToCount: 65_536) ?? Data()
    }

    func write(_ data: Data) throws {
        guard let handle, stage != nil else { throw Self.fileChanged }
        verified = nil
        try handle.write(contentsOf: data)
    }

    func verifyDownloaded(bytes: Int64, hash: String) throws {
        guard let handle, let stage else { throw Self.fileChanged }
        let before = try fileStatus(handle)
        guard Self.sameFile(stage.identity, before) else { throw Self.fileChanged }
        let actual = try scan(handle, original: before)
        guard actual.0 == bytes, actual.1 == hash else {
            throw CompanionBoundaryError("file_integrity_failed", "The received file did not match its declared size and SHA-256. It was not saved.")
        }
        try handle.synchronize()
        guard Self.sameContents(before, try fileStatus(handle)) else { throw Self.fileChanged }
        verified = before
    }

    func close() {
        try? handle?.close()
        handle = nil
        verified = nil
    }

    func checkDestination(_ destination: URL) throws {
        var status = stat()
        if lstat(destination.path, &status) == 0 { throw Self.destinationExists }
        guard errno == ENOENT else {
            throw CompanionBoundaryError("file_unavailable", "DroidAlly couldn’t check the destination. Choose a writable folder and try again.")
        }
    }

    private static var destinationExists: CompanionBoundaryError {
        CompanionBoundaryError("destination_exists", "A file already exists at that destination. Choose a different name.")
    }

    func publish(_ stagedURL: URL, destination: URL) throws {
        guard let handle, let stage, let verified, stage.url.path == stagedURL.path,
              stagedURL.deletingLastPathComponent().path == destination.deletingLastPathComponent().path,
              Self.sameContents(verified, try fileStatus(handle)), Self.matchesPath(stagedURL, identity: stage.identity) else {
            throw Self.fileChanged
        }
        // Mark the verified inode before it becomes visible under the user’s
        // chosen name. A destination that cannot carry this marker is refused.
        let quarantine = "0081;\(String(Int(Date().timeIntervalSince1970), radix: 16));DroidAlly;"
        let result = quarantine.withCString {
            fsetxattr(handle.fileDescriptor, "com.apple.quarantine", $0, strlen($0), 0, 0)
        }
        guard result == 0 else {
            throw CompanionBoundaryError("quarantine_unavailable", "DroidAlly couldn’t mark this as a downloaded file. Choose a local Mac folder and save it again.")
        }
        try Task.checkCancellation()
        guard Self.matchesPath(stagedURL, identity: stage.identity), Self.sameData(verified, try fileStatus(handle)) else { throw Self.fileChanged }
        if renamex_np(stagedURL.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
            if errno == EEXIST || errno == ENOTEMPTY { throw Self.destinationExists }
            throw CompanionBoundaryError("file_unavailable", "DroidAlly couldn’t publish the verified file. Choose a writable local folder and try again.")
        }
        self.stage = nil
        close()
    }

    func remove(_ url: URL) {
        guard let stage, stage.url.path == url.path, Self.matchesPath(url, identity: stage.identity) else { return }
        try? FileManager.default.removeItem(at: url)
        self.stage = nil
    }

    private static func matchesPath(_ url: URL, identity: stat) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0 && status.st_mode & S_IFMT == S_IFREG && sameFile(status, identity)
    }
}

@MainActor final class CompanionTransfers {
    private enum SendFailure: Error {
        case cleanupUnconfirmed(Error)
        case deliveryUnconfirmed
    }

    private struct TransferScope: Sendable {
        let device: String
        let trustID: String
        let id: String

        func request(_ action: String, using broker: CompanionBrokerIPCClient,
                     payload: [String: CompanionJSON] = [:], requestID: UUID = UUID()) async throws -> CompanionBrokerReply {
            var fields = payload
            fields["action"] = .string(action)
            fields["device_id"] = .string(device)
            fields["expected_trust_id"] = .string(trustID)
            fields["transfer_id"] = .string(id)
            do {
                return try await broker.request(operation: "transfer_scoped", payload: fields, requestID: requestID)
            } catch let failure as CompanionBoundaryError where failure.code == "unsupported_operation" {
                throw CompanionBoundaryError("transfer_scope_unsupported", "Quit and reopen DroidAlly to update its local companion service, then try again.")
            }
        }
    }

    private struct DownloadReceipt: Sendable {
        let scope: TransferScope
        let phoneName: String
        let bytes: Int64
        let hash: String
        let request = UUID()

        func confirm(using broker: CompanionBrokerIPCClient) async throws {
            let reply = try await scope.request("receipt", using: broker, payload: [
                "accepted_bytes": .number(Double(bytes)),
                "sha256": .string(hash), "status": .string("downloaded")
            ], requestID: request)
            guard reply.data["transfer_id"]?.string.flatMap(UUID.init(uuidString:)) == UUID(uuidString: scope.id),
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

    func send(_ source: URL, phone: CompanionDesktopDevice) {
        guard let trustID = phone.trustID, phone.paired, phone.connected else { return }
        let device = phone.id
        begin(sending: true) { [weak self, broker] id, file, progress in
            let metadata = try await file.prepareUpload(source)
            try Task.checkCancellation()
            let scope = TransferScope(device: device, trustID: trustID, id: id)
            let beginPayload: [String: CompanionJSON] = [
                "direction": .string("mac_to_phone"),
                "display_name": .string(String(source.lastPathComponent.prefix(255))),
                "mime_type": .string(UTType(filenameExtension: source.pathExtension)?.preferredMIMEType ?? "application/octet-stream"),
                "size": .number(Double(metadata.0)),
                "sha256": .string(metadata.1)
            ]
            // Await admission even when the upload task is cancelled. Deleting
            // an ID before its in-flight begin can leave a remote partial.
            let admission = Task {
                try await scope.request("begin", using: broker, payload: beginPayload)
            }
            var admitted = false
            do {
                _ = try await admission.value
                admitted = true
                try Task.checkCancellation()
                var total: Int64 = 0, index = 0
                while true {
                    try Task.checkCancellation()
                    let bytes = try await file.read()
                    if bytes.isEmpty { break }
                    guard total + Int64(bytes.count) <= metadata.0 else { throw CompanionBoundaryError("file_changed", "The selected file changed while sending.") }
                    let receipt = try await scope.request("chunk", using: broker, payload: [
                        "index": .number(Double(index)), "bytes": .string(bytes.base64EncodedString())
                    ])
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
                                "transfer_conflict", "invalid_request", "trust_changed", "phone_unavailable", "transfer_scope_unsupported"]
                if !admitted, let code = (failure as? CompanionBoundaryError)?.code, rejected.contains(code) {
                    throw failure
                }
                // Cleanup survives task cancellation and keeps the transfer
                // occupied until the exact phone request has finished.
                let cleanup = Task {
                    try await scope.request("cancel", using: broker)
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
                let result = try await scope.request("commit", using: broker)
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
        let scope = TransferScope(device: phone.id, trustID: trustID, id: id)
        let receipt = DownloadReceipt(scope: scope, phoneName: phone.name, bytes: Int64(size), hash: hash)
        begin(id: id, sending: false) { [weak self, broker] _, file, progress in
            let stage = destination.deletingLastPathComponent().appendingPathComponent(".droidally-transfer-\(UUID().uuidString).partial")
            do {
                try await file.checkDestination(destination)
                try await file.openWrite(stage)
                var total = 0, index = 0
                while total < Int(size) {
                    try Task.checkCancellation()
                    let reply = try await scope.request("download", using: broker, payload: ["index": .number(Double(index))])
                    guard let encoded = reply.data["bytes"]?.string, let bytes = Data(base64Encoded: encoded), !bytes.isEmpty, bytes.count <= 65_536, total + bytes.count <= Int(size) else { throw CompanionBoundaryError("invalid_chunk", "The received file chunk was invalid.") }
                    try await file.write(bytes); total += bytes.count; index += 1; await progress(Int64(total), Int64(size)); await Task.yield()
                }
                try await file.verifyDownloaded(bytes: Int64(size), hash: hash)
                await self?.beginFinalTransfer("Saving and confirming the verified file…")
                try Task.checkCancellation(); try await file.publish(stage, destination: destination)
                await self?.didSave(destination)
                do {
                    try await receipt.confirm(using: broker)
                    return "File saved after size and SHA-256 verification; the phone confirmed completion. It was not opened."
                } catch {
                    return await self?.recordConfirmationFailure(error, receipt: receipt) ?? "File saved and verified locally."
                }
            } catch { await file.remove(stage); await file.close(); throw error }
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
        if (error as? CompanionBoundaryError)?.code == "transfer_scope_unsupported" {
            return "File saved and verified on this Mac. Phone confirmation needs an updated companion service. You can dismiss the confirmation and keep the saved file."
        }
        return "File saved and verified on this Mac. Phone confirmation is pending for \(receipt.phoneName). Reconnect that phone and choose Retry File Confirmation, or dismiss the confirmation to keep the file and continue."
    }
    func confirmationRetryHelp(for phone: CompanionDesktopDevice?) -> String? {
        guard let receipt = pendingReceipt else { return nil }
        guard let phone, phone.id == receipt.scope.device else { return "Select \(receipt.phoneName) to confirm the saved file." }
        guard phone.paired, phone.trustID == receipt.scope.trustID else { return "The original pairing changed. Dismiss the confirmation to keep the saved file and continue." }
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
