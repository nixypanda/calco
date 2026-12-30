module Page.Diary.Day exposing (contentView)

import Action exposing (Action(..))
import Core.CalorieTone as CalorieTone exposing (CalorieTone)
import Core.DayView exposing (DayView)
import Core.DiaryEvent as DiaryEvent exposing (DiaryEvent)
import Core.DiaryRowView exposing (DiaryRowView)
import Core.DiarySectionView exposing (DiarySectionView)
import Core.DiaryView exposing (DiaryView)
import Core.Level as Level exposing (Level)
import Core.Macro as Macro exposing (Macro)
import Core.MacroView exposing (MacroView)
import Core.MealSlot as MealSlot exposing (MealSlot)
import Core.Pose as Pose exposing (Pose)
import Core.Status as Status
import Core.SummaryView exposing (SummaryView)
import Element exposing (Device, Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Element.Input as Input
import Html.Attributes
import I18n
import Lib.Date as LocalDate
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env as Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Icon as Icon
import Ui.Ringo as Ringo
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Theme as Theme exposing (Theme)
import Ui.Typography as Typography
import View.Nutrients as Nutrients
import View.Problem as Problem


contentView : Env -> DiaryView -> Element (Action DiaryEvent)
contentView env page =
    Element.column
        [ Element.width Element.fill
        , Element.height Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ dayView env page
        , Button.floatingButton env.device
            env.theme
            { icon = Icon.Search
            , title = I18n.t env.language TidNavSearchFoods
            , onPress = Send (DiaryEvent.AddFood Nothing)
            , testId = "diary-search"
            }
        ]


shownDay : DiaryView -> Maybe DayView
shownDay page =
    List.filter (\day -> day.date == page.date) page.days |> List.head


dayView : Env -> DiaryView -> Element (Action DiaryEvent)
dayView env page =
    case shownDay page of
        Just day ->
            case day.status of
                Status.Failed problem ->
                    column
                        [ headerView env page day
                        , Problem.retry env problem
                        , manageMealSlotsButton env
                        ]

                Status.Loading ->
                    Skeleton.busy
                        { label = I18n.t env.language TidCommonLoading }
                        [ skeletonView env (List.length page.slots) ]

                Status.Ready ->
                    column
                        (dateCard env page day
                            :: List.map (Feedback.warningBanner env.theme)
                                (maybeList page.slotsError)
                            ++ Feedback.errorBanners env.theme page.error
                            ++ [ logGroupsView env day.sections ]
                        )

        Nothing ->
            Element.none


column : List (Element msg) -> Element msg
column =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]


maybeList : Maybe a -> List a
maybeList =
    Maybe.map List.singleton >> Maybe.withDefault []


dateCard : Env -> DiaryView -> DayView -> Element (Action DiaryEvent)
dateCard env page day =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        , UiCommon.testId "diary-date-card"
        ]
        [ headerView env page day
        , day.summary
            |> Maybe.map (summaryCard env page)
            |> Maybe.withDefault Element.none
        , summaryActions env
        ]


