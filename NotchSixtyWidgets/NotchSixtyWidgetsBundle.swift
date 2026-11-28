import SwiftUI
import WidgetKit

// E16 S3 (behind `e16.automation`): the widget extension. It reads the state file the app writes into the shared app
// group and never touches audio. Its buttons and controls run the intents in `NotchSixtyShared`, which hand a command to
// the app. There is no Quiet Zone, MIMO or arm control here.
@main
struct NotchSixtyWidgetsBundle: WidgetBundle {
    var body: some Widget {
        NotchSixtyStatusWidget()
        ProcessingControl()
        MuteControl()
        RoomCorrectionControl()
        PresetControl()
    }
}
