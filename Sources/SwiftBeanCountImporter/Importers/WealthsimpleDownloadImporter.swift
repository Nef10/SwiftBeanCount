//
//  WealthsimpleDownloadImporter.swift
//  SwiftBeanCountImporter
//
//  Created by Steffen Kötte on 2021-09-10.
//  Copyright © 2021 Steffen Kötte. All rights reserved.
//

import Foundation
import SwiftBeanCountModel
import SwiftBeanCountWealthsimpleMapper
import WealthsimpleDownloader

protocol WealthsimpleDownloaderProvider {
    init(authenticationCallback: @escaping WealthsimpleAPI.AuthenticationCallback, credentialStorage: CredentialStorage)
    func authenticate(completion: @escaping (Error?) -> Void)
    func getAccounts(completion: @escaping (Result<[WealthsimpleDownloader.Account], WealthsimpleDownloader.AccountError>) -> Void)
    func getPositions(
        in account: WealthsimpleDownloader.Account,
        completion: @escaping (Result<[WealthsimpleDownloader.Position], WealthsimpleDownloader.PositionError>) -> Void
    )
    func getTransactions(
        in account: WealthsimpleDownloader.Account,
        startDate: Date,
        completion: @escaping (Result<[WealthsimpleDownloader.Transaction], WealthsimpleDownloader.TransactionError>) -> Void
    )
    func downloadTransactions(
        in account: WealthsimpleDownloader.Account,
        startDate: Date,
        completion: @escaping (Result<TransactionDownload, WealthsimpleDownloader.TransactionError>) -> Void
    )
}

private struct SkippedWealthsimpleActivities: LocalizedError {
    let counts: [String: Int]

    var errorDescription: String? {
        let summary = counts.sorted { $0.key < $1.key }.map { "\($0.value) × \($0.key)" }.joined(separator: "\n")
        return "Wealthsimple skipped \(counts.values.reduce(0, +)) activities.\n\n\(summary)"
    }
}

class WealthsimpleDownloadImporter: BaseImporter, DownloadImporter { // swiftlint:disable:this type_body_length

    override class var importerName: String { "Wealthsimple Download" }
    override class var importerType: String { "wealthsimple" }
    override class var helpText: String {
        """
        Downloads transactions, prices and balances from Wealthsimple.

        The importer relies on meta data in your Beancount file to find accounts and commodities. Please add these to your Beancount file:

        Commodities:

        If the commodity in your ledger differs from the symbol used by Wealthsimple, simply add `wealthsimple-symbol` as meta data, for example:

        2011-10-18 commodity ACWVETF
          wealthsimple-symbol: "ACWV"

        Accounts:

        For Wealthsimple accounts themselves, you need to add this metadata: `importer-type: "wealthsimple"` and `number: "XXX"`. If the account can hold more than one commodity (all accounts except chequing and saving), it needs to follow this structure: `Assets:X:Y:Z:CashAccountName`, `Assets:X:Y:Z:CommodityName`, `Assets:X:Y:Z:OtherCommodityName`. The name of the cash account does not matter, but all other account must end with the commodity symbol (see above). Add the `importer-type` and `number` only to the cash account.

        For accounts used in transactions to and from your Wealthsimple accounts you need to provide meta data as well. These is in the form of `wealthsimple-key: "accountNumber1 accountNumber2"`. The account number is the same as above, and you can specify one or multiple per key. As keys use these values:
        * For dividend income accounts `wealthsimple-dividend-COMMODITYSYMBOL`, e.g. `wealthsimple-dividend-XGRO`
        * For the assset account you are using to contribute to registered accounts from, use `wealthsimple-contribution`
        * For the assset account you are using to deposit to non-registered accounts from, use `wealthsimple-deposit`
        * Use `wealthsimple-fee` on an expense account to track the wealthsimple fees
        * Use `wealthsimple-charged-interest` on an expense account for margin interest
        * Use `wealthsimple-non-resident-withholding-tax` on an expense account for non resident withholding tax
        * In case some transaction does not balance within your ledger, an expense account with `wealthsimple-rounding` will get the difference
        * If you want to track contribution room, use `wealthsimple-contribution-room` on an asset and expense account (optional, if not set it will not create postings for the contribution room)
        * Other values for transaction types you might incur are:
            * `wealthsimple-reimbursement`
            * `wealthsimple-interest`
            * `wealthsimple-stock-lending`
            * `wealthsimple-withdrawal`
            * `wealthsimple-payment-transfer-in` and `wealthsimple-payment-transfer-out`
            * `wealthsimple-transfer-in` and `wealthsimple-transfer-out`
            * `wealthsimple-referral-bonus`
            * `wealthsimple-giveaway-bonus`
            * `wealthsimple-refund`
            * `wealthsimple-payment-spend` (optional, will use fallback account if not provided)

        Configuration:

        By default the last two month of data are loaded. To control this, add a custom options like this to your file: YYYY-MM-DD custom "wealthsimple-importer" "pastDaysToLoad" "5".

        Full Example:

        2020-07-31 open Assets:Checking:Wealthsimple CAD
          importer-type: "wealthsimple"
          number: "A001"

        2020-07-31 open Assets:Investment:Wealthsimple:TFSA:Parking CAD
          importer-type: "wealthsimple"
          number: "B002"
        2020-07-31 open Assets:Investment:Wealthsimple:TFSA:ACWV ACWV
        2020-07-31 open Assets:Investment:Wealthsimple:TFSA:XGRO XGRO

        2020-07-31 open Income:Capital:Dividend:ACWV USD
          wealthsimple-dividend-ACWV: "A001 B002"

        2020-07-31 open Assets:Checking:Bank CAD
          wealthsimple-contribution: "A001 B002"

        2020-07-31 open Expenses:FinancialInstitutions:Investment:NonRegistered:Fees
          wealthsimple-fee: "A001"

        2020-07-31 open Expenses:FinancialInstitutions:Investment:Registered:Fees
          wealthsimple-fee: "B002"

        2020-07-31 open Assets:TFSAContributionRoom TFSA.ROOM
          wealthsimple-contribution-room: "B002"

        2020-07-31 open Expenses:TFSAContributionRoom TFSA.ROOM
          wealthsimple-contribution-room: "B002"
        """
    }

