// burn-control: the service, and every command that talks to it (ControlCommand.main), with no ops and the neutral
// words. The app also carries it under the name burn-claude (ClaudeHelper).
import BurnControl
import Foundation

exit(await ControlCommand.main(composition: .public))
