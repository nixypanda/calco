module Page.Goals.Settings exposing (view)

import Action exposing (Action(..))
import Core.GoalField as GoalField exposing (GoalField)
import Core.GoalsEvent as GoalsEvent exposing (GoalsEvent)
import Core.GoalsView exposing (GoalsView)
import Core.Status as Status
import Data.Route as Route
import Element exposing (Element)
import Element.Font as Font
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env as Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Stepper as Stepper
import Ui.Surface as Surface
import Ui.Typography as Typography
import View.Nutrients as Nutrients
import View.Problem as Problem


view : Env -> GoalsView -> Element (Action GoalsEvent)
view env page =
    UiPage.pageContainer
        (header env
            :: (case page.status of
                    Status.Loading ->
                        [ Skeleton.busy
                            { label = I18n.t env.language TidCommonLoading }
                            [ skeletonView env ]
                        ]

                    Status.Failed problem ->
                        [ Problem.retry env problem ]

                    Status.Ready ->
                        [ caloriesCard env page
                        , macrosCard env page
                        , Feedback.maybeErrorBanner env.theme page.error
                        , saveButton env page
                        , Typography.mutedParagraph env.theme
                            (page.message
                                ++ " "
                                ++ I18n.t env.language TidGoalSettingsChangesFromToday
                            )
                        ]
               )
        )


saveButton : Env -> GoalsView -> Element (Action GoalsEvent)
saveButton env page =
    Button.textButtonWithAttributes env.device
        env.theme
        [ UiCommon.testId "action-primary" ]
        { tone = Button.Primary
        , width = Button.FullWidth
        , label = I18n.t env.language TidGoalSettingsSave
        , onPress = Send GoalsEvent.Submit
        , submitState =
            Just
                (if page.overspent then
                    Button.Disabled

                 else
                    Button.submittingOrIdle page.busy
                )
        , submittingLabel = Just (I18n.t env.language TidCommonSaving)
        , trailing = Nothing
        }


caloriesCard : Env -> GoalsView -> Element (Action GoalsEvent)
caloriesCard env page =
    Surface.section env.theme
        { header = Nothing
        , body =
            [ Element.column
                [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ Element.el [ Element.centerX ]
                    (Typography.mutedCaption env.theme
                        (I18n.t env.language TidGoalSettingsCaloriesPerDay)
                    )
                , fieldStepper env Stepper.Hero GoalField.Calories page.calories
                , Element.el [ Element.centerX ]
                    (Typography.mutedCaption env.theme
                        (I18n.t env.language TidGoalSettingsCaloriesHint)
                    )
                ]
            ]
        , footer = Nothing
        }


macrosCard : Env -> GoalsView -> Element (Action GoalsEvent)
macrosCard env page =
    let
        percents : { proteinPct : Int, carbsPct : Int, fatPct : Int }
        percents =
            if page.overspent then
                Nutrients.macroPercents
                    { protein = grams page.protein, carbs = 0, fat = grams page.fat }

            else
                Nutrients.sharePercents page.macroShares

        grams : String -> Float
        grams =
            String.toFloat >> Maybe.withDefault 0

        ofCalories : Int -> String
        ofCalories percent =
            I18n.t env.language (TidGoalSettingsShare (String.fromInt percent))
    in
    Surface.section env.theme
        { header = Nothing
        , body =
            [ Nutrients.macroBar env.theme percents
            , macroRow env
                { color = env.theme.protein
                , name = I18n.t env.language TidNutrientProtein
                , share = ofCalories percents.proteinPct
                , value = fieldStepper env Stepper.Compact GoalField.Protein page.protein
                }
            , macroRow env
                { color = env.theme.carbs
                , name = I18n.t env.language TidNutrientCarbs
                , share =
                    I18n.t env.language
                        (TidGoalSettingsShareFillsRest (String.fromInt percents.carbsPct))
                , value = carbsValue page.carbs
                }
            , macroRow env
                { color = env.theme.fat
                , name = I18n.t env.language TidNutrientFat
                , share = ofCalories percents.fatPct
                , value = fieldStepper env Stepper.Compact GoalField.Fat page.fat
                }
            ]
        , footer = Nothing
        }


macroRow :
    Env
    -> { color : Element.Color, name : String, share : String, value : Element msg }
    -> Element msg
