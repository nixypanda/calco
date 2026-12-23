module NoRawDesignValuesTest exposing (all)

import Dict
import NoRawDesignValues exposing (rule)
import Review.Project as Project
import Review.Test
import Test exposing (Test, describe, test)


all : Test
all =
    describe "NoRawDesignValues"
        [ describe "rejects raw values" (List.map rejects rejected)
        , describe "accepts tokens, zero and component dimensions" (List.map accepts accepted)
        , test "reports raw stylesheet values with their position" <|
            \_ ->
                runOnCss
                    (".ui-card {\n  padding: 0 14px;\n  gap: 0;\n}\n"
                        ++ "@media (min-width: 600px) {\n  .ui-row { transition: color 0.2s ease }\n}\n"
                    )
                    |> Review.Test.expectErrorsForExtraFile "src/main.css"
                        [ rawValue "14px", rawValue "0.2s" ]
        , test "accepts stylesheet tokens, hairlines, comments and Ringo's loops" <|
            \_ ->
                runOnCss
                    (":root {\n  --ui-space-12: 12px;\n  --ui-motion-color: 160ms;\n}\n"
                        ++ "/* padding: 14px; */\n"
                        ++ ".ui-a { padding: 0 var(--ui-space-12); margin: -1px; height: 22px; }\n"
                        ++ ".ui-ringo-star,\n.ui-ringo-z { animation: twinkle 1.8s infinite; }\n"
                    )
                    |> Review.Test.expectNoErrors
        , test "rejects a raw value in a style attribute string" <|
            \_ ->
                Review.Test.run rule
                    (source "Html.Attributes.attribute \"style\" \"color:red;padding:14px\"")
                    |> Review.Test.expectErrors
                        [ Review.Test.error
                            { message = "Raw design value 14px"
                            , details = NoRawDesignValues.details
                            , under = "\"color:red;padding:14px\""
                            }
                        ]
        , test "rejects a raw value in one branch of a style attribute" <|
            \_ ->
                Review.Test.run rule
                    (source "Html.Attributes.attribute \"style\" (if width then \"gap: 37px\" else \"\")")
                    |> Review.Test.expectErrors
                        [ Review.Test.error
                            { message = "Raw design value  37px"
                            , details = NoRawDesignValues.details
                            , under = "\"gap: 37px\""
                            }
                        ]
        , test "rejects raw line sizes inside Ui.Skeleton itself" <|
            \_ ->
                """module Ui.Skeleton exposing (stat)
elLine config = config
stat = elLine { size = 14 }
"""
                    |> Review.Test.run rule
                    |> Review.Test.expectErrors [ rawValue "14" ]
        , test "rejects unknown custom properties in the stylesheet" <|
            \_ ->
                runOnCss
                    ":root { --ui-space-4: 4px; }\n.ui-a { gap: var(--ui-space-4); padding: var(--ui-space-5); }"
                    |> Review.Test.expectErrorsForExtraFile "src/main.css"
                        [ unknownVariable "--ui-space-5" "--ui-space-5" ]
        , test "rejects unknown custom properties in Elm strings" <|
            \_ ->
                Review.Test.run rule
                    (source "Html.Attributes.style \"color\" \"var(--ui-nope)\"")
                    |> Review.Test.expectErrors [ unknownVariable "--ui-nope" "\"var(--ui-nope)\"" ]
        , test "a property defined in an Elm string is known to the stylesheet" <|
            \_ ->
                Review.Test.runWithProjectData
                    (Project.addExtraFiles
                        (Dict.singleton "src/main.css" ".ui-a { color: var( --ui-ink ); }")
                        Project.new
                    )
                    rule
                    (source "Html.Attributes.attribute \"style\" (\"--ui-ink: \" ++ width)")
                    |> Review.Test.expectNoErrors
        , test "a selector list that is only partly Ringo is still checked" <|
            \_ ->
                runOnCss ".ui-ringo, .ui-card { animation: spin 9s infinite; }"
                    |> Review.Test.expectErrorsForExtraFile "src/main.css" [ rawValue "9s" ]
        ]


