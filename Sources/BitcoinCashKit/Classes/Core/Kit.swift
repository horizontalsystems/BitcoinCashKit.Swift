import BigInt
import BitcoinCore
import Foundation
import HdWalletKit
import HsToolKit

public class Kit: AbstractKit {
    private static let name = "BitcoinCashKit"
    private static let accountDepth: UInt8 = 3 // m/purpose'/coin'/account'
    private static let svChainForkHeight = 556_767 // 2018 November 14
    private static let bchnChainForkHeight = 661_648 // 2020 November 15, 14:13 GMT
    private static let abcChainForkBlockHash = "0000000000000000004626ff6e3b936941d341c5932ece4357eeccac44e6d56c".reversedData!
    private static let bchnChainForkBlockHash = "0000000000000000029e471c41818d24b8b74c911071c4ef0b4a0509f9b5a8ce".reversedData!

    private static let legacyHeightInterval = 2016 // Default block count in difficulty change circle ( Bitcoin )
    private static let legacyTargetSpacing = 10 * 60 // Time to mining one block ( 10 min. Bitcoin )
    private static let legacyMaxTargetBits = 0x1D00_FFFF // Initially and max. target difficulty for blocks

    private static let heightInterval = 144 // Blocks count in window for calculating difficulty ( BitcoinCash )
    private static let targetSpacing = 10 * 60 // Time to mining one block ( 10 min. same as Bitcoin )
    private static let maxTargetBits = 0x1D00_FFFF // Initially and max. target difficulty for blocks

    public enum KitError: Error {
        /// Only P2PKH addresses can be watched: P2SH watch accounts are not supported
        case unsupportedWatchAddress
    }

    public enum NetworkType {
        case mainNet(coinType: CoinType)
        case testNet

        var network: INetwork {
            switch self {
            case let .mainNet(coinType):
                return MainNet(coinType: coinType)
            case .testNet:
                return TestNet()
            }
        }

        var description: String {
            switch self {
            case let .mainNet(coinType):
                switch coinType {
                case .type0: return "mainNet" // back compatibility for database file name in old NetworkType
                case .type145: return "mainNet-145"
                }
            case .testNet:
                return "testNet"
            }
        }
    }

    public weak var delegate: BitcoinCoreDelegate? {
        didSet {
            bitcoinCore.delegate = delegate
        }
    }