    override var importName: String { "Wealthsimple Download" }
    var downloaderClass: WealthsimpleDownloaderProvider.Type = WealthsimpleAPI.self

    private let existingLedger: Ledger
    private let sixtyTwoDays = -60 * 60 * 24 * 62.0
    private let customsKey = "wealthsimple-importer"
    private let daysSettings = "pastDaysToLoad"

    private var downloader: WealthsimpleDownloaderProvider!
    private var mapper: WealthsimpleLedgerMapper

    private var downloadedAccounts = [WealthsimpleDownloader.Account]()

    /// Results
    private var transactions = [ImportedTransaction]()
    private var balances = [Balance]()
    private var prices = [Price]()

    override required init(ledger: Ledger?) {
        existingLedger = ledger ?? Ledger()
        mapper = WealthsimpleLedgerMapper(ledger: existingLedger)
        super.init(ledger: ledger)
    }

    override func load() {
        downloader = downloaderClass.init(authenticationCallback: authenticationCallback, credentialStorage: self)

        let group = DispatchGroup()
        group.enter()

        download {
            group.leave()
        }

        group.wait()
    }

    private func dateToLoadFrom() -> Date {
        guard let days = Int(existingLedger.custom.filter({ $0.name == customsKey && $0.values.first == daysSettings }).max(by: { $0.date < $1.date })?.values[1] ?? "") else {
            return Date(timeIntervalSinceNow: sixtyTwoDays )
        }
        return Date(timeIntervalSinceNow: -60 * 60 * 24 * Double(days) )
    }

    private func download(_ completion: @escaping () -> Void) {
        downloader.authenticate { error in
            if let error {
                self.reportError(error, completion: completion)
            } else {
                self.downloadAccounts(completion)
            }
        }
    }

    private func downloadAccounts(_ completion: @escaping () -> Void) {
        downloader.getAccounts { result in
            switch result {
            case let .failure(error):
                self.reportError(error, completion: completion)
            case let .success(accounts):
                self.downloadedAccounts = accounts
                self.mapper.accounts = accounts
                DispatchQueue.global(qos: .userInitiated).async {
                    self.downloadPositions(completion)
                }
            }
        }
    }

    private func downloadPositions(_ completion: @escaping () -> Void) {
        let succeeded = downloadFromAccounts { account, callback in
            downloader.getPositions(in: account, completion: callback)
        } process: { positions in
            let (accountPrices, accountBalances) = try mapper.mapPositionsToPriceAndBalance(positions)
            prices.append(contentsOf: accountPrices)
            balances.append(contentsOf: accountBalances)
        }

        if succeeded {
            downloadTransactions(completion)
        } else {
            completion()
        }
    }

    private func downloadTransactions(_ completion: @escaping () -> Void) {
        let startDate = dateToLoadFrom()
        var allWealthsimpleTransactions = [WealthsimpleDownloader.Transaction]()
        var skipped = [String: Int]()
        let succeeded = downloadFromAccounts { account, callback in
            downloader.downloadTransactions(in: account, startDate: startDate, completion: callback)
        } process: { download in
            allWealthsimpleTransactions.append(contentsOf: download.transactions)
            skipped.merge(download.skippedActivities, uniquingKeysWith: +)
        }
        if !skipped.isEmpty {
            showError(SkippedWealthsimpleActivities(counts: skipped))
        }
        guard succeeded else {
            completion()
            return
        }

        do {
            let (mappedPrices, downloadedTransactions) = try mapper.mapTransactionsToPriceAndTransactions(allWealthsimpleTransactions)
            prices.append(contentsOf: mappedPrices)
            mapTransactions(downloadedTransactions, completion)
        } catch {
            showError(error)
            completion()
        }
    }

