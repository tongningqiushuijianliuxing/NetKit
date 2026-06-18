import SwiftSyntax
import SwiftSyntaxMacros
import SwiftDiagnostics

/// Implementation for `@Endpoint(.get, "/users/{id}")` plus the `@Path` / `@Query` / `@Body`
/// property markers.
///
/// Generates an `extension MyType: Endpoint { ... }` that contains:
///   * `method` and `path` (with `{id}` placeholders rewritten to Swift interpolations).
///   * `query` — auto-collected from `@Query` properties (optionals are skipped when nil,
///     arrays are expanded into multiple `URLQueryItem`s).
///   * `body` — auto-derived from the single `@Body` property by JSON-encoding it.
///
/// User-declared `method`/`path`/`query`/`body` win — the macro only synthesizes what's missing.
public enum EndpointMacro {}

// MARK: - Property model

private struct ResolvedProperty {
    enum Role {
        case path(name: String)
        case query(name: String)
        case header(name: String)
        case body
        case other
    }
    let identifier: String
    let typeText: String
    let isOptional: Bool
    let isArray: Bool
    let role: Role
}

private struct ParsedEndpointArgs {
    let methodLiteral: String
    let pathValue: String
    /// Source text for the user-supplied `auth:` argument (e.g. ".none"). Nil when not supplied.
    let authLiteral: String?
}

// MARK: - ExtensionMacro

extension EndpointMacro: ExtensionMacro {
    public static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        guard let parsed = try Self.parseArguments(node, in: context) else {
            return []
        }

        let properties = Self.resolveProperties(in: declaration)
        let pathPlaceholderNames = Set(properties.compactMap { p -> String? in
            if case .path(let n) = p.role { return n }
            return nil
        })
        let storedNames = Set(properties.map { $0.identifier })
        let userDefinedMembers = Self.userDefinedMemberNames(in: declaration)

        let interpolatedPath = try Self.rewritePath(
            parsed.pathValue,
            knownProperties: storedNames,
            pathMarkedNames: pathPlaceholderNames,
            attribute: node,
            context: context
        )

        let queryProps = properties.filter {
            if case .query = $0.role { return true } else { return false }
        }
        let headerProps = properties.filter {
            if case .header = $0.role { return true } else { return false }
        }
        let bodyProps = properties.filter {
            if case .body = $0.role { return true } else { return false }
        }

        if bodyProps.count > 1 {
            context.diagnose(.init(node: Syntax(node), message: NetKitMacroDiagnostic.multipleBodyProperties))
        }

        var members: [DeclSyntax] = []
        if !userDefinedMembers.contains("method") {
            members.append("public var method: HTTPMethod { \(raw: parsed.methodLiteral) }")
        }
        if !userDefinedMembers.contains("path") {
            members.append("public var path: String { \"\(raw: interpolatedPath)\" }")
        }
        if !queryProps.isEmpty && !userDefinedMembers.contains("query") {
            members.append(Self.synthesizeQuery(from: queryProps))
        }
        if !headerProps.isEmpty && !userDefinedMembers.contains("headers") {
            members.append(Self.synthesizeHeaders(from: headerProps))
        }
        if let body = bodyProps.first, !userDefinedMembers.contains("body") {
            members.append(Self.synthesizeBody(from: body))
        }
        if let auth = parsed.authLiteral, !userDefinedMembers.contains("authRequirement") {
            members.append("public var authRequirement: AuthRequirement { \(raw: auth) }")
        }

        let inheritance = protocols.isEmpty
            ? InheritanceClauseSyntax(inheritedTypes: [
                InheritedTypeSyntax(type: TypeSyntax("Endpoint"))
            ])
            : InheritanceClauseSyntax(inheritedTypes: InheritedTypeListSyntax(
                protocols.map { InheritedTypeSyntax(type: $0) }
            ))

        let ext = try ExtensionDeclSyntax(
            "extension \(type.trimmed)"
        ) {
            for member in members { member }
        }
        var withInheritance = ext
        withInheritance.inheritanceClause = inheritance
        return [withInheritance]
    }
}

// MARK: - Synthesis

private extension EndpointMacro {
    static func synthesizeQuery(from properties: [ResolvedProperty]) -> DeclSyntax {
        var lines: [String] = []
        lines.append("var __netkit_items: [URLQueryItem] = []")
        for prop in properties {
            guard case .query(let key) = prop.role else { continue }
            if prop.isOptional {
                lines.append("""
                if let __value = self.\(prop.identifier) {
                    __netkit_items.append(contentsOf: _NetKitMacroSupport.queryItems(name: "\(key)", value: __value))
                }
                """)
            } else {
                lines.append("__netkit_items.append(contentsOf: _NetKitMacroSupport.queryItems(name: \"\(key)\", value: self.\(prop.identifier)))")
            }
        }
        lines.append("return __netkit_items")
        let body = lines.joined(separator: "\n")
        return """
        public var query: [URLQueryItem] {
            \(raw: body)
        }
        """
    }

