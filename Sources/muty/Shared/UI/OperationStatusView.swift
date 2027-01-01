import SwiftUI

struct IssueLabel: View {
    let message: String
    let isFailure: Bool

    init(_ message: String, isFailure: Bool = true) {
        self.message = message
        self.isFailure = isFailure
    }

    var body: some View {
        if isFailure {
            Text(message).foregroundStyle(.primary).accessibilityLabel("Error, \(message)")
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle").accessibilityLabel("Warning")
                Text(message)
            }.foregroundStyle(.secondary)
        }
    }
}

struct OperationNotice {
    enum Kind { case progress, success, warning }
    let message: String
    let kind: Kind
}

struct OperationStatusView: View {
    let model: AppModel
    var body: some View {
        if let notice = model.operationNotice, notice.kind != .success {
            HStack(alignment: .top, spacing: 10) {
                if notice.kind == .progress {
                    ProgressView().controlSize(.small).accessibilityLabel("In progress")
                } else {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.secondary).accessibilityLabel("Completed with warnings")
                }
                Text(notice.message).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(notice.kind == .warning ? Color.secondary : .primary)
                Spacer(minLength: 4)
                Button { model.operationNotice = nil } label: { Image(systemName: "xmark") }.dialogTabStop()
                    .buttonStyle(.plain).help("Dismiss status")
            }
            .padding(12).frame(maxWidth: 600)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator))
            .padding(12)
        }
    }
}
