module View.Nutrients exposing
    ( compositionCard
    , compositionSkeletonCard
    , legendDot
    , macroBar
    , macroColor
    , macroDot
    , macroDotSmall
    , nutritionCard
    , otherNutrientsCard
    , preview
    , skeletonCard
    , unavailableCard
    )

import Core.Macro as Macro exposing (Macro)
import Core.NutrientAmountView exposing (NutrientAmountView)
import Core.NutritionCompositionView exposing (NutritionCompositionView)
import Core.NutritionMacroView exposing (NutritionMacroView)
import Core.NutritionView exposing (NutritionView)
import Element exposing (Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Html.Attributes
import I18n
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


macroDot : Env -> Maybe Macro -> Element msg
macroDot env dominant =
    Surface.accentDotLabeled
        { color =
            dominant
                |> Maybe.map (macroColor env.theme)
                |> Maybe.withDefault env.theme.accent
        , label = dominantLabel env.language dominant
        }


{-| The compact 8px dot used inside meal and log rows. It keeps the same
accessible label as `macroDot`.
-}
macroDotSmall : Env -> Maybe Macro -> Element msg
macroDotSmall env dominant =
    let
        label : String
        label =
            dominantLabel env.language dominant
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


dominantLabel : Language -> Maybe Macro -> String
dominantLabel language dominant =
    I18n.t language
        (case dominant of
            Just Macro.Protein ->
                TidNutrientProteinRich

            Just Macro.Carbs ->
                TidNutrientCarbRich

            Just Macro.Fat ->
                TidNutrientFatRich

            Nothing ->
                TidNutrientNutrition
        )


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


{-| What a portion is made of: its calories, how the macros split them, and the
grams of each macro. Every screen that shows a food uses this same block.
-}
composition : Env -> NutritionView -> Element msg
composition env nutrition =
    let
        shown : NutritionCompositionView
        shown =
            nutrition.composition

        percents : { proteinPct : Int, carbsPct : Int, fatPct : Int }
        percents =
            if shown.known then
                { proteinPct = Maybe.withDefault 0 shown.protein.percent
                , carbsPct = Maybe.withDefault 0 shown.carbs.percent
                , fatPct = Maybe.withDefault 0 shown.fat.percent
                }

            else
                { proteinPct = 0, carbsPct = 0, fatPct = 0 }

        energy : String
        energy =
            if shown.known then
                Maybe.withDefault "0" shown.energy

            else
                "–"

        amounts : NutritionMacroView -> Maybe ( Int, String )
        amounts macro =
            if shown.known then
                Just
                    ( Maybe.withDefault 0 macro.percent
                    , Maybe.withDefault "0" macro.grams
                    )

            else
                Nothing
    in
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
        [ Element.row [ Element.spacing DesignTokens.space4 ]
            [ Typography.secondaryNumeral env.theme energy
            , Element.el [ Typography.body, Font.color env.theme.muted, Element.alignBottom ]
                (Element.text "kcal")
            ]
        , macroBar env.theme percents
        , Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            [ macroColumn env
                { color = env.theme.protein
                , name = TidNutrientProtein
                , amounts = amounts shown.protein
                }
            , macroColumn env
                { color = env.theme.carbs
                , name = TidNutrientCarbs
                , amounts = amounts shown.carbs
                }
            , macroColumn env
                { color = env.theme.fat
                , name = TidNutrientFat
                , amounts = amounts shown.fat
                }
            ]
        ]


macroColumn :
    Env
    -> { color : Element.Color, name : TranslationId, amounts : Maybe ( Int, String ) }
    -> Element msg
macroColumn env macro =
    let
        ( share, grams ) =
            case macro.amounts of
                Just ( pct, value ) ->
                    ( " " ++ String.fromInt pct ++ "%", value ++ " g" )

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
nutrientsTableInner : Env -> List NutrientAmountView -> Element msg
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
                            (Element.text n.label)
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
                            (Typography.decimalNumber n.displayValue)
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
nutritionCard : Env -> NutritionView -> Element msg
nutritionCard env nutrition =
    Element.el [ Element.width Element.fill, UiCommon.testId "nutrition-card" ]
        (Surface.section env.theme
            { header =
                Just
                    (Typography.subsectionTitle env.theme
                        (I18n.t env.language TidNutrientNutrition)
                    )
            , body =
                [ composition env nutrition
                , Surface.hairline env.theme
                , nutrientsTableInner env nutrition.rows
                ]
            , footer = Nothing
            }
        )


{-| The composition on its own, for forms that keep it next to the amount.
-}
compositionCard : Env -> NutritionView -> Element msg
compositionCard env nutrition =
    Element.el [ Element.width Element.fill, UiCommon.testId "nutrition-card" ]
        (Surface.section env.theme
            { header = Nothing, body = [ composition env nutrition ], footer = Nothing }
        )


{-| Everything `compositionCard` leaves out, or nothing when that is all.
-}
otherNutrientsCard : Env -> NutritionView -> Element msg
otherNutrientsCard env nutrition =
    let
        others : List NutrientAmountView
        others =
            List.filter
                (\nutrient ->
                    not
                        (List.member nutrient.code
                            [ "ENERGY_KCAL", "PROTEIN_G", "CARBS_G", "FAT_G" ]
                        )
                )
                nutrition.rows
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


macroColor : Theme -> Macro -> Element.Color
macroColor theme m =
    case m of
        Macro.Protein ->
            theme.protein

        Macro.Carbs ->
            theme.carbs

        Macro.Fat ->
            theme.fat


{-| Nutrition the server works out, which may still be loading or have failed.
-}
preview :
    Env
    ->
        { page
            | nutrition : Maybe NutritionView
            , nutritionLoading : Bool
            , nutritionError : Maybe String
        }
    -> Element msg
preview env page =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
        [ case ( page.nutritionLoading, page.nutrition, page.nutritionError ) of
            ( True, _, _ ) ->
                skeletonCard env

            ( False, Just nutrition, _ ) ->
                nutritionCard env nutrition

            ( False, Nothing, Just error ) ->
                Feedback.errorBanner env.theme error

            ( False, Nothing, Nothing ) ->
                Feedback.errorBanner env.theme (I18n.t env.language TidNutrientUnavailable)
        ]
