// ∅ 2026 lil org

import Foundation
import WalletDomain

public struct TransactionInspector: Sendable {
    private struct FixedCall: Sendable {
        enum Word: String {
            case address, bool, uint8, uint256, bytes32
        }

        let signature: String
        let hexLength: Int

        init(_ name: String, _ inputs: Word...) {
            signature = name + "(" + inputs.map(\.rawValue).joined(separator: ",") + ")"
            hexLength = 8 + inputs.count * 64
        }

        var selector: String {
            WalletEncoding.hexString(WalletEncoding.keccak256(data: Data(signature.utf8)).prefix(4))
        }
    }

    private static let calls: [String: FixedCall] = {
        let signatures: [FixedCall] = [
            .init("transfer", .address, .uint256),
            .init("transferFrom", .address, .address, .uint256),
            .init("approve", .address, .uint256),
            .init("increaseAllowance", .address, .uint256),
            .init("decreaseAllowance", .address, .uint256),
            .init("permit", .address, .address, .uint256, .uint256, .uint8, .bytes32, .bytes32),
            .init("setApprovalForAll", .address, .bool),
            .init("safeTransferFrom", .address, .address, .uint256),
            .init("mint", .uint256),
            .init("mint", .address, .uint256),
            .init("mint", .uint256, .address),
            .init("burn", .uint256),
            .init("burnFrom", .address, .uint256),
            .init("deposit"),
            .init("deposit", .uint256),
            .init("deposit", .uint256, .address),
            .init("withdraw", .uint256),
            .init("withdraw", .uint256, .address, .address),
            .init("redeem", .uint256, .address, .address),
            .init("stake", .uint256),
            .init("unstake", .uint256),
            .init("claim"),
            .init("getReward"),
            .init("delegate", .address),
            .init("castVote", .uint256, .uint8),
            .init("transferOwnership", .address),
            .init("acceptOwnership"),
            .init("renounceOwnership")
        ]
        return Dictionary(grouping: signatures, by: \.selector).compactMapValues { $0.count == 1 ? $0.first : nil }
    }()

    private enum ParsedArgument {
        case type(String)
        case tuple([ParsedArgument], suffix: String)
    }

    private struct SignatureResourceFrame {
        var maximumDepth = 0
        var argumentDepth = 0
        var hasArgument = false
        var inArraySuffix = false

        mutating func finishArgument() {
            maximumDepth = max(maximumDepth, argumentDepth)
            argumentDepth = 0
            hasArgument = false
            inArraySuffix = false
        }
    }

    public init() {}

    @concurrent
    public func interpret(data: String) async throws -> String? {
        try Task.checkCancellation()
        let hex = data.hasPrefix("0x") ? data.dropFirst(2) : data[...]
        let selector = hex.prefix(8).lowercased()
        guard selector.utf8.count == 8, let call = Self.calls[selector],
              hex.utf8.count == call.hexLength else { return nil }
        try Task.checkCancellation()
        let decoded = decode(data: data, nameHex: selector, signature: call.signature)
        try Task.checkCancellation()
        return decoded
    }

    public func decode(data: String, nameHex: String, signature: String) -> String? {
        guard Self.hasSafeSignatureResources(signature) else { return nil }
        guard let start = signature.firstIndex(of: "("), signature.hasSuffix(")") else { return nil }
        let name = signature.prefix(upTo: start)
        let args = String(signature.dropFirst(name.count + 1).dropLast())
        guard let parsedArguments = parseArguments(args) else { return nil }
        let inputs = parsedArguments.map { argToDict(arg: $0) }
        let dict: [String: Any] = ["inputs": inputs, "name": name, "outputs": []]
        let abi = [nameHex: dict]
        if let abiData = try? JSONSerialization.data(withJSONObject: abi),
           let abiString = String(data: abiData, encoding: .utf8),
           let callData = WalletEncoding.hexData(string: data),
           let decoded = WalletEncoding.decodeEthereumCall(data: callData, abi: abiString),
           let decodedData = decoded.data(using: .utf8),
           let decodedInputs = (try? JSONSerialization.jsonObject(with: decodedData) as? [String: Any])?["inputs"] as? [[String: Any]] {
            let values = decodedInputs.compactMap { flatValueFrom(input: $0) }
            guard values.count == decodedInputs.count else { return nil }
            guard values.isEmpty || values.contains(where: { !$0.isEmpty }) else { return nil }
            let flat = [signature] + values
            return flat.joined(separator: "\n\n")
        } else {
            return nil
        }
    }