    private func downloadFromAccounts<Value, Failure: Error>(
        _ request: (WealthsimpleDownloader.Account, @escaping (Result<Value, Failure>) -> Void) -> Void,
        process: (Value) throws -> Void
    ) -> Bool {
        let group = DispatchGroup()
        let lock = NSLock()
        var results = [Result<Value, Failure>?](repeating: nil, count: downloadedAccounts.count)
        for (index, account) in downloadedAccounts.enumerated() {
            group.enter()
            request(account) { result in
                lock.withLock { results[index] = result }
                group.leave()
            }
        }
        group.wait()
        let completed = lock.withLock { results }

        var succeeded = true
        for case let result? in completed {
            do {
                try process(result.get())
            } catch {
                succeeded = false
                showError(error)
            }
        }
        return succeeded
    }

    private func mapTransactions(_ transactions: [SwiftBeanCountModel.Transaction], _ completion: () -> Void) {
        self.transactions = transactions.map {
            if $0.postings.contains(where: { $0.accountName == WealthsimpleLedgerMapper.fallbackExpenseAccountName }) {
                var expenseAccounts = [WealthsimpleLedgerMapper.fallbackExpenseAccountName]
                let description = sanitize(description: $0.metaData.narration)
                let (savedDescription, savedPayee) = savedDescriptionAndPayeeFor(description: description)
                let metaData = TransactionMetaData(date: $0.metaData.date,
                                                   payee: savedPayee ?? $0.metaData.payee,
                                                   narration: savedDescription ?? description,
                                                   metaData: $0.metaData.metaData)
                var transaction = Transaction(metaData: metaData, postings: $0.postings)
                if let account = savedAccountNameFor(payee: metaData.payee),
                    let posting = transaction.postings.first(where: { $0.accountName == WealthsimpleLedgerMapper.fallbackExpenseAccountName }) {
                    expenseAccounts.append(account)
                    var postings: [Posting] = transaction.postings.filter { $0 != posting }
                    let price = posting.priceType == .total ? posting.totalPrice : posting.price
                    guard let newPosting = try? Posting(accountName: account, amount: posting.amount, price: price, priceType: posting.priceType, cost: posting.cost) else {
                        fatalError("Invalid price configuration in posting")
                    }
                    postings.append(newPosting)
                    transaction = Transaction(metaData: transaction.metaData, postings: postings)
                }
                return ImportedTransaction(transaction,
                                           originalDescription: description,
                                           shouldAllowUserToEdit: true,
                                           accountName: transaction.postings.first { !expenseAccounts.contains($0.accountName) }!.accountName)
            }
            return ImportedTransaction($0)
        }
        completion()
    }

    override func nextTransaction() -> ImportedTransaction? {
        guard !transactions.isEmpty else {
            return nil
        }
        return transactions.removeFirst()
    }

    override func balancesToImport() -> [Balance] {
       balances
    }

    override func pricesToImport() -> [Price] {
        prices
    }

    private func reportError(_ error: Error, completion: @escaping () -> Void) {
        guard let delegate else {
            completion()
            return
        }
        delegate.error(error, completion: completion)
    }

    private func showError(_ error: Error) {
        let group = DispatchGroup()
        group.enter()
        reportError(error) {
            group.leave()
        }
        group.wait()
    }

    private func authenticationCallback(callback: ((String, String, String) -> Void)) {
        var username, password, otp: String!

        let group = DispatchGroup()
        group.enter()

        delegate?.requestInput(name: "Username", type: .text([])) {
            username = $0
            group.leave()
            return true
        }
        group.wait()
        group.enter()
        delegate?.requestInput(name: "Password", type: .secret) {
            password = $0
            group.leave()
            return true
        }
        group.wait()
        group.enter()
        delegate?.requestInput(name: "OTP", type: .otp) {
            otp = $0
            group.leave()
            return true
        }
        group.wait()
        callback(username, password, otp)
    }

}

extension WealthsimpleDownloadImporter: CredentialStorage {

    func save(_ value: String, for key: String) {
        delegate?.saveCredential(value, for: "\(Self.importerType)-\(key)")
    }

    func read(_ key: String) -> String? {
        delegate?.readCredential("\(Self.importerType)-\(key)")
    }

}

extension WealthsimpleAPI: WealthsimpleDownloaderProvider {
}

extension WealthsimpleDownloaderProvider {
    func downloadTransactions(
        in account: WealthsimpleDownloader.Account,
        startDate: Date,
        completion: @escaping (Result<TransactionDownload, WealthsimpleDownloader.TransactionError>) -> Void
    ) {
        getTransactions(in: account, startDate: startDate) { result in
            completion(result.map { TransactionDownload(transactions: $0) })
        }
    }
}
