import SwiftUI

struct OperationNotice {
    enum Kind { case progress, success, warning }
    let message: String
    let kind: Kind
}

struct OperationStatusView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        if let status = model.operationStatus {
            HStack(alignment: .top, spacing: 10) {
                switch model.operationNotice?.kind ?? .success {
                case .progress: ProgressView().controlSize(.small).accessibilityLabel("In progress")
                case .success: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Completed")
                case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Completed with warnings")
                }
                Text(status).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button { model.operationStatus = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Dismiss status")
            }
            .padding(12).frame(maxWidth: 600)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator))
            .padding(12)
        }
    }
}
