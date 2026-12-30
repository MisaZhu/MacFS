import Foundation
import SwiftUI
import MacFSCore

if let cli = HeadlessCLI.parse(Array(CommandLine.arguments.dropFirst())) {
    exit(cli.run())
}

MacFSApp.main()
