import SwiftUI

struct DetailRootView<EditorPane: View, PreviewPane: View, CurrentPane: View>: View {
    let editorPane: EditorPane
    let previewPane: PreviewPane
    let currentPane: CurrentPane
    let hasEditorPane: Bool
    let previewDisclosure: PaneDisclosure

    var body: some View {
        let isPreviewCollapsed = previewDisclosure.isCollapsed
        VStack(spacing: 12) {
            if hasEditorPane {
                HStack(
                    alignment: .top,
                    spacing: isPreviewCollapsed ? 0 : 12
                ) {
                    editorPane
                        .excludingInterfaceAnimation(.disclosure)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .frame(
                            width: isPreviewCollapsed ? 0 : nil,
                            height: isPreviewCollapsed ? 0 : nil,
                            alignment: .topLeading
                        )
                        .clipped()
                        .opacity(isPreviewCollapsed ? 0 : 1)
                        .allowsHitTesting(!isPreviewCollapsed)
                        .accessibilityHidden(isPreviewCollapsed)

                    previewPane
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            } else {
                previewPane
            }

            currentPane
        }
        .padding(20)
        .frame(minWidth: WorkspaceSplitViewController.minimumDetailWidth)
    }
}
