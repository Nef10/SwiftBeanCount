//
//  Asset.swift
//
//
//  Created by Steffen Kötte on 2020-07-12.
//

import Foundation

/// Errors which can happen when retrieving an Asset
public enum AssetError: Error, Equatable {
    /// When the received JSON does not have all expected values
    case missingResultParamenter(json: String)
    /// When the received JSON does have an unexpected value
    case invalidResultParamenter(json: String)
}

/// Type of the asset
public enum AssetType: String {
    /// Cash
    case currency
    /// Equity
    case equity
    /// Mutal Funds
    case mutualFund = "mutual_fund"
    /// Bonds
    case bond
    /// ETFs
    case exchangeTradedFund = "exchange_traded_fund"
}

/// An asset, like a stock or a currency
public protocol Asset {
    /// Symbol of the asset, e.g. currency or ticker symbol
    var symbol: String { get }
    /// Full name of the asset
    var name: String { get }
    /// Currency the asset is held in
    var currency: String { get }
    /// Type of the asset, e.g. currency or ETF
    var type: AssetType { get }
}

struct WealthsimpleAsset: Asset {

    let symbol: String
    let name: String
    let currency: String
    let type: AssetType
    let id: String

    init(id: String, symbol: String, name: String, currency: String, type: AssetType) {
        self.id = id
        self.symbol = symbol
        self.name = name
        self.currency = currency
        self.type = type
    }

    init(currency: String) {
        self.init(id: currency, symbol: currency, name: currency, currency: currency, type: .currency)
    }

}
