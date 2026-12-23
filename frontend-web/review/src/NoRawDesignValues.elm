module NoRawDesignValues exposing (details, rule, unknownVariableDetails)

{-| Rejects raw spacing, radius, font size and duration values, so layouts keep
to the family scales in co-design/design-spec.md §4, §5 and §7.

It checks elm-ui attributes, inline `Html.Attributes.style` values and
`src/main.css`. It also rejects `var(--ui-…)` names that nothing defines, since
a browser ignores the whole declaration without a warning. A component-specific
value belongs in a named constant beside its component, which this rule leaves
alone.

A partial application on the function side of a pipe is visited on its own, so
`pipedErrors` only checks the piped argument. In CSS values, 1px is the hairline
exemption, and `.ui-ringo` rules are drawing (design-spec.md §5 and §7).

-}

import Dict exposing (Dict)
import Elm.Syntax.Expression as Expression exposing (Expression)
import Elm.Syntax.Node as Node exposing (Node(..))
import Elm.Syntax.Range exposing (Location, Range)
import Regex exposing (Regex)
import Review.FilePattern as FilePattern
import Review.ModuleNameLookupTable as ModuleNameLookupTable exposing (ModuleNameLookupTable)
import Review.Rule as Rule exposing (Rule)
import Set exposing (Set)


type alias ProjectContext =
    { defined : Set String
    , uses : List VariableUse
    }


type alias VariableUse =
    { name : String
    , report : { message : String, details : List String } -> Rule.Error { useErrorForModule : () }
    }


type alias ModuleContext =
    { lookupTable : ModuleNameLookupTable
    , moduleKey : Rule.ModuleKey
    , moduleName : List String
    , defined : Set String
    , uses : List VariableUse
    }


rule : Rule
rule =
    Rule.newProjectRuleSchema "NoRawDesignValues" { defined = Set.empty, uses = [] }
        |> Rule.withModuleVisitor
            (Rule.withExpressionEnterVisitor
                (\node context ->
                    ( expressionErrors context node, collectVariables node context )
                )
            )
        |> Rule.withModuleContextUsingContextCreator
            { fromProjectToModule =
                Rule.initContextCreator
                    (\lookupTable moduleKey moduleName _ ->
                        { lookupTable = lookupTable
                        , moduleKey = moduleKey
                        , moduleName = moduleName
                        , defined = Set.empty
                        , uses = []
                        }
                    )
                    |> Rule.withModuleNameLookupTable
                    |> Rule.withModuleKey
                    |> Rule.withModuleName
            , fromModuleToProject =
                Rule.initContextCreator
                    (\context -> { defined = context.defined, uses = context.uses })
            , foldProjectContexts = mergeContexts
            }
        |> Rule.withExtraFilesProjectVisitor stylesheetVisitor
            [ FilePattern.include "src/main.css" ]
        |> Rule.withFinalProjectEvaluation unknownVariableErrors
        |> Rule.fromProjectRuleSchema


mergeContexts : ProjectContext -> ProjectContext -> ProjectContext
mergeContexts new previous =
    { defined = Set.union new.defined previous.defined
    , uses = new.uses ++ previous.uses
    }


details : List String
details =
    [ "Use Ui.DesignTokens for spacing and radii, Ui.Typography for font sizes, and the --ui-* custom properties in main.css."
    , "Give a genuinely component-specific value a named constant beside its component."
    ]


message : String -> String
message value =
    "Raw design value " ++ value


unknownVariableDetails : List String
unknownVariableDetails =
    [ "Nothing defines this custom property, so the browser drops the declaration."
    , "Use a name from :root in main.css or from Ui.Css, or add it there."
    ]


unknownVariableErrors : ProjectContext -> List (Rule.Error { useErrorForModule : () })
unknownVariableErrors context =
    context.uses
        |> List.filter (\use -> not (Set.member use.name context.defined))
        |> List.map
            (\use ->
                use.report
                    { message = "Unknown custom property " ++ use.name
                    , details = unknownVariableDetails
                    }
            )


collectVariables : Node Expression -> ModuleContext -> ModuleContext
collectVariables (Node range expression) context =
    case expression of
        Expression.Literal text ->
            { context
                | defined = Set.union (definedVariables text) context.defined
                , uses =
                    List.map
                        (\name ->
                            { name = name
                            , report = \error -> Rule.errorForModule context.moduleKey error range
                            }
                        )
                        (List.map Tuple.first (usedVariables text))
                        ++ context.uses
            }

        _ ->
            context


