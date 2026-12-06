//
//  MetaDataKeys.swift
//  SwiftBeanCountWealthsimpleMapper
//
//  Created by Steffen Kötte on 2020-07-31.
//

/// Data in meta data used in the ledger
enum MetaData {
    /// name of the importer
    static let importerType = "wealthsimple"
}

/// Keys for meta data used in the ledger
enum MetaDataKeys {

    /// Prefix used for several keys
    static let prefix = "wealthsimple-"

    /// Key prefix used to look up dividend accounts
    static let dividendPrefix = "\(prefix)dividend-"

    /// Key used to save and look up credit-card transaction IDs.
    static let id = "\(prefix)id"

    /// Key used to save and look up a GraphQL activity ID.
    static let graphID = "\(prefix)graphid"

    /// Key used to save and look up a GraphQL tax activity merged into a dividend.
    static let graphNRWTID = "\(prefix)graphid-nrwt"

    /// Key used to save the record date of a dividend on dividend transactions
    static let dividendRecordDate = "record-date"

    /// Key used to save the number of shares for which a dividend was received on dividend transactions
    static let dividendShares = "shares"

    /// Key used to save the symbol of shares for which non resident witholding tax was paid
    static let symbol = "symbol"

    /// Key used to identify wealthsimple accounts in the ledger
    static let importerType = "importer-type"

    /// Key used for wealthsimple account numbers in the ledger
    static let number = "number"

    /// Key used to look up commodities for wealthsimple symbols in the ledger
    static let commoditySymbol = "\(prefix)symbol"

    /// Key used to look up accounts tracking the contribution room
    static let contributionRoom = "\(prefix)contribution-room"

    /// Key used to look up accounts tracking rounding errors
    static let rounding = "\(prefix)rounding"

}
