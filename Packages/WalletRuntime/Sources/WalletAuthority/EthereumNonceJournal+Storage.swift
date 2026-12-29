import CryptoKit
import Darwin
import Foundation
import Synchronization
import WalletStorageSupport

extension EthereumNonceJournal {
    static let maximumIndexBytes = 2 * 1_024 * 1_024

    struct Quarantine: Codable, Equatable {
        let recoveryEpoch: UUID
        var nonceQuarantineStartUptime: TimeInterval
        var waitingForPriorOwners: Bool
    }

    final class Storage: Sendable {
        let indexURL: URL
        private let marker: URL
        private let witnessURL: URL
        private let io: ExtensionRequestStoreFiles.IO
        private let cachedEpoch = Mutex<(digest: Data, file: FileDescriptorMetadata, epoch: UUID, recoveryDeadline: Date?)?>(nil)

        init(rootURL: URL, io: ExtensionRequestStoreFiles.IO) {
            indexURL = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
            let base = indexURL.deletingPathExtension()
            marker = base.appendingPathExtension("sha256")
            witnessURL = base.appendingPathExtension("used")
            self.io = io
        }

        var urls: [URL] { [indexURL, marker, witnessURL] }

        func fileIdentity() -> FileDescriptorMetadata? {
            var metadata = stat()
            guard Darwin.lstat(indexURL.path, &metadata) == 0 else { return nil }
            return FileDescriptorMetadata(metadata)
        }

        func cachedEpochLocked(for identity: FileDescriptorMetadata?, now: @autoclosure () -> Date) -> UUID? {
            guard case .data(let digest) = io.readSnapshot(marker, SHA256.Digest.byteCount),
                  let cached = cachedEpoch.withLock({ $0 }), cached.digest == digest, cached.file == identity,
                  io.readSnapshot(witnessURL, SHA256.Digest.byteCount) == .data(digest),
                  cached.recoveryDeadline.map({ now() >= $0 }) != false else { return nil }
            return cached.epoch
        }

        func cacheEpochLocked(_ epoch: UUID, deadline: Date?, digest: Data, identity: FileDescriptorMetadata?) {
            guard let identity, identity == fileIdentity() else { return }
            cachedEpoch.withLock { $0 = (digest, identity, epoch, deadline) }
        }

        func synchronizeLocked() throws {
            try io.synchronizePublishedFile(indexURL)
        }

        private struct PendingPublication: Codable {
            // An empty digest records a verified missing file. Nil leaves the previous state untrusted.
            let previousDigest: Data?
            let nextDigest: Data
            let previousWitness: Data?

            var isValid: Bool {
                nextDigest.count == SHA256.Digest.byteCount &&
                    (previousDigest.map { $0.isEmpty || $0.count == SHA256.Digest.byteCount } ?? true) &&
                    (previousWitness.map { $0.count <= SHA256.Digest.byteCount } ?? true)
            }
        }

        private static let maximumMarkerBytes = 512

        struct Read {
            let snapshot: RegularFileSnapshotReader.Result
            let digest: Data?
            let witness: Data?
            let verified: Bool
            let needsSeal: Bool

            var quarantine: Quarantine? {
                guard verified, case .data(let data) = snapshot,
                      let marker = try? PropertyListDecoder().decode(Quarantine.self, from: data),
                      marker.nonceQuarantineStartUptime.isFinite, marker.nonceQuarantineStartUptime >= 0 else { return nil }
                return marker
            }

            var index: Index? {
                guard verified, case .data(let data) = snapshot, data.count <= EthereumNonceJournal.maximumIndexBytes,
                      let index = try? PropertyListDecoder().decode(Index.self, from: data),
                      index.hasValidIssuanceHistory, index.hasValidReservations else { return nil }
                return index
            }
        }

        private func readWitnessLocked() throws -> Data? {
            switch io.readSnapshot(witnessURL, SHA256.Digest.byteCount) {
            case .missing: return nil
            case .data(let data): return data
            case .tooLarge: return Data()
            case .unsafe, .changed, .unavailable: throw CocoaError(.fileReadUnknown)
            }
        }

