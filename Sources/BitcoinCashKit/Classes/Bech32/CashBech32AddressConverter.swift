import BitcoinCore
import Foundation

public class CashBech32AddressConverter: IAddressConverter {
    /// Payload sizes a CashAddr version byte can express; the index is the 3-bit size code (bit 2 set from 40 bytes on)
    private static let payloadSizes = [20, 24, 28, 32, 40, 48, 56, 64]

    private let prefix: String

    public init(prefix: String) {
        self.prefix = prefix
    }

    public func convert(address: String) throws -> Address {
        var correctedAddress = address
        if address.firstIndex(of: ":") == nil {
            correctedAddress = "\(prefix):\(address)"
        }
        if let cashAddrData = CashAddrBech32.decode(correctedAddress) {
            guard prefix == cashAddrData.prefix else {
                throw BitcoinCoreErrors.AddressConversion.wrongAddressPrefix
            }
            // version byte: the top bit must be zero, the next 4 bits are the type, the last 3 bits the payload size
            // (0 - 20 bytes, each next value 4 or 8 bytes more: 24, 28, 32, 40, 48, 56, 64)

            // a valid checksum over an empty payload decodes to empty data
            guard let versionByte = cashAddrData.data.first else {
                throw BitcoinCoreErrors.AddressConversion.invalidAddressLength
            }
            guard versionByte & 0b1000_0000 == 0 else {
                throw BitcoinCoreErrors.AddressConversion.unknownAddressType
            }

            // 0x10 and 0x18 are the token-aware forms (CashTokens) of P2PKH and P2SH; their locking scripts are the same
            let type: AddressType
            switch versionByte & 0b0111_1000 {
            case 0x00, 0x10: type = .pubKeyHash
            case 0x08, 0x18: type = .scriptHash
            default: throw BitcoinCoreErrors.AddressConversion.unknownAddressType
            }

            let sizeOffset = (versionByte & 0b0000_0100) >> 2 == 1
            let size = 20 + (sizeOffset ? 20 : 0) + (versionByte & 0b0000_0011) * (sizeOffset ? 8 : 4) // first 3 value with steps by 4, than by 8

            let hex = Data(cashAddrData.data.dropFirst())
            // Only 20-byte hashes have a locking script here: a 32-byte P2SH (P2SH32) would need OP_HASH256, which the kit does not build
            guard hex.count == size, size == 20 else {
                throw BitcoinCoreErrors.AddressConversion.invalidAddressLength
            }
            return CashAddress(type: type, payload: hex, cashAddrBech32: correctedAddress, version: versionByte)
        }
        throw BitcoinCoreErrors.AddressConversion.unknownAddressType
    }

    public func convert(lockingScriptPayload: Data, type: ScriptType) throws -> Address {
        let addressType: AddressType
        switch type {
        case .p2pkh, .p2pk:
            addressType = AddressType.pubKeyHash
        case .p2sh:
            addressType = AddressType.scriptHash
        default: throw BitcoinCoreErrors.AddressConversion.unknownAddressType
        }
        // make version byte use rules in convert address method
        guard let sizeCode = Self.payloadSizes.firstIndex(of: lockingScriptPayload.count) else {
            throw BitcoinCoreErrors.AddressConversion.invalidAddressLength
        }
        let versionByte = addressType.rawValue + UInt8(sizeCode)
        let bech32 = CashAddrBech32.encode(Data([versionByte]) + lockingScriptPayload, prefix: prefix)
        return CashAddress(type: addressType, payload: lockingScriptPayload, cashAddrBech32: bech32, version: versionByte)
    }

    public func convert(publicKey: PublicKey, type: ScriptType) throws -> Address {
        try convert(lockingScriptPayload: publicKey.hashP2pkh, type: type)
    }
}
