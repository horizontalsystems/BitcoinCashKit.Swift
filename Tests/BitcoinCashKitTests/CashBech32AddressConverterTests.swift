@testable import BitcoinCashKit
import BitcoinCore
import XCTest

final class CashBech32AddressConverterTests: XCTestCase {
    private let prefix = "bitcoincash"
    private var converter: CashBech32AddressConverter!

    override func setUp() {
        super.setUp()
        converter = CashBech32AddressConverter(prefix: prefix)
    }

    override func tearDown() {
        converter = nil
        super.tearDown()
    }

    func testEmptyPayloadAddressThrowsInvalidAddressLength() {
        // the prefix plus a valid checksum over an empty payload
        let address = CashAddrBech32.encode(Data(), prefix: prefix)

        XCTAssertThrowsError(try converter.convert(address: address)) { error in
            XCTAssertEqual(error as? BitcoinCoreErrors.AddressConversion, .invalidAddressLength)
        }
    }

    func testUnsupportedPayloadSizesThrow() {
        for count in [0, 4, 8, 12, 16, 19, 36, 72] {
            XCTAssertThrowsError(try converter.convert(lockingScriptPayload: Data(repeating: 1, count: count), type: .p2pkh), "count \(count)") { error in
                XCTAssertEqual(error as? BitcoinCoreErrors.AddressConversion, .invalidAddressLength, "count \(count)")
            }
        }
    }

    func testSupportedPayloadSizesEncode() throws {
        for (sizeCode, count) in [20, 24, 28, 32, 40, 48, 56, 64].enumerated() {
            for type in [ScriptType.p2pkh, .p2sh] {
                let payload = Data((0 ..< count).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })

                let address = try converter.convert(lockingScriptPayload: payload, type: type)
                let typeBits: UInt8 = type == .p2sh ? 8 : 0
                XCTAssertEqual((address as? CashAddress)?.version, typeBits + UInt8(sizeCode), "count \(count)")

                // only 20-byte hashes decode: there is no locking script for longer ones
                if count == 20 {
                    let decoded = try converter.convert(address: address.stringValue)
                    XCTAssertEqual(decoded.lockingScriptPayload, payload)
                    XCTAssertEqual(decoded.scriptType, type)
                    XCTAssertEqual(decoded.stringValue, address.stringValue)
                } else {
                    XCTAssertThrowsError(try converter.convert(address: address.stringValue), "count \(count)")
                }
            }
        }
    }

    func testSpecVector() throws {
        // CashAddr spec test vector: 20-byte P2PKH hash F5BF48B397DAE70BE82B3CCA4793F8EB2B6CDAC9
        let hash = Data([0xF5, 0xBF, 0x48, 0xB3, 0x97, 0xDA, 0xE7, 0x0B, 0xE8, 0x2B, 0x3C, 0xCA, 0x47, 0x93, 0xF8, 0xEB, 0x2B, 0x6C, 0xDA, 0xC9])
        let string = "bitcoincash:qr6m7j9njldwwzlg9v7v53unlr4jkmx6eylep8ekg2"

        let decoded = try converter.convert(address: string)
        XCTAssertEqual(decoded.scriptType, .p2pkh)
        XCTAssertEqual(decoded.lockingScriptPayload, hash)
        XCTAssertEqual(try converter.convert(lockingScriptPayload: hash, type: .p2pkh).stringValue, string)
    }

    func testTokenAwareAddressesDecodeToTheirBaseType() throws {
        let hash = Data(repeating: 0x5A, count: 20)

        for (versionByte, type) in [(UInt8(0x10), ScriptType.p2pkh), (0x18, .p2sh)] {
            let address = CashAddrBech32.encode(Data([versionByte]) + hash, prefix: prefix)

            let decoded = try converter.convert(address: address)
            XCTAssertEqual(decoded.scriptType, type, "version \(versionByte)")
            XCTAssertEqual(decoded.lockingScriptPayload, hash, "version \(versionByte)")
        }
    }

    func testUnknownTypeThrows() {
        let hash = Data(repeating: 0x5A, count: 20)

        // type bits 0x20 and the reserved top bit
        for versionByte in [UInt8(0x20), 0x80] {
            let address = CashAddrBech32.encode(Data([versionByte]) + hash, prefix: prefix)

            XCTAssertThrowsError(try converter.convert(address: address), "version \(versionByte)") { error in
                XCTAssertEqual(error as? BitcoinCoreErrors.AddressConversion, .unknownAddressType)
            }
        }
    }

    func testP2sh32Throws() {
        // P2SH with a 32-byte hash (size bits 3)
        let address = CashAddrBech32.encode(Data([0x0B]) + Data(repeating: 0x5A, count: 32), prefix: prefix)

        XCTAssertThrowsError(try converter.convert(address: address)) { error in
            XCTAssertEqual(error as? BitcoinCoreErrors.AddressConversion, .invalidAddressLength)
        }
    }

    func testDecodedPayloadIsZeroBased() throws {
        let payload = Data(repeating: 0xAB, count: 20)
        let address = try converter.convert(lockingScriptPayload: payload, type: .p2pkh)

        let decoded = try converter.convert(address: address.stringValue)
        XCTAssertEqual(decoded.lockingScriptPayload.startIndex, 0)
        XCTAssertEqual(decoded.lockingScriptPayload[0], 0xAB)
    }

    func testP2pkhAddressOfPublicKeyWithoutP2pkhHashThrows() throws {
        // a watch-only P2SH address: the public key has no P2PKH hash
        let publicKey = try WatchAddressPublicKey(data: Data(repeating: 1, count: 20), scriptType: .p2sh)

        XCTAssertThrowsError(try converter.convert(publicKey: publicKey, type: .p2pkh)) { error in
            XCTAssertEqual(error as? BitcoinCoreErrors.AddressConversion, .invalidAddressLength)
        }
    }
}