        func readLocked(sealPublication: Bool = true) throws -> Read {
            let snapshot = io.readSnapshot(indexURL, EthereumNonceJournal.maximumIndexBytes)
            let digest: Data?
            switch snapshot {
            case .missing: digest = Data()
            case .data(let data): digest = Data(SHA256.hash(data: data))
            case .tooLarge: digest = nil
            case .unsafe, .changed, .unavailable: throw CocoaError(.fileReadUnknown)
            }
            let verified: Bool
            var needsSeal = false
            var witness = try readWitnessLocked()
            switch io.readSnapshot(marker, Self.maximumMarkerBytes) {
            case .missing: verified = snapshot == .missing && witness == nil
            case .data(let bytes):
                let witnessMatches = snapshot == .missing ? witness == nil : digest != nil && witness == digest
                if let digest, digest == bytes, witnessMatches {
                    verified = true
                } else if let digest, let pending = try? PropertyListDecoder().decode(PendingPublication.self, from: bytes),
                          pending.isValid {
                    needsSeal = !sealPublication
                    if digest == pending.nextDigest, witness == pending.previousWitness || witness == digest {
                        if sealPublication {
                            try io.synchronizePublishedFile(indexURL)
                            try writeMarkerLocked(digest, at: witnessURL)
                            witness = digest
                        }
                        verified = true
                    } else {
                        verified = digest == pending.previousDigest && witness == pending.previousWitness && witnessMatches
                    }
                    if verified && sealPublication { try writeMarkerLocked(digest, at: marker) }
                } else {
                    verified = false
                }
            case .tooLarge: verified = false
            case .unsafe, .changed, .unavailable: throw CocoaError(.fileReadUnknown)
            }
            return Read(snapshot: snapshot, digest: digest, witness: witness, verified: verified, needsSeal: needsSeal)
        }

        func observeLocked() throws -> (data: Data, witnessed: Bool) {
            let read = try readLocked(sealPublication: false)
            guard read.index != nil, case .data(let data) = read.snapshot else { throw CocoaError(.fileReadCorruptFile) }
            return (data, read.witness == read.digest)
        }

        private func writeMarkerLocked(_ data: Data, at url: URL) throws {
            do { try io.replace(data, url) }
            catch {
                guard io.readSnapshot(url, Self.maximumMarkerBytes) == .data(data) else { throw error }
                try io.synchronizePublishedFile(url)
            }
        }

        @discardableResult
        func publishLocked(_ data: Data, replacing read: Read,
                           failureRecovery: ExtensionRequestStoreFiles.WriteFailureRecovery) throws -> Data {
            let nextDigest = Data(SHA256.hash(data: data))
            let pending = PendingPublication(previousDigest: read.verified ? read.digest : nil, nextDigest: nextDigest,
                                             previousWitness: read.witness)
            try writeMarkerLocked(ExtensionRequestProfileCodec.encode(pending), at: marker)
            do { try io.replace(data, indexURL) }
            catch {
                guard failureRecovery == .readBack, io.readSnapshot(indexURL, EthereumNonceJournal.maximumIndexBytes) == .data(data) else { throw error }
                try io.synchronizePublishedFile(indexURL)
            }
            try writeMarkerLocked(nextDigest, at: witnessURL)
            try writeMarkerLocked(nextDigest, at: marker)
            return nextDigest
        }

        @discardableResult
        func publishLocked(_ index: Index, replacing read: Read,
                           failureRecovery: ExtensionRequestStoreFiles.WriteFailureRecovery = .readBack) throws -> Data {
            let data = try ExtensionRequestProfileCodec.encode(index)
            guard data.count <= EthereumNonceJournal.maximumIndexBytes else { throw CocoaError(.fileWriteOutOfSpace) }
            return try publishLocked(data, replacing: read, failureRecovery: failureRecovery)
        }
    }
}
