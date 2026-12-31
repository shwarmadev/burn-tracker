import BurnAccounts
import BurnCore
import BurnProfile
import Foundation
import OSLog

/// What a person or agent reads when an account action ends: one safe sentence, never the raw error.
enum AccountMessages {
    private static let logger = Logger(subsystem: BuildProfile.loggerSubsystem, category: "accounts")

    static let recoveryRequired = "Burn could not tell which Claude account is signed in after a switch was cut short, so switching is paused. Burn checks again every poll. If this stays, run `\(burn) reauth claude <email or ID>` for the active account, and for any account marked as needing a sign-in."

    /// A sign-in the stop cancelled.
    static let stoppedSignIn = "Burn is stopping, so the sign-in was cancelled. Nothing changed."

    /// The UI shows a safe sentence; the real error goes to the unified log for diagnosis.
    static func failure(_ error: Error) -> String {
        logger.error("burn failure: \(String(describing: error), privacy: .public)")
        return switch error {
        case let error as AccountFolderRefused:
            "\(error.message) The sign-in was not saved."
        case is ClaudeAccountServiceError, is KeychainError:
            "Account credentials are unavailable."
        case ClaudeSwitchError.busy:
            "Another Claude account change is in progress. Try again in a moment."
        case ClaudeSwitchError.recoveryRequired:
            recoveryRequired
        case ClaudeSwitchError.targetUnavailable:
            "That Claude account needs to be reauthenticated before switching."
        case ClaudeSwitchError.targetCheckFailed:
            "That Claude account could not be checked right now. Try again in a moment."
        case is MacAsleep, ClaudeSwitchError.macAsleep:
            "This Mac is asleep, and that account's login must be renewed first, which a sleep could cut off. Nothing changed. Wake the Mac and try again."
        case ClaudeSwitchError.liveIdentityUnverified:
            "Couldn't confirm which Claude account is signed in. If this keeps happening, sign in to the account Burn names."
        case ClaudeSwitchError.activationFailed(.sharedCredentialWrite):
            "Claude credentials could not be updated. Your previous account was restored."
        case ClaudeSwitchError.activationFailed(.claudeStateWrite):
            "Claude account state could not be updated. Your previous account was restored."
        case ClaudeSwitchError.activationFailed(.claudeStateVerification):
            "Claude rejected the account state update. Your previous account was restored."
        case ClaudeSwitchError.activationFailed(.journalCleanup):
            "Claude switched, but its safety journal could not be cleared. Your previous account was restored."
        case ClaudeSwitchError.signInNotLive:
            "The new sign-in is saved and Claude Code may already be using it, but Burn could not check it. Nothing older was put back."
        case ClaudeSwitchError.targetMayBeLiveLogin:
            "That Claude account's saved login matches the one signed in now, so Burn did not refresh or switch to it. Run `\(burn) reauth claude <email or ID>` for that account to save its own login."
        case ClaudeSwitchError.activeAccountNotEnrolled:
            // Also what a crash between a first sign-in going live and its enrolment leaves.
            "Claude Code is signed in to an account Burn does not list, so Burn did not switch. If you were adding it, the sign-in stopped before it was listed: add it again with `\(burn) add claude`."
        case is ClaudeSwitchError:
            "Claude could not switch safely. No retry was attempted."
        case ControlSignInError.cancelled:
            "The sign-in was cancelled. Nothing changed."
        case ControlSignInError.cannotSave:
            "Burn can't save a Claude sign-in right now, so none was started. Check that the disk isn't full and that Burn's data folder can be written to, then try again."
        case ProviderAuthenticatorError.identityMismatch:
            "Sign-in used a different account than requested. Nothing changed. Retry and sign in as the requested account."
        case ProviderAuthenticatorError.workspaceTaken(let holder):
            "Burn already holds \(holder) in that Codex workspace, and keeps one person per workspace. Nothing changed."
        case ProviderAuthenticatorError.timedOut:
            "Sign-in timed out. Nothing changed."
        case ProviderAuthenticatorError.partialCode:
            "Claude got only part of the code. Nothing changed. Run the command again and copy all of it, including the # in the middle."
        case ProviderAuthenticatorError.credentialUnavailable:
            "Sign-in finished but Burn could not read the new login. Nothing changed."
        case ProviderAuthenticatorError.cliUnavailable:
            "The provider's command-line tool is not available."
        case CodexAccountServiceError.liveLoginNotInFile, ProviderAuthenticatorError.liveLoginNotInFile:
            "Codex on this Mac keeps its login in the Keychain, so Burn can't change the account it uses. Nothing live changed (a reauth still saved Burn's copy). To let Burn switch Codex, \(CodexLoginStore.fix)."
        case is ProviderAuthenticatorError:
            "Sign-in could not be completed."
        case CodexAccountServiceError.identityMismatch:
            "A Codex login belonged to a different account than Burn expected, so Burn stopped. Codex may now be signed in to another account: check `\(burn) status`."
        case CodexAccountServiceError.liveLoginNotSaved:
            "Codex is signed in with a login Burn never saved, so Burn did not replace it. Nothing changed. Check `\(burn) status` first: sign out with `codex logout` and switch again only once that account shows fresh there. If it isn't listed, add it with `\(burn) add codex`; if it isn't fresh, run `\(burn) reauth codex <email or ID>`."
        case CodexAccountServiceError.liveLoginChanged:
            "The Codex login changed while Burn was switching, so Burn left it in place. Codex did not switch. Check `\(burn) status` and try again."
        case CodexAccountServiceError.savedLoginKept:
            "Burn could not tell whether the Codex login in use is newer than its saved copy, so it kept the saved copy and changed nothing. Sign in to that account again."
        case CodexAccountServiceError.liveLoginBusy:
            "Codex was saving its login, so Burn did not replace it. Nothing changed. Try again in a moment."
        case CodexAccountServiceError.standbyLoginIsLive:
            "The Codex login in use is also saved as another account, so Burn did not switch. Check `\(burn) status` and try again after the next poll."
        case CodexAccountServiceError.otherLoginUnreadable(let accountID, damaged: true):
            "Another Codex account's saved login can't be read and may be this same one, so Burn did not switch. Sign in to that account again: `\(burn) reauth codex \(accountID)`."
        case CodexAccountServiceError.otherLoginUnreadable(let accountID, damaged: false):
            "Another Codex account's saved login can't be opened and may be this same one, so Burn did not switch. In Burn's accounts folder (`\(burn) paths`), look at the file `\(accountID).json`: a link is in its place, or you may not open it or its folder."
        case CodexAccountServiceError.liveLoginUnreadable:
            "Codex's login file (auth.json in your Codex folder) can't be read, so Burn did not switch. Open Codex once, or sign in again in Codex itself."
        case AccountError.codexHeld, CodexAccountServiceError.switchingDenied:
            "An agent run is using Codex, so Burn did not switch. Nothing changed. Try again when it ends."
        case AccountError.switchingDisabled:
            "Switching is off, so nothing changed. To turn it on, run `\(burn) allow switching`."
        case is DecodingError, ConfigurationStoreError.invalidDocument:
            "Burn's configuration is invalid."
        default:
            "Burn could not refresh. Check account authentication."
        }
    }
}
