//
//  FunctionDeclSyntax+Extensions.swift
//  MockableMacro
//
//  Created by Kolos Foltanyi on 2024. 03. 23..
//

import SwiftSyntax

extension FunctionDeclSyntax {
    var isVoid: Bool {
        signature.returnClause == nil
    }

    var isThrowing: Bool {
        #if canImport(SwiftSyntax600)
        signature.effectSpecifiers?.throwsClause?.throwsSpecifier.tokenKind == .keyword(.throws)
        #else
        signature.effectSpecifiers?.throwsSpecifier?.tokenKind == .keyword(.throws)
        #endif
    }

    var closureType: FunctionTypeSyntax {
        let params = signature.parameterClause.parameters
            .map { $0.resolvedType(for: .parameter) }

        #if canImport(SwiftSyntax600)
        let effectSpecifiers = TypeEffectSpecifiersSyntax(
            throwsClause: isThrowing ? .init(throwsSpecifier: .keyword(.throws)) : nil
        )
        #else
        let effectSpecifiers = TypeEffectSpecifiersSyntax(
            throwsSpecifier: isThrowing ? .keyword(.throws) : nil
        )
        #endif
        return FunctionTypeSyntax(
            parameters: TupleTypeElementListSyntax {
                for param in params {
                    TupleTypeElementSyntax(type: param)
                }
            },
            effectSpecifiers: effectSpecifiers,
            returnClause: signature.returnClause ?? .init(type: IdentifierTypeSyntax(name: NS.Void))
        )
    }

    func containsGenericType(in functionParameter: FunctionParameterSyntax) -> Bool {
        let genericParameters = genericParameterClause?.parameters ?? []
        guard !genericParameters.isEmpty else { return false }
        let generics = genericParameters.map(\.name.trimmedDescription)
        return nil != TokenFinder.find(in: functionParameter.type) {
            guard case .identifier(let name) = $0.tokenKind else { return false }
            return generics.contains(name)
        }
    }
}

// MARK: - Opaque Parameter Resolution

extension FunctionDeclSyntax {
    /// Transforms `some Protocol` parameters into explicit generic type parameters.
    ///
    /// For example, `func foo(value: some Equatable)` becomes
    /// `func foo<_SomeParam0: Equatable>(value: _SomeParam0)`.
    var resolvingOpaqueParameters: FunctionDeclSyntax {
        var counter = 0
        var syntheticParams = [GenericParameterSyntax]()

        // Resolve opaque types in each parameter's type
        let newParameters = signature.parameterClause.parameters.map { param -> FunctionParameterSyntax in
            let resolvedType = OpaqueTypeResolver.resolveOpaqueTypes(
                in: param.type,
                counter: &counter,
                params: &syntheticParams
            )
            guard resolvedType.description != param.type.description else { return param }
            return param.with(\.type, resolvedType)
        }

        guard !syntheticParams.isEmpty else { return self }

        // Build the new parameter list
        var parameterList = FunctionParameterListSyntax(newParameters)

        // Fix trailing commas: ensure all but last have a comma, last has none
        let lastIndex = parameterList.index(before: parameterList.endIndex)
        parameterList = FunctionParameterListSyntax(parameterList.enumerated().map { index, param in
            let idx = parameterList.index(parameterList.startIndex, offsetBy: index)
            if idx == lastIndex {
                return param.with(\.trailingComma, nil)
            } else {
                return param.with(\.trailingComma, param.trailingComma ?? .commaToken(trailingTrivia: .space))
            }
        })

        let newParameterClause = signature.parameterClause.with(\.parameters, parameterList)
        let newSignature = signature.with(\.parameterClause, newParameterClause)

        // Merge synthetic generic parameters with existing ones
        var existingParams = genericParameterClause?.parameters.map { $0 } ?? []

        for (i, syntheticParam) in syntheticParams.enumerated() {
            // Ensure all params except the last have trailing comma
            if !existingParams.isEmpty || i < syntheticParams.count - 1 {
                let needsComma = i < syntheticParams.count - 1 || false
                if needsComma {
                    existingParams.append(
                        syntheticParam.with(\.trailingComma, .commaToken(trailingTrivia: .space))
                    )
                } else {
                    existingParams.append(syntheticParam)
                }
            } else {
                existingParams.append(syntheticParam)
            }
        }

        // Fix: ensure existing params (except last overall) have trailing commas
        let allParams: [GenericParameterSyntax] = existingParams.enumerated().map { idx, param in
            if idx < existingParams.count - 1 {
                return param.with(\.trailingComma, .commaToken(trailingTrivia: .space))
            } else {
                return param.with(\.trailingComma, nil)
            }
        }

        let genericParamList = GenericParameterListSyntax(allParams)
        let newGenericClause: GenericParameterClauseSyntax
        if let existing = genericParameterClause {
            newGenericClause = existing.with(\.parameters, genericParamList)
        } else {
            newGenericClause = GenericParameterClauseSyntax(
                leftAngle: .leftAngleToken(),
                parameters: genericParamList,
                rightAngle: .rightAngleToken()
            )
        }

        return self
            .with(\.signature, newSignature)
            .with(\.genericParameterClause, newGenericClause)
    }
}

