module Page.Diary.Calendar exposing (contentView)

import Action exposing (Action(..))
import Core.CalendarEvent as CalendarEvent exposing (CalendarEvent)
import Core.CalendarView exposing (CalendarView)
import Core.CellView exposing (CellView)
import Core.MonthView exposing (MonthView)
import Core.Status as Status
import Element exposing (Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Element.Input as Input
import Html
import Html.Attributes as Attr
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.MonthCalendar as MonthCalendar
import Ui.RingChart as Ring
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography
import View.Problem as Problem


contentView : Env -> Maybe String -> CalendarView -> Element (Action CalendarEvent)
contentView env selectedDate page =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        (case page.status of
            Status.Loading ->
                [ Skeleton.busy
                    { label = I18n.t env.language TidCommonLoading }
                    [ skeletonView env (List.map .key page.months) ]
                ]

            Status.Failed problem ->
                [ Problem.retry env problem ]

            Status.Ready ->
                List.map (monthView env selectedDate) page.months
                    ++ Feedback.errorBanners env.theme page.earlierError
                    ++ [ loadEarlierButton env page.loadingEarlier ]
        )


monthCellHeight : Int
monthCellHeight =
    68


{-| The page-shaped loading body. An empty month list is the pre-date boot
shell: one generic month so the calendar frame is visible without guessing a
period. The caller owns the single `Skeleton.busy` wrapper.
-}
skeletonView : Env -> List String -> Element msg
skeletonView env months =
    let
        monthCards : List (Element msg)
        monthCards =
            case months of
                [] ->
                    [ monthSkeleton env.theme Nothing ]

                _ ->
                    List.map (\month -> monthSkeleton env.theme (Just month)) months
    in
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        , UiCommon.skeletonRegion
        ]
        (monthCards ++ [ Skeleton.button env.theme ])


monthSkeleton : Theme -> Maybe String -> Element msg
monthSkeleton theme maybeMonth =
    Surface.section theme
        { header =
            Just (Skeleton.barCustom theme { width = Element.px 140, height = 24 })
        , body =
            [ MonthCalendar.skeleton theme
                { period = maybeMonth
                , rows = 5
                , cellHeight = monthCellHeight
                }
            ]
        , footer = Nothing
        }


monthView : Env -> Maybe String -> MonthView -> Element (Action CalendarEvent)
monthView env selectedDate month =
    Surface.section env.theme
        { header =
            Just
                (Surface.sectionHeader
                    { title =
                        Typography.sectionTitle env.theme
                            month.title
                    , description = Nothing
                    , trailing =
                        Just
                            (Element.el
                                (Typography.numeral Typography.sizeSecondary
                                    ++ [ Font.semiBold, Font.color env.theme.text2 ]
                                )
                                (Element.text month.totalCompact)
                            )
                    }
                )
        , body =
            [ MonthCalendar.view
                { period = month.key
                , weekdayLabels =
                    [ I18n.t env.language TidDiaryCalendarWeekdaySun
                    , I18n.t env.language TidDiaryCalendarWeekdayMon
                    , I18n.t env.language TidDiaryCalendarWeekdayTue
                    , I18n.t env.language TidDiaryCalendarWeekdayWed
                    , I18n.t env.language TidDiaryCalendarWeekdayThu
                    , I18n.t env.language TidDiaryCalendarWeekdayFri
                    , I18n.t env.language TidDiaryCalendarWeekdaySat
                    ]
                , weekdayColor = env.theme.muted
                , cellHeight = monthCellHeight
                , viewDay = dayView env selectedDate month
                }
            ]
        , footer = Nothing
        }


dayView :
    Env
    -> Maybe String
    -> MonthView
    -> Int
    -> List (Element.Attribute (Action CalendarEvent))
    -> Element (Action CalendarEvent)
dayView env selectedDate month day attributes =
    month.cells
        |> List.filterMap identity
        |> List.filter (\cell -> cell.day == day)
        |> List.head
        |> Maybe.map (\cell -> cellView env (selectedDate == Just cell.date) cell attributes)
        |> Maybe.withDefault Element.none


