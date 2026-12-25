module View.Nutrients exposing
    ( NutritionInput
    , NutritionState(..)
    , compositionCard
    , compositionSkeletonCard
    , defaultNutritionInput
    , legendDot
    , macroBar
    , macroDot
    , macroDotSmall
    , macroPercents
    , mapNutritionInput
    , nutrientLabel
    , nutritionCard
    , nutritionInput
    , otherNutrientsCard
    , preview
    , skeletonCard
    , unavailableCard
    )

import Api.Client as Client
import Data.Nutrition as Nutrition exposing (NutrientAmount, defaultCode)
import Element exposing (Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Html.Attributes
import I18n
import Lib.Number as Number
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography


type alias NutritionInput =
    { amount : String, unit : String, unitOpen : Bool }


type NutritionState
    = NutritionLoading NutritionInput
    | NutritionLoaded NutritionInput (List NutrientAmount)
    | NutritionFailed NutritionInput Client.ApiError
    | NutritionUnavailable NutritionInput


defaultNutritionInput : NutritionInput
defaultNutritionInput =
    { amount = "100", unit = defaultCode, unitOpen = False }


{-| Render a friendly name for a nutrient code. Known backend codes
(`ENERGY_KCAL`, `SATURATED_FAT_G`, etc.) are mapped explicitly. Unknown
codes are parsed generically: `RIBOFLAVIN_MG` becomes `"Riboflavin (mg)"`.

Codes that have no recognized unit suffix (e.g. a bare `MYSTERY`) fall
back to the raw code.

-}
nutrientLabel : Language -> String -> String
nutrientLabel language code =
    case code of
        "ENERGY_KCAL" ->
            I18n.t language TidNutrientEnergy

        "PROTEIN_G" ->
            I18n.t language TidNutrientProtein

        "CARBS_G" ->
            I18n.t language TidNutrientCarbohydrates

        "FAT_G" ->
            I18n.t language TidNutrientFat

        "SATURATED_FAT_G" ->
            I18n.t language TidNutrientSaturatedFat

        "MONOUNSATURATED_FAT_G" ->
            I18n.t language TidNutrientMonounsaturatedFat

        "POLYUNSATURATED_FAT_G" ->
            I18n.t language TidNutrientPolyunsaturatedFat

        "TRANS_FAT_G" ->
            I18n.t language TidNutrientTransFat

        "FIBER_G" ->
            I18n.t language TidNutrientFiber

        "SUGAR_G" ->
            I18n.t language TidNutrientSugar

        "ADDED_SUGAR_G" ->
            I18n.t language TidNutrientAddedSugars

        "STARCH_G" ->
            I18n.t language TidNutrientStarch

        "SODIUM_MG" ->
            I18n.t language TidNutrientSodium

        "CHOLESTEROL_MG" ->
            I18n.t language TidNutrientCholesterol

        "POTASSIUM_MG" ->
            I18n.t language TidNutrientPotassium

        "CALCIUM_MG" ->
            I18n.t language TidNutrientCalcium

        "IRON_MG" ->
            I18n.t language TidNutrientIron

        "MAGNESIUM_MG" ->
            I18n.t language TidNutrientMagnesium

        "ZINC_MG" ->
            I18n.t language TidNutrientZinc

        "PHOSPHORUS_MG" ->
            I18n.t language TidNutrientPhosphorus

        "VITAMIN_A_UG" ->
            I18n.t language TidNutrientVitaminA

        "VITAMIN_C_MG" ->
            I18n.t language TidNutrientVitaminC

        "VITAMIN_D_UG" ->
            I18n.t language TidNutrientVitaminD

        "VITAMIN_E_MG" ->
            I18n.t language TidNutrientVitaminE

        "VITAMIN_B6_MG" ->
            I18n.t language TidNutrientVitaminB6

        "VITAMIN_B12_UG" ->
            I18n.t language TidNutrientVitaminB12

        "FOLATE_UG" ->
            I18n.t language TidNutrientFolate

        _ ->
            genericNutrientLabel code


macroDot : Env -> List NutrientAmount -> Element msg
macroDot env nutrients =
    let
        dominant : Maybe Nutrition.Macro
        dominant =
            Nutrition.dominantMacro nutrients
    in
    Surface.accentDotLabeled
        { color =
            dominant
                |> Maybe.map (macroColor env.theme)
                |> Maybe.withDefault env.theme.accent
        , label =
            dominant
                |> Maybe.map (macroLabel env.language)
                |> Maybe.withDefault (I18n.t env.language TidNutrientNutrition)
        }


{-| The compact 8px dot used inside meal and log rows. It keeps the same
accessible label as `macroDot`.
-}
macroDotSmall : Env -> List NutrientAmount -> Element msg
macroDotSmall env nutrients =
    let
        dominant : Maybe Nutrition.Macro
        dominant =
            Nutrition.dominantMacro nutrients

        label : String
        label =
            dominant
                |> Maybe.map (macroLabel env.language)
                |> Maybe.withDefault (I18n.t env.language TidNutrientNutrition)
    in
    Element.el
        [ Element.width (Element.px 8)
        , Element.height (Element.px 8)
        , Background.color
            (dominant
                |> Maybe.map (macroColor env.theme)
                |> Maybe.withDefault env.theme.muted
            )
        , Border.rounded DesignTokens.radiusPill
        , Element.htmlAttribute (Html.Attributes.attribute "role" "img")
        , Element.htmlAttribute (Html.Attributes.attribute "title" label)
        , Element.htmlAttribute (Html.Attributes.attribute "aria-label" label)
        ]
        Element.none


macroLabel : Language -> Nutrition.Macro -> String
macroLabel language macro =
    case macro of
        Nutrition.Protein ->
            I18n.t language TidNutrientProteinRich

        Nutrition.Carbs ->
            I18n.t language TidNutrientCarbRich

        Nutrition.Fat ->
            I18n.t language TidNutrientFatRich


{-| Parses arbitrary backend nutrient codes into readable labels.

Examples:

  - `RIBOFLAVIN_MG` → `"Riboflavin (mg)"`
  - `BETA_CAROTENE_UG` → `"Beta Carotene (ug)"`
  - `LYCOPENE_G` → `"Lycopene (g)"`
  - `MYSTERY` → `"MYSTERY"` (no recognized unit)

A recognized unit is the suffix token if it matches one of `G`, `MG`,
`UG`, or `KCAL` (case-insensitive). Codes that render only blank tokens
(e.g. `_` or `__`) fall back to the raw code so a label is always shown.

-}
genericNutrientLabel : String -> String
genericNutrientLabel code =
    let
        rendered : String
        rendered =
            renderGenericNutrientLabel code
    in
    if String.trim rendered == "" then
        code

    else
        rendered


renderGenericNutrientLabel : String -> String
renderGenericNutrientLabel code =
    let
        tokens : List String
        tokens =
            String.split "_" code

        lastToken : Maybe String
        lastToken =
            tokens |> List.reverse |> List.head

        unit : Maybe String
        unit =
            lastToken
                |> Maybe.andThen
                    (\t ->
                        case String.toUpper t of
                            "G" ->
                                Just "g"

                            "MG" ->
                                Just "mg"

                            "UG" ->
                                Just "ug"

                            "KCAL" ->
                                Just "kcal"

                            _ ->
                                Nothing
                    )

        nameTokens : List String
        nameTokens =
            case unit of
                Just _ ->
                    tokens |> List.reverse |> List.drop 1 |> List.reverse

                Nothing ->
                    tokens
    in
    case ( unit, nameTokens ) of
        ( Nothing, [] ) ->
            code

        ( Just u, [] ) ->
            code ++ " (" ++ u ++ ")"

        ( Just u, words ) ->
            words
                |> List.map titleCase
                |> String.join " "
                |> (\rendered -> rendered ++ " (" ++ u ++ ")")

        ( Nothing, words ) ->
            words |> List.map titleCase |> String.join " "


titleCase : String -> String
titleCase word =
    case String.uncons word of
        Just ( head, rest ) ->
            String.fromChar (Char.toUpper head) ++ String.toLower rest

        Nothing ->
            word


{-| The shared nutrition-card loading body. It mirrors `nutritionCard`: a card-title
header line, the responsive macro breakdown, a hairline, and the nutrient
table. It is an in-place sub-skeleton, not a page-level status region.
-}
skeletonCard : Env -> Element msg
skeletonCard env =
    Element.el
        [ Element.width Element.fill
        , UiCommon.testId "nutrition-card"
        , UiCommon.skeletonRegion
        ]
        (Surface.section env.theme
            { header =
                Just
                    (Skeleton.elLine env.theme
                        { size = Typography.sizeCardTitle
                        , width = Element.px 160
                        }
                    )
            , body =
                [ compositionSkeleton env
                , Surface.hairline env.theme
                , skeletonNutrientTable env.theme
                ]
            , footer = Nothing
            }
        )


compositionSkeletonCard : Env -> Element msg
compositionSkeletonCard env =
    Element.el
        [ Element.width Element.fill
        , UiCommon.testId "nutrition-card"
        , UiCommon.skeletonRegion
        ]
        (Surface.section env.theme
            { header = Nothing, body = [ compositionSkeleton env ], footer = Nothing }
        )


{-| Mirrors `composition`.
-}
compositionSkeleton : Env -> Element msg
compositionSkeleton env =
    let
        line : Int -> Int -> Element msg
        line size width =
            Skeleton.elLine env.theme { size = size, width = Element.px width }
    in
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
        [ line Typography.sizeSecondaryNumeral 110
        , Skeleton.barCustom env.theme { width = Element.fill, height = 24 }
        , Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            (List.repeat 3
                (Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
                    [ line (Skeleton.lineBox Typography.sizeCaption) 76
                    , line Typography.sizeBody 48
                    ]
                )
            )
        ]


skeletonNutrientTable : Theme -> Element msg
skeletonNutrientTable theme =
    Element.column [ Element.width Element.fill ]
        (skeletonTableHeader theme :: List.repeat 6 (skeletonTableRow theme))


skeletonTableHeader : Theme -> Element msg
skeletonTableHeader theme =
    Element.row
        [ Element.width Element.fill
        , Element.paddingXY 0 DesignTokens.space8
        , Element.spacing DesignTokens.space8
        ]
        [ Skeleton.elLine theme { size = Typography.sizeBody, width = Element.px 120 }
        , Skeleton.elLine theme { size = Typography.sizeBody, width = Element.px 48 }
        , Skeleton.elLine theme { size = Typography.sizeBody, width = Element.px 28 }
        ]


skeletonTableRow : Theme -> Element msg
skeletonTableRow theme =
    Element.row
        [ Element.width Element.fill
        , Element.paddingXY 0 DesignTokens.space8
        , Element.spacing DesignTokens.space8
        ]
        [ Skeleton.elLine theme { size = Typography.sizeBody, width = Element.fill }
        , Skeleton.elLine theme { size = Typography.sizeBody, width = Element.px 56 }
        , Skeleton.elLine theme { size = Typography.sizeBody, width = Element.px 32 }
        ]


preview : Env -> NutritionState -> Element msg
preview env state =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
        [ case state of
            NutritionLoading _ ->
                skeletonCard env

            NutritionLoaded _ nutrients ->
                nutritionCard env nutrients

            NutritionFailed _ error ->
                Feedback.errorBanner env.theme (Client.displayError env.language error)

            NutritionUnavailable _ ->
                Feedback.errorBanner env.theme (I18n.t env.language TidNutrientUnavailable)
        ]


nutritionInput : NutritionState -> NutritionInput
nutritionInput state =
    case state of
        NutritionLoading input ->
            input

        NutritionLoaded input _ ->
            input

        NutritionFailed input _ ->
            input

        NutritionUnavailable input ->
            input


mapNutritionInput : (NutritionInput -> NutritionInput) -> NutritionState -> NutritionState
mapNutritionInput transform state =
    let
        input : NutritionInput
        input =
            transform (nutritionInput state)
    in
    case state of
        NutritionLoading _ ->
            NutritionLoading input

        NutritionLoaded _ nutrients ->
            NutritionLoaded input nutrients

        NutritionFailed _ error ->
            NutritionFailed input error

        NutritionUnavailable _ ->
            NutritionUnavailable input


{-| What a portion is made of: its calories, how the macros split them, and the
grams of each macro. Every screen that shows a food uses this same block.
-}
composition : Env -> List NutrientAmount -> Element msg
composition env nutrients =
    let
        -- Nothing is known without a valid amount, which is not the same as zero.
        known : a -> Maybe a
        known value =
            if List.isEmpty nutrients then
                Nothing

            else
                Just value

        portions : MacroPortions
        portions =
            macroPortions nutrients
    in
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
        [ Element.row [ Element.spacing DesignTokens.space4 ]
            [ Typography.secondaryNumeral env.theme
                (known (Nutrition.caloriesFrom nutrients)
                    |> Maybe.map (Number.toFixedTrimmed 0)
                    |> Maybe.withDefault "–"
                )
            , Element.el [ Typography.body, Font.color env.theme.muted, Element.alignBottom ]
                (Element.text "kcal")
            ]
        , macroBar env.theme portions
        , Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            [ macroColumn env
                { color = env.theme.protein
                , name = TidNutrientProtein
                , amounts = known ( portions.proteinPct, portions.protein )
                }
            , macroColumn env
                { color = env.theme.carbs
                , name = TidNutrientCarbs
                , amounts = known ( portions.carbsPct, portions.carbs )
                }
            , macroColumn env
                { color = env.theme.fat
                , name = TidNutrientFat
                , amounts = known ( portions.fatPct, portions.fat )
                }
            ]
        ]


macroColumn :
    Env
    -> { color : Element.Color, name : TranslationId, amounts : Maybe ( Int, Float ) }
    -> Element msg
macroColumn env macro =
    let
        ( share, grams ) =
            case macro.amounts of
                Just ( pct, value ) ->
                    ( " " ++ String.fromInt pct ++ "%", Number.toFixedTrimmed 1 value ++ " g" )

                Nothing ->
                    ( "", "–" )
    in
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space4
        , Element.alignTop
        , UiCommon.minWidthZero
        ]
        [ Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
            [ legendDot macro.color
            , Typography.mutedCaptionParagraph env.theme
                (I18n.t env.language macro.name ++ share)
            ]
        , Element.el (Font.semiBold :: Typography.numeral Typography.sizeBody)
            (Element.text grams)
        ]


