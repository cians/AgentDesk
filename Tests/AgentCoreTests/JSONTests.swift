import AgentCore
import Foundation
import Testing

struct JSONTests {
    @Test func navigatesNestedValuesAndToleratesMissingKeys() throws {
        let json = try JSON(parsing: #"{"a":[{"b":"x"},2],"ok":true,"n":null,"d":1.5}"#)
        #expect(json["a"][0]["b"].string == "x")
        #expect(json["a"][1].int == 2)
        #expect(json["a"][9].isNull)
        #expect(json["missing"]["deeper"].string == nil)
        #expect(json["n"].isNull)
        #expect(json["d"].double == 1.5)
    }

    @Test func keepsBooleansAndNumbersApart() throws {
        let json = try JSON(parsing: #"{"flag":true,"one":1}"#)
        #expect(json["flag"].bool == true)
        #expect(json["flag"].int == nil)
        #expect(json["one"].int == 1)
        #expect(json["one"].bool == nil)
    }

    @Test func literalsOmitNilAndRoundTrip() throws {
        let model: String? = nil
        let json: JSON = ["model": model, "cwd": "/tmp/a", "list": [1, "two"] as JSON, "on": true, "none": JSON.null]
        let parsed = try JSON(parsing: json.data())
        #expect(parsed.object?.keys.sorted() == ["cwd", "list", "none", "on"])
        #expect(parsed["cwd"].string == "/tmp/a")
        #expect(json.text.contains("/tmp/a"))
        #expect(parsed == json)
    }

    @Test func settingReplacesAndRemovesKeys() {
        let json: JSON = ["a": 1]
        #expect(json.setting("b", to: "x")["b"].string == "x")
        #expect(json.setting("a", to: nil).object?.isEmpty == true)
    }
}