    private init(extendedKey: HDExtendedKey?, watchAddressPublicKey: WatchAddressPublicKey?, publicKeySource: IHDPublicKeySource?, inputSigner: ITransactionInputSigner?, walletId: String, syncMode: BitcoinCore.SyncMode = .api, networkType: NetworkType = .mainNet(coinType: .type145), confirmationsThreshold: Int = 6, logger: Logger?) throws {
        let network = networkType.network
        let validScheme: String
        switch networkType {
        case .mainNet:
            validScheme = "bitcoincash"
        case .testNet:
            validScheme = "bchtest"
        }

        let logger = logger ?? Logger(minLogLevel: .verbose)
        let databaseFilePath = try DirectoryHelper.directoryURL(for: Kit.name).appendingPathComponent(Kit.databaseFileName(walletId: walletId, networkType: networkType, syncMode: syncMode)).path
        let storage = try GrdbStorage(databaseFilePath: databaseFilePath)
        let checkpoint = try Checkpoint.resolveCheckpoint(network: network, syncMode: syncMode, storage: storage)
        let apiSyncStateManager = ApiSyncStateManager(storage: storage, restoreFromApi: network.syncableFromApi && syncMode != BitcoinCore.SyncMode.full)

        let apiTransactionProvider: IApiTransactionProvider?
        let blockchairApi = BlockchairApi(chainId: network.blockchairChainId, logger: logger)
        let blockchairBlockHashFetcher = BlockchairBlockHashFetcher(blockchairApi: blockchairApi)

        switch networkType {
        case .mainNet:
            let apiTransactionProviderUrl = "https://api.haskoin.com/bch/blockchain"
            if case .blockchair = syncMode {
                apiTransactionProvider = BlockchairTransactionProvider(blockchairApi: blockchairApi, blockHashFetcher: blockchairBlockHashFetcher)
            } else {
                apiTransactionProvider = BlockchainComApi(url: apiTransactionProviderUrl, blockHashFetcher: blockchairBlockHashFetcher, logger: logger)
            }
        case .testNet:
            apiTransactionProvider = BlockchainComApi(url: "https://api.haskoin.com/bchtest/blockchain", blockHashFetcher: blockchairBlockHashFetcher, logger: logger)
        }

        let paymentAddressParser = PaymentAddressParser(validScheme: validScheme, removeScheme: false)
        let difficultyEncoder = DifficultyEncoder()

        let blockValidatorSet = BlockValidatorSet()
        blockValidatorSet.add(blockValidator: ProofOfWorkValidator(difficultyEncoder: difficultyEncoder))

        let blockValidatorChain = BlockValidatorChain()
        let coreBlockHelper = BlockValidatorHelper(storage: storage)
        let blockHelper = BitcoinCashBlockValidatorHelper(coreBlockValidatorHelper: coreBlockHelper)

        let daaValidator = DAAValidator(encoder: difficultyEncoder, blockHelper: blockHelper, targetSpacing: Kit.targetSpacing, heightInterval: Kit.heightInterval)
        let asertValidator = ASERTValidator(encoder: difficultyEncoder)

        switch networkType {
        case .mainNet:
            blockValidatorChain.add(blockValidator: ForkValidator(concreteValidator: asertValidator, forkHeight: Kit.bchnChainForkHeight, expectedBlockHash: Kit.bchnChainForkBlockHash))
            blockValidatorChain.add(blockValidator: asertValidator)
            blockValidatorChain.add(blockValidator: ForkValidator(concreteValidator: daaValidator, forkHeight: Kit.svChainForkHeight, expectedBlockHash: Kit.abcChainForkBlockHash))
            blockValidatorChain.add(blockValidator: daaValidator)
            blockValidatorChain.add(blockValidator: LegacyDifficultyAdjustmentValidator(encoder: difficultyEncoder, blockValidatorHelper: coreBlockHelper, heightInterval: Kit.legacyHeightInterval, targetTimespan: Kit.legacyTargetSpacing * Kit.legacyHeightInterval, maxTargetBits: Kit.legacyMaxTargetBits))
            blockValidatorChain.add(blockValidator: EDAValidator(encoder: difficultyEncoder, blockHelper: blockHelper, blockMedianTimeHelper: BlockMedianTimeHelper(storage: storage), maxTargetBits: Kit.legacyMaxTargetBits))
        case .testNet: ()
            // not use test validators
        }

        blockValidatorSet.add(blockValidator: blockValidatorChain)

        let bitcoinCore = try BitcoinCoreBuilder(logger: logger)
            .set(network: network)
            .set(apiTransactionProvider: apiTransactionProvider)
            .set(checkpoint: checkpoint)
            .set(apiSyncStateManager: apiSyncStateManager)
            .set(extendedKey: extendedKey)
            .set(watchAddressPublicKey: watchAddressPublicKey)
            .set(publicKeySource: publicKeySource)
            .set(inputSigner: inputSigner)
            .set(paymentAddressParser: paymentAddressParser)
            .set(walletId: walletId)
            .set(confirmationsThreshold: confirmationsThreshold)
            .set(peerSize: 10)
            .set(syncMode: syncMode)
            .set(storage: storage)
            .set(blockValidator: blockValidatorSet)
            .set(purpose: .bip44)
            .build()

        super.init(bitcoinCore: bitcoinCore, network: network)
    }

    /// Creates the kit from an extended key, without an input signer: a public key gives a watch account.
    ///
    /// - Warning: Passing a private key is discouraged and will be removed; the compiler gives no warning for it. Use
    ///   `init(publicKeySource:inputSigner:...)` in place of a master private key, and `init(extendedKey:inputSigner:...)` with the public
    ///   key in place of an account private key.
    public convenience init(extendedKey: HDExtendedKey, walletId: String, syncMode: BitcoinCore.SyncMode = .api, networkType: NetworkType = .mainNet(coinType: .type145), confirmationsThreshold: Int = 6, logger: Logger?) throws {
        try self.init(extendedKey: extendedKey,
                      inputSigner: nil,
                      walletId: walletId,
                      syncMode: syncMode,
                      networkType: networkType,
                      confirmationsThreshold: confirmationsThreshold,
                      logger: logger)
    }

