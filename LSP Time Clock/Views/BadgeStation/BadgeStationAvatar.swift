import SwiftUI

/// Badge Station's avatar. Now the same cached, off-main thumbnail avatar
/// the rest of the admin screens use (`EmployeeAvatar`, backed by
/// `AvatarThumbnailCache`); kept as a name so the station files read the
/// same as before.
struct BadgeStationAvatar: View {
    let employee: Employee
    var size: CGFloat = 44

    var body: some View {
        EmployeeAvatar(employee: employee, size: size)
    }
}
