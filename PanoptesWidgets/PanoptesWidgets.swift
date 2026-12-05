import AppIntents
import SwiftUI
import WidgetKit

@main
struct PanoptesWidgets: WidgetBundle {
    var body: some Widget {
        SOSControl()
        RideLiveActivity()
    }
}

/// Control Center, Lock Screen and Action button control that opens Emergency SOS.
struct SOSControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "dog.kyro.panoptes.sos") {
            ControlWidgetButton(action: OpenSOSIntent()) {
                Label("Emergency SOS", systemImage: "sos")
            }
            .tint(.red)
        }
        .displayName("Panoptes SOS")
        .description("Opens Emergency SOS to alert your contacts.")
    }
}