macroRow env config =
    let
        name : Element msg
        name =
            Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ Nutrients.legendDot config.color
                , Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
                    [ Element.paragraph [ Typography.body, Font.semiBold ]
                        [ Element.text config.name ]
                    , Typography.mutedCaptionParagraph env.theme config.share
                    ]
                ]
    in
    case env.viewport of
        Env.NarrowViewport ->
            Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ name, Element.el [ Element.alignRight ] config.value ]

        Env.RegularViewport ->
            Element.row
                [ Element.width Element.fill
                , Element.height (Element.fill |> Element.minimum DesignTokens.minimumTargetSize)
                , Element.spacing DesignTokens.space8
                ]
                [ name, config.value ]


{-| Centred under the numbers of the steppers above and below it.
-}
carbsValue : String -> Element msg
carbsValue carbs =
    Element.el
        [ Element.width (Element.px Stepper.compactWidth)
        , UiCommon.testId "goal-carbs"
        ]
        (Element.el
            (Element.centerX :: Font.semiBold :: Typography.numeral Typography.sizeCardTitle)
            (Element.text
                (if String.isEmpty carbs then
                    "–"

                 else
                    carbs ++ " g"
                )
            )
        )


fieldStepper : Env -> Stepper.Size -> GoalField -> String -> Element (Action GoalsEvent)
fieldStepper env size field value =
    let
        ( label, name ) =
            case field of
                GoalField.Calories ->
                    ( TidGoalSettingsCalories, TidGoalSettingsCalories )

                GoalField.Protein ->
                    ( TidGoalSettingsProtein, TidNutrientProtein )

                GoalField.Fat ->
                    ( TidGoalSettingsFat, TidNutrientFat )
    in
    Stepper.stepper env.device
        env.theme
        { size = size
        , label = I18n.t env.language label
        , decreaseLabel =
            I18n.t env.language (TidGoalSettingsDecrease (I18n.t env.language name))
        , increaseLabel =
            I18n.t env.language (TidGoalSettingsIncrease (I18n.t env.language name))
        , value = value
        , onChange = \typed -> Send (GoalsEvent.Set { field = field, value = typed })
        , onStep =
            \direction ->
                Send (GoalsEvent.Step { field = field, up = direction == Stepper.Up })
        }


header : Env -> Element msg
header env =
    UiPage.titledHeaderLink env
        { backHref = Route.routeToPath (Route.DiaryDay Nothing Nothing)
        , backTitle = I18n.t env.language TidNavBack
        , title = I18n.t env.language TidTitleGoals
        , actions = []
        }


{-| The page body below `UiPage.pageContainer`. The caller owns the single
`Skeleton.busy` wrapper.
-}
skeletonView : Env -> Element msg
skeletonView env =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ responsiveHeaderSkeleton env
        , Surface.section env.theme
            { header = Nothing
            , body =
                [ Element.column
                    [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                    [ centredLine env 120
                    , Element.el [ Element.width (Element.px 200), Element.centerX ]
                        (Skeleton.barCustom env.theme
                            { width = Element.fill, height = Stepper.heroHeight }
                        )
                    , centredLine env 180
                    ]
                ]
            , footer = Nothing
            }
        , Surface.section env.theme
            { header = Nothing
            , body =
                Skeleton.barCustom env.theme { width = Element.fill, height = 24 }
                    :: List.repeat 3 (macroRowSkeleton env)
            , footer = Nothing
            }
        , Skeleton.buttonWithAttributes env.theme
            [ UiCommon.testId "action-primary" ]
        ]


centredLine : Env -> Int -> Element msg
centredLine env width =
    Element.el [ Element.centerX ]
        (Skeleton.elLine env.theme
            { size = Typography.sizeCaption, width = Element.px width }
        )


macroRowSkeleton : Env -> Element msg
macroRowSkeleton env =
    Element.row
        [ Element.width Element.fill
        , Element.height (Element.px DesignTokens.minimumTargetSize)
        , Element.spacing DesignTokens.space8
        ]
        [ Skeleton.dot env.theme
        , Skeleton.elLine env.theme
            { size = Typography.sizeBody, width = Element.px 120 }
        ]


responsiveHeaderSkeleton : Env -> Element msg
responsiveHeaderSkeleton env =
    if UiCommon.isSmall env.device then
        Skeleton.icon env.theme

    else
        Skeleton.elLine env.theme { size = Typography.sizePageTitle, width = Element.px 180 }