    private static func hasSafeSignatureResources(_ signature: String) -> Bool {
        guard signature.utf8.count <= 16_384 else { return false }
        guard let start = signature.firstIndex(of: "(") else { return true }
        var nodes = 0
        var frames = [SignatureResourceFrame()]
        for character in signature[signature.index(after: start)...] {
            let current = frames.count - 1
            switch character {
            case "(":
                nodes += 1
                frames.append(SignatureResourceFrame())
            case ")":
                frames[current].finishArgument()
                if frames.count > 1 {
                    let tupleDepth = frames.removeLast().maximumDepth + 1
                    frames[frames.count - 1].argumentDepth += tupleDepth
                    frames[frames.count - 1].hasArgument = true
                }
            case ",":
                frames[current].finishArgument()
            case "[":
                nodes += 1
                frames[current].argumentDepth += 1
                frames[current].inArraySuffix = true
            case "]":
                frames[current].inArraySuffix = false
            default:
                if !character.isWhitespace, !frames[current].hasArgument, !frames[current].inArraySuffix {
                    nodes += 1
                    frames[current].hasArgument = true
                }
            }
            guard frames.count <= 33, nodes <= 1_024,
                  frames.last!.argumentDepth <= 32, frames.last!.maximumDepth <= 32 else { return false }
        }
        while frames.count > 1 {
            frames[frames.count - 1].finishArgument()
            let tupleDepth = frames.removeLast().maximumDepth + 1
            frames[frames.count - 1].argumentDepth += tupleDepth
        }
        frames[0].finishArgument()
        return frames[0].maximumDepth <= 32
    }

    private func parseArguments(_ arguments: String) -> [ParsedArgument]? {
        var args = [ParsedArgument]()
        var currentArg = ""
        var parenthesisLevel = 0
        var pendingTupleComponents: [ParsedArgument]?

        func appendCurrentArgument() -> Bool {
            let text = currentArg.trimmingCharacters(in: .whitespacesAndNewlines)
            defer {
                currentArg = ""
                pendingTupleComponents = nil
            }
            if let pendingTupleComponents {
                guard isTupleSuffix(text) else { return false }
                args.append(.tuple(pendingTupleComponents, suffix: text))
            } else if !text.isEmpty {
                args.append(.type(text))
            }
            return true
        }

        for char in arguments {
            if char == "(" {
                guard pendingTupleComponents == nil else { return nil }
                if parenthesisLevel == 0, !currentArg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return nil
                }
                parenthesisLevel += 1
                if parenthesisLevel > 1 {
                    currentArg.append(char)
                }
            } else if char == ")" {
                parenthesisLevel -= 1
                guard parenthesisLevel >= 0 else { return nil }
                if parenthesisLevel > 0 {
                    currentArg.append(char)
                } else if parenthesisLevel == 0 {
                    guard let components = parseArguments(currentArg) else { return nil }
                    pendingTupleComponents = components
                    currentArg = ""
                }
            } else if char == "," {
                if parenthesisLevel == 0 {
                    guard appendCurrentArgument() else { return nil }
                } else {
                    currentArg.append(char)
                }
            } else {
                currentArg.append(char)
            }
        }

        guard parenthesisLevel == 0, appendCurrentArgument() else { return nil }

        return args
    }

    private func flatValueFrom(input: [String: Any], inAggregate: Bool = false) -> String? {
        if let components = input["components"] as? [[String: Any]] {
            return flatTupleFrom(components: components)
        }
        guard let value = input["value"] else { return nil }
        return flatValueFrom(value: value, type: input["type"] as? String, inAggregate: inAggregate)
    }

    private func flatValueFrom(value: Any, type: String?, inAggregate: Bool) -> String? {
        if let value = value as? String {
            if inAggregate, type == "string" {
                return quotedString(value)
            }
            return value
        }
        if let value = value as? Bool {
            return value ? "true" : "false"
        }
        if let values = value as? [Any], values.isEmpty {
            return "[]"
        }
        if let components = value as? [[String: Any]] {
            return flatTupleFrom(components: components)
        }
        if let values = value as? [Any] {
            let elementType = arrayElementType(from: type)
            let flatValues = values.compactMap { flatValueFrom(value: $0, type: elementType, inAggregate: true) }
            guard flatValues.count == values.count else { return nil }
            return "[" + flatValues.joined(separator: ", ") + "]"
        }
        return nil
    }

    private func flatTupleFrom(components: [[String: Any]]) -> String? {
        let flatComponents = components.compactMap { flatValueFrom(input: $0, inAggregate: true) }
        guard flatComponents.count == components.count else { return nil }
        let joined = flatComponents.joined(separator: ", ")
        return "(" + joined + ")"
    }

    private func argToDict(arg: ParsedArgument) -> [String: Any] {
        switch arg {
        case let .type(argString):
            return ["name": "", "type": argString]
        case let .tuple(args, suffix):
            let components = args.map { argToDict(arg: $0) }
            return ["name": "", "type": "tuple" + suffix, "components": components]
        }
    }

    private func isTupleSuffix(_ suffix: String) -> Bool {
        var remaining = suffix[...]
        while !remaining.isEmpty {
            guard remaining.first == "[" else { return false }
            guard let close = remaining.firstIndex(of: "]") else { return false }
            let countStart = remaining.index(after: remaining.startIndex)
            let count = remaining[countStart..<close]
            guard count.allSatisfy({ $0.isNumber }) else { return false }
            remaining = remaining[remaining.index(after: close)...]
        }
        return true
    }

    private func arrayElementType(from type: String?) -> String? {
        guard let type,
              let bracket = type.lastIndex(of: "["),
              type.hasSuffix("]") else { return nil }
        return String(type[..<bracket])
    }

    private func quotedString(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let json = String(data: data, encoding: .utf8),
              json.hasPrefix("["),
              json.hasSuffix("]") else { return "\"\(value)\"" }
        return String(json.dropFirst().dropLast())
    }

}
