module Page.NutritionDetails exposing (view)

import Action exposing (Action(..))
import Core.DetailsEvent as DetailsEvent exposing (DetailsEvent)
import Core.DetailsNutrientView exposing (DetailsNutrientView)
import Core.DetailsSectionView exposing (DetailsSectionView)
import Core.DetailsView exposing (DetailsView)
import Core.Status as Status
import Data.Route as Route
import Element exposing (Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Element.Input as Input
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Chip as Chip
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Icon as Icon
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography
import View.Problem as Problem


view : Env -> DetailsView -> Element (Action DetailsEvent)
view env page =
    UiPage.pageContainer
        [ UiPage.titledHeader env
            { back =
                Just
                    { title = I18n.t env.language TidNavBack
                    , onPress = Open (Route.DiaryDay Nothing Nothing)
                    }
            , title = I18n.t env.language TidTitleNutritionDetails
            , actions = []
            }
        , dateHeader env page
        , case page.status of
            Status.Loading ->
                Skeleton.busy
                    { label = I18n.t env.language TidCommonLoading }
                    [ skeletonView env ]

            Status.Failed problem ->
                Problem.retry env problem

            Status.Ready ->
                reportView env page
        ]


dateHeader : Env -> DetailsView -> Element (Action DetailsEvent)
dateHeader env page =
    Element.el
        [ Element.width Element.fill, UiCommon.testId "date-header" ]
        (Surface.section env.theme
            { header =
                Just
                    (UiPage.pageHeader env.theme
                        { leading =
                            Just
                                (Button.iconButton env.device
                                    env.theme
                                    { icon = Icon.ChevronLeft
                                    , title = I18n.t env.language TidNutritionDetailsPreviousDay
                                    , onPress = Just (Send DetailsEvent.PreviousDay)
                                    , tone = Button.Primary
                                    }
                                )
                        , title =
                            Typography.sectionTitle env.theme
                                page.date
                        , subtitle = Nothing
                        , actions =
                            [ if page.canGoNext then
                                Button.iconButton env.device
                                    env.theme
                                    { icon = Icon.ChevronRight
                                    , title = I18n.t env.language TidNutritionDetailsNextDay
                                    , onPress = Just (Send DetailsEvent.NextDay)
                                    , tone = Button.Primary
                                    }

                              else
                                Button.iconButton env.device
                                    env.theme
                                    { icon = Icon.ChevronRight
                                    , title = ""
                                    , onPress = Nothing
                                    , tone = Button.Primary
                                    }
                            ]
                        }
                    )
            , body = []
            , footer = Nothing
            }
        )


{-| The report body below the real date header. The page's own loading state
and `Page.bootstrapView` both call this so the coverage banner, overview and
first nutrient section keep their position while the report loads.
-}
skeletonView : Env -> Element msg
skeletonView env =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        , UiCommon.testId "nutrition-details-skeleton"
        ]
        [ coverageBannerSkeleton env
        , overviewSkeleton env
        , nutrientSectionSkeleton env
        , nutrientSectionSkeleton env
        , nutrientSectionSkeleton env
        , nutrientSectionSkeleton env
        , referenceSkeleton env
        ]


{-| The loaded report always renders `Feedback.infoBanner` or
`Feedback.warningBanner`. The shell keeps the loaded 12px padding and 4px
paragraph line gap: one line on Tablet/Desktop and two on Phone, matching the
seeded wrap. The banner text is data-derived, so a longer message can still add
a line and is explicitly variable.
-}
coverageBannerSkeleton : Env -> Element msg
coverageBannerSkeleton env =
    let
        lineCount : Int
        lineCount =
            if UiCommon.isSmall env.device then
                2

            else
                1
    in
    Element.el
        [ Element.width Element.fill, UiCommon.testId "coverage-banner" ]
        (Element.column
            [ Element.width Element.fill
            , Element.padding DesignTokens.space12
            , Element.spacing DesignTokens.space4
            , Background.color env.theme.accentSoft
            , Border.rounded DesignTokens.radiusControl
            , UiCommon.skeletonRegion
            ]
            (List.repeat lineCount
                (Skeleton.elLine env.theme
                    { size = Skeleton.lineBox Typography.sizeBody, width = Element.fill }
                )
            )
        )


{-| The backend guidance defines exactly four overview rows (energy, protein,
carbohydrates and fat), so the skeleton reserves four tiles rather than a
three-tile guess that reflows at intermediate pane widths.
-}
overviewNutrientCount : Int
overviewNutrientCount =
    4