// MARK: - OpaqueTypeResolver

/// Recursively resolves `some Protocol` occurrences in type syntax,
/// replacing them with synthetic generic type parameter names.
enum OpaqueTypeResolver {
    /// Resolve opaque types in a `TypeSyntax`, returning the transformed type.
    static func resolveOpaqueTypes(
        in type: TypeSyntax,
        counter: inout Int,
        params: inout [GenericParameterSyntax]
    ) -> TypeSyntax {
        // `some Protocol` → synthetic generic param
        if let someOrAny = type.as(SomeOrAnyTypeSyntax.self),
           someOrAny.someOrAnySpecifier.tokenKind == .keyword(.some) {
            let paramName = "_SomeParam\(counter)"
            counter += 1
            let genericParam = GenericParameterSyntax(
                name: .identifier(paramName),
                colon: .colonToken(leadingTrivia: [], trailingTrivia: .space),
                inheritedType: someOrAny.constraint
            )
            params.append(genericParam)
            return TypeSyntax(IdentifierTypeSyntax(name: .identifier(paramName)))
        }

        // `Foo<Bar, some P>` → recurse into generic arguments
        if let identifierType = type.as(IdentifierTypeSyntax.self),
           let argumentClause = identifierType.genericArgumentClause {
            let newArguments = resolveGenericArguments(
                argumentClause.arguments,
                counter: &counter,
                params: &params
            )
            if newArguments.description != argumentClause.arguments.description {
                let newClause = argumentClause.with(\.arguments, newArguments)
                return TypeSyntax(identifierType.with(\.genericArgumentClause, newClause))
            }
            return type
        }

        // `Module.Foo<some P>` → member type syntax
        if let memberType = type.as(MemberTypeSyntax.self) {
            var modified = memberType
            // Recurse into base type
            let newBase = resolveOpaqueTypes(in: memberType.baseType, counter: &counter, params: &params)
            if newBase.description != memberType.baseType.description {
                modified = modified.with(\.baseType, newBase)
            }
            // Recurse into generic arguments if present
            if let argumentClause = memberType.genericArgumentClause {
                let newArguments = resolveGenericArguments(
                    argumentClause.arguments,
                    counter: &counter,
                    params: &params
                )
                if newArguments.description != argumentClause.arguments.description {
                    let newClause = argumentClause.with(\.arguments, newArguments)
                    modified = modified.with(\.genericArgumentClause, newClause)
                }
            }
            return TypeSyntax(modified)
        }

        // `[some P]` → ArrayTypeSyntax
        if let arrayType = type.as(ArrayTypeSyntax.self) {
            let newElement = resolveOpaqueTypes(in: arrayType.element, counter: &counter, params: &params)
            if newElement.description != arrayType.element.description {
                return TypeSyntax(arrayType.with(\.element, newElement))
            }
            return type
        }

        // `[Key: some P]` → DictionaryTypeSyntax
        if let dictType = type.as(DictionaryTypeSyntax.self) {
            let newKey = resolveOpaqueTypes(in: dictType.key, counter: &counter, params: &params)
            let newValue = resolveOpaqueTypes(in: dictType.value, counter: &counter, params: &params)
            if newKey.description != dictType.key.description || newValue.description != dictType.value.description {
                return TypeSyntax(dictType.with(\.key, newKey).with(\.value, newValue))
            }
            return type
        }

        // `(some P, Int)` → TupleTypeSyntax
        if let tupleType = type.as(TupleTypeSyntax.self) {
            let newElements = TupleTypeElementListSyntax(tupleType.elements.map { element in
                let newType = resolveOpaqueTypes(in: element.type, counter: &counter, params: &params)
                if newType.description != element.type.description {
                    return element.with(\.type, newType)
                }
                return element
            })
            if newElements.description != tupleType.elements.description {
                return TypeSyntax(tupleType.with(\.elements, newElements))
            }
            return type
        }

        // `(some P)?` → OptionalTypeSyntax
        if let optionalType = type.as(OptionalTypeSyntax.self) {
            let newWrapped = resolveOpaqueTypes(in: optionalType.wrappedType, counter: &counter, params: &params)
            if newWrapped.description != optionalType.wrappedType.description {
                return TypeSyntax(optionalType.with(\.wrappedType, newWrapped))
            }
            return type
        }

        // `(some P)!` → ImplicitlyUnwrappedOptionalTypeSyntax
        if let iuoType = type.as(ImplicitlyUnwrappedOptionalTypeSyntax.self) {
            let newWrapped = resolveOpaqueTypes(in: iuoType.wrappedType, counter: &counter, params: &params)
            if newWrapped.description != iuoType.wrappedType.description {
                return TypeSyntax(iuoType.with(\.wrappedType, newWrapped))
            }
            return type
        }

        // `inout some P` → AttributedTypeSyntax (handles inout, __shared, etc.)
        if let attrType = type.as(AttributedTypeSyntax.self) {
            let newBase = resolveOpaqueTypes(in: attrType.baseType, counter: &counter, params: &params)
            if newBase.description != attrType.baseType.description {
                return TypeSyntax(attrType.with(\.baseType, newBase))
            }
            return type
        }

        // `any SomeProtocol<some P>` — recurse into the constraint's generic arguments
        if let someOrAnyType = type.as(SomeOrAnyTypeSyntax.self),
           someOrAnyType.someOrAnySpecifier.tokenKind == .keyword(.any) {
            let newConstraint = resolveOpaqueTypes(in: someOrAnyType.constraint, counter: &counter, params: &params)
            if newConstraint.description != someOrAnyType.constraint.description {
                return TypeSyntax(someOrAnyType.with(\.constraint, newConstraint))
            }
            return type
        }

        // `P & Q` → CompositionTypeSyntax
        if let compositionType = type.as(CompositionTypeSyntax.self) {
            let newElements = CompositionTypeElementListSyntax(compositionType.elements.map { element in
                let newType = resolveOpaqueTypes(in: element.type, counter: &counter, params: &params)
                if newType.description != element.type.description {
                    return element.with(\.type, newType)
                }
                return element
            })
            if newElements.description != compositionType.elements.description {
                return TypeSyntax(compositionType.with(\.elements, newElements))
            }
            return type
        }

        return type
    }

    /// Resolve opaque types within generic argument lists (e.g., `Array<some P>`).
    static func resolveGenericArguments(
        _ arguments: GenericArgumentListSyntax,
        counter: inout Int,
        params: inout [GenericParameterSyntax]
    ) -> GenericArgumentListSyntax {
        GenericArgumentListSyntax(arguments.map { arg in
            #if canImport(SwiftSyntax601)
            switch arg.argument {
            case .type(let typeSyntax):
                let newType = resolveOpaqueTypes(in: typeSyntax, counter: &counter, params: &params)
                if newType.description != typeSyntax.description {
                    return arg.with(\.argument, .type(newType))
                }
                return arg
            default:
                return arg
            }
            #else
            let newType = resolveOpaqueTypes(in: arg.argument, counter: &counter, params: &params)
            if newType.description != arg.argument.description {
                return arg.with(\.argument, newType)
            }
            return arg
            #endif
        })
    }
}

#if canImport(SwiftSyntax600)
extension FunctionDeclSyntax {
    var errorType: TypeSyntax? {
        signature.effectSpecifiers?.throwsClause?.type
    }
}
#endif
