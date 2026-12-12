import SwiftUI

/// Space belongs to the waveform only when it has keyboard focus.
struct AIAuditionKeyboard: ViewModifier {
    @ObservedObject var model: AISeparationModel
    func body(content: Content) -> some View {
        content.focusable()
            .accessibilityLabel("音频波形，按空格播放或暂停")
            .onKeyPress(.space) {
                guard model.canChooseSource, model.sourceURL != nil, !model.audition.loading else { return .ignored }
                Task { await model.audition.toggleCurrent(source: model.sourceURL, directory: model.resultDirectory) }
                return .handled
            }
    }
}
