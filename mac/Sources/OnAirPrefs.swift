// The Preferences controls for the sound Windows 4.0.0 added: the On air
// sound page, next to Voice, and the two rows under the ducking depth on
// Sounds and beds. Ports of `_build_onair_tab` and the duck while talking rows
// in dropdeck/dialogs.py, with the same words.
//
// Built here and placed by Preferences.swift with a line each, so that file
// only grows by the lines that put them on their pages and read them back.

import AppKit

/// Shared look, the same as Preferences.swift's own helpers.
private enum PrefsLook {
    static func stack() -> NSStackView {
        let s = NSStackView()
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 8
        s.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        return s
    }

    static func note(_ words: String) -> NSTextField {
        let t = NSTextField(wrappingLabelWithString: words)
        t.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        t.textColor = .secondaryLabelColor
        t.preferredMaxLayoutWidth = 560
        return t
    }

    static func check(_ title: String, _ on: Bool) -> NSButton {
        let b = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        b.state = on ? .on : .off
        b.setAccessibilityLabel(title)
        return b
    }

    static func field(_ label: String, _ control: NSView) -> NSView {
        let text = NSTextField(labelWithString: label)
        text.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        text.textColor = .secondaryLabelColor
        let s = NSStackView(views: [text, control])
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 2
        control.widthAnchor.constraint(greaterThanOrEqualToConstant: 420).isActive = true
        return s
    }
}

/// The On air sound page.
final class OnAirSoundPage: NSObject {

    let box = PrefsLook.stack()
    let onBox: NSButton
    let evenPopup = NSPopUpButton()
    /// A slider in decibels, minus 12 to 0 in half decibel steps. VoiceOver
    /// reads its value as the number it is.
    let ceilingSlider: NSSlider
    let matchBox: NSButton
    private let speaker: Speaker?
    private var mode: String

    init(board: Board, speaker: Speaker?) {
        self.speaker = speaker
        // Worded as the Voice page's "Process my voice" is, for the show. A
        // check box says on or off itself.
        onBox = PrefsLook.check("Process the on air sound", board.onAirOn)
        onBox.toolTip = "Evens out the music and holds its peaks to a ceiling, on the "
            + "stream, in recordings and in the send. Option+Shift+P turns it off and on "
            + "for a moment, to compare."
        let steps = Int(((C.maxOnAirCeilingDB - C.minOnAirCeilingDB) / 0.5).rounded()) + 1
        ceilingSlider = NSSlider(value: board.onAirCeilingDB, minValue: C.minOnAirCeilingDB,
                                 maxValue: C.maxOnAirCeilingDB, target: nil, action: nil)
        ceilingSlider.numberOfTickMarks = steps
        ceilingSlider.allowsTickMarkValuesOnly = true
        ceilingSlider.setAccessibilityLabel("Never louder than, in dBFS")
        ceilingSlider.toolTip = "The ceiling for the show's peaks, between the samples as "
            + "well. Ordinary music stays under it with Even out the music on Gentle or "
            + "Firm; with it Off, or with hard material such as noise, the loudest moments "
            + "can still come out up to about a decibel over. Minus two leaves room for MP3 "
            + "and AAC, which come back out louder than they went in; Firm starts at minus "
            + "three, because music limited hard all the time can still go a little over."
        // "for you and on air" in the label: unlike everything else on this
        // page it changes what you hear.
        matchBox = PrefsLook.check("Match the loudness of songs and sounds, for you and on air",
                                   board.matchLoudness)
        matchBox.toolTip = "Each song and sound is measured once, in the background, and "
            + "played at a level that matches the rest. A level you set on a pad yourself "
            + "always wins, 0 dB included. This changes what you hear as well as what goes out."
        mode = C.onAirEvenKeys.contains(board.onAirEven) ? board.onAirEven : C.defaultOnAirEven
        super.init()

        evenPopup.setAccessibilityLabel("Even out the music")
        for choice in C.onAirEvenChoices { evenPopup.addItem(withTitle: choice.label) }
        evenPopup.selectItem(at: C.onAirEvenKeys.firstIndex(of: mode) ?? 1)
        evenPopup.toolTip = "Gentle brings a quiet song up and a loud one down over a few "
            + "seconds. Firm does it about twice as fast and from further away. Off leaves "
            + "the music as it is and keeps only the ceiling."
        evenPopup.target = self
        evenPopup.action = #selector(evenMoved)
        onBox.target = self
        onBox.action = #selector(follows)

        box.addArrangedSubview(onBox)
        box.addArrangedSubview(PrefsLook.field("Even out the music", evenPopup))
        box.addArrangedSubview(PrefsLook.field("Never louder than, in dBFS", ceilingSlider))
        box.addArrangedSubview(PrefsLook.note(
            "What your listeners get: the stream, both recordings and the send. Never what "
            + "you hear yourself, so a key sounds exactly as soon as it always did."))
        box.addArrangedSubview(PrefsLook.field("Songs and sounds", matchBox))
        follows()
    }