    /// Creates the kit from an extended key. With a public account key (`m/44'/coin'/account'`) and an `inputSigner` the kit signs through
    /// the signer and never sees a private key; with a public key alone it is a watch account.
    ///
    /// A kit built from an account key reports `account` 0 in every `InputSigningRequest`, whatever the account number of the key: the
    /// signer must use its own account number and compare the key it derives with `request.publicKey`.
    ///
    /// - Warning: Passing a private key is discouraged and will be removed; the compiler gives no warning for it. Use
    ///   `init(publicKeySource:inputSigner:...)` in place of a master private key, and the public key with an `inputSigner` in place of an
    ///   account private key. When both a private key and an `inputSigner` are given, the signer signs.
    public convenience init(extendedKey: HDExtendedKey, inputSigner: ITransactionInputSigner?, walletId: String, syncMode: BitcoinCore.SyncMode = .api, networkType: NetworkType = .mainNet(coinType: .type145), confirmationsThreshold: Int = 6, logger: Logger?) throws {
        try self.init(extendedKey: extendedKey, watchAddressPublicKey: nil,
                      publicKeySource: nil,
                      inputSigner: inputSigner,
                      walletId: walletId,
                      syncMode: syncMode,
                      networkType: networkType,
                      confirmationsThreshold: confirmationsThreshold,
                      logger: logger)

        addConverters(syncMode: syncMode)
    }

    /// Creates the kit of a wallet whose private keys stay outside the kit. `publicKeySource` supplies the account public keys
    /// `m/44'/coin'/account'`, where `coin` is the coin type of `networkType` (145 or 0 on MainNet, 1 on TestNet); the key of account 0
    /// must be available now. `inputSigner` signs the inputs of outgoing transactions; without it the kit cannot send.
    /// For the same wallet and parameters it opens the same database as `init(seed:)`.
    ///
    /// - Warning: The kit cannot tell whether a key of the source belongs to this wallet and coin type, unless it conflicts with keys already
    ///   stored. With a wrong key it gives out that key's addresses and every send fails. The signer must compare the key it derives with
    ///   `request.publicKey`.
    public convenience init(publicKeySource: IHDPublicKeySource, inputSigner: ITransactionInputSigner?, walletId: String, syncMode: BitcoinCore.SyncMode = .api, networkType: NetworkType = .mainNet(coinType: .type145), confirmationsThreshold: Int = 6, logger: Logger?) throws {
        try self.init(extendedKey: nil, watchAddressPublicKey: nil,
                      publicKeySource: publicKeySource,
                      inputSigner: inputSigner,
                      walletId: walletId,
                      syncMode: syncMode,
                      networkType: networkType,
                      confirmationsThreshold: confirmationsThreshold,
                      logger: logger)

        addConverters(syncMode: syncMode)
    }

    public convenience init(watchAddress: String, walletId: String, syncMode: BitcoinCore.SyncMode = .api, networkType: NetworkType = .mainNet(coinType: .type145), confirmationsThreshold: Int = 6, logger: Logger?) throws {
        let network = networkType.network
        let base58AddressConverter = Base58AddressConverter(addressVersion: network.pubKeyHash, addressScriptVersion: network.scriptHash)
        let bech32AddressConverter = CashBech32AddressConverter(prefix: network.bech32PrefixPattern)
        let parserChain = AddressConverterChain()
        parserChain.prepend(addressConverter: base58AddressConverter)
        parserChain.prepend(addressConverter: bech32AddressConverter)

        let address = try parserChain.convert(address: watchAddress)
        guard address.scriptType == .p2pkh, address.lockingScriptPayload.count == 20 else {
            throw KitError.unsupportedWatchAddress
        }

        let publicKey = try WatchAddressPublicKey(data: address.lockingScriptPayload, scriptType: address.scriptType)

        try self.init(extendedKey: nil, watchAddressPublicKey: publicKey,
                      publicKeySource: nil,
                      inputSigner: nil,
                      walletId: walletId,
                      syncMode: syncMode,
                      networkType: networkType,
                      confirmationsThreshold: confirmationsThreshold,
                      logger: logger)

        addConverters(syncMode: syncMode)
    }