definedVariables : String -> Set String
definedVariables text =
    Regex.find variableDefinition text
        |> List.filterMap (.submatches >> List.head >> Maybe.andThen identity)
        |> Set.fromList


usedVariables : String -> List ( String, Int )
usedVariables text =
    Regex.find variableUse text
        |> List.filterMap
            (\{ match, index, submatches } ->
                case submatches of
                    [ Just name ] ->
                        Just ( name, index + String.length match - String.length name )

                    _ ->
                        Nothing
            )


variableDefinition : Regex
variableDefinition =
    regex "(--ui-[\\w-]+)\\s*:"


variableUse : Regex
variableUse =
    regex "var\\(\\s*(--ui-[\\w-]+)"


expressionErrors : ModuleContext -> Node Expression -> List (Rule.Error {})
expressionErrors context (Node _ expression) =
    case expression of
        Expression.Application (function :: arguments) ->
            callErrors context function arguments

        Expression.OperatorApplication "<|" _ left right ->
            pipedErrors context left right

        Expression.OperatorApplication "|>" _ left right ->
            pipedErrors context right left

        _ ->
            []


pipedErrors : ModuleContext -> Node Expression -> Node Expression -> List (Rule.Error {})
pipedErrors context function argument =
    case Node.value (unwrap function) of
        Expression.Application (called :: applied) ->
            case ( designFunction context called, applied ) of
                ( Just StyleProperty, property :: [] ) ->
                    styleErrors property argument

                ( Just StyleAttribute, name :: [] ) ->
                    styleAttributeErrors name argument

                ( Just Measure, _ ) ->
                    rawNumbers argument

                ( Just Skeleton, _ ) ->
                    skeletonErrors argument

                _ ->
                    []

        _ ->
            callErrors context function [ argument ]


callErrors : ModuleContext -> Node Expression -> List (Node Expression) -> List (Rule.Error {})
callErrors context function arguments =
    case ( designFunction context (unwrap function), arguments ) of
        ( Just Measure, _ ) ->
            List.concatMap rawNumbers arguments

        ( Just StyleProperty, [ property, value ] ) ->
            styleErrors property value

        ( Just StyleAttribute, [ name, value ] ) ->
            styleAttributeErrors name value

        ( Just Skeleton, _ ) ->
            List.concatMap skeletonErrors arguments

        _ ->
            []


type DesignFunction
    = Measure
    | StyleProperty
    | StyleAttribute
    | Skeleton


designFunction : ModuleContext -> Node Expression -> Maybe DesignFunction
designFunction context (Node range expression) =
    case expression of
        Expression.FunctionOrValue _ name ->
            ModuleNameLookupTable.moduleNameAt context.lookupTable range
                |> Maybe.map
                    (\origin ->
                        if List.isEmpty origin then
                            context.moduleName

                        else
                            origin
                    )
                |> Maybe.andThen
                    (\origin ->
                        if origin == [ "Ui", "Skeleton" ] then
                            Just Skeleton

                        else
                            Dict.get ( origin, name ) designFunctions
                    )

        _ ->
            Nothing


designFunctions : Dict ( List String, String ) DesignFunction
designFunctions =
    Dict.fromList
        [ ( ( [ "Element" ], "padding" ), Measure )
        , ( ( [ "Element" ], "paddingXY" ), Measure )
        , ( ( [ "Element" ], "paddingEach" ), Measure )
        , ( ( [ "Element" ], "spacing" ), Measure )
        , ( ( [ "Element" ], "spacingXY" ), Measure )
        , ( ( [ "Element" ], "moveUp" ), Measure )
        , ( ( [ "Element" ], "moveDown" ), Measure )
        , ( ( [ "Element" ], "moveLeft" ), Measure )
        , ( ( [ "Element" ], "moveRight" ), Measure )
        , ( ( [ "Element", "Border" ], "rounded" ), Measure )
        , ( ( [ "Element", "Border" ], "roundEach" ), Measure )
        , ( ( [ "Element", "Font" ], "size" ), Measure )
        , ( ( [ "Ui", "Typography" ], "numeral" ), Measure )
        , ( ( [ "Html", "Attributes" ], "style" ), StyleProperty )
        , ( ( [ "Html", "Attributes" ], "attribute" ), StyleAttribute )
        ]


skeletonErrors : Node Expression -> List (Rule.Error {})
skeletonErrors argument =
    case Node.value (unwrap argument) of
        Expression.RecordExpr setters ->
            setters
                |> List.map Node.value
                |> List.filter
                    (\( Node _ field, _ ) -> List.member field [ "size", "gap", "spacing" ])
                |> List.concatMap (Tuple.second >> rawNumbers)

        _ ->
            []


