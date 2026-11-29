import Foundation
import Testing
@testable import CcinnMysql

@Suite("Completion database names")
struct CompletionDatabaseNamesTests {
    @Test func aNameMeansTheListedOne() {
        let names = CompletionDatabaseNames(["shop", "Crm"])
        #expect(names.listed("SHOP") == "shop" && names.listed("crm") == "Crm" && names.listed("nowhere") == nil)
        #expect(names.meant(by: "crm", in: "shop") == "Crm")
        #expect(names.meant(by: "nowhere", in: nil) == "nowhere", "asked for as it is written")
        #expect(names.contains("Crm") && !names.contains("crm"))
        #expect(names.ambiguous.isEmpty)
    }

    @Test func whereSeveralDifferOnlyByCaseTheTabsOwnIsMeant() {
        let names = CompletionDatabaseNames(["Shop", "shop", "crm"])
        #expect(names.meant(by: "shop", in: "shop") == "shop")
        #expect(names.meant(by: "shop", in: "Shop") == "Shop")
        #expect(names.meant(by: "shop", in: "crm") == "Shop", "the first listed otherwise")
        #expect(names.listed("shop") == "shop" && names.listed("SHOP") == "Shop")
        #expect(names.ambiguous == ["shop": ["Shop", "shop"]])
    }

    @Test func eachHasACacheNameOfItsOwn() {
        let names = CompletionDatabaseNames(["Shop", "shop", "Crm"])
        let caches = ["Shop", "shop", "Crm"].map(names.cacheName)
        #expect(Set(caches).count == 3)
        #expect(caches.map(names.database(ofCacheName:)) == ["Shop", "shop", "Crm"])
        #expect(names.cacheName(of: "Crm") == "crm", "an ordinary name's is the lower-cased name, as snapshots have it")
        #expect(names.cacheName(of: "nowhere") == "nowhere")
        #expect(names.cacheNames == Set(caches))
    }

    @Test func strangeNamesAreSafe() {
        let names = CompletionDatabaseNames(["", "a\u{1F}1", "A\u{1F}1", "a\u{1F}", "é", "É"])
        for name in ["", "a\u{1F}1", "A\u{1F}1", "a\u{1F}", "é", "É"] {
            #expect(names.database(ofCacheName: names.cacheName(of: name)) == name, "\(name.debugDescription)")
        }
        for cache in ["\u{1F}", "\u{1F}9", "x\u{1F}-1", "shop\u{1F}99999999999999999999"] { _ = names.database(ofCacheName: cache) }
        #expect(CompletionDatabaseNames([]).listed("a") == nil)
    }
}
