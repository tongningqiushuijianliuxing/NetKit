import SwiftCompilerPlugin
import SwiftSyntaxMacros

@main
struct NetKitMacrosPlugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = [
        EndpointMacro.self,
        PathMarkerMacro.self,
        QueryMarkerMacro.self,
        BodyMarkerMacro.self,
        HeaderMarkerMacro.self,
    ]
}