styleAttributeErrors : Node Expression -> Node Expression -> List (Rule.Error {})
styleAttributeErrors name value =
    if Node.value (unwrap name) == Expression.Literal "style" then
        styleAttributeParts value { inDesignValue = False, errors = [] }
            |> .errors
            |> List.reverse

    else
        []


type alias StyleScan =
    { inDesignValue : Bool
    , errors : List (Rule.Error {})
    }


styleAttributeParts : Node Expression -> StyleScan -> StyleScan
styleAttributeParts value scan =
    List.foldl styleAttributePart scan (concatenated value)


styleAttributeBranches : List (Node Expression) -> StyleScan -> StyleScan
styleAttributeBranches branches scan =
    List.foldl
        (\branch merged ->
            let
                result : StyleScan
                result =
                    styleAttributeParts branch { scan | errors = merged.errors }
            in
            { result | inDesignValue = merged.inDesignValue || result.inDesignValue }
        )
        { inDesignValue = False, errors = scan.errors }
        branches


styleAttributePart : Node Expression -> StyleScan -> StyleScan
styleAttributePart node scan =
    case Node.value node of
        Expression.Literal text ->
            String.split ";" text
                |> List.indexedMap Tuple.pair
                |> List.foldl (styleDeclaration node) scan

        Expression.IfBlock _ whenTrue whenFalse ->
            styleAttributeBranches [ whenTrue, whenFalse ] scan

        Expression.CaseExpression { cases } ->
            styleAttributeBranches (List.map Tuple.second cases) scan

        Expression.LetExpression block ->
            styleAttributeParts block.expression scan

        _ ->
            if scan.inDesignValue then
                { scan | errors = List.reverse (rawNumbers node ++ rawStrings node) ++ scan.errors }

            else
                scan


styleDeclaration : Node Expression -> ( Int, String ) -> StyleScan -> StyleScan
styleDeclaration node ( index, declaration ) scan =
    let
        ( inDesignValue, value ) =
            case String.split ":" declaration of
                property :: rest ->
                    if index == 0 && scan.inDesignValue then
                        ( True, declaration )

                    else
                        ( isDesignProperty (String.trim property), String.join ":" rest )

                [] ->
                    ( False, "" )
    in
    { inDesignValue = inDesignValue
    , errors =
        if inDesignValue && Regex.contains rawCssValue value then
            Rule.error { message = message value, details = details } (Node.range node) :: scan.errors

        else
            scan.errors
    }


concatenated : Node Expression -> List (Node Expression)
concatenated node =
    case Node.value node of
        Expression.OperatorApplication "++" _ left right ->
            concatenated left ++ concatenated right

        Expression.ParenthesizedExpression child ->
            concatenated child

        _ ->
            [ node ]


styleErrors : Node Expression -> Node Expression -> List (Rule.Error {})
styleErrors property value =
    case Node.value (unwrap property) of
        Expression.Literal name ->
            if isDesignProperty name then
                rawNumbers value ++ rawStrings value

            else
                []

        _ ->
            []


rawNumbers : Node Expression -> List (Rule.Error {})
rawNumbers node =
    let
        literal : String -> Bool -> List (Rule.Error {})
        literal text isZero =
            if isZero then
                []

            else
                [ Rule.error { message = message text, details = details } (Node.range node) ]
    in
    case Node.value node of
        Expression.Integer value ->
            literal (String.fromInt value) (value == 0)

        Expression.Hex value ->
            literal (String.fromInt value) (value == 0)

        Expression.Floatable value ->
            literal (String.fromFloat value) (value == 0)

        _ ->
            List.concatMap rawNumbers (valueChildren node)


rawStrings : Node Expression -> List (Rule.Error {})
rawStrings node =
    case Node.value node of
        Expression.Literal text ->
            if Regex.contains rawCssValue text then
                [ Rule.error { message = message text, details = details } (Node.range node) ]

            else
                []

        _ ->
            List.concatMap rawStrings (valueChildren node)


valueChildren : Node Expression -> List (Node Expression)
valueChildren (Node _ expression) =
    case expression of
        Expression.ParenthesizedExpression child ->
            [ child ]

        Expression.Negation child ->
            [ child ]

        Expression.OperatorApplication _ _ left right ->
            [ left, right ]

        Expression.Application children ->
            children

        Expression.IfBlock _ whenTrue whenFalse ->
            [ whenTrue, whenFalse ]

        Expression.CaseExpression { cases } ->
            List.map Tuple.second cases

        Expression.LetExpression block ->
            [ block.expression ]

        Expression.RecordExpr setters ->
            List.map (Node.value >> Tuple.second) setters

        _ ->
            []


