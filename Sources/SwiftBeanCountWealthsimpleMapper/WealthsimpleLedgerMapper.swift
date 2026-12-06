//
//  WealthsimpleLedgerMapper.swift
//  SwiftBeanCountWealthsimpleMapper
//
//  Created by Steffen Kötte on 2020-07-26.
//

import Foundation
import SwiftBeanCountModel
import SwiftBeanCountParserUtils
import WealthsimpleDownloader

/// Functions to transform downloaded Wealthsimple data into SwiftBeanCountModel types
public struct WealthsimpleLedgerMapper {

    typealias WTransaction = WealthsimpleDownloader.Transaction
    typealias STransaction = SwiftBeanCountModel.Transaction
    typealias WAccount = WealthsimpleDownloader.Account

    private struct CategorizedTransactions {
        var currencyConversions: [WTransaction]
        var nrwt: [WTransaction]
        var stockSplits: [WTransaction]
        var cashback: [WTransaction]
        var transfers: [WTransaction]
        var regular: [WTransaction]
    }

    struct RegularTransactionsResult {
        let prices: [Price]
        let transactions: [STransaction]
        let mergedNRWTIds: Set<WealthsimpleTransactionID>
    }

    /// Fallback account for payments if not account with the correct meta data could be found
    ///
    /// Only used for certain transaction types
    public static let fallbackExpenseAccountName = try! AccountName("Expenses:TODO") // swiftlint:disable:this force_try

    /// Payee used for fee transactions
    static let payee = "Wealthsimple"

    static let renameStockSplitPattern = "at 1.00000000 per share"