headerView : Env -> DiaryView -> DayView -> Element (Action DiaryEvent)
headerView env page day =
    let
        displayedDate : String
        displayedDate =
            LocalDate.displayTimestamp env.language day.date

        canGoNext : Bool
        canGoNext =
            List.any (\other -> other.date > day.date) page.days

        previousButton : Element (Action DiaryEvent)
        previousButton =
            Button.iconButtonWithAttributes env.device
                env.theme
                [ UiCommon.testId "diary-prev-day" ]
                { icon = Icon.ChevronLeft
                , title = I18n.t env.language TidDiaryPreviousDay
                , onPress = Just (Send DiaryEvent.PreviousDay)
                , tone = Button.Primary
                }

        calendarButton : Element (Action DiaryEvent)
        calendarButton =
            Button.iconButtonWithAttributes env.device
                env.theme
                [ UiCommon.testId "open-calendar"
                , Element.htmlAttribute
                    (Html.Attributes.title (I18n.t env.language TidDiaryOpenCalendar))
                , Element.htmlAttribute
                    (Html.Attributes.attribute "aria-label"
                        (I18n.t env.language (TidDiaryOpenCalendarFor displayedDate))
                    )
                ]
                { icon = Icon.Calendar
                , title = ""
                , onPress = Just (Send DiaryEvent.OpenCalendar)
                , tone = Button.Primary
                }

        nextButton : Element (Action DiaryEvent)
        nextButton =
            if canGoNext then
                Button.iconButtonWithAttributes env.device
                    env.theme
                    [ UiCommon.testId "diary-next-day" ]
                    { icon = Icon.ChevronRight
                    , title = I18n.t env.language TidDiaryNextDay
                    , onPress = Just (Send DiaryEvent.NextDay)
                    , tone = Button.Primary
                    }

            else
                Button.iconButtonWithAttributes env.device
                    env.theme
                    [ UiCommon.testId "diary-next-day"
                    , Element.htmlAttribute
                        (Html.Attributes.title (I18n.t env.language TidDiaryNextDay))
                    , Element.htmlAttribute
                        (Html.Attributes.attribute "aria-label"
                            (I18n.t env.language TidDiaryNextDay)
                        )
                    , Element.htmlAttribute (Html.Attributes.attribute "aria-disabled" "true")
                    ]
                    { icon = Icon.ChevronRight
                    , title = ""
                    , onPress = Nothing
                    , tone = Button.Primary
                    }

        titleBlock : Element (Action DiaryEvent)
        titleBlock =
            Element.column
                [ Element.width Element.fill
                , Element.spacing DesignTokens.space4
                , UiCommon.minWidthZero
                ]
                [ Typography.eyebrow env.theme
                    (String.toUpper day.longTitle)
                , responsivePageTitle env
                    (if day.isToday then
                        I18n.t env.language TidDiaryToday

                     else
                        day.shortTitle
                    )
                ]
    in
    if dateNavigationInline env then
        Element.row
            [ Element.width Element.fill
            , Element.spacing DesignTokens.space12
            , Element.centerY
            , UiCommon.minWidthZero
            ]
            [ titleBlock
            , Element.row [ Element.spacing DesignTokens.space8 ]
                [ previousButton, calendarButton, nextButton ]
            ]

    else
        Element.column
            [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
            [ titleBlock
            , Element.row [ Element.spacing DesignTokens.space8 ]
                [ previousButton, calendarButton, nextButton ]
            ]


{-| The chrome bar owns the Phone h1, so the diary header drops to h2 there
while keeping the 34px page-title look. Desktop has no bar title and keeps h1.
-}
responsivePageTitle : Env -> String -> Element (Action DiaryEvent)
responsivePageTitle env title =
    if UiCommon.isSmall env.device then
        Typography.secondaryPageTitle env.theme title

    else
        Typography.pageTitle env.theme title


{-| A phone-width card has `windowWidth - 32px` of page gutter and `- 40px`
of card padding. The date button plus the two 44px arrows and 12px gaps need
roughly 280px, so the regular viewport category (360px and wider) is the first
comfortable inline row. `Ui.Env.viewportForWidth` makes that decision once at
the resize boundary instead of re-rendering for every pixel inside a category.
This is deliberately narrower than `Element.Phone`'s 600px boundary: a 485px
phone has plenty of room, while a 320px phone does not.
-}
dateNavigationInline : Env -> Bool
dateNavigationInline env =
    case env.viewport of
        Env.NarrowViewport ->
            False

        Env.RegularViewport ->
            True


{-| The spec's 900 px summary breakpoint is not in `Env`, so the row is kept
for the desktop classes only and tablets stack with phones.
-}
summaryWide : Env -> Bool
summaryWide env =
    case env.device.class of
        Element.Desktop ->
            True

        Element.BigDesktop ->
            True

        Element.Tablet ->
            False

        Element.Phone ->
            False


{-| The mascot stage shrinks on phones, where the summary card only has the
page gutter and its own padding to work with. Narrow phones (under 360px) get
the compact stage so the plate and the macro legend still fit side by side.
-}
summaryPlateSize : Env -> Int
summaryPlateSize env =
    if env.viewport == Env.NarrowViewport then
        96

    else if UiCommon.isSmall env.device then
        136

    else
        168


summaryRingoSize : Env -> Int
summaryRingoSize env =
    if env.viewport == Env.NarrowViewport then
        88

    else if UiCommon.isSmall env.device then
        120

    else
        156


{-| The phone row tightens its gap too, since every pixel left over belongs to
the macro legend.
-}
summaryStackedSpacing : Env -> Int
summaryStackedSpacing env =
    if UiCommon.isSmall env.device then
        DesignTokens.space12

    else
        DesignTokens.space16


{-| One summary card: the calories block, Ringo on his plate and the macro
legend. The card's own text states every number; Ringo is decorative.
-}
summaryCard : Env -> DiaryView -> SummaryView -> Element (Action DiaryEvent)
summaryCard env page summary =
    let
        theme : Theme
        theme =
            env.theme

        pose : Ringo.Pose
        pose =
            if page.celebrating then
                Ringo.Celebrate

            else
                ringoPose summary.pose

        eaten : Macro -> Float
        eaten macro =
            summary.macros
                |> List.filter (\row -> row.kind == macro)
                |> List.map .fraction
                |> List.sum

        ringo : Element (Action DiaryEvent)
        ringo =
            Ringo.view theme
                (Ringo.config pose (summaryRingoSize env)
                    |> Ringo.withRing
                        (Ringo.Macros
                            { fat = eaten Macro.Fat
                            , protein = eaten Macro.Protein
                            , carbs = eaten Macro.Carbs
                            }
                        )
                    |> Ringo.withBody (Ringo.Fat (clamp 0 1 (summary.overKcal / 1000)))
                )

        plate : Element (Action DiaryEvent)
        plate =
            Element.el
                [ UiCommon.testId "ringo-plate"
                , UiCommon.dataAttribute "data-size"
                    (String.fromInt (summaryPlateSize env))
                ]
                (Surface.plate (summaryPlateSize env) ringo)

        body : Element (Action DiaryEvent)
        body =
            if summaryWide env then
                Element.row
                    [ Element.width Element.fill
                    , Element.spacing DesignTokens.space16
                    , Element.centerY
                    , UiCommon.dataAttribute "data-summary-layout" "row"
                    ]
                    [ caloriesBlock env summary
                    , plate
                    , macroLegend env page.percent summary.macros
                    ]

            else
                Element.column
                    [ Element.width Element.fill
                    , Element.spacing DesignTokens.space16
                    , UiCommon.dataAttribute "data-summary-layout" "stacked"
                    ]
                    [ caloriesBlock env summary
                    , Element.row
                        [ Element.width Element.fill
                        , Element.spacing (summaryStackedSpacing env)
                        , Element.centerY
                        , UiCommon.dataAttribute "data-summary-stacked-row" "plate-legend"
                        ]
                        [ plate, macroLegend env page.percent summary.macros ]
                    ]
    in
    Element.el [ Element.width Element.fill, UiCommon.testId "diary-summary" ]
        (Surface.card theme
            [ body
            , celebrationStatus env page.celebrating
            ]
        )


ringoPose : Pose -> Ringo.Pose
ringoPose pose =
    case pose of
        Pose.Idle ->
            Ringo.Idle

        Pose.Hungry ->
            Ringo.Hungry

        Pose.Eating ->
            Ringo.Eating

        Pose.Strong ->
            Ringo.Strong

        Pose.Stuffed ->
            Ringo.Stuffed


caloriesBlock : Env -> SummaryView -> Element (Action DiaryEvent)
caloriesBlock env summary =
    let
        theme : Theme
        theme =
            env.theme

        hasTarget : Bool
        hasTarget =
            summary.targetKcal /= ""

        targetLine : List (Element (Action DiaryEvent))
        targetLine =
            if hasTarget then
                [ Element.el [ Typography.body, Font.color theme.muted ]
                    (Element.text summary.target)
                ]

            else
                []

        numeral : Element (Action DiaryEvent)
        numeral =
            Typography.heroNumeral theme summary.eaten

        statusLine : Element (Action DiaryEvent)
        statusLine =
            if hasTarget then
                calorieStatusLine env summary

            else
                Element.none

        summaryRow : Element (Action DiaryEvent)
        summaryRow =
            if summaryWide env then
                Element.column
                    [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
                    [ numeral
                    , Element.wrappedRow
                        [ Element.width Element.fill
                        , Element.spacingXY DesignTokens.space12 DesignTokens.space4
                        , UiCommon.testId "calorie-target-status"
                        ]
                        (targetLine ++ [ statusLine ])
                    ]

            else
                Element.column
                    [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
                    [ Element.row
                        [ Element.spacing DesignTokens.space8
                        , Element.centerY
                        , UiCommon.minWidthZero
                        ]
                        (numeral :: targetLine)
                    , Element.el [ Element.alignRight ] statusLine
                    ]
    in
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space8
        , UiCommon.minWidthZero
        ]
        [ Typography.eyebrow theme (I18n.t env.language TidDiaryCalories)
        , summaryRow
        , calorieBar env summary
        ]


onTargetSize : Int
onTargetSize =
    18


calorieStatusLine : Env -> SummaryView -> Element (Action DiaryEvent)
calorieStatusLine env summary =
    let
        theme : Theme
        theme =
            env.theme

        withUnit : Element.Color -> Element (Action DiaryEvent)
        withUnit color =
            Element.row [ Element.spacing DesignTokens.space4, Element.centerY ]
                [ Element.el
                    (Typography.numeral Typography.sizeSecondaryNumeral
                        ++ [ Font.bold
                           , Font.color color
                           ]
                    )
                    (Element.text summary.amount)
                , Element.el [ Typography.body, Font.color color ]
                    (Element.text (" " ++ summary.unit))
                ]
    in
    case summary.tone of
        CalorieTone.Under _ ->
            withUnit theme.accentInk

        CalorieTone.OnTarget ->
            Element.el
                [ Font.size onTargetSize, Font.semiBold, Font.color theme.accentInk ]
                (Element.text summary.unit)

        CalorieTone.Over _ ->
            withUnit theme.overText


type alias CalorieBarStyle =
    { color : Element.Color, name : String }


calorieBar : Env -> SummaryView -> Element (Action DiaryEvent)
calorieBar env summary =
    let
        theme : Theme
        theme =
            env.theme

        style : CalorieBarStyle
        style =
            calorieBarStyle theme summary.tone

        filled : Int
        filled =
            round (summary.fraction * 1000)

        fill : Element (Action DiaryEvent)
        fill =
            if filled <= 0 then
                Element.none

            else
                Element.el
                    [ Element.height Element.fill
                    , Element.width (Element.fillPortion filled)
                    , Background.color style.color
                    , Border.rounded DesignTokens.radiusPill
                    , UiCommon.testId "calorie-bar-fill"
                    ]
                    Element.none

        rest : List (Element (Action DiaryEvent))
        rest =
            if filled >= 1000 then
                []

            else
                [ Element.el
                    [ Element.width (Element.fillPortion (1000 - filled)) ]
                    Element.none
                ]
    in
    Element.row
        [ Element.width Element.fill
        , Element.height (Element.px 12)
        , Background.color theme.track
        , Border.rounded DesignTokens.radiusPill
        , Element.clip
        , UiCommon.testId "calorie-bar"
        , UiCommon.dataAttribute "data-fill" style.name
        , UiCommon.dataAttribute "data-width" (String.fromFloat summary.fraction)
        ]
        (fill :: rest)


calorieBarStyle : Theme -> CalorieTone -> CalorieBarStyle
calorieBarStyle theme tone =
    case tone of
        CalorieTone.Under level ->
            { color = levelFill theme level, name = levelName level }

        CalorieTone.OnTarget ->
            { color = theme.levelMet, name = "levelMet" }

        CalorieTone.Over band ->
            case band of
                1 ->
                    { color = theme.over1, name = "over1" }

                2 ->
                    { color = theme.over2, name = "over2" }

                _ ->
                    { color = theme.over3, name = "over3" }


levelFill : Theme -> Level -> Element.Color
levelFill theme level =
    case level of
        Level.Far ->
            theme.levelFar

        Level.Mid ->
            theme.levelMid

        Level.Almost ->
            theme.levelAlmost

        Level.Met ->
            theme.levelMet


levelName : Level -> String
levelName levelValue =
    case levelValue of
        Level.Far ->
            "levelFar"

        Level.Mid ->
            "levelMid"

        Level.Almost ->
            "levelAlmost"

        Level.Met ->
            "levelMet"


macroLegend : Env -> Bool -> List MacroView -> Element (Action DiaryEvent)
macroLegend env percent macros =
    let
        theme : Theme
        theme =
            env.theme

        width : Element.Length
        width =
            if summaryWide env then
                Element.px 190

            else
                Element.fill
    in
    Element.column
        [ Element.width width
        , Element.spacing DesignTokens.space8
        , UiCommon.testId "macro-legend"
        ]
        (Element.row [ Element.width Element.fill, Element.centerY ]
            [ Typography.eyebrow theme (I18n.t env.language TidDiaryMacros)
            , Element.el [ Element.alignRight ] (macroModeToggle env percent)
            ]
            :: List.map (macroLegendRow env percent) macros
        )


macroLabel : Env -> Macro -> String
macroLabel env macro =
    case macro of
        Macro.Protein ->
            I18n.t env.language TidNutrientProtein

        Macro.Carbs ->
            I18n.t env.language TidDiaryCarbs

        Macro.Fat ->
            I18n.t env.language TidNutrientFat


macroModeToggle : Env -> Bool -> Element (Action DiaryEvent)
macroModeToggle env percent =
    Input.button
        [ Element.height (Element.px DesignTokens.minimumTargetSize)
        , Element.paddingEach
            { top = 0
            , right = DesignTokens.space8
            , bottom = 0
            , left = DesignTokens.space8
            }
        , Border.width 1
        , Border.color env.theme.divider
        , Border.rounded DesignTokens.radiusPill
        , UiCommon.hoverEffect env.device
            [ Background.color env.theme.accentSoft ]
        , UiCommon.testId "macro-mode-toggle"
        ]
        { onPress = Just (Send DiaryEvent.ToggleMacroMode)
        , label =
            Element.el
                [ Font.size Typography.sizeEyebrow
                , Font.semiBold
                , Font.color env.theme.accentInk
                , Element.centerX
                , Element.centerY
                ]
                (Element.text
                    (if percent then
                        I18n.t env.language TidDiaryMacroModePercent

                     else
                        I18n.t env.language TidDiaryMacroModeGrams
                    )
                )
        }


macroLegendRow : Env -> Bool -> MacroView -> Element msg
macroLegendRow env percent macro =
    let
        theme : Theme
        theme =
            env.theme

        unit : String -> Element msg
        unit text =
            Element.el
                [ Font.size Typography.sizeSecondary, Font.color theme.muted ]
                (Element.text text)

        valueNodes : List (Element msg)
        valueNodes =
            case ( percent, macro.targetGrams ) of
                ( True, Just _ ) ->
                    [ macroValue theme macro.percent ]

                ( False, Just target ) ->
                    [ macroValue theme macro.grams, unit (" / " ++ target ++ " g") ]

                ( _, Nothing ) ->
                    [ macroValue theme macro.grams, unit " g" ]
    in
    Element.row
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space8
        , Element.centerY
        , UiCommon.testId "macro-row"
        ]
        [ Element.el
            [ Element.width (Element.px 10)
            , Element.height (Element.px 10)
            , Background.color (Nutrients.macroColor theme macro.kind)
            , Border.rounded DesignTokens.radiusPill
            ]
            Element.none
        , Element.el
            [ Element.width Element.fill
            , Font.size Typography.sizeSecondary
            , Font.color theme.muted
            ]
            (Element.text (macroLabel env macro.kind))
        , Element.row [ Element.spacing 0, Element.centerY ] valueNodes
        ]


macroValue : Theme -> String -> Element msg
macroValue theme value =
    Element.el
        (Typography.numeral Typography.sizeSecondary ++ [ Font.semiBold, Font.color theme.text ])
        (Element.text value)


{-| A persistent live region: empty until the one-shot celebration starts, so
the announcement happens once and never by re-creating the region.
-}
celebrationStatus : Env -> Bool -> Element msg
celebrationStatus env celebrating =
    Element.el
        [ UiCommon.dataAttribute "role" "status"
        , UiCommon.testId "celebration-status"
        , UiCommon.uiClass "ui-visually-hidden"
        ]
        (Element.text
            (if celebrating then
                I18n.t env.language TidDiaryProteinGoalReached

             else
                ""
            )
        )


summaryActions : Env -> Element (Action DiaryEvent)
summaryActions env =
    Element.wrappedRow
        [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
        [ Button.textButton env.device
            env.theme
            { tone = Button.Soft
            , width = Button.ContentWidth
            , label = I18n.t env.language TidDiaryDetails
            , onPress = Send DiaryEvent.OpenDetails
            , submitState = Nothing
            , submittingLabel = Nothing
            , trailing = Nothing
            }
        , Button.textButtonWithAttributes env.device
            env.theme
            [ Element.htmlAttribute
                (Html.Attributes.title (I18n.t env.language TidDiaryEditGoals))
            , Element.htmlAttribute
                (Html.Attributes.attribute "aria-label"
                    (I18n.t env.language TidDiaryEditGoals)
                )
            ]
            { tone = Button.Soft
            , width = Button.ContentWidth
            , label = I18n.t env.language TidDiaryEditGoals
            , onPress = Send DiaryEvent.OpenGoals
            , submitState = Nothing
            , submittingLabel = Nothing
            , trailing =
                Just
                    (Icon.view
                        { icon = Icon.Pencil
                        , size = 16
                        , color = env.theme.accentInk
                        }
                    )
            }
        ]


{-| The number of meals is only known once they load. Until then one neutral card
stands in, rather than a guess of five.
-}
skeletonView : Env -> Int -> Element msg
skeletonView env slotCount =
    column
        [ skeletonDateCard env
        , column
            (Skeleton.button env.theme
                :: List.repeat (max 1 slotCount) (skeletonMealSlot env)
            )
        ]


skeletonDateCard : Env -> Element msg
skeletonDateCard env =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        , UiCommon.testId "diary-date-card"
        ]
        [ skeletonDateHeader env
        , skeletonSummary env
        ]


skeletonDateHeader : Env -> Element msg
skeletonDateHeader env =
    let
        theme : Theme
        theme =
            env.theme

        titleBlock : Element msg
        titleBlock =
            Element.column
                [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
                [ Skeleton.elLine theme { size = Typography.sizeEyebrow, width = Element.px 140 }
                , Skeleton.elLine theme { size = Typography.sizePageTitle, width = Element.px 180 }
                ]

        controls : Element msg
        controls =
            Element.row [ Element.spacing DesignTokens.space8 ]
                [ Skeleton.icon theme, Skeleton.icon theme, Skeleton.icon theme ]
    in
    if dateNavigationInline env then
        Element.row
            [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
            [ titleBlock, controls ]

    else
        Element.column
            [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
            [ titleBlock, controls ]


skeletonSummary : Env -> Element msg
skeletonSummary env =
    let
        theme : Theme
        theme =
            env.theme

        calories : Element msg
        calories =
            Element.column
                [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ Skeleton.elLine theme { size = Typography.sizeEyebrow, width = Element.px 80 }
                , Skeleton.elLine theme
                    { size = Typography.sizeHeroNumeral
                    , width = Element.px 160
                    }
                , Skeleton.elLine theme { size = Typography.sizeBody, width = Element.px 120 }
                , skeletonProgressBar theme 12
                ]

        plate : Element msg
        plate =
            let
                size : Int
                size =
                    summaryPlateSize env
            in
            Element.el
                [ Element.width (Element.px size)
                , Element.height (Element.px size)
                , Background.color theme.inset
                , Border.rounded
                    (if size >= 120 then
                        DesignTokens.plateRadiusLarge

                     else
                        DesignTokens.plateRadiusSmall
                    )
                , UiCommon.uiClass "ui-skeleton"
                , UiCommon.skeletonRegion
                , UiCommon.testId "ringo-plate-skeleton"
                ]
                Element.none

        legendDot : Element msg
        legendDot =
            Element.el
                [ Element.width (Element.px 10)
                , Element.height (Element.px 10)
                , Background.color theme.inset
                , Border.rounded DesignTokens.radiusPill
                , UiCommon.uiClass "ui-skeleton"
                , UiCommon.skeletonRegion
                ]
                Element.none

        legendRow : Element msg
        legendRow =
            Element.row
                [ Element.width Element.fill
                , Element.spacing DesignTokens.space8
                , Element.centerY
                , UiCommon.testId "macro-row-skeleton"
                ]
                [ legendDot
                , Skeleton.elLine theme { size = Typography.sizeSecondary, width = Element.fill }
                , Skeleton.elLine theme { size = Typography.sizeSecondary, width = Element.px 64 }
                ]

        legend : Element msg
        legend =
            Element.column
                [ Element.width
                    (if summaryWide env then
                        Element.px 190

                     else
                        Element.fill
                    )
                , Element.spacing DesignTokens.space8
                ]
                (Skeleton.elLine theme { size = Typography.sizeEyebrow, width = Element.px 70 }
                    :: List.repeat 3 legendRow
                )

        body : Element msg
        body =
            if summaryWide env then
                Element.row
                    [ Element.width Element.fill
                    , Element.spacing DesignTokens.space16
                    , Element.centerY
                    ]
                    [ calories, plate, legend ]

            else
                Element.column
                    [ Element.width Element.fill
                    , Element.spacing DesignTokens.space16
                    , UiCommon.dataAttribute "data-summary-layout" "stacked"
                    ]
                    [ calories
                    , Element.row
                        [ Element.width Element.fill
                        , Element.spacing (summaryStackedSpacing env)
                        , Element.centerY
                        , UiCommon.testId "summary-skeleton-row"
                        ]
                        [ plate, legend ]
                    ]

        actions : Element msg
        actions =
            Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ Skeleton.button theme, Skeleton.button theme ]
    in
    Element.el [ Element.width Element.fill ]
        (Surface.card theme
            [ body, actions ]
        )


{-| Pill-shaped skeleton bar, matching the loaded calorie progress bar rather
than the generic `barCustom` radius.
-}
skeletonProgressBar : Theme -> Int -> Element msg
skeletonProgressBar theme height =
    Element.el
        [ Element.width Element.fill
        , Element.height (Element.px height)
        , Background.color theme.inset
        , Border.rounded DesignTokens.radiusPill
        , UiCommon.uiClass "ui-skeleton"
        , UiCommon.skeletonRegion
        ]
        Element.none


skeletonMealSlot : Env -> Element msg
skeletonMealSlot env =
    Element.el [ Element.width Element.fill, UiCommon.testId "meal-slot-card" ]
        (Surface.heroCard env.theme
            { header = skeletonSlotHeader env.theme
            , body =
                [ Surface.hairline env.theme
                , Element.el
                    [ Element.width Element.fill, Element.padding DesignTokens.space12 ]
                    (Skeleton.button env.theme)
                , Surface.hairline env.theme
                , Skeleton.button env.theme
                ]
            , mediaHeader =
                Just
                    { height = DesignTokens.heroHeaderHeight
                    , backgroundAttrs = [ Background.color env.theme.inset ]
                    , fade = Nothing
                    , contentPadding =
                        { top = DesignTokens.heroHeaderPaddingTop
                        , right = mealSlotHorizontalPadding env.device
                        , bottom = DesignTokens.heroHeaderPaddingBottom
                        , left = mealSlotHorizontalPadding env.device
                        }
                    }
            }
        )


skeletonSlotHeader : Theme -> Element msg
skeletonSlotHeader theme =
    Element.row
        [ Element.width Element.fill
        , Element.padding DesignTokens.space12
        , Element.spacing DesignTokens.space12
        ]
        [ Element.column [ Element.width Element.fill, Element.spacing 0 ]
            [ Skeleton.elLine theme { size = Typography.sizeSectionTitle, width = Element.px 100 }
            , Element.el [ Element.height (Element.px DesignTokens.minimumTargetSize) ]
                (Element.el [ Element.centerY ]
                    (Skeleton.elLine theme
                        { size = Typography.sizeCaption
                        , width = Element.px 120
                        }
                    )
                )
            ]
        , Skeleton.elLine theme { size = Typography.sizeSecondary, width = Element.px 40 }
        ]


logGroupsView : Env -> List DiarySectionView -> Element (Action DiaryEvent)
logGroupsView env sections =
    column (manageMealSlotsButton env :: List.map (slotView env) sections)


manageMealSlotsButton : Env -> Element (Action DiaryEvent)
manageMealSlotsButton env =
    Button.textButtonWithAttributes env.device
        env.theme
        [ UiCommon.testId "manage-meal-slots" ]
        { tone = Button.Ghost
        , width = Button.FullWidth
        , label = I18n.t env.language TidDiaryManageMealSlots
        , onPress = Send DiaryEvent.OpenMealSlots
        , submitState = Nothing
        , submittingLabel = Nothing
        , trailing = Nothing
        }


slotView : Env -> DiarySectionView -> Element (Action DiaryEvent)
slotView env section =
    let
        body : List (Element (Action DiaryEvent))
        body =
            case section.slot of
                Just slot ->
                    (if List.isEmpty section.rows then
                        [ emptySlotView env slot section ]

                     else
                        List.map (logRow env) section.rows
                    )
                        ++ [ Surface.hairline env.theme
                           , Button.textButton env.device
                                env.theme
                                { tone = Button.Soft
                                , width = Button.FullWidth
                                , label = I18n.t env.language TidDiaryAddFood
                                , onPress = Send (DiaryEvent.AddFood (Just slot))
                                , submitState = Nothing
                                , submittingLabel = Nothing
                                , trailing =
                                    Just
                                        (Icon.view
                                            { icon = Icon.Plus
                                            , size = 18
                                            , color = env.theme.accent
                                            }
                                        )
                                }
                           ]

                Nothing ->
                    List.map (logRow env) section.rows
    in
    mealSlotCard env
        section.slot
        (mealSlotHeader env section)
        (Surface.hairline env.theme :: body)


emptySlotView : Env -> MealSlot -> DiarySectionView -> Element (Action DiaryEvent)
emptySlotView env slot section =
    case section.copyLabel of
        Just label ->
            emptySlotBody
                (Button.textButton env.device
                    env.theme
                    { tone = Button.Ghost
                    , width = Button.FullWidth
                    , label = label
                    , onPress = Send (DiaryEvent.CopyLatest slot)
                    , submitState = Just (Button.submittingOrIdle section.copying)
                    , submittingLabel = Just (I18n.t env.language TidDiaryLogging)
                    , trailing = Nothing
                    }
                )

        Nothing ->
            emptySlotBody
                (Button.textButton env.device
                    env.theme
                    { tone = Button.Ghost
                    , width = Button.FullWidth
                    , label = I18n.t env.language TidDiaryNoItems
                    , onPress = Send (DiaryEvent.AddFood (Just slot))
                    , submitState = Just Button.Disabled
                    , submittingLabel = Nothing
                    , trailing = Nothing
                    }
                )


emptySlotBody : Element msg -> Element msg
emptySlotBody content =
    Element.el [ Element.width Element.fill, Element.padding DesignTokens.space12 ] content


mealSlotHeader : Env -> DiarySectionView -> Element (Action DiaryEvent)
mealSlotHeader env section =
    let
        theme : Theme
        theme =
            Maybe.map (mealSlotHeaderTheme env) section.slot
                |> Maybe.withDefault env.theme
    in
    Element.row
        [ Element.width Element.fill
        , Element.padding DesignTokens.space12
        , Element.spacing DesignTokens.space12
        ]
        [ Element.column
            [ Element.width Element.fill, Element.spacing 0, UiCommon.minWidthZero ]
            [ Typography.sectionTitle theme section.title
            , Input.button
                [ Element.width Element.fill
                , Element.height (Element.px DesignTokens.minimumTargetSize)
                , Element.paddingEach { top = 0, right = 0, bottom = 0, left = 0 }
                , UiCommon.testId "meal-macro-mode-toggle"
                ]
                { onPress = Just (Send DiaryEvent.ToggleMacroMode)
                , label =
                    Element.el [ Element.width Element.fill, Element.centerY ]
                        (Element.paragraph
                            [ Typography.caption
                            , Font.color theme.text
                            , Element.width Element.fill
                            , UiCommon.minWidthZero
                            ]
                            [ Element.text section.macroLine ]
                        )
                }
            ]
        , Element.el
            (Typography.numeral Typography.sizeSecondary
                ++ [ Font.semiBold
                   , Font.color theme.text
                   ]
            )
            (Element.text section.kcal)
        ]


mealSlotCard :
    Env
    -> Maybe MealSlot
    -> Element (Action DiaryEvent)
    -> List (Element (Action DiaryEvent))
    -> Element (Action DiaryEvent)
mealSlotCard env maybeSlot header bodyChildren =
    case maybeSlot of
        Nothing ->
            Surface.section env.theme
                { header = Just header, body = bodyChildren, footer = Nothing }

        Just slot ->
            Element.el [ Element.width Element.fill, UiCommon.testId "meal-slot-card" ]
                (Surface.heroCard env.theme
                    { header = header
                    , body = bodyChildren
                    , mediaHeader =
                        Just
                            { height = DesignTokens.heroHeaderHeight
                            , backgroundAttrs = mealSlotBackground slot
                            , fade = Just (mealSlotHeaderTheme env slot)
                            , contentPadding =
                                { top = DesignTokens.heroHeaderPaddingTop
                                , right = mealSlotHorizontalPadding env.device
                                , bottom = DesignTokens.heroHeaderPaddingBottom
                                , left = mealSlotHorizontalPadding env.device
                                }
                            }
                    }
                )


mealSlotHorizontalPadding : Device -> Int
mealSlotHorizontalPadding device =
    if UiCommon.isSmall device then
        DesignTokens.heroHeaderPaddingXSmall

    else
        DesignTokens.heroHeaderPaddingXWide


mealSlotBackground : MealSlot -> List (Element.Attribute msg)
mealSlotBackground slot =
    let
        image : { url : String, focusX : String }
        image =
            mealSlotImage slot
    in
    [ Element.htmlAttribute
        (Html.Attributes.style "background-image" ("url(\"" ++ image.url ++ "\")"))
    , Element.htmlAttribute (Html.Attributes.style "background-size" "max(100%, 1120px) auto")
    , Element.htmlAttribute (Html.Attributes.style "background-position" (image.focusX ++ " top"))
    , Element.htmlAttribute (Html.Attributes.style "background-repeat" "no-repeat")
    ]


{-| The night pictures are dark whatever the app theme, so their header text and
fade always use the dark theme.
-}
mealSlotHeaderTheme : Env -> MealSlot -> Theme
mealSlotHeaderTheme env slot =
    case slot of
        MealSlot.Dinner ->
            Theme.forMode Theme.Dark

        MealSlot.LateNightSnack ->
            Theme.forMode Theme.Dark

        MealSlot.Breakfast ->
            env.theme

        MealSlot.Lunch ->
            env.theme

        MealSlot.Snack ->
            env.theme


mealSlotImage : MealSlot -> { url : String, focusX : String }
mealSlotImage slot =
    case slot of
        MealSlot.Breakfast ->
            { url = "/assets/breakfast.png", focusX = "13%" }

        MealSlot.Lunch ->
            { url = "/assets/lunch.png", focusX = "50%" }

        MealSlot.Dinner ->
            { url = "/assets/dinner.png", focusX = "47%" }

        MealSlot.Snack ->
            { url = "/assets/snacks.png", focusX = "82%" }

        MealSlot.LateNightSnack ->
            { url = "/assets/late-night-snack.png", focusX = "73%" }


logRow : Env -> DiaryRowView -> Element (Action DiaryEvent)
logRow env row =
    Input.button [ Element.width Element.fill, Element.padding DesignTokens.space12 ]
        { onPress = Just (Send (DiaryEvent.OpenLog row.id))
        , label =
            Element.row
                [ Element.width Element.fill
                , Element.spacing DesignTokens.space12
                , Element.centerY
                ]
                [ Nutrients.macroDotSmall env row.dominant
                , Element.el [ Element.width Element.fill, UiCommon.minWidthZero ]
                    (Element.paragraph
                        [ Element.width Element.fill
                        , UiCommon.minWidthZero
                        , Typography.body
                        , Font.semiBold
                        , Font.color env.theme.text
                        ]
                        [ Element.text row.name ]
                    )
                , Element.row
                    [ Element.alignRight
                    , Element.spacing DesignTokens.space12
                    , Element.centerY
                    ]
                    [ Element.el
                        (Typography.numeral Typography.sizeCaption
                            ++ [ Font.color env.theme.muted ]
                        )
                        (Element.text row.quantity)
                    , Element.el
                        (Typography.numeral Typography.sizeSecondary
                            ++ [ Font.semiBold
                               , Font.color env.theme.text
                               ]
                        )
                        (Element.text row.kcal)
                    ]
                ]
        }