overviewSkeleton : Env -> Element msg
overviewSkeleton env =
    Element.el
        [ Element.width Element.fill, UiCommon.testId "nutrition-overview" ]
        (Surface.section env.theme
            { header =
                Just
                    (Skeleton.elLine env.theme
                        { size = Typography.sizeCardTitle, width = Element.px 120 }
                    )
            , body =
                [ Element.wrappedRow
                    [ Element.width Element.fill
                    , Element.spacing DesignTokens.space8
                    ]
                    (List.repeat overviewNutrientCount (Skeleton.stat env.theme))
                ]
            , footer = Nothing
            }
        )


nutrientSectionSkeleton : Env -> Element msg
nutrientSectionSkeleton env =
    Element.el
        [ Element.width Element.fill, UiCommon.testId "nutrient-section" ]
        (Surface.section env.theme
            { header =
                Just
                    (Skeleton.elLine env.theme
                        { size = Typography.sizeCardTitle, width = Element.px 160 }
                    )
            , body =
                List.repeat 4 (nutrientRowSkeleton env.theme)
            , footer = Nothing
            }
        )


{-| Mirrors the tappable `nutrientRow`: a bold 16px name with a right-aligned
amount, a 10px progress bar and a 13px guidance caption. The advice chevron is
decorative and has no effect on the row's vertical rhythm.
-}
nutrientRowSkeleton : Theme -> Element msg
nutrientRowSkeleton theme =
    Element.column
        [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
        [ Element.row
            [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            [ Skeleton.elLine theme { size = Typography.sizeBody, width = Element.fill }
            , Skeleton.elLine theme { size = Typography.sizeBody, width = Element.px 56 }
            ]
        , Element.el
            [ Element.width Element.fill
            , Element.height (Element.px 10)
            , Background.color theme.inset
            , Border.rounded DesignTokens.radiusPill
            , UiCommon.skeletonRegion
            ]
            Element.none
        , Skeleton.elLine theme
            { size = Typography.sizeCaption, width = Element.fillPortion 2 }
        ]


referenceSkeleton : Env -> Element msg
referenceSkeleton env =
    Element.el
        [ Element.width Element.fill, UiCommon.testId "nutrition-reference" ]
        (Surface.section env.theme
            { header =
                Just
                    (Skeleton.elLine env.theme
                        { size = Typography.sizeCardTitle, width = Element.px 160 }
                    )
            , body =
                [ Skeleton.elLine env.theme
                    { size = Skeleton.lineBox Typography.sizeBody, width = Element.fill }
                , Skeleton.elLine env.theme
                    { size = Skeleton.lineBox Typography.sizeBody, width = Element.fillPortion 2 }
                , Skeleton.elLine env.theme
                    { size = Skeleton.lineBox Typography.sizeBody, width = Element.px 160 }
                ]
            , footer = Nothing
            }
        )


reportView : Env -> DetailsView -> Element (Action DetailsEvent)
reportView env page =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        (coverageNotice env page
            :: overviewSection env page.overview
            :: List.map (nutrientSection env) page.sections
            ++ [ referenceSection env page ]
        )


overviewSection : Env -> List DetailsNutrientView -> Element (Action DetailsEvent)
overviewSection env overview =
    Element.el
        [ Element.width Element.fill, UiCommon.testId "nutrition-overview" ]
        (Surface.section env.theme
            { header =
                Just
                    (Typography.subsectionTitle env.theme
                        (I18n.t env.language TidNutritionDetailsOverview)
                    )
            , body =
                if List.isEmpty overview then
                    [ Feedback.loading env.theme
                        (I18n.t env.language TidNutritionDetailsOverviewEmpty)
                    ]

                else
                    [ Element.wrappedRow
                        [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                        (List.map (overviewItem env) overview)
                    ]
            , footer = Nothing
            }
        )


{-| Complete coverage shows a non-breaking space: the caption must keep its line,
so every tile has the same height.
-}
overviewItem : Env -> DetailsNutrientView -> Element msg
overviewItem env nutrient =
    Element.column
        [ Element.width (Element.minimum 130 Element.fill)
        , Element.spacing DesignTokens.space2
        , Element.padding DesignTokens.space12
        , Background.color env.theme.inset
        , Border.rounded DesignTokens.radiusControl
        , UiCommon.testId "stat"
        ]
        [ Element.paragraph [ Font.color env.theme.muted, Typography.caption ]
            [ Element.text nutrient.label ]
        , Element.paragraph (Font.bold :: Typography.numeral Typography.sizeBody)
            [ Element.text nutrient.known ]
        , Element.paragraph [ Font.color env.theme.muted, Typography.caption ]
            [ Element.text (Maybe.withDefault "\u{00A0}" nutrient.coverage) ]
        ]


nutrientSection : Env -> DetailsSectionView -> Element (Action DetailsEvent)
nutrientSection env section =
    Element.el
        [ Element.width Element.fill, UiCommon.testId "nutrient-section" ]
        (Surface.section env.theme
            { header = Just (Typography.subsectionTitle env.theme section.title)
            , body =
                if List.isEmpty section.nutrients then
                    [ Feedback.loading env.theme
                        (I18n.t env.language TidNutritionDetailsNoNutrientData)
                    ]

                else
                    List.map (nutrientRow env) section.nutrients
            , footer = Nothing
            }
        )


coverageNotice : Env -> DetailsView -> Element msg
coverageNotice env page =
    Element.el [ Element.width Element.fill, UiCommon.testId "coverage-banner" ]
        (case page.notices of
            notice :: _ ->
                Feedback.warningBanner env.theme notice

            [] ->
                Feedback.infoBanner env.theme page.included
        )


nutrientRow : Env -> DetailsNutrientView -> Element (Action DetailsEvent)
nutrientRow env nutrient =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
        [ Input.button [ Element.width Element.fill ]
            { onPress = Just (Send (DetailsEvent.ToggleAdvice nutrient.code))
            , label =
                Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                    [ Element.row
                        [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                        [ Element.paragraph
                            [ Element.width Element.fill, Font.bold, Typography.body ]
                            [ Element.text nutrient.label ]
                        , Element.el
                            (Typography.numeral Typography.sizeBody
                                ++ [ Element.alignRight, Font.color env.theme.text2 ]
                            )
                            (Element.text nutrient.amount)
                        ]
                    , progressView env.theme nutrient
                    , Element.row
                        [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                        [ guidanceView env nutrient
                        , Icon.view
                            { icon =
                                if nutrient.advice /= Nothing then
                                    Icon.ChevronUp

                                else
                                    Icon.ChevronDown
                            , size = 16
                            , color = env.theme.muted
                            }
                        ]
                    ]
            }
        , case nutrient.advice of
            Just advice ->
                Element.paragraph
                    [ Element.width Element.fill
                    , Background.color env.theme.inset
                    , Font.color env.theme.muted
                    , Element.padding DesignTokens.space12
                    , Typography.caption
                    ]
                    [ Element.text advice ]

            Nothing ->
                Element.none
        ]


guidanceView : Env -> DetailsNutrientView -> Element msg
guidanceView env nutrient =
    if nutrient.isPartial then
        Element.wrappedRow [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            [ Chip.coloredPill
                { label = I18n.t env.language TidNutritionDetailsPartialData
                , bg = env.theme.accentSoft
                , fg = env.theme.accent
                }
            , Element.paragraph [ Font.color env.theme.text, Typography.caption ]
                [ Element.text nutrient.summary ]
            ]

    else
        Element.paragraph
            [ Element.width Element.fill
            , Font.color (guidanceColor env.theme nutrient)
            , Typography.caption
            ]
            [ Element.text nutrient.summary ]


progressView : Theme -> DetailsNutrientView -> Element msg
progressView theme nutrient =
    case nutrient.progress of
        Just fraction ->
            Feedback.linearProgress theme
                { value = fraction, max = 1, color = progressColor theme nutrient }

        Nothing ->
            Element.none


progressColor : Theme -> DetailsNutrientView -> Element.Color
progressColor theme nutrient =
    if nutrient.isDanger then
        theme.dangerSolid

    else if nutrient.reached then
        theme.successFg

    else
        theme.accent


guidanceColor : Theme -> DetailsNutrientView -> Element.Color
guidanceColor theme nutrient =
    if nutrient.isDanger then
        theme.dangerFg

    else if nutrient.isGood then
        theme.successFg

    else
        theme.muted


referenceSection : Env -> DetailsView -> Element msg
referenceSection env page =
    Element.el
        [ Element.width Element.fill, UiCommon.testId "nutrition-reference" ]
        (Surface.section env.theme
            { header =
                Just
                    (Typography.subsectionTitle env.theme
                        (I18n.t env.language TidNutritionDetailsAboutReferences)
                    )
            , body =
                [ Element.paragraph [ Font.color env.theme.muted, Typography.body ]
                    [ Element.text
                        page.reference
                    ]
                , Element.newTabLink
                    [ Font.color env.theme.accent
                    , Font.underline
                    , Typography.body
                    ]
                    { url = Maybe.withDefault "" page.referenceUrl
                    , label =
                        Element.text
                            (I18n.t env.language TidNutritionDetailsViewReferenceSource)
                    }
                ]
            , footer = Nothing
            }
        )