    static func synthesizeHeaders(from properties: [ResolvedProperty]) -> DeclSyntax {
        var lines: [String] = []
        lines.append("var __netkit_h: [String: String] = [:]")
        for prop in properties {
            guard case .header(let key) = prop.role else { continue }
            if prop.isOptional {
                lines.append("""
                if let __value = self.\(prop.identifier) {
                    __netkit_h["\(key)"] = String(describing: __value)
                }
                """)
            } else {
                lines.append("__netkit_h[\"\(key)\"] = String(describing: self.\(prop.identifier))")
            }
        }
        lines.append("return __netkit_h")
        let body = lines.joined(separator: "\n")
        return """
        public var headers: [String: String] {
            \(raw: body)
        }
        """
    }

    static func synthesizeBody(from property: ResolvedProperty) -> DeclSyntax {
        """
        public var body: RequestBody {
            _NetKitMacroSupport.jsonBody(
                from: self.\(raw: property.identifier),
                label: "\\(Self.self).\(raw: property.identifier)"
            )
        }
        """
    }
}

// MARK: - Parsing helpers

private extension EndpointMacro {
    static func parseArguments(
        _ node: AttributeSyntax,
        in context: some MacroExpansionContext
    ) throws -> ParsedEndpointArgs? {
        guard let arguments = node.arguments?.as(LabeledExprListSyntax.self), arguments.count >= 2 else {
            context.diagnose(.init(node: Syntax(node), message: NetKitMacroDiagnostic.missingArguments))
            return nil
        }
        let methodExpr = arguments[arguments.startIndex].expression
        let pathExpr = arguments[arguments.index(after: arguments.startIndex)].expression

        let methodLiteral = methodExpr.trimmedDescription
        guard methodLiteral.hasPrefix(".") else {
            context.diagnose(.init(node: Syntax(methodExpr), message: NetKitMacroDiagnostic.invalidMethod))
            return nil
        }

        guard let stringLiteral = pathExpr.as(StringLiteralExprSyntax.self),
              stringLiteral.segments.count == 1,
              case let .stringSegment(segment) = stringLiteral.segments.first! else {
            context.diagnose(.init(node: Syntax(pathExpr), message: NetKitMacroDiagnostic.invalidPath))
            return nil
        }

        var authLiteral: String?
        var idx = arguments.index(arguments.startIndex, offsetBy: 2)
        while idx < arguments.endIndex {
            let arg = arguments[idx]
            if let label = arg.label?.text {
                switch label {
                case "auth":
                    authLiteral = arg.expression.trimmedDescription
                default:
                    context.diagnose(.init(node: Syntax(arg), message: NetKitMacroDiagnostic.unknownArgument(name: label)))
                }
            }
            idx = arguments.index(after: idx)
        }

        return ParsedEndpointArgs(
            methodLiteral: methodLiteral,
            pathValue: segment.content.text,
            authLiteral: authLiteral
        )
    }

    static func resolveProperties(in declaration: some DeclGroupSyntax) -> [ResolvedProperty] {
        var result: [ResolvedProperty] = []
        for member in declaration.memberBlock.members {
            guard let variable = member.decl.as(VariableDeclSyntax.self) else { continue }
            for binding in variable.bindings {
                guard binding.accessorBlock == nil,
                      let identifier = binding.pattern.as(IdentifierPatternSyntax.self) else { continue }
                let name = identifier.identifier.text
                let typeAnnotation = binding.typeAnnotation?.type
                let typeText = typeAnnotation?.trimmedDescription ?? ""
                let isOptional = (typeAnnotation?.is(OptionalTypeSyntax.self) ?? false)
                    || typeText.hasSuffix("?")
                    || typeText.hasPrefix("Optional<")
                let isArray = (typeAnnotation?.is(ArrayTypeSyntax.self) ?? false)
                    || typeText.hasPrefix("[")
                let role = roleFromAttributes(variable.attributes, propertyName: name)
                result.append(.init(
                    identifier: name,
                    typeText: typeText,
                    isOptional: isOptional,
                    isArray: isArray,
                    role: role
                ))
            }
        }
        return result
    }

