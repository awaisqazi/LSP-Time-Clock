import SwiftUI
import SwiftData

/// Minimal "new hire who isn't on the import" form. Creates a pending
/// employee (placeholder tag) and hands the new ID back so Badge Station
/// can select them and take the next scan.
struct BadgeStationAddPersonSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.modelContext) private var modelContext

    var onCreated: (UUID) -> Void

    @State private var firstName = ""
    @State private var lastName = ""
    @State private var email = ""
    @State private var role: EmployeeRole = .instructor
    @State private var errorText: String?
    @FocusState private var focused: Field?

    enum Field: Hashable { case first, last, email }

    private var trimmedFirst: String { firstName.trimmingCharacters(in: .whitespaces) }
    private var trimmedLast: String { lastName.trimmingCharacters(in: .whitespaces) }
    private var normalizedEmail: String { EmployeeLookup.normalizedEmail(email) }

    private var canSave: Bool {
        !trimmedFirst.isEmpty && !trimmedLast.isEmpty && EmployeeLookup.isValidEmail(normalizedEmail)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(spacing: 14) {
                        field("First name", text: $firstName, field: .first)
                        field("Last name", text: $lastName, field: .last)
                        field("Email", text: $email, field: .email, keyboard: .emailAddress)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("CLASSIFICATION")
                                .font(.system(size: 11, weight: .heavy, design: .rounded))
                                .tracking(2)
                                .foregroundStyle(Theme.textFaint)
                            Picker("Classification", selection: $role) {
                                ForEach(EmployeeRole.allCases) { Text($0.displayName).tag($0) }
                            }
                            .pickerStyle(.segmented)
                        }
                    }
                    .card()

                    if let errorText {
                        Label(errorText, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                            .foregroundStyle(Theme.danger)
                    }

                    Text("They'll be added without a badge and selected, so the next badge you scan goes to them.")
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(Theme.textMuted)

                    Button(action: save) {
                        Text("Add & Select")
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(!canSave)
                }
                .padding(24)
            }
            .background(Theme.backgroundGradient.ignoresSafeArea())
            .navigationTitle("Add Person")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear { focused = .first }
        }
        .tint(Theme.gold)
    }

    private func field(
        _ title: String,
        text: Binding<String>,
        field: Field,
        keyboard: UIKeyboardType = .default
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .heavy, design: .rounded))
                .tracking(2)
                .foregroundStyle(Theme.textFaint)
            TextField("", text: text)
                .focused($focused, equals: field)
                .keyboardType(keyboard)
                .autocorrectionDisabled(field == .email)
                .textInputAutocapitalization(field == .email ? .never : .words)
                .submitLabel(field == .email ? .done : .next)
                .onSubmit {
                    switch field {
                    case .first: focused = .last
                    case .last: focused = .email
                    case .email: focused = nil
                    }
                }
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.text)
                .padding(.vertical, 8)
                .overlay(
                    Rectangle()
                        .fill(focused == field ? Theme.gold : Theme.surfaceStroke)
                        .frame(height: 1.5),
                    alignment: .bottom
                )
        }
    }

    private func save() {
        guard canSave else { return }
        errorText = nil
        if let existing = EmployeeLookup.byEmail(normalizedEmail, in: modelContext) {
            errorText = "\(existing.displayName) already uses \(normalizedEmail)."
            Feedback.error()
            return
        }
        let employee = Employee(
            rfidTag: Employee.makePendingTag(),
            firstName: trimmedFirst,
            lastName: trimmedLast,
            email: normalizedEmail,
            photoFileName: "",
            profileRole: role
        )
        modelContext.insert(employee)
        employee.markDirty()
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            errorText = "Couldn't save: \(error.localizedDescription)"
            Feedback.error()
            return
        }
        Feedback.success()
        coordinator.showToast("\(employee.displayName) added.", style: .success)
        let id = employee.id
        dismiss()
        onCreated(id)
    }
}
