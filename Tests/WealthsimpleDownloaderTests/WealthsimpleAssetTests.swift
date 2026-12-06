import Testing
@testable import WealthsimpleDownloader

@Suite
final class WealthsimpleAssetTests {

   @Test
   func initWithCurrency() {
       let asset = WealthsimpleAsset(currency: "CAD")
       #expect(asset.id == "CAD")
       #expect(asset.symbol == "CAD")
       #expect(asset.currency == "CAD")
       #expect(asset.name == "CAD")
       #expect(asset.type == .currency)
   }

   @Test
   func initWithCurrencyDifferentValue() {
       let asset = WealthsimpleAsset(currency: "USD")
       #expect(asset.id == "USD")
       #expect(asset.symbol == "USD")
       #expect(asset.currency == "USD")
       #expect(asset.name == "USD")
       #expect(asset.type == .currency)
   }
}