rejected : List ( String, List String )
rejected =
    [ ( "Element.spacing 6", [ "6" ] )
    , ( "Element.padding 18", [ "18" ] )
    , ( "Element.paddingXY 10 space8", [ "10" ] )
    , ( "Element.paddingEach { top = 0, right = 3, bottom = 0, left = space8 }", [ "3" ] )
    , ( "Element.spacing (if width > 600 then 24 else space8)", [ "24" ] )
    , ( "Element.spacing <| 7", [ "7" ] )
    , ( "14 |> Element.padding", [ "14" ] )
    , ( "Element.paddingXY space8 <| 9", [ "9" ] )
    , ( "Border.rounded 5", [ "5" ] )
    , ( "Font.size 11", [ "11" ] )
    , ( "Html.Attributes.style \"font-size\" \"13px\"", [ "\"13px\"" ] )
    , ( "Html.Attributes.style \"padding\" (String.fromInt 14 ++ \"px\")", [ "14" ] )
    , ( "Html.Attributes.style \"transition\" <| \"color 200ms\"", [ "\"color 200ms\"" ] )
    , ( "Element.moveUp 4", [ "4" ] )
    , ( "Element.moveDown 4", [ "4" ] )
    , ( "Element.moveLeft 4", [ "4" ] )
    , ( "Element.moveRight 4", [ "4" ] )
    , ( "Html.Attributes.attribute \"style\" (\"padding:\" ++ String.fromInt 14 ++ \"px\")", [ "14" ] )
    , ( "Html.Attributes.attribute \"style\" <| \"color:red;gap:\" ++ String.fromInt 6", [ "6" ] )
    , ( "Html.Attributes.attribute \"style\" (\"gap:\" ++ (if width then \"6px\" else \"0\"))", [ "\"6px\"" ] )
    , ( "Html.Attributes.attribute \"style\" ((if width then \"gap:\" else \"color:\") ++ String.fromInt 6)", [ "6" ] )
    , ( "Html.Attributes.attribute \"style\" (case width of\n        True -> \"color:red\"\n        False -> \"padding:\" ++ String.fromInt 9)", [ "9" ] )
    , ( "Skeleton.elLine theme { size = 20, width = width }", [ "20" ] )
    , ( "Skeleton.field theme { labelWidth = width, gap = 7 }", [ "7" ] )
    , ( "Skeleton.paragraphLine theme { size = space8, spacing = 5 }", [ "5" ] )
    , ( "Skeleton.elLine theme <| { size = 20, width = width }", [ "20" ] )
    ]


accepted : List String
accepted =
    [ "Element.spacing space8"
    , "Element.padding 0"
    , "Element.paddingXY space8 0"
    , "Element.spacing (if width > 600 then space8 else 0)"
    , "Element.px 44"
    , "Border.width 2"
    , "Html.Attributes.style \"width\" \"44px\""
    , "Html.Attributes.style \"border-radius\" \"50%\""
    , "Html.Attributes.style \"border-radius\" (String.fromInt space8 ++ \"px\")"
    , "Html.Attributes.attribute \"style\" (if width then \"gap:0\" else \"width:37px\")"
    , "Element.moveDown (toFloat space8)"
    , "Html.Attributes.attribute \"style\" \"position:relative;z-index:30;padding:0\""
    , "Html.Attributes.attribute \"style\" (\"padding:\" ++ String.fromInt space8 ++ \"px;width:\" ++ String.fromInt 40)"
    , "Html.Attributes.attribute \"data-gap\" \"padding:14px\""
    , "Skeleton.elLine theme { size = bodySize, width = width }"
    , "Skeleton.barCustom theme { width = width, height = 96 }"
    ]


rejects : ( String, List String ) -> Test
rejects ( expression, raw ) =
    test expression <|
        \_ ->
            Review.Test.run rule (source expression)
                |> Review.Test.expectErrors (List.map rawValue raw)


accepts : String -> Test
accepts expression =
    test expression <|
        \_ ->
            Review.Test.run rule (source expression)
                |> Review.Test.expectNoErrors


source : String -> String
source expression =
    String.join "\n"
        [ "module Page exposing (attribute)"
        , "import Element"
        , "import Element.Border as Border"
        , "import Element.Font as Font"
        , "import Html.Attributes"
        , "import Ui.Skeleton as Skeleton"
        , "attribute width space8 ="
        , "    " ++ expression
        ]


runOnCss : String -> Review.Test.ReviewResult
runOnCss css =
    Review.Test.runWithProjectData
        (Project.addExtraFiles (Dict.singleton "src/main.css" css) Project.new)
        rule
        (source "Element.padding 0")


rawValue : String -> Review.Test.ExpectedError
rawValue under =
    Review.Test.error
        { message = "Raw design value " ++ String.replace "\"" "" under
        , details = NoRawDesignValues.details
        , under = under
        }


unknownVariable : String -> String -> Review.Test.ExpectedError
unknownVariable name under =
    Review.Test.error
        { message = "Unknown custom property " ++ name
        , details = NoRawDesignValues.unknownVariableDetails
        , under = under
        }
