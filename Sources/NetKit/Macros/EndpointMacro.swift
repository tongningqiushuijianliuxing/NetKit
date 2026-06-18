import Foundation

/// Synthesizes `Endpoint` conformance for the attached type.
///
/// Usage:
///
///     @Endpoint(.get, "/users/{id}")
///     struct GetUser {
///         let id: String
///         typealias Response = User
///     }
///
/// Generates an extension with `method` and `path`, rewriting `{placeholder}` tokens into
/// Swift string interpolations against your stored properties (compile error if the property
/// doesn't exist). You can still declare a custom `body`, `query`, `cachePolicy`, etc. inside
/// the type — the macro only synthesizes what you didn't write yourself.
@attached(extension, conformances: Endpoint,
          names: named(method), named(path), named(query), named(headers), named(body),
                 named(authRequirement))
public macro Endpoint(_ method: HTTPMethod, _ path: String) =
    #externalMacro(module: "NetKitMacros", type: "EndpointMacro")

/// Same as `@Endpoint(_:_:)` with an explicit auth requirement (e.g. `.none` for public APIs).
@attached(extension, conformances: Endpoint,
          names: named(method), named(path), named(query), named(headers), named(body),
                 named(authRequirement))
public macro Endpoint(_ method: HTTPMethod, _ path: String, auth: AuthRequirement) =
    #externalMacro(module: "NetKitMacros", type: "EndpointMacro")

/// Marks a property as participating in URL path interpolation.
/// Optional `name` lets the placeholder in the path string differ from the Swift identifier.
@attached(peer)
public macro Path(_ name: String? = nil) =
    #externalMacro(module: "NetKitMacros", type: "PathMarkerMacro")

/// Marks a property as a URL query parameter. Optional values are skipped when nil;
/// arrays are expanded into multiple `URLQueryItem`s (`?tags=a&tags=b`).
///
///     @Query var page: Int?
///     @Query("per_page") var perPage: Int = 20
///     @Query var tags: [String]
@attached(peer)
public macro Query(_ name: String? = nil) =
    #externalMacro(module: "NetKitMacros", type: "QueryMarkerMacro")

/// Marks the single property whose value should be JSON-encoded as the request body.
/// The property type must be `Encodable`. Only one `@Body` property per endpoint is allowed.
@attached(peer)
public macro Body() =
    #externalMacro(module: "NetKitMacros", type: "BodyMarkerMacro")

/// Marks a property as a request header. Optional values are skipped when nil; the value is
/// stringified through `String(describing:)`, so `CustomStringConvertible` types Just Work.
///
///     @Header("X-Account-ID") var accountID: String
///     @Header var traceID: String?
@attached(peer)
public macro Header(_ name: String? = nil) =
    #externalMacro(module: "NetKitMacros", type: "HeaderMarkerMacro")
