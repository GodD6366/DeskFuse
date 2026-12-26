import DeskFuseAppSupport
import DeskFuseCore
import Testing
@testable import DeskFuseApp

struct MouseButtonMapTests {
    @Test func dpiOnlyCommitsAnActualChangeAndUsesTheCurrentPreset() throws {
        let range = try #require(HIDPPDPILevels(rangeLow: 100, step: 50, high: 25600).range)
        var edit = MouseDPIEdit()
        edit.begin(current: 1200)
        #expect(edit.draft == 1200)
        #expect(edit.end(current: 1200) == nil)
        edit.begin(current: 2400)
        #expect(edit.draft == 2400)
        #expect(edit.change(1627, range: range, current: 2400) == nil)
        #expect(edit.end(current: 2400) == 1650)
        #expect(edit.draft == nil)
        #expect(edit.change(1700, range: range, current: 1650) == 1700)
        #expect(edit.end(current: 1700) == nil)
    }

    @Test(arguments: [MousePhotoModel?.none] + MousePhotoModel.allCases.map(Optional.some))
    func listCoversEveryControlAndKeepsTheSameNumbersAcrossViews(model: MousePhotoModel?) throws {
        let buttons = MouseButtonMap(model: model, hasDPI: false).entries
        let withDPI = MouseButtonMap(model: model, hasDPI: true).entries
        let pins = MousePhotoModel.schematicPins(for: model)
        #expect(buttons.compactMap(\.pin).sorted { $0.id < $1.id } == pins.sorted { $0.id < $1.id })
        #expect(buttons.map(\.number) == Array(1...pins.count))
        #expect(buttons.filter { $0.group == .side }.compactMap { $0.pin?.id } == [4, 3])
        #expect(withDPI.count == buttons.count + 1)
        #expect(withDPI.dropLast().map(\.pin) == buttons.map(\.pin))
        let pointer = try #require(withDPI.last)
        #expect(pointer.pin == nil)
        #expect(pointer.anchor(in: .side) == nil)

        for mode in MousePhotoModel.availableModes(for: model) {
            for entry in withDPI {
                let shown = entry.preview(from: mode)
                #expect(entry.anchor(in: shown) != nil)
                if entry.anchor(in: mode) != nil { #expect(shown == mode) }
            }
        }
        guard let model else { return }
        for angle in MousePhotoModel.Angle.allCases {
            let mode: MousePhotoModel.CanvasMode = angle == .top ? .top : .side
            for pin in model.pins(angle) {
                let entry = try #require(buttons.first { $0.pin?.id == pin.id })
                #expect(entry.anchor(in: mode) == pin.anchor)
                #expect(entry.pin?.controls == pin.controls)
            }
        }
    }
}
