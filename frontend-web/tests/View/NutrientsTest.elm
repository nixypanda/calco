module View.NutrientsTest exposing (tests)

{-| Rendered laws for `View.Nutrients.nutritionCard` display precision
(exact cell/legend text at 2dp) and fuzz laws for the generic fallback in
`View.Nutrients.nutrientLabel`. The curated code-to-label table is data, so
it is not asserted here.
-}

import Element
import Expect
import Fuzz exposing (Fuzzer)
import Html.Attributes as Attr
import Test exposing (Test, describe, fuzz, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import Translations.Util as Util exposing (Language(..))
import Ui.Env exposing (Env, Viewport(..))
import Ui.Theme as Theme
import View.Nutrients as Nutrients


tests : Test
tests =
    describe "View.Nutrients"
        [ test "nutrition card displays amounts at 2dp and macro legend trimmed to 2dp" <|
            \_ ->
                let
                    html : Query.Single ()
                    html =
                        Nutrients.nutritionCard env
                            [ { code = "PROTEIN_G", amount = "10.123456", unit = "g" }
                            , { code = "CARBS_G", amount = "2.567", unit = "g" }
                            , { code = "FAT_G", amount = "0.000001", unit = "g" }
                            , { code = "FIBER_G", amount = "0.000001", unit = "g" }
                            , { code = "ENERGY_KCAL", amount = "19.36765", unit = "kcal" }
                            ]
                            |> Element.layout []
                            |> Query.fromHtml
                in
                Expect.all
                    [ \_ -> html |> Query.has [ Selector.exactText "10.12" ]
                    , \_ -> html |> Query.has [ Selector.exactText "2.57" ]
                    , \_ -> html |> Query.has [ Selector.exactText "0.00" ]
                    , \_ -> html |> Query.has [ Selector.exactText "19.37" ]
                    , \_ -> html |> Query.has [ Selector.exactText "Protein 10.12g" ]
                    , \_ -> html |> Query.has [ Selector.exactText "Carbs 2.57g" ]
                    , \_ -> html |> Query.has [ Selector.exactText "Fat 0g" ]
                    , \_ -> html |> Query.hasNot [ Selector.exactText "10.123" ]
                    , \_ -> html |> Query.hasNot [ Selector.exactText "10.1" ]
                    , \_ -> html |> Query.hasNot [ Selector.exactText "2.567" ]
                    , \_ -> html |> Query.hasNot [ Selector.exactText "2.5" ]
                    , \_ -> html |> Query.hasNot [ Selector.exactText "19.368" ]
                    , \_ -> html |> Query.hasNot [ Selector.exactText "0.000" ]
                    , \_ -> html |> Query.hasNot [ Selector.exactText "0.000001" ]
                    ]
                    ()
        , test "the compact macro dot keeps its dominant-macro and fallback labels" <|
            \_ ->
                Expect.all
                    [ \_ ->
                        Nutrients.macroDotSmall env
                            [ { code = "PROTEIN_G", amount = "10", unit = "g" } ]
                            |> Element.layout []
                            |> Query.fromHtml
                            |> Query.has
                                [ Selector.attribute
                                    (Attr.attribute "aria-label" "Protein-rich")
                                ]
                    , \_ ->
                        Nutrients.macroDotSmall env []
                            |> Element.layout []
                            |> Query.fromHtml
                            |> Query.has
                                [ Selector.attribute
                                    (Attr.attribute "aria-label" "Nutrition")
                                ]
                    ]
                    ()
        , describe "nutrientLabel generic fallback"
            [ fuzz unitCode "a recognized unit suffix becomes a canonical parenthesized unit" <|
                \generated ->
                    Nutrients.nutrientLabel Util.EN_US generated.code
                        |> Expect.equal generated.label
            , fuzz plainCode "a code without a recognized unit becomes title-cased words" <|
                \generated ->
                    Nutrients.nutrientLabel Util.EN_US generated.code
                        |> Expect.equal generated.label
            ]
        ]


type alias GeneratedCode =
    { code : String
    , label : String
    }


{-| Words that can never start a curated nutrient code, so every generated code
reaches the generic fallback. None of them is a unit token either.
-}
safeWords : List String
safeWords =
    [ "alpha"
    , "Beta"
    , "GAMMA"
    , "mystery"
    , "custom"
    , "riboflavin"
    , "lycopene"
    , "boron"
    , "selenium"
    , "copper"
    , "manganese"
    , "chromium"
    , "iodine"
    , "niacin"
    , "biotin"
    , "choline"
    ]


nameTokens : Fuzzer (List String)
nameTokens =
    Fuzz.map2 (::) (Fuzz.oneOfValues safeWords) (Fuzz.list (Fuzz.oneOfValues safeWords))


{-| Case-insensitive spellings of the recognized unit suffixes.
-}
unitToken : Fuzzer ( String, String )
unitToken =
    Fuzz.oneOfValues
        [ ( "G", "g" )
        , ( "g", "g" )
        , ( "MG", "mg" )
        , ( "mg", "mg" )
        , ( "Mg", "mg" )
        , ( "UG", "ug" )
        , ( "ug", "ug" )
        , ( "Ug", "ug" )
        , ( "KCAL", "kcal" )
        , ( "kcal", "kcal" )
        , ( "Kcal", "kcal" )
        , ( "kCal", "kcal" )
        ]


unitCode : Fuzzer GeneratedCode
unitCode =
    Fuzz.map2
        (\tokens ( rawUnit, canonicalUnit ) ->
            let
                rendered : String
                rendered =
                    if List.isEmpty tokens then
                        rawUnit

                    else
                        String.join " " (List.map titleCase tokens)
            in
            { code = String.join "_" (tokens ++ [ rawUnit ])
            , label = rendered ++ " (" ++ canonicalUnit ++ ")"
            }
        )
        (Fuzz.list (Fuzz.oneOfValues safeWords))
        unitToken


plainCode : Fuzzer GeneratedCode
plainCode =
    Fuzz.map
        (\tokens ->
            { code = String.join "_" tokens
            , label = String.join " " (List.map titleCase tokens)
            }
        )
        nameTokens


env : Env
env =
    { theme = Theme.light
    , device = { class = Element.Desktop, orientation = Element.Landscape }
    , viewport = RegularViewport
    , language = EN_US
    }


titleCase : String -> String
titleCase word =
    case String.uncons word of
        Just ( head, rest ) ->
            String.fromChar (Char.toUpper head) ++ String.toLower rest

        Nothing ->
            word