type alias MacroPortions =
    { protein : Float, carbs : Float, fat : Float, proteinPct : Int, carbsPct : Int, fatPct : Int }


macroPortions : List NutrientAmount -> MacroPortions
macroPortions nutrients =
    let
        totals : Nutrition.MacroTotals
        totals =
            Nutrition.macroTotals [ { nutrients = nutrients } ]

        percents : MacroPercents
        percents =
            macroPercents totals
    in
    { protein = totals.protein
    , carbs = totals.carbs
    , fat = totals.fat
    , proteinPct = percents.proteinPct
    , carbsPct = percents.carbsPct
    , fatPct = percents.fatPct
    }


type alias MacroPercents =
    { proteinPct : Int, carbsPct : Int, fatPct : Int }


{-| Whole shares of the macro calories. They add up to 100, or are all 0 when
there are no macros.
-}
macroPercents : { macros | protein : Float, carbs : Float, fat : Float } -> MacroPercents
macroPercents grams =
    let
        kcal : { protein : Float, carbs : Float, fat : Float }
        kcal =
            { protein = max 0 grams.protein * 4
            , carbs = max 0 grams.carbs * 4
            , fat = max 0 grams.fat * 9
            }

        total : Float
        total =
            kcal.protein + kcal.carbs + kcal.fat
    in
    if total > 0 then
        let
            protein : Int
            protein =
                round (kcal.protein / total * 100)

            carbs : Int
            carbs =
                min (100 - protein) (round (kcal.carbs / total * 100))
        in
        { proteinPct = protein, carbsPct = carbs, fatPct = 100 - protein - carbs }

    else
        { proteinPct = 0, carbsPct = 0, fatPct = 0 }