    /// Regex to parse the amount in foreign currency and the record date on dividend transactions from the description
    static let dividendRegEx: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: """
             ^[^:]*:\\s+([^\\s]+)\\s+\\(record date\\)\\s+([^\\s]+)\\s+shares(,\\s+gross\\s+([-+]?[0-9]+(,[0-9]{3})*(.[0-9]+)?)\\s+([^\\s]+), convert to\\s+.*)?$
             """,
                                 options: [])
    }()

    /// Regex to parse the amount in foreign currency on non residend tax withholding transactions from the description
    static let nrwtRegEx: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: "^[^:]*: Non-resident tax withheld at source \\(([-+]?[0-9]+(,[0-9]{3})*(.[0-9]+)?)\\s+([^\\s]+), convert to\\s+.*$", options: [])
    }()

    /// Date formatter to parse the record date of dividends from the description of dividend transaction
    static let dividendDescriptionDateFormatter: DateFormatter = {
        var dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "dd-MMM-yy"
        return dateFormatter
    }()

    /// Date formatter used to save the dividend record date into transaction meta data
    static let dateFormatter: DateFormatter = {
        var dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd"
        return dateFormatter
    }()

    let lookup: LedgerLookup

    /// Downloaded Wealthsimple accounts
    ///
    /// Need to be set before attempting to map positions or transactions
    public var accounts = [WealthsimpleDownloader.Account]()

    /// Create a WealthsimpleLedgerMapper
    /// - Parameter ledger: Ledger to look up accounts, commodities or duplicate entries in
    public init(ledger: Ledger) {
        self.lookup = LedgerLookup(ledger)
    }

    /// Maps downloaded wealthsimple positions from one account to SwiftBeanCountModel prices and balances
    ///
    /// It also removes prices and balances which are already existing in the ledger
    ///
    /// Notes:
    ///  - Do not call with transactions from different accounts
    ///  - Make sure to set accounts on this class to the Wealthsimple accounts first
    ///  - Do not assume that the count of input and balance output is the same
    ///
    /// - Parameter positions: downloaded positions from one account
    /// - Throws: WealthsimpleConversionError
    /// - Returns: Prices and Balances
    public func mapPositionsToPriceAndBalance(_ positions: [Position]) throws -> ([Price], [Balance]) {
        guard let firstPosition = positions.first else {
            return ([], [])
        }
        guard let account = accounts.first( where: { $0.id == firstPosition.accountId }) else {
            throw WealthsimpleConversionError.accountNotFound(firstPosition.accountId)
        }
        var prices = [Price]()
        var balances = [Balance]()
        try positions.forEach {
            let price = Amount(for: $0.priceAmount, in: $0.priceCurrency)
            let balanceAmount = Amount(for: $0.quantity, in: try lookup.commoditySymbol(for: $0.asset.symbol))
            if $0.asset.type != .currency {
                let price = try Price(date: $0.positionDate, commoditySymbol: try lookup.commoditySymbol(for: $0.asset.symbol), amount: price)
                if !lookup.doesPriceExistInLedger(price) {
                    prices.append(price)
                }
            }
            let balance = Balance(date: $0.positionDate,
                                  accountName: try lookup.ledgerAccountName(of: account, symbol: account.currency != $0.asset.symbol ? $0.asset.symbol : nil),
                                  amount: balanceAmount)
            if !lookup.doesBalanceExistInLedger(balance) {
                balances.append(balance)
            }
        }
        return (prices, balances)
    }

    /// Maps downloaded wealthsimple transactions to SwiftBeanCountModel transactions and prices
    ///
    /// It also removes transactions and prices which are already existing in the ledger
    ///
    /// Notes:
    ///  - Can handle transactions from different accounts
    ///  - Make sure to set accounts on this class to the Wealthsimple accounts first
    ///  - Do not assume that the count of input and transaction output is the same, as this function consolidates transactions
    ///
    /// - Parameter wealthsimpleTransactions: downloaded transactions from all accounts
    /// - Throws: WealthsimpleConversionError
    /// - Returns: Prices and Transactions
    public func mapTransactionsToPriceAndTransactions(
        _ wealthsimpleTransactions: [WealthsimpleDownloader.Transaction]
    ) throws -> ([Price], [SwiftBeanCountModel.Transaction]) {
        guard !wealthsimpleTransactions.isEmpty else {
            return ([], [])
        }
        let categorized = categorizeTransactions(wealthsimpleTransactions)
        var prices = [Price](), transactions = [STransaction]()
        // Process transactions by account type
        let regularResult = try processRegularTransactions(categorized.regular, nrwt: categorized.nrwt)
        prices.append(contentsOf: regularResult.prices)
        transactions.append(contentsOf: regularResult.transactions)
        transactions.append(contentsOf: try processCurrencyConversions(categorized.currencyConversions))
        // Only process NRWT transactions that weren't merged
        let unmergedNRWT = categorized.nrwt.filter { !regularResult.mergedNRWTIds.contains(WealthsimpleTransactionID($0)) }
        transactions.append(contentsOf: try processNRWTTransactions(unmergedNRWT))
        transactions.append(contentsOf: try processStockSplits(categorized.stockSplits))
        transactions.append(contentsOf: try processCashback(categorized.cashback))
        transactions.append(contentsOf: mergeTransferTransactions(categorized.transfers)
            .filter { !lookup.doesTransactionExistInLedger($0) })
        return (prices, transactions)
    }

    private func categorizeTransactions(_ transactions: [WTransaction]) -> CategorizedTransactions {
        var currencyConversions = [WTransaction](), nrwt = [WTransaction](), stockSplits = [WTransaction](), cashback = [WTransaction]()
        var transfers = [WTransaction](), regular = [WTransaction]()
        for transaction in transactions {
            switch transaction.transactionType {
            case .currencyConversionBuy, .currencyConversionSell:
                currencyConversions.append(transaction)
            case .nonResidentWithholdingTax:
                nrwt.append(transaction)
            case .stockDistribution:
                stockSplits.append(transaction)
            case .cashbackBonus:
                cashback.append(transaction)
            case .transferIn, .transferOut:
                transfers.append(transaction)
            default:
                regular.append(transaction)
            }
        }
        return CategorizedTransactions(
            currencyConversions: currencyConversions,
            nrwt: nrwt,
            stockSplits: stockSplits,
            cashback: cashback,
            transfers: transfers,
            regular: regular
        )
    }

    /// Maps regular transactions (excluding NRWT, stock splits, and cashback), merging dividend transactions with their corresponding NRWT transactions
    func mapRegularTransactions(
        _ wealthsimpleTransactions: [WTransaction],
        nrwtTransactions: inout [WTransaction],
        in account: WAccount
    ) throws -> ([Price], [STransaction]) {
        var prices = [Price](), transactions = [STransaction]()
        for wealthsimpleTransaction in wealthsimpleTransactions {
            let (price, transaction) = try mapTransaction(wealthsimpleTransaction, in: account)
            if var transaction, !lookup.doesTransactionExistInLedger(transaction) {
                if wealthsimpleTransaction.transactionType == .dividend,
                   let index = withholdingTaxIndex(for: wealthsimpleTransaction, in: nrwtTransactions, dividends: wealthsimpleTransactions) {
                    transaction = try mergeNRWT(
                        nrwtTransactions[index],
                        withDividendTransaction: transaction,
                        in: account,
                        taxAlreadyBooked: wealthsimpleTransaction.embeddedWithholdingTaxAmount != nil
                    )
                    nrwtTransactions.remove(at: index)
                }
                transactions.append(transaction)
            }
            if let price, !lookup.doesPriceExistInLedger(price) {
                prices.append(price)
            }
        }
        return (prices, transactions)
    }

    private func withholdingTaxIndex(for dividend: WTransaction, in taxes: [WTransaction], dividends: [WTransaction]) -> Int? {
        // Same-day GraphQL activities lack a direct link between the dividend and the tax.
        let matchingDividends = dividends.filter {
            $0.transactionType == .dividend && $0.processDate == dividend.processDate &&
                $0.symbol == dividend.symbol && $0.netCashCurrency == dividend.netCashCurrency
        }
        guard matchingDividends.count == 1 else {
            return nil
        }
        let embeddedTax = dividend.embeddedWithholdingTaxAmount.map { Amount(for: $0, in: dividend.netCashCurrency) }
        let matches = taxes.indices.filter { index in
            let tax = taxes[index]
            return tax.symbol == dividend.symbol && tax.processDate == dividend.processDate && tax.netCashCurrency == dividend.netCashCurrency &&
                (embeddedTax == nil || embeddedTax?.number == tax.negatedNetCash.number)
        }
        return matches.count == 1 ? matches.first : nil
    }

    /// Merges duplicate cashback transactions by date, description and amount, combining their IDs space-separated in metadata
    func mergeCashbackTransactions(_ transactions: [WTransaction], in account: WAccount) throws -> [STransaction] { // swiftlint:disable:this function_body_length
        struct CashbackKey: Hashable {
            let date: Date
            let description: String
            let amount: String
        }
        let grouped = Dictionary(grouping: transactions) { CashbackKey(date: $0.processDate, description: $0.description, amount: $0.marketValueAmount) }

        var results: [STransaction] = []
        for group in grouped.values {
            // Count positive and negative transactions
            let positive = group.filter { !$0.netCashAmount.starts(with: "-") }
            let negative = group.filter { $0.netCashAmount.starts(with: "-") }

            // Only merge if we have 2 positive and 1 negative with the same absolute amount
            if positive.count == 2 && negative.count == 1 {
                // Use one of the positive transactions as the base
                guard let positiveTransaction = positive.first else {
                    continue
                }

                let (_, result) = try mapTransaction(positiveTransaction, in: account)
                guard let result else {
                    continue
                }

                // Merge all IDs (sorted for consistent ordering)
                var ids = result.metaData.metaData
                ids.merge(mergedTransactionIDMetaData(group)) { _, mergedValue in mergedValue }
                let meta = TransactionMetaData(date: result.metaData.date, payee: result.metaData.payee, narration: result.metaData.narration, metaData: ids)
                results.append(STransaction(metaData: meta, postings: result.postings))
            } else {
                // Pattern doesn't match - return transactions individually
                for transaction in group {
                    let (_, result) = try mapTransaction(transaction, in: account)
                    if let result {
                        results.append(result)
                    }
                }
            }
        }
        return results
    }

    /// Merges transfers that share an activity group, date, and amount and identify each other's accounts.
    /// The merged transaction stores both IDs in its metadata. Unmatched transfers are mapped individually.
    private func mergeTransferTransactions(_ transactions: [WTransaction]) -> [STransaction] {
        struct TransferKey: Hashable {
            let date: Date
            let amount: String
            let activityGroupID: String?
        }
        let grouped = Dictionary(grouping: transactions) {
            TransferKey(
                date: $0.processDate,
                amount: $0.netCashAmount.replacingOccurrences(of: "-", with: ""),
                activityGroupID: $0.activityGroupID
            )
        }
        var results: [STransaction] = []
        for group in grouped.values {
            if let merged = tryMergeTransferPair(group) {
                results.append(merged)
            } else {
                results.append(contentsOf: mapTransfersIndividually(group))
            }
        }
        return results
    }

    /// Merges a non-resident withholding tax (NRWT) transaction with its corresponding dividend transaction.
    ///
    /// This method combines the NRWT transaction and the dividend transaction into a single transaction,
    /// updating the asset posting and adding an expense posting for the withheld tax.
    ///
    /// - Parameters:
    ///   - transaction: The NRWT transaction to merge.
    ///   - dividend: The dividend transaction to merge with.
    ///   - account: The Wealthsimple account associated with the transactions.
    /// - Throws: `WealthsimpleConversionError` if parsing or mapping fails.
    /// - Returns: A new `Transaction` representing the merged result.
    private func mergeNRWT(
        _ transaction: WTransaction,
        withDividendTransaction dividend: STransaction,
        in account: WAccount,
        taxAlreadyBooked: Bool
    ) throws -> STransaction {
        let taxID = WealthsimpleTransactionID(transaction)
        var ids = dividend.metaData.metaData
        ids[MetaDataKeys.graphNRWTID] = taxID.value
        let metaData = TransactionMetaData(date: dividend.metaData.date, metaData: ids)
        if taxAlreadyBooked {
            return STransaction(metaData: metaData, postings: dividend.postings)
        }
        let expenseAmount = try withholdingTaxAmount(transaction)
        let oldAsset = dividend.postings.first { $0.accountName.accountType == .asset }!
        let assetAmount = (oldAsset.amount + transaction.netCash).amountFor(symbol: transaction.netCashCurrency)
        let postings = [
            dividend.postings.first { $0.accountName.accountType == .income }!, // income stays the same
            Posting(accountName: try lookup.ledgerAccountName(for: .transactionType(transaction.transactionType), in: account, ofType: [.expense]), amount: expenseAmount),
            Posting(accountName: oldAsset.accountName, amount: assetAmount, price: oldAsset.price, cost: oldAsset.cost, metaData: oldAsset.metaData)
        ]
        return STransaction(metaData: metaData, postings: postings)
    }

}