    /// Extends BitcoinCore with the CashAddr converter and the restore key converter of the sync mode.
    private func addConverters(syncMode: BitcoinCore.SyncMode) {
        let bech32AddressConverter = CashBech32AddressConverter(prefix: network.bech32PrefixPattern)
        bitcoinCore.prepend(addressConverter: bech32AddressConverter)

        let restoreKeyConverter: IRestoreKeyConverter
        if case .blockchair = syncMode {
            restoreKeyConverter = BlockchairCashRestoreKeyConverter(addressConverter: bech32AddressConverter, prefix: network.bech32PrefixPattern)
        } else {
            let base58 = Base58AddressConverter(addressVersion: network.pubKeyHash, addressScriptVersion: network.scriptHash)
            restoreKeyConverter = Bip44RestoreKeyConverter(addressConverter: base58)
        }

        bitcoinCore.add(restoreKeyConverter: restoreKeyConverter)
    }

    @available(*, deprecated, message: "Use init(publicKeySource:inputSigner:walletId:syncMode:networkType:confirmationsThreshold:logger:), which keeps the seed out of the kit.")
    public convenience init(seed: Data, walletId: String, syncMode: BitcoinCore.SyncMode = .api, networkType: NetworkType = .mainNet(coinType: .type145), confirmationsThreshold: Int = 6, logger: Logger?) throws {
        let masterPrivateKey = HDPrivateKey(seed: seed, xPrivKey: Purpose.bip44.rawValue)

        try self.init(extendedKey: .private(key: masterPrivateKey),
                      walletId: walletId,
                      syncMode: syncMode,
                      networkType: networkType,
                      confirmationsThreshold: confirmationsThreshold,
                      logger: logger)
    }
}

extension Kit {
    public static func clear(exceptFor walletIdsToExclude: [String] = []) throws {
        try DirectoryHelper.removeAll(inDirectory: Kit.name, except: walletIdsToExclude)
    }

    private static func databaseFileName(walletId: String, networkType: NetworkType, syncMode: BitcoinCore.SyncMode) -> String {
        "\(walletId)-\(networkType.description)-\(syncMode)"
    }
    
    private static func addressConverter(network: INetwork) -> AddressConverterChain {
        let addressConverter = AddressConverterChain()

        let bech32AddressConverter = CashBech32AddressConverter(prefix: network.bech32PrefixPattern)
        addressConverter.prepend(addressConverter: bech32AddressConverter)

        return addressConverter
    }

    public static func firstAddress(seed: Data, networkType: NetworkType) throws -> Address {
        let network = networkType.network

        return try BitcoinCore.firstAddress(
            seed: seed,
            purpose: Purpose.bip44,
            network: network,
            addressCoverter: addressConverter(network: network)
        )
    }
    
    /// The first receive address (`0/0`) below the account public key `m/44'/coin'/account'`. Throws for a key of another depth.
    public static func firstAddress(accountPublicKey: HDPublicKey, networkType: NetworkType) throws -> Address {
        guard accountPublicKey.depth == accountDepth else {
            throw BitcoinCoreBuilder.BuildError.notSupported
        }

        return try firstAddress(extendedKey: .public(key: accountPublicKey), networkType: networkType)
    }

    public static func firstAddress(extendedKey: HDExtendedKey, networkType: NetworkType) throws -> Address {
        let network = networkType.network
        
        return try BitcoinCore.firstAddress(
            extendedKey: extendedKey,
            purpose: Purpose.bip44,
            network: network,
            addressCoverter: addressConverter(network: network)
        )
    }
}