    static func roleFromAttributes(
        _ attributes: AttributeListSyntax,
        propertyName: String
    ) -> ResolvedProperty.Role {
        for attribute in attributes {
            guard let attr = attribute.as(AttributeSyntax.self) else { continue }
            let attrName = attr.attributeName.trimmedDescription
            switch attrName {
            case "Path":
                let custom = firstStringArgument(in: attr.arguments)
                return .path(name: custom ?? propertyName)
            case "Query":
                let custom = firstStringArgument(in: attr.arguments)
                return .query(name: custom ?? propertyName)
            case "Body":
                return .body
            case "Header":
                let custom = firstStringArgument(in: attr.arguments)
                return .header(name: custom ?? propertyName)
            default:
                continue
            }
        }
        return .other
    }

    static func firstStringArgument(in arguments: AttributeSyntax.Arguments?) -> String? {
        guard let args = arguments?.as(LabeledExprListSyntax.self),
              let first = args.first else { return nil }
        guard let literal = first.expression.as(StringLiteralExprSyntax.self),
              literal.segments.count == 1,
              case let .stringSegment(segment) = literal.segments.first! else { return nil }
        return segment.content.text
    }

    static func userDefinedMemberNames(in declaration: some DeclGroupSyntax) -> Set<String> {
        var names: Set<String> = []
        for member in declaration.memberBlock.members {
            if let variable = member.decl.as(VariableDeclSyntax.self) {
                for binding in variable.bindings {
                    if let id = binding.pattern.as(IdentifierPatternSyntax.self) {
                        names.insert(id.identifier.text)
                    }
                }
            } else if let function = member.decl.as(FunctionDeclSyntax.self) {
                names.insert(function.name.text)
            }
        }
        return names
    }

    /// Rewrites `/users/{id}/posts/{postId}` into `/users/\(id)/posts/\(postId)`.
    /// Placeholders must correspond to a stored property; if `@Path("custom")` was used the
    /// alias name should match a `{custom}` token.
    static func rewritePath(
        _ path: String,
        knownProperties: Set<String>,
        pathMarkedNames: Set<String>,
        attribute: AttributeSyntax,
        context: some MacroExpansionContext
    ) throws -> String {
        var output = ""
        var index = path.startIndex
        while index < path.endIndex {
            let char = path[index]
            if char == "{" {
                guard let endIndex = path[index...].firstIndex(of: "}") else {
                    context.diagnose(.init(node: Syntax(attribute), message: NetKitMacroDiagnostic.unterminatedPlaceholder))
                    output.append(String(path[index...]))
                    break
                }
                let nameStart = path.index(after: index)
                let token = String(path[nameStart..<endIndex])
                // If `@Path("alias")` was used, the placeholder may match the alias rather than
                // the actual identifier. The synthesized property reference must still use the
                // real Swift identifier — so resolve back.
                let identifier: String
                if knownProperties.contains(token) {
                    identifier = token
                } else if pathMarkedNames.contains(token) {
                    // Reverse-lookup not necessary right now because we only support
                    // identifier-based replacement; the placeholder text must equal the property
                    // name. Aliased paths can be added later if needed.
                    identifier = token
                } else {
                    context.diagnose(.init(node: Syntax(attribute), message: NetKitMacroDiagnostic.unknownPlaceholder(name: token)))
                    identifier = token
                }
                output.append("\\(\(identifier))")
                index = path.index(after: endIndex)
            } else {
                output.append(char)
                index = path.index(after: index)
            }
        }
        return output
    }
}

// MARK: - Diagnostics

enum NetKitMacroDiagnostic: DiagnosticMessage {
    case missingArguments
    case invalidMethod
    case invalidPath
    case unterminatedPlaceholder
    case unknownPlaceholder(name: String)
    case multipleBodyProperties
    case unknownArgument(name: String)

    var message: String {
        switch self {
        case .missingArguments:
            return "@Endpoint requires two arguments: a method (.get/.post/...) and a path string"
        case .invalidMethod:
            return "The first @Endpoint argument must be a method literal like .get / .post"
        case .invalidPath:
            return "The path must be a plain string literal (no interpolation in the macro argument)"
        case .unterminatedPlaceholder:
            return "Unterminated `{` in @Endpoint path"
        case .unknownPlaceholder(let name):
            return "@Endpoint path references `{\(name)}` but no stored property named `\(name)` was found"
        case .multipleBodyProperties:
            return "Only one @Body property is allowed per @Endpoint type"
        case .unknownArgument(let name):
            return "@Endpoint does not recognize argument `\(name):`. Supported: auth:"
        }
    }

    var diagnosticID: MessageID {
        MessageID(domain: "NetKitMacros", id: String(describing: self))
    }

    var severity: DiagnosticSeverity { .error }
}
