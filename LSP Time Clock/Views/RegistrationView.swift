import SwiftUI
import SwiftData
import PhotosUI

/// Registers an unknown badge to a staff member and clocks them in.
///
/// Layout by `LayoutMode`: landscape is two columns (header and photo on
/// the left, form and actions on the right); portrait and compact are one
/// column. The two arrangements share one `AnyLayout`, so the text fields
/// keep their identity (and typed text and focus) across rotation.
struct RegistrationView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.modelContext) private var modelContext
    @Environment(\.kioskTheme) private var theme

    let rfidTag: String

    @State private var firstName = ""
    @State private var lastName = ""
    @State private var email = ""
    @State private var profileRole: EmployeeRole = .instructor
    @State private var pickedItem: PhotosPickerItem?
    @State private var selectedImage: UIImage?
    @State private var showingCamera = false
    @State private var showingPhotosPicker = false
    @State private var saveError: String?

    @FocusState private var focused: Field?

    enum Field: Hashable { case first, last, email }

    private var canSave: Bool { missingMessage == nil }

    /// What still has to be filled in before Save can be pressed, in plain
    /// words; nil when the form is complete. Photo is optional.
    private var missingMessage: String? {
        var missing: [String] = []
        if firstName.trimmingCharacters(in: .whitespaces).isEmpty { missing.append("first name") }
        if lastName.trimmingCharacters(in: .whitespaces).isEmpty { missing.append("last name") }
        let trimmedEmail = email.trimmingCharacters(in: .whitespaces)
        if trimmedEmail.isEmpty {
            missing.append("email")
        } else if !EmployeeLookup.isValidEmail(email) {
            if missing.isEmpty { return "Check the email address to save." }
            missing.append("a valid email")
        }
        guard !missing.isEmpty else { return nil }
        return "Add " + ListFormatter.localizedString(byJoining: missing) + " to save."
    }

    var body: some View {
        ZStack {
            KioskBackground()

            LayoutModeReader { mode, _ in
                let landscape = mode == .landscape
                let compact = mode == .compact
                let layout = landscape
                    ? AnyLayout(HStackLayout(alignment: .top, spacing: 48))
                    : AnyLayout(VStackLayout(spacing: compact ? 20 : 28))

                ScrollView {
                    layout {
                        VStack(spacing: compact ? 20 : 28) {
                            header(compact: compact, leading: landscape)
                            photoSection(compact: compact)
                        }
                        .frame(maxWidth: landscape ? 340 : .infinity)

                        VStack(spacing: compact ? 14 : 18) {
                            formCard(compact: compact)
                            actions(compact: compact, sideBySide: !compact)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .padding(.horizontal, compact ? 16 : (landscape ? 48 : 40))
                    .padding(.vertical, compact ? 16 : 32)
                    .frame(maxWidth: landscape ? 1080 : 720)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .onChange(of: pickedItem) { _, newItem in
            Task { await loadPicked(newItem) }
        }
        .simultaneousGesture(TapGesture().onEnded { coordinator.userActivity() })
        .fullScreenCover(isPresented: $showingCamera) {
            CameraCaptureView(
                onCapture: { img in
                    selectedImage = img
                    showingCamera = false
                    coordinator.setPresentingSystemModal(false)
                },
                onCancel: {
                    showingCamera = false
                    coordinator.setPresentingSystemModal(false)
                }
            )
            .ignoresSafeArea()
        }
        .photosPicker(
            isPresented: $showingPhotosPicker,
            selection: $pickedItem,
            matching: .images,
            photoLibrary: .shared()
        )
        .onChange(of: showingPhotosPicker) { _, isShowing in
            if !isShowing {
                coordinator.setPresentingSystemModal(false)
            }
        }
    }

    // MARK: Sections

    private func header(compact: Bool, leading: Bool) -> some View {
        let p = theme.palette
        let titleSize: CGFloat = compact ? 28 : 36
        return VStack(alignment: leading ? .leading : .center, spacing: compact ? 8 : 12) {
            Image(systemName: "person.crop.circle.badge.plus")
                .font(.system(size: compact ? 38 : 46, weight: .black))
                .foregroundStyle(p.accentText)
                .accessibilityHidden(true)

            Text("New badge")
                .font(theme.type.display(titleSize))
                .tracking(theme.type.displayTracking(titleSize))
                .foregroundStyle(p.text)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)

            Text("This badge isn't registered yet. Add the staff member it belongs to and they'll be clocked in.")
                .font(theme.type.body(compact ? 15 : 17))
                .foregroundStyle(p.textMuted)
                .multilineTextAlignment(leading ? .leading : .center)
                .fixedSize(horizontal: false, vertical: true)

            Text(rfidTag)
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .tracking(3)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(p.surface).overlay(Capsule().stroke(p.surfaceStroke, lineWidth: 1)))
                .foregroundStyle(p.textMuted)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityLabel("Badge number \(rfidTag)")
        }
        .frame(maxWidth: .infinity, alignment: leading ? .leading : .center)
    }

    private func photoSection(compact: Bool) -> some View {
        let size: CGFloat = compact ? 140 : 180
        let p = theme.palette

        return VStack(spacing: 12) {
            fieldLabel("Photo (optional)")

            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(p.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .stroke(p.surfaceStroke, lineWidth: 1)
                    )
                    .frame(width: size, height: size)

                if let img = selectedImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size, height: size)
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "person.crop.square.badge.camera")
                            .font(.system(size: size * 0.27, weight: .light))
                        Text("No photo")
                            .font(theme.type.body(13))
                    }
                    .foregroundStyle(p.textMuted)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(selectedImage == nil ? "No photo" : "Photo selected")

            HStack(spacing: 12) {
                Button {
                    coordinator.setPresentingSystemModal(true)
                    showingCamera = true
                } label: {
                    Label(compact ? "Camera" : "Take photo", systemImage: "camera.fill")
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .buttonStyle(SecondaryButtonStyle())

                Button {
                    // Programmatic presentation guarantees the modal flag
                    // is set in the same synchronous step, before scenePhase
                    // flips to .inactive on iPad. (PhotosPicker's own button
                    // races simultaneousGesture and would cause the kiosk
                    // lock to fire while the picker was opening.)
                    coordinator.setPresentingSystemModal(true)
                    showingPhotosPicker = true
                } label: {
                    Label(compact ? "Library" : "Photo library", systemImage: "photo.on.rectangle")
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .buttonStyle(SecondaryButtonStyle())
            }
        }
    }

    private func formCard(compact: Bool) -> some View {
        VStack(spacing: compact ? 14 : 20) {
            textField("First name", text: $firstName, field: .first, compact: compact)
            textField("Last name", text: $lastName, field: .last, compact: compact)
            textField("Email", text: $email, field: .email, keyboard: .emailAddress, compact: compact)
            rolePicker
        }
        .card()
    }

    private func actions(compact: Bool, sideBySide: Bool) -> some View {
        let p = theme.palette
        let save = Button(action: save) {
            Text("Save and clock in")
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .buttonStyle(PrimaryButtonStyle())
        .disabled(!canSave)
        .accessibilityHint(missingMessage ?? "")

        let cancel = Button(role: .cancel) {
            coordinator.goHome()
        } label: { Text("Cancel") }
        .buttonStyle(SecondaryButtonStyle())

        return VStack(spacing: 12) {
            if let saveError {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .accessibilityHidden(true)
                    Text(saveError)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(theme.type.body(16, weight: .semibold))
                .foregroundStyle(p.dangerText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(p.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(p.dangerText.opacity(0.6), lineWidth: 1.5)
                        )
                )
                .accessibilityElement(children: .combine)
            }

            if let missingMessage {
                Label(missingMessage, systemImage: "info.circle")
                    .font(theme.type.body(compact ? 14 : 16, weight: .semibold))
                    .foregroundStyle(p.textMuted)
                    .frame(maxWidth: .infinity, alignment: sideBySide ? .trailing : .center)
            }

            if sideBySide {
                HStack(spacing: 16) {
                    cancel
                    save
                }
            } else {
                VStack(spacing: 12) {
                    save
                    cancel
                }
            }
        }
    }

    private var rolePicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            fieldLabel("Role")
            HStack(spacing: 10) {
                ForEach(EmployeeRole.allCases) { role in
                    ChoiceChip(label: role.displayName, isSelected: profileRole == role) {
                        Feedback.tap()
                        profileRole = role
                        coordinator.userActivity()
                    }
                }
            }
        }
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(theme.type.eyebrow(12))
            .tracking(theme.type.eyebrowTracking(12))
            .foregroundStyle(theme.palette.textMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityHidden(true)
    }

    private func textField(
        _ title: String,
        text: Binding<String>,
        field: Field,
        keyboard: UIKeyboardType = .default,
        compact: Bool
    ) -> some View {
        let p = theme.palette
        return VStack(alignment: .leading, spacing: 6) {
            fieldLabel(title)
            TextField("", text: text)
                .focused($focused, equals: field)
                .keyboardType(keyboard)
                .autocorrectionDisabled(field == .email)
                .textInputAutocapitalization(field == .email ? .never : .words)
                .textContentType(field == .email ? .emailAddress : (field == .first ? .givenName : .familyName))
                .submitLabel(field == .email ? .done : .next)
                .onSubmit { advanceFocus(from: field) }
                .font(theme.type.body(compact ? 18 : 22, weight: .semibold))
                .foregroundStyle(p.text)
                .tint(p.accentText)
                .padding(.vertical, 10)
                .overlay(
                    Rectangle()
                        .fill(focused == field ? p.accent : p.surfaceStroke)
                        .frame(height: focused == field ? 2 : 1.5),
                    alignment: .bottom
                )
                .accessibilityLabel(title)
        }
    }

    private func advanceFocus(from field: Field) {
        switch field {
        case .first: focused = .last
        case .last:  focused = .email
        case .email:
            focused = nil
            if canSave { save() }
        }
    }

    // MARK: Data

    private func loadPicked(_ item: PhotosPickerItem?) async {
        defer {
            Task { @MainActor in coordinator.setPresentingSystemModal(false) }
        }
        guard let item else { return }
        if let data = try? await item.loadTransferable(type: Data.self),
           let ui = UIImage(data: data) {
            await MainActor.run { selectedImage = ui }
        }
    }

    private func save() {
        guard canSave else { return }
        coordinator.userActivity()
        saveError = nil

        // Before creating anyone, see whether this person is already on the
        // roster (typically a CSV-imported new hire who hasn't been handed a
        // badge yet). Creating a second profile would split their history
        // and leave the imported one stranded in "Needs badge".
        let normalizedEmail = EmployeeLookup.normalizedEmail(email)
        if let existing = EmployeeLookup.byEmail(normalizedEmail, in: modelContext) {
            attachCard(to: existing)
            return
        }

        // Belt and braces: the tag reached this screen because it was
        // unknown, but make sure nobody claimed it in the meantime — a
        // duplicate would trip the unique constraint (or worse, upsert).
        if let owner = EmployeeLookup.byRFID(rfidTag, in: modelContext) {
            saveError = "This card is already assigned to \(owner.displayName). Please see an admin."
            Feedback.error()
            return
        }

        do {
            // Photo is optional. When omitted we store an empty file
            // name; the rest of the app already treats that as "no
            // photo" and falls back to the placeholder avatar.
            let photoFileName: String
            if let image = selectedImage {
                photoFileName = try PhotoStorage.save(image)
            } else {
                photoFileName = ""
            }
            let employee = Employee(
                rfidTag: rfidTag,
                firstName: firstName.trimmingCharacters(in: .whitespaces),
                lastName: lastName.trimmingCharacters(in: .whitespaces),
                email: normalizedEmail,
                photoFileName: photoFileName,
                profileRole: profileRole
            )
            modelContext.insert(employee)

            // Auto-clock-in for the freshly registered card. A "both"
            // employee defaults to the instructor side because that's the
            // overwhelmingly common case at the studio; the admin can flip
            // the shift role and scheduled-class count from the punch-log
            // editor if this happens to be a coordinator-only shift.
            let log = makeClockIn(for: employee, role: profileRole)
            employee.isCurrentlyClockedIn = true

            employee.markDirty()
            log.markDirty()

            try modelContext.save()
            Feedback.clockedIn()
            coordinator.go(to: .punchSuccess(name: employee.fullName, didClockIn: true))
        } catch {
            // Drop the half-inserted employee and punch so a retry starts
            // clean instead of tripping the unique badge constraint.
            modelContext.rollback()
            saveError = "This badge couldn't be saved. Please try again, or let a coordinator know. (\(error.localizedDescription))"
            Feedback.error()
        }
    }

    /// The entered email belongs to someone already on the roster.
    private func attachCard(to existing: Employee) {
        if existing.hasAssignedCard {
            saveError = "\(existing.displayName) already has a badge. Please see an admin to replace it."
            Feedback.error()
            return
        }
        if !existing.isActive {
            saveError = "This profile is deactivated. Please see a coordinator."
            Feedback.error()
            return
        }
        if let owner = EmployeeLookup.byRFID(rfidTag, in: modelContext), owner.id != existing.id {
            saveError = "This card is already assigned to \(owner.displayName). Please see an admin."
            Feedback.error()
            return
        }

        do {
            // Only fill blanks on the existing profile — the roster copy
            // (often from the CSV) is the source of truth for names/role.
            var newPhotoFileName: String?
            if !existing.hasAssignedPhoto, let image = selectedImage {
                newPhotoFileName = try PhotoStorage.save(image)
                existing.photoFileName = newPhotoFileName ?? ""
            }
            if existing.firstName.trimmingCharacters(in: .whitespaces).isEmpty {
                existing.firstName = firstName.trimmingCharacters(in: .whitespaces)
            }
            if existing.lastName.trimmingCharacters(in: .whitespaces).isEmpty {
                existing.lastName = lastName.trimmingCharacters(in: .whitespaces)
            }
            existing.rfidTag = rfidTag

            if existing.isCurrentlyClockedIn {
                // Already on the clock (e.g. an admin added a manual punch):
                // don't open a second shift — hand over to the normal punch
                // flow, which will offer the clock-out.
                existing.markDirty()
                try modelContext.save()
                Feedback.success()
                coordinator.go(to: .verifying(employeeID: existing.id, missedPunchFrom: nil))
                return
            }

            let log = makeClockIn(for: existing, role: existing.profileRole)
            existing.isCurrentlyClockedIn = true
            existing.markDirty()
            log.markDirty()
            try modelContext.save()
            Feedback.clockedIn()
            coordinator.showToast("Badge linked to your existing profile.", style: .success)
            coordinator.go(to: .punchSuccess(name: existing.fullName, didClockIn: true))
        } catch {
            modelContext.rollback()
            saveError = "This badge couldn't be linked. Please try again, or let a coordinator know. (\(error.localizedDescription))"
            Feedback.error()
        }
    }

    private func makeClockIn(for employee: Employee, role: EmployeeRole) -> PunchLog {
        let initialShiftRole: ShiftRole = role == .coordinator ? .coordinator : .instructor
        let log = PunchLog(
            employee: employee,
            clockInTime: Date(),
            shiftRole: initialShiftRole,
            scheduledClasses: initialShiftRole == .instructor ? 1 : 0,
            actualClassesTaught: 0
        )
        modelContext.insert(log)
        return log
    }
}