unwrap : Node Expression -> Node Expression
unwrap node =
    case Node.value node of
        Expression.ParenthesizedExpression child ->
            unwrap child

        _ ->
            node


isDesignProperty : String -> Bool
isDesignProperty name =
    List.member name [ "font", "font-size", "gap", "row-gap", "column-gap" ]
        || List.any (\prefix -> String.startsWith prefix name)
            [ "padding", "margin", "transition", "animation" ]
        || (String.startsWith "border" name && String.endsWith "radius" name)


rawCssValue : Regex
rawCssValue =
    regex "(?<![\\w.-])-?(?!1px\\b)(?=[\\d.]*[1-9])[\\d.]+(?:px|rem|em|pt|ms|s)\\b"


stylesheetVisitor :
    Dict String { fileKey : Rule.ExtraFileKey, content : String }
    -> ProjectContext
    -> ( List (Rule.Error { useErrorForModule : () }), ProjectContext )
stylesheetVisitor files context =
    Dict.values files
        |> List.foldl
            (\{ fileKey, content } ( errors, previous ) ->
                let
                    source : String
                    source =
                        Regex.replace cssComment (.match >> String.map blank) content
                in
                ( List.map
                    (\{ value, range } ->
                        Rule.errorForExtraFile fileKey
                            { message = message value, details = details }
                            range
                    )
                    (rawDeclarations source)
                    ++ errors
                , mergeContexts
                    { defined = definedVariables source
                    , uses =
                        List.map
                            (\( name, start ) ->
                                { name = name
                                , report =
                                    \error ->
                                        Rule.errorForExtraFile fileKey
                                            error
                                            (rangeAt source start name)
                                }
                            )
                            (usedVariables source)
                    }
                    previous
                )
            )
            ( [], context )


rangeAt : String -> Int -> String -> Range
rangeAt source start text =
    { start = location source start
    , end = location source (start + String.length text)
    }


rawDeclarations : String -> List { value : String, range : Range }
rawDeclarations source =
    Regex.find cssChunk source
        |> List.foldl (collectChunk source) { selectors = [], found = [] }
        |> .found
        |> List.reverse


type alias Scan =
    { selectors : List String
    , found : List { value : String, range : Range }
    }


collectChunk : String -> Regex.Match -> Scan -> Scan
collectChunk source chunk scan =
    let
        body : String
        body =
            String.dropRight 1 chunk.match
    in
    if String.endsWith "{" chunk.match then
        { scan | selectors = body :: scan.selectors }

    else
        let
            found : List { value : String, range : Range }
            found =
                if List.any isMascotRule scan.selectors then
                    scan.found

                else
                    declarationValues source chunk.index body ++ scan.found
        in
        { selectors =
            if String.endsWith "}" chunk.match then
                List.drop 1 scan.selectors

            else
                scan.selectors
        , found = found
        }


isMascotRule : String -> Bool
isMascotRule selector =
    String.split "," selector
        |> List.all (String.contains ".ui-ringo")


declarationValues : String -> Int -> String -> List { value : String, range : Range }
declarationValues source offset declaration =
    case String.indexes ":" declaration of
        colon :: _ ->
            if isDesignProperty (String.trim (String.left colon declaration)) then
                String.dropLeft colon declaration
                    |> Regex.find rawCssValue
                    |> List.map
                        (\{ match, index } ->
                            { value = match
                            , range = rangeAt source (offset + colon + index) match
                            }
                        )
                    |> List.reverse

            else
                []

        [] ->
            []


location : String -> Int -> Location
location source offset =
    let
        lines : List String
        lines =
            String.lines (String.left offset source)
    in
    { row = List.length lines
    , column =
        List.reverse lines
            |> List.head
            |> Maybe.withDefault ""
            |> String.length
            |> (+) 1
    }


blank : Char -> Char
blank char =
    if char == '\n' then
        char

    else
        ' '


cssComment : Regex
cssComment =
    regex "/\\*[\\s\\S]*?\\*/"


cssChunk : Regex
cssChunk =
    regex "[^{};]*[{};]"


regex : String -> Regex
regex pattern =
    Regex.fromString pattern |> Maybe.withDefault Regex.never