macroBar :
    Theme
    -> { portions | proteinPct : Int, carbsPct : Int, fatPct : Int }
    -> Element msg
macroBar theme portions =
    Element.row
        [ Element.width Element.fill
        , Element.height (Element.px 24)
        , Background.color theme.divider
        , Border.rounded DesignTokens.radiusPill
        , Element.clip
        ]
        [ barSegment theme.protein portions.proteinPct
        , barSegment theme.carbs portions.carbsPct
        , barSegment theme.fat portions.fatPct
        ]


barSegment : Element.Color -> Int -> Element msg
barSegment color pct =
    Element.el
        [ Element.width (Element.fillPortion pct)
        , Element.height Element.fill
        , Background.color color
        ]
        Element.none


legendDot : Element.Color -> Element msg
legendDot color =
    Element.el
        [ Element.width (Element.px 10)
        , Element.height (Element.px 10)
        , Background.color color
        , Border.rounded DesignTokens.radiusPill
        ]
        Element.none


{-| The bare nutrient table (no card wrapper), used by `nutritionCard`
to compose macro breakdown + table inside a single shared card.
-}
nutrientsTableInner : Env -> List NutrientAmount -> Element msg
nutrientsTableInner env nutrients =
    Element.table [ Element.width Element.fill ]
        { data = nutrients
        , columns =
            [ { header =
                    Element.el [ Element.paddingXY 0 DesignTokens.space8 ]
                        (Typography.tableHeader env.theme
                            (I18n.t env.language TidNutrientTableNutrient)
                        )
              , width = Element.fill
              , view =
                    \n ->
                        Element.el [ Typography.body, Element.paddingXY 0 DesignTokens.space8 ]
                            (Element.text (nutrientLabel env.language n.code))
              }
            , { header =
                    Element.el
                        [ Font.alignRight
                        , Element.paddingEach
                            { top = DesignTokens.space8
                            , bottom = DesignTokens.space8
                            , left = 0
                            , right = DesignTokens.space8
                            }
                        ]
                        (Typography.tableHeader env.theme
                            (I18n.t env.language TidNutrientTableAmount)
                        )
              , width = Element.shrink
              , view =
                    \n ->
                        Element.el
                            [ Font.alignRight
                            , Element.paddingEach
                                { top = DesignTokens.space8
                                , bottom = DesignTokens.space8
                                , left = 0
                                , right = DesignTokens.space8
                                }
                            ]
                            (Typography.decimalNumber (formatAmount n.amount))
              }
            , { header =
                    Element.el
                        [ Element.paddingEach
                            { top = DesignTokens.space8
                            , bottom = DesignTokens.space8
                            , left = 0
                            , right = 0
                            }
                        ]
                        (Typography.tableHeader
                            env.theme
                            (I18n.t env.language TidNutrientTableUnit)
                        )
              , width = Element.shrink
              , view =
                    \n ->
                        Element.el [ Typography.body, Element.paddingXY 0 DesignTokens.space8 ]
                            (Element.text n.unit)
              }
            ]
        }


