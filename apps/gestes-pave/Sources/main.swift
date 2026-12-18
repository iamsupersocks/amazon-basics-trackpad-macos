import Foundation

if CommandLine.arguments.dropFirst().contains("--selftest") {
    exit(SelfTest.run())
}

#if canImport(AppKit)
MainActor.assumeIsolated {
    runGestesPaveApp()
}
#else
FileHandle.standardError.write(Data("Gestes Pavé nécessite macOS (AppKit) ; seul --selftest est disponible ici.\n".utf8))
exit(1)
#endif