cellView :
    Env
    -> Bool
    -> CellView
    -> List (Element.Attribute (Action CalendarEvent))
    -> Element (Action CalendarEvent)
cellView env selected cell attributes =
    let
        todayOutline : List (Element.Attribute (Action CalendarEvent))
        todayOutline =
            if cell.isToday then
                [ Element.htmlAttribute
                    (Attr.style "box-shadow"
                        ("inset 0 0 0 1.5px " ++ UiCommon.toCssColor env.theme.accent)
                    )
                ]

            else
                []
    in
    if cell.isFuture then
        Element.el (Font.color env.theme.muted :: attributes)
            (Element.el [ Element.centerX, Element.centerY ]
                (Element.text (String.fromInt cell.day))
            )

    else
        Input.button
            (Border.rounded DesignTokens.radiusSmall
                :: Background.color
                    (if selected then
                        env.theme.accentSoft

                     else
                        Element.rgba 0 0 0 0
                    )
                :: todayOutline
                ++ [ Element.htmlAttribute
                        (Attr.attribute "aria-label" cell.accessibility)
                   , Element.htmlAttribute
                        (Attr.attribute "aria-pressed"
                            (if selected then
                                "true"

                             else
                                "false"
                            )
                        )
                   ]
                ++ attributes
            )
            { onPress = Just (Send (CalendarEvent.OpenDay cell.date))
            , label = dayLabel env selected cell
            }


dayLabel : Env -> Bool -> CellView -> Element msg
dayLabel env selected cell =
    let
        number : Element msg
        number =
            Element.el
                [ Element.width (Element.px 38)
                , Element.height (Element.px 38)
                , Element.centerX
                , Element.centerY
                , Border.rounded DesignTokens.radiusPill
                , Font.center
                ]
                (Element.el
                    [ Element.centerX, Element.centerY ]
                    (Element.text (String.fromInt cell.day))
                )
    in
    Element.column
        [ Element.width Element.fill
        , Element.height Element.fill
        , Element.centerX
        , Element.spacing DesignTokens.space4
        , Element.paddingXY DesignTokens.space2 DesignTokens.space4
        ]
        [ Element.el [ Element.centerX ]
            (case cell.kcal of
                Just _ ->
                    Ring.view
                        { size = 38
                        , thickness = 4
                        , gap = 2
                        , segments = macroSegments env.theme cell.macroShares
                        , emptyColor = env.theme.track
                        , centerColor =
                            if selected then
                                env.theme.accentSoft

                            else
                                env.theme.card
                        , label = cell.accessibility
                        , center =
                            Html.span
                                [ Attr.style "font-size"
                                    (String.fromInt Typography.sizeCaption ++ "px")
                                , Attr.style "font-weight" "600"
                                ]
                                [ Html.text (String.fromInt cell.day) ]
                        }

                Nothing ->
                    number
            )
        , case cell.kcal of
            Just kcal ->
                Element.el
                    [ Element.centerX
                    , Typography.caption
                    , Font.semiBold
                    , Font.color env.theme.text2
                    ]
                    (Element.text
                        (if UiCommon.isSmall env.device then
                            Maybe.withDefault kcal cell.kcalShort

                         else
                            kcal
                        )
                    )

            Nothing ->
                Element.el [ Element.height (Element.px 14) ] Element.none
        ]


macroSegments : Theme -> List Float -> List Ring.Segment
macroSegments theme shares =
    List.map2 (\color value -> { color = color, value = value })
        [ theme.protein, theme.carbs, theme.fat ]
        shares


loadEarlierButton : Env -> Bool -> Element (Action CalendarEvent)
loadEarlierButton env loading =
    Button.textButton env.device
        env.theme
        { tone = Button.Soft
        , width = Button.FullWidth
        , label =
            if loading then
                I18n.t env.language TidCommonLoading

            else
                I18n.t env.language TidDiaryCalendarLoadEarlier
        , onPress = Send CalendarEvent.LoadEarlier
        , submitState = Nothing
        , submittingLabel = Nothing
        , trailing = Nothing
        }
