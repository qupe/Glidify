//
//  GlidifyMain.swift
//  Glidify
//
//  Routes `Glidify --cli ...` directly to the headless CLI before SwiftUI initializes
//  NSApplication, so agent checks and config updates exit in milliseconds with zero GUI flash.
//

import Darwin
import Foundation
import SwiftUI

@main
enum GlidifyMain {
    static func main() {
        if GlidifyCLI.shouldRun {
            Darwin.exit(GlidifyCLI.run())
        }
        GlidifyApp.main()
    }
}