    private var chosenEven: String {
        let i = evenPopup.indexOfSelectedItem
        return C.onAirEvenKeys.indices.contains(i) ? C.onAirEvenKeys[i] : C.defaultOnAirEven
    }

    /// The two settings under the switch go with it.
    @objc func follows() {
        let on = onBox.state == .on
        evenPopup.isEnabled = on
        ceilingSlider.isEnabled = on
    }

    /// Firm starts at minus three and the others at minus two. A ceiling still
    /// at the default of the mode being left moves with the mode, and says so,
    /// queued behind the reading of the choice: a control you are not on
    /// changed under you. One the user chose stays where they put it.
    @objc func evenMoved() {
        let was = mode, now = chosenEven
        mode = now
        let ceiling = C.defaultOnAirCeiling(now)
        if was != now
            && abs(ceilingSlider.doubleValue - C.defaultOnAirCeiling(was)) < 0.01
            && abs(ceiling - C.defaultOnAirCeiling(was)) >= 0.01 {
            ceilingSlider.doubleValue = ceiling
            speaker?.announce("Never louder than is now minus "
                              + String(format: "%g", abs(ceiling)), interrupt: false)
        }
    }

    /// Onto the board. True when matching has just been turned on, so the
    /// caller can start the measuring.
    @discardableResult
    func apply(to board: Board) -> Bool {
        let wasMatching = board.matchLoudness
        board.onAirOn = onBox.state == .on
        board.onAirEven = chosenEven
        board.onAirCeilingDB = Board.cleanOnAirCeiling((ceilingSlider.doubleValue * 2).rounded() / 2)
        board.matchLoudness = matchBox.state == .on
        return board.matchLoudness && !wasMatching
    }
}

/// "Duck further while I am talking", under the ducking depth. A second dip
/// under the open microphone's, never instead of it.
final class TalkDuckRows: NSObject {

    let check: NSButton
    /// Whole decibels, 1 to 18.
    let slider: NSSlider

    init(board: Board) {
        check = PrefsLook.check("Duck further while I am talking", board.talkDuck)
        check.toolTip = "While your microphone is on the music is already ducked. With "
            + "this on it goes further down while your voice is coming through, and back "
            + "up to the ducked level a moment after you stop."
        slider = NSSlider(value: board.talkDuckDB.rounded(), minValue: C.minTalkDuckDB,
                          maxValue: C.maxTalkDuckDB, target: nil, action: nil)
        slider.numberOfTickMarks = Int(C.maxTalkDuckDB - C.minTalkDuckDB) + 1
        slider.allowsTickMarkValuesOnly = true
        slider.setAccessibilityLabel("By how much further, in decibels")
        super.init()
        check.target = self
        check.action = #selector(follows)
        follows()
    }

    func add(to box: NSStackView) {
        box.addArrangedSubview(check)
        box.addArrangedSubview(PrefsLook.field("By how much further, in decibels", slider))
    }

    /// The depth does nothing without the switch, so it goes with it.
    @objc func follows() { slider.isEnabled = check.state == .on }

    func apply(to board: Board) {
        board.talkDuck = check.state == .on
        board.talkDuckDB = Board.cleanTalkDuckDB(slider.doubleValue.rounded())
    }
}
