import BitcoinCashKit
import BitcoinCore
import HdWalletKit
import HsCryptoKit
import XCTest

final class ExternalSignerTests: XCTestCase {
    private static let words = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about".components(separatedBy: " ")
    private static let xPrivKey: UInt32 = 0x0488_ADE4

    private var walletIds = [String]()

    override func tearDown() {
        // only the files of this test's wallets; the directory can hold databases of other tests
        if let directory = try? DirectoryHelper.directoryURL(for: "BitcoinCashKit"), let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for url in urls where walletIds.contains(where: { url.lastPathComponent.contains($0) }) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        walletIds = []

        super.tearDown()
    }

    private func seed() throws -> Data {
        try XCTUnwrap(Mnemonic.seed(mnemonic: Self.words))
    }

    private func wallet(coinType: CoinType) throws -> HDWallet {
        HDWallet(seed: try seed(), coinType: coinType.rawValue, xPrivKey: Self.xPrivKey, purpose: .bip44)
    }

    private func newWalletId() -> String {
        let walletId = UUID().uuidString
        walletIds.append(walletId)
        return walletId
    }

    private func databaseFiles(walletId: String) throws -> Set<String> {
        let urls = try FileManager.default.contentsOfDirectory(at: DirectoryHelper.directoryURL(for: "BitcoinCashKit"), includingPropertiesForKeys: nil)
        // the write-ahead log and shared memory files of the same database are not databases of their own
        return Set(urls.map(\.lastPathComponent).filter { $0.contains(walletId) && !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") })
    }

    private func legacyAddress(_ publicKey: PublicKey) throws -> String {
        try Base58AddressConverter(addressVersion: 0x00, addressScriptVersion: 0x05).convert(publicKey: publicKey, type: .p2pkh).stringValue
    }

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// The deprecated synchronous entry point: in an async function the compiler picks the async overload.
    private func signSynchronously(_ kit: Kit, params: SendParameters) throws -> FullTransaction {
        try kit.signedTransaction(params: params)
    }

    private func seedKit(walletId: String, coinType: CoinType) throws -> Kit {
        try Kit(seed: seed(), walletId: walletId, networkType: .mainNet(coinType: coinType), logger: nil)
    }

    /// Stores a transaction that pays to the kit's next receive and change keys, so the kit has two outputs to spend without a network.
    private func fund(kit: Kit, walletId: String) throws {
        let receiveKey = try kit.receivePublicKey()
        let changeKey = try kit.changePublicKey()

        let outputs = [receiveKey, changeKey].enumerated().map { index, publicKey in
            Output(
                withValue: 150_000 - index * 70000, index: index,
                lockingScript: OpCode.p2pkhStart + OpCode.push(publicKey.hashP2pkh) + OpCode.p2pkhFinish,
                type: .p2pkh, lockingScriptPayload: publicKey.hashP2pkh, publicKey: publicKey
            )
        }

        // an outgoing relayed transaction is spendable without a block
        let header = Transaction(version: 1, lockTime: 0, timestamp: 1_700_000_000)
        header.isMine = true
        header.isOutgoing = true
        header.status = .relayed

        let databaseFileName = try XCTUnwrap(databaseFiles(walletId: walletId).first)
        let storage = try GrdbStorage(databaseFilePath: DirectoryHelper.directoryURL(for: "BitcoinCashKit").appendingPathComponent(databaseFileName).path)
        try storage.add(transaction: FullTransaction(header: header, inputs: [], outputs: outputs))
    }

    private func sendParameters() -> SendParameters {
        // more than the larger output, so both are spent; deterministic order of inputs and outputs
        SendParameters(address: "bitcoincash:qqyx49mu0kkn9ftfj6hje6g2wfer34yfnq5tahq3q6", value: 200_000, feeRate: 3, sortType: .bip69, senderPay: true, rbfEnabled: false)
    }

    /// Opens one wallet's database with a kit that holds the private keys and with a kit that signs through `signer`, and compares what they sign.
    private func assertSignsIdentically(
        walletId: String, signer: KeyBackedSigner,
        privateKeyKit: Kit, externalKit: () throws -> Kit, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try fund(kit: privateKeyKit, walletId: walletId)
        let filesBefore = try databaseFiles(walletId: walletId)

        let externalKit = try externalKit()

        // the second kit opened the database of the first one: no new file, and it sees the stored outputs
        XCTAssertEqual(filesBefore.count, 1, file: file, line: line)
        XCTAssertEqual(try databaseFiles(walletId: walletId), filesBefore, file: file, line: line)
        XCTAssertEqual(try externalKit.unspentOutputs(filters: UtxoFilters()).count, 2, file: file, line: line)
        XCTAssertEqual(externalKit.receiveAddress(), privateKeyKit.receiveAddress(), file: file, line: line)

        let expected = try signSynchronously(privateKeyKit, params: sendParameters())
        let actual = try await externalKit.signedTransaction(params: sendParameters())

        XCTAssertEqual(expected.inputs.count, 2, file: file, line: line)
        XCTAssertEqual(
            hex(TransactionSerializer.serialize(transaction: actual)), hex(TransactionSerializer.serialize(transaction: expected)),
            file: file, line: line
        )

        // one call for the transaction, a request per input, signed with the Bitcoin Cash sighash through ECDSA
        XCTAssertEqual(signer.calls.count, 1, file: file, line: line)
        let requests = signer.calls.first ?? []
        XCTAssertEqual(requests.count, 2, file: file, line: line)
        XCTAssertTrue(requests.allSatisfy { $0.scheme == .ecdsa && $0.account == 0 && $0.index == 0 && $0.digest.count == 32 }, file: file, line: line)
        XCTAssertEqual(Set(requests.map(\.external)), [true, false], file: file, line: line)

        // a kit with an external signer cannot sign synchronously
        XCTAssertThrowsError(try signSynchronously(externalKit, params: sendParameters()), file: file, line: line) { error in
            XCTAssertEqual(error as? BitcoinCore.SendError, .asyncSignerRequired, file: file, line: line)
        }
    }

    func testAddressesMatchSeedInitializerOnFixedVectors() throws {
        // BIP44 first addresses of the test mnemonic, in the legacy form: m/44'/145'/0'/0/0 and m/44'/0'/0'/0/0
        let vectors: [(coinType: CoinType, legacy: String, cash: String?)] = [
            (.type145, "1mW6fDEMjKrDHvLvoEsaeLxSCzZBf3Bfg", "bitcoincash:qqyx49mu0kkn9ftfj6hje6g2wfer34yfnq5tahq3q6"),
            (.type0, "1LqBGSKuX5yYUonjxT5qGfpUsXKYYWeabA", nil),
        ]

        for vector in vectors {
            let networkType = Kit.NetworkType.mainNet(coinType: vector.coinType)
            let wallet = try wallet(coinType: vector.coinType)
            let source = PublicKeySourceStub(wallet: wallet)

            let seedKit = try seedKit(walletId: newWalletId(), coinType: vector.coinType)
            let sourceKit = try Kit(publicKeySource: source, inputSigner: nil, walletId: newWalletId(), networkType: networkType, logger: nil)

            XCTAssertEqual(try legacyAddress(sourceKit.receivePublicKey()), vector.legacy)
            if let cash = vector.cash {
                XCTAssertEqual(sourceKit.receiveAddress(), cash)
            }
            XCTAssertEqual(sourceKit.receiveAddress(), seedKit.receiveAddress())
            XCTAssertEqual(try sourceKit.changePublicKey().raw, try seedKit.changePublicKey().raw)

            // receive and change keys of the first accounts, beyond the stored gap too
            for path in ["0/0/0", "0/0/19", "0/0/250", "0/1/0", "0/1/7", "1/0/0", "1/1/3", "2/0/11"] {
                XCTAssertEqual(try sourceKit.publicKey(byPath: path).raw, try seedKit.publicKey(byPath: path).raw, path)
            }

            let accountPublicKey = try wallet.privateKey(account: 0).publicKey()
            let firstAddress = try Kit.firstAddress(accountPublicKey: accountPublicKey, networkType: networkType).stringValue
            XCTAssertEqual(firstAddress, try Kit.firstAddress(seed: seed(), networkType: networkType).stringValue)
            XCTAssertEqual(firstAddress, seedKit.receiveAddress())

            // a key that is not an account key would give an address no kit scans
            for wrongDepthKey in [try wallet.privateKey(account: 0, index: 0, chain: .external).publicKey(), HDPrivateKey(seed: try seed(), xPrivKey: Self.xPrivKey).publicKey()] {
                XCTAssertThrowsError(try Kit.firstAddress(accountPublicKey: wrongDepthKey, networkType: networkType))
            }
        }
    }

    func testPublicKeySourceKitOpensSeedDatabaseAndSignsIdentically() async throws {
        for coinType: CoinType in [.type145, .type0] {
            let walletId = newWalletId()
            let networkType = Kit.NetworkType.mainNet(coinType: coinType)
            let wallet = try wallet(coinType: coinType)
            let signer = KeyBackedSigner { request in
                try wallet.privateKey(account: request.account, index: request.index, chain: request.external ? .external : .internal).raw
            }

            try await assertSignsIdentically(
                walletId: walletId, signer: signer,
                privateKeyKit: try seedKit(walletId: walletId, coinType: coinType),
                externalKit: { try Kit(publicKeySource: PublicKeySourceStub(wallet: wallet), inputSigner: signer, walletId: walletId, networkType: networkType, logger: nil) }
            )
        }
    }

    func testAccountPublicKeyWithSignerOpensAccountKeyDatabaseAndSignsIdentically() async throws {
        let walletId = newWalletId()
        let networkType = Kit.NetworkType.mainNet(coinType: .type145)
        let accountPrivateKey = try wallet(coinType: .type145).privateKey(account: 0)
        let accountWallet = HDAccountWallet(privateKey: accountPrivateKey)
        let signer = KeyBackedSigner { request in
            try accountWallet.privateKey(index: request.index, chain: request.external ? .external : .internal).raw
        }

        try await assertSignsIdentically(
            walletId: walletId, signer: signer,
            privateKeyKit: try Kit(extendedKey: .private(key: accountPrivateKey), walletId: walletId, networkType: networkType, logger: nil),
            externalKit: { try Kit(extendedKey: .public(key: accountPrivateKey.publicKey()), inputSigner: signer, walletId: walletId, networkType: networkType, logger: nil) }
        )
    }
}

private final class PublicKeySourceStub: IHDPublicKeySource, @unchecked Sendable {
    private let wallet: HDWallet

    init(wallet: HDWallet) {
        self.wallet = wallet
    }

    func accountPublicKey(account: Int) -> HDPublicKey? {
        try? wallet.privateKey(account: account).publicKey()
    }

    func requestAccountPublicKey(account _: Int) {}
}

private final class KeyBackedSigner: ITransactionInputSigner, @unchecked Sendable {
    enum SignError: Error { case wrongPublicKey }

    private let privateKey: (InputSigningRequest) throws -> Data
    private(set) var calls = [[InputSigningRequest]]()

    init(privateKey: @escaping (InputSigningRequest) throws -> Data) {
        self.privateKey = privateKey
    }

    func sign(_ requests: [InputSigningRequest]) async throws -> [Data] {
        calls.append(requests)

        return try requests.map { request in
            let privateKey = try privateKey(request)

            guard Crypto.publicKey(privateKey: privateKey, compressed: true) == request.publicKey else {
                throw SignError.wrongPublicKey
            }

            return try Crypto.sign(data: request.digest, privateKey: privateKey, compact: true)
        }
    }
}
