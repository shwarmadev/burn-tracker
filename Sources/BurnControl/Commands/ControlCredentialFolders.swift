// Doctor check: Burn's saved-login folders must be real folders. Both vaults refuse a folder (or the
// `credentials` folder above it) that is a symbolic link, so a link stops every standby check and sign-in.
import BurnAccounts
import Foundation

extension ControlDoctor {
    static func credentialFoldersCheck(_ home: URL) -> ControlDoctorCheck {
        let id = "credential_folders"
        let paths = AppPaths(home: home)
        let folders = [paths.claudeCredentials.deletingLastPathComponent(), paths.claudeCredentials, paths.codexCredentials]
        guard let linked = folders.first(where: CredentialFiles.isSymbolicLink) else { return .pass(id) }
        let path = linked.path
        return .fail(
            id,
            "\(path) is a link, so Burn will not read or save logins there. Standby accounts are not checked and sign-ins fail.",
            fix: "Put back a real folder: `mv '\(path)' '\(path).link' && mkdir -m 700 '\(path)' && cp -Rp '\(path).link/' '\(path)/'`, then run `\(burn) doctor`.",
            needsPerson: true
        )
    }
}
