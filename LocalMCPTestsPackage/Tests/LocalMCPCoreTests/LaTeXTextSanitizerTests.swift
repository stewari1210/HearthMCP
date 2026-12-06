import XCTest
@testable import LocalMCPCore

final class LaTeXTextSanitizerTests: XCTestCase {
    func testConvertsSqrtWithDollarSignsToUnicodeRoot() {
        let input = "The dictionary entry for the stem *ara* suggests it means \"swift\" or \"speedy\" (from the root $\\sqrt{f}$)."
        let expected = "The dictionary entry for the stem *ara* suggests it means \"swift\" or \"speedy\" (from the root √f)."
        XCTAssertEqual(LaTeXTextSanitizer.clean(input), expected)
    }

    func testConvertsNestedTextInsideSqrt() {
        XCTAssertEqual(LaTeXTextSanitizer.clean("from $\\sqrt{\\text{gam}}$"), "from √gam")
        XCTAssertEqual(LaTeXTextSanitizer.clean("from $$\\sqrt{ \\textit{ṛ} }$$"), "from √ṛ")
        XCTAssertEqual(LaTeXTextSanitizer.clean("root \\sqrt{bhū}"), "root √bhū")
    }

    func testUnwrapsTextStyleLatexAndBareDollarTerms() {
        XCTAssertEqual(LaTeXTextSanitizer.clean("stem $\\textit{ara}$ and $\\text{अग्नि}$"), "stem ara and अग्नि")
        XCTAssertEqual(LaTeXTextSanitizer.clean("word $ara$ in RV"), "word ara in RV")
    }

    func testPreservesRealMathAndInlineCode() {
        XCTAssertEqual(LaTeXTextSanitizer.clean("Solve $x^2 + y^2 = z^2$"), "Solve $x^2 + y^2 = z^2$")
        XCTAssertEqual(LaTeXTextSanitizer.clean("Costs $5 and $10"), "Costs $5 and $10")
        XCTAssertEqual(LaTeXTextSanitizer.clean("Literal `$\\sqrt{x}$` in code, but $\\sqrt{x}$ in prose"),
                       "Literal `$\\sqrt{x}$` in code, but √x in prose")
    }
}