{-| Combined "Nutrition" card: macro breakdown across the top, a hairline,
then the full nutrients table below — all inside a single card. Replaces
the prior pattern of two stacked cards.
-}
nutritionCard : Env -> List NutrientAmount -> Element msg
nutritionCard env nutrients =
    Element.el [ Element.width Element.fill, UiCommon.testId "nutrition-card" ]
        (Surface.section env.theme
            { header =
                Just
                    (Typography.subsectionTitle env.theme
                        (I18n.t env.language TidNutrientNutrition)
                    )
            , body =
                [ composition env nutrients
                , Surface.hairline env.theme
                , nutrientsTableInner env nutrients
                ]
            , footer = Nothing
            }
        )


{-| The composition on its own, for forms that keep it next to the amount.
-}
compositionCard : Env -> List NutrientAmount -> Element msg
compositionCard env nutrients =
    Element.el [ Element.width Element.fill, UiCommon.testId "nutrition-card" ]
        (Surface.section env.theme
            { header = Nothing, body = [ composition env nutrients ], footer = Nothing }
        )


{-| Everything `compositionCard` leaves out, or nothing when that is all.
-}
otherNutrientsCard : Env -> List NutrientAmount -> Element msg
otherNutrientsCard env nutrients =
    let
        others : List NutrientAmount
        others =
            List.filter
                (\nutrient ->
                    not
                        (List.member nutrient.code
                            [ "ENERGY_KCAL", "PROTEIN_G", "CARBS_G", "FAT_G" ]
                        )
                )
                nutrients
    in
    if List.isEmpty others then
        Element.none

    else
        Surface.section env.theme
            { header =
                Just
                    (Typography.subsectionTitle env.theme (I18n.t env.language TidNutrientOther))
            , body = [ nutrientsTableInner env others ]
            , footer = Nothing
            }


{-| Stands where `nutritionCard` would when there are no totals to show.
-}
unavailableCard : Env -> Element msg
unavailableCard env =
    Element.el [ Element.width Element.fill, UiCommon.testId "nutrition-card" ]
        (Surface.section env.theme
            { header =
                Just
                    (Typography.subsectionTitle env.theme
                        (I18n.t env.language TidNutrientNutrition)
                    )
            , body =
                [ Feedback.errorBanner env.theme (I18n.t env.language TidNutrientUnavailable) ]
            , footer = Nothing
            }
        )


macroColor : Theme -> Nutrition.Macro -> Element.Color
macroColor theme m =
    case m of
        Nutrition.Protein ->
            theme.protein

        Nutrition.Carbs ->
            theme.carbs

        Nutrition.Fat ->
            theme.fat


formatAmount : String -> String
formatAmount raw =
    case String.toFloat raw of
        Just value ->
            Number.toFixed 2 value

        Nothing ->
            raw
