import XCTest
import MediaEditor
import ChatMediaEditorScreen

final class ChatMediaEditorVideoPresetTests: XCTestCase {
    func testFreshVideoUsesHighestPreset() {
        XCTAssertEqual(chatMediaEditorPreferredVideoQualityPreset(), .compressedVeryHigh)
    }
}
