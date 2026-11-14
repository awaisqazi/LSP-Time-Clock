import SwiftUI
import SwiftData
import PhotosUI

/// Sheet presented from `EmployeeDetailView` for editing an existing
/// instructor's name, email, and profile photo. Saving requires re-entry
/// of the admin PIN — the dashboard is already unlocked, but mutating an
/// existing record is still treated as a privileged action.
///
/// RFID assignment is intentionally NOT exposed here; Badge Station (via
/// "Assign Badge" / "Replace Lost Card" on the detail view) owns that.
struct EmployeeEditView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.modelContext) private var modelContext
    @Environment(\.horizontalSizeClass) private var hSizeClass

    let employee: Employee

    @State private var firstName: String = ""
    @State private var lastName: String = ""
    @State private var email: String = ""
    @State private var role: String = ""
    @State private var pin: String = ""
    @State private var isActive: Bool = true
    @State private var profileRole: EmployeeRole = .instructor

    /// Set only when the admin picks a new image; nil means "keep the
    /// employee's existing photo". This lets us avoid rewriting the photo
    /// file on every save and avoid a flaky "is the displayed image the
    /// stored one or a fresh pick?" check.
    @State private var newImage: UIImage?
    @State private var existingImage: UIImage?
    @State private var pickedItem: PhotosPickerItem?
    @State private var showingCamera = false
    @State private var showingPhotosPicker = false

    @State private var askingPIN = false
    @State private var twoColumns = false
    @State private var saveError: String?

    @FocusState private var focused: Field?

    enum Field: Hashable { case first, last, email, role, pin }

    private var isCompact: Bool { hSizeClass == .compact }

    private var trimmedFirst: String { firstName.trimmingCharacters(in: .whitespaces) }
    private var trimmedLast: String { lastName.trimmingCharacters(in: .whitespaces) }
    private var trimmedEmail: String { email.trimmingCharacters(in: .whitespaces).lowercased() }
    private var trimmedRole: String { role.trimmingCharacters(in: .whitespaces) }
    private var trimmedPIN: String { pin.trimmingCharacters(in: .whitespaces) }

    private var canSave: Bool {
        !trimmedFirst.isEmpty &&
        !trimmedLast.isEmpty &&
        EmployeeLookup.isValidEmail(trimmedEmail) &&
        isValidPIN(trimmedPIN) &&
        hasChanges
    }

    private var hasChanges: Bool {
        trimmedFirst != employee.firstName ||
        trimmedLast != employee.lastName ||
        trimmedEmail != employee.email ||
        trimmedRole != employee.role ||
        trimmedPIN != employee.pin ||
        isActive != employee.isActive ||
        profileRole != employee.profileRole ||
        newImage != nil
    }

    private func isValidPIN(_ value: String) -> Bool {
        // Empty PIN is allowed (means "not assigned"). Otherwise it has to
        // be 4 digits to match the kiosk's existing PIN entry pad.
        if value.isEmpty { return true }
        return value.count == 4 && value.allSatisfy(\.isNumber)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.backgroundGradient.ignoresSafeArea()

                ScrollView {
                    Group {
                        if twoColumns {
                            // Wide sheet (landscape page sheet): who on the
                            // left, how they clock in on the right, so every
                            // field is above the fold without scrolling.
                            HStack(alignment: .top, spacing: 20) {
                                VStack(spacing: 20) {
                                    photoSection
                                    nameCard
                                }
                                .frame(maxWidth: .infinity)
                                VStack(spacing: 20) {
                                    settingsCard
                                    errorText
                                }
                                .frame(maxWidth: .infinity)
                            }
                        } else {
                            VStack(spacing: isCompact ? 18 : 24) {
                                photoSection
                                nameCard
                                settingsCard
                                errorText
                            }
                            .frame(maxWidth: 720)
                        }
                    }
                    .padding(isCompact ? 16 : 24)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                // Width only — the keyboard changes the height, and the
                // layout must not flip while someone is typing.
                .onGeometryChange(for: Bool.self) { proxy in
                    proxy.size.width >= 880
                } action: { wide in
                    twoColumns = wide
                }
            }
            .navigationTitle("Edit Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        focused = nil
                        askingPIN = true
                    }
                    .disabled(!canSave)
                }
            }
        }
        // A page sheet rather than the default form sheet: in landscape
        // (820 pt tall) the form sheet left the PIN / Active controls below
        // the fold.
        .presentationSizing(.page)
        .onAppear {
            firstName = employee.firstName
            lastName = employee.lastName
            email = employee.email
            role = employee.role
            pin = employee.pin
            isActive = employee.isActive
            profileRole = employee.profileRole
        }
        .task { await loadExistingPhoto() }
        .tint(Theme.goldInk)
        .onChange(of: pickedItem) { _, newItem in
            Task { await loadPicked(newItem) }
        }
        .fullScreenCover(isPresented: $showingCamera) {
            CameraCaptureView(
                onCapture: { img in
                    newImage = img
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
        .sheet(isPresented: $askingPIN) {
            PINConfirmationView(
                title: "Confirm Edits",
                subtitle: "Enter the admin PIN to save changes for \(employee.fullName).",
                onSuccess: {
                    askingPIN = false
                    commitSave()
                },
                onCancel: {
                    askingPIN = false
                }
            )
        }
    }

    // MARK: - Sections

    private var nameCard: some View {
        VStack(spacing: isCompact ? 12 : 16) {
            textField("First name", text: $firstName, field: .first)
            textField("Last name", text: $lastName, field: .last)
            textField("Email", text: $email, field: .email, keyboard: .emailAddress)
        }
        .card()
    }

    @ViewBuilder
    private var errorText: some View {
        if let saveError {
            Text(saveError)
                .font(.footnote.weight(.medium))
                .foregroundStyle(Theme.danger)
        }
    }

    private var settingsCard: some View {
        VStack(spacing: isCompact ? 12 : 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("CLASSIFICATION")
                    .font(.system(size: 11, weight: .heavy, design: .rounded))
                    .tracking(2)
                    .foregroundStyle(Theme.textFaint)
                Picker("Classification", selection: $profileRole) {
                    ForEach(EmployeeRole.allCases) { role in
                        Text(role.displayName).tag(role)
                    }
                }
                .pickerStyle(.segmented)
            }
    
            textField("Job title (optional)", text: $role, field: .role)
            textField("PIN (4 digits, optional)", text: $pin, field: .pin, keyboard: .numberPad)
    
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("ACTIVE")
                        .font(.system(size: 11, weight: .heavy, design: .rounded))
                        .tracking(2)
                        .foregroundStyle(Theme.textFaint)
                    Text(isActive
                         ? "Visible in roster, can clock in."
                         : "Hidden from active roster, history kept.")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                }
                Spacer()
                Toggle("", isOn: $isActive)
                    .labelsHidden()
                    .tint(Theme.success)
            }
            .padding(.vertical, 6)
        }
        .card()
    }

    /// Photo beside its two buttons (it used to sit above them, centred,
    /// costing ~100 pt of sheet height before the first field).
    private var photoSection: some View {
        let size: CGFloat = isCompact ? 110 : 124

        return HStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Theme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .stroke(Theme.surfaceStroke, lineWidth: 1)
                    )
                    .frame(width: size, height: size)

                if let displayed = displayedImage {
                    Image(uiImage: displayed)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size, height: size)
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "person.crop.square.badge.camera")
                            .font(.system(size: size * 0.27, weight: .light))
                        Text("No photo")
                            .font(.system(size: 13, weight: .medium, design: .rounded))
                    }
                    .foregroundStyle(Theme.textFaint)
                }
            }
            .accessibilityLabel(displayedImage == nil ? "No photo" : "Profile photo")

            VStack(spacing: 10) {
                Button {
                    coordinator.setPresentingSystemModal(true)
                    showingCamera = true
                } label: {
                    Label("Take Photo", systemImage: "camera.fill")
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .buttonStyle(AdminActionButtonStyle())

                Button {
                    coordinator.setPresentingSystemModal(true)
                    showingPhotosPicker = true
                } label: {
                    Label("Photo Library", systemImage: "photo.on.rectangle")
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .buttonStyle(AdminActionButtonStyle())
            }
        }
    }

    /// The new pick if there is one, otherwise the stored photo — decoded
    /// once off the main thread (`loadExistingPhoto`) instead of with a
    /// synchronous full-size decode on every keystroke.
    private var displayedImage: UIImage? {
        newImage ?? existingImage
    }

    private func loadExistingPhoto() async {
        let fileName = employee.photoFileName
        guard !fileName.isEmpty else { return }
        existingImage = await AvatarThumbnailCache.load(fileName, maxPixel: AvatarThumbnailCache.largePixel)
    }

    private func textField(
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
                .autocorrectionDisabled(field == .email || field == .pin)
                .textInputAutocapitalization((field == .email || field == .pin) ? .never : .words)
                .submitLabel(field == .pin ? .done : .next)
                .onSubmit { advanceFocus(from: field) }
                .font(.system(size: isCompact ? 18 : 22, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.text)
                .tint(Theme.goldInk)
                .padding(.vertical, 10)
                .accessibilityLabel(title)
                .overlay(
                    Rectangle()
                        .fill(focused == field ? Theme.goldInk : Theme.surfaceStroke)
                        .frame(height: 1.5),
                    alignment: .bottom
                )
        }
    }

    private func advanceFocus(from field: Field) {
        switch field {
        case .first: focused = .last
        case .last:  focused = .email
        case .email: focused = .role
        case .role:  focused = .pin
        case .pin:   focused = nil
        }
    }

    // MARK: - Save flow

    private func loadPicked(_ item: PhotosPickerItem?) async {
        defer {
            Task { @MainActor in coordinator.setPresentingSystemModal(false) }
        }
        guard let item else { return }
        if let data = try? await item.loadTransferable(type: Data.self),
           let ui = UIImage(data: data) {
            await MainActor.run { newImage = ui }
        }
    }

    private func commitSave() {
        guard canSave else { return }

        // Detect email collisions with another instructor (model doesn't
        // enforce uniqueness on email, so we have to check ourselves).
        if trimmedEmail != EmployeeLookup.normalizedEmail(employee.email),
           let conflict = EmployeeLookup.byEmail(trimmedEmail, in: modelContext),
           conflict.id != employee.id {
            saveError = "Another staff member already uses \(trimmedEmail)."
            Feedback.error()
            return
        }

        do {
            // Apply the photo first so we can roll back the file on failure.
            var newPhotoFileName: String?
            if let image = newImage {
                newPhotoFileName = try PhotoStorage.save(image)
            }

            let oldPhoto = employee.photoFileName
            employee.firstName = trimmedFirst
            employee.lastName = trimmedLast
            employee.email = trimmedEmail
            employee.role = trimmedRole
            employee.pin = trimmedPIN
            // If the admin is deactivating someone who's currently on the
            // clock, close their open shift so payroll isn't left dangling.
            if employee.isActive && !isActive, employee.isCurrentlyClockedIn {
                if let open = employee.punchLogs.filter(\.isOpen).max(by: { $0.clockInTime < $1.clockInTime }) {
                    open.clockOutTime = .now
                    open.wasForcedOut = true
                    open.markDirty()
                }
                employee.isCurrentlyClockedIn = false
            }
            employee.isActive = isActive
            employee.profileRole = profileRole
            if let newPhotoFileName {
                employee.photoFileName = newPhotoFileName
            }
            employee.markDirty()

            try modelContext.save()

            // Once SwiftData has the new value committed, prune the orphan.
            if let newPhotoFileName, !oldPhoto.isEmpty, oldPhoto != newPhotoFileName {
                PhotoStorage.delete(fileName: oldPhoto)
            }

            Feedback.success()
            coordinator.showToast("Changes saved.", style: .success)
            dismiss()
        } catch {
            saveError = error.localizedDescription
            Feedback.error()
        }
    }
}
