module Page.Food.Show exposing (view)

import Action exposing (Action(..))
import Component.FoodLogForm as FoodLogForm
import Core.FoodEvent as FoodEvent exposing (FoodEvent)
import Core.FoodView exposing (FoodView)
import Core.FormView exposing (FormView)
import Core.NutritionView exposing (NutritionView)
import Core.Status as Status
import Data.Route as Route
import Element exposing (Element)
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography
import View.Nutrients as Nutrients
import View.Problem as Problem
import View.Product


view : Env -> Maybe String -> FoodView -> Element (Action FoodEvent)
view env menu page =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ UiPage.titledHeaderLink env
            { backHref = Route.routeToPath (Route.FoodSearch Nothing Nothing)
            , backTitle = I18n.t env.language TidNavBack
            , title = I18n.t env.language TidTitleLogFood
            , actions = []
            }
        , case ( page.status, page.form ) of
            ( Status.Failed problem, _ ) ->
                Problem.retry env problem

            ( Status.Ready, Just form ) ->
                loadedView env menu page form

            _ ->
                Skeleton.busy
                    { label = I18n.t env.language TidCommonLoading }
                    [ skeletonView env page.note ]
        ]


loadedView : Env -> Maybe String -> FoodView -> FormView -> Element (Action FoodEvent)
loadedView env menu page form =
    let
        nutrition : NutritionView
        nutrition =
            page.nutrition
                |> Maybe.withDefault
                    { kcal = ""
                    , dominant = Nothing
                    , macroShares = []
                    , rows = []
                    , composition =
                        { known = False
                        , energy = Nothing
                        , protein = { grams = Nothing, percent = Nothing }
                        , carbs = { grams = Nothing, percent = Nothing }
                        , fat = { grams = Nothing, percent = Nothing }
                        }
                    }
    in
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ page.note
            |> Maybe.map (Feedback.infoBanner env.theme)
            |> Maybe.withDefault Element.none
        , View.Product.foodHeaderElement env page [ page.brand, Just page.day ]
        , Surface.section env.theme
            { header = Nothing
            , body =
                List.map (Element.map (Action.map FoodEvent.Form))
                    (FoodLogForm.fields env menu form)
            , footer = Nothing
            }
        , Nutrients.compositionCard env nutrition
        , Button.textButton env.device
            env.theme
            { tone = Button.Primary
            , width = Button.FullWidth
            , label = I18n.t env.language TidTitleLogFood
            , onPress = Send FoodEvent.Submit
            , submitState = Just (Button.submittingOrIdle form.busy)
            , submittingLabel = Just (I18n.t env.language TidFoodShowLogging)
            , trailing = Nothing
            }
        , Nutrients.otherNutrientsCard env nutrition
        ]


{-| The page body below `contentView`'s column. `Page.bootstrapView` calls the
same function with the route-known `lookup_note`, so the banner is present in
both the initial skeleton and the page's own loading state.

Quick amounts and the other nutrients depend on the food, so neither is invented
while loading.

-}
skeletonView : Env -> Maybe String -> Element msg
skeletonView env lookupNote =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ responsiveHeaderSkeleton env
        , Maybe.withDefault Element.none
            (Maybe.map (Feedback.infoBanner env.theme) lookupNote)
        , foodHeaderSkeleton env.theme
        , Surface.section env.theme
            { header = Nothing, body = FoodLogForm.fieldSkeletons env.theme, footer = Nothing }
        , Nutrients.compositionSkeletonCard env
        , Skeleton.button env.theme
        ]


{-| Mirrors `View.Product.foodHeaderElement`: a 4x24 macro dot, a 23px title
line (`Typography.truncatedHeader` is a 22px paragraph with elm-ui's 1.05
line-height, measured at 23px) and a 17px single-line meta subtitle.
-}
foodHeaderSkeleton : Theme -> Element msg
foodHeaderSkeleton theme =
    Skeleton.pageHeader
        { leading = Just (Skeleton.dot theme)
        , title =
            Skeleton.elLine theme
                { size = Skeleton.lineBox Typography.sizeSectionTitle
                , width = Element.fill
                }
        , subtitle =
            [ Skeleton.elLine theme
                { size = Skeleton.lineBox Typography.sizeBody
                , width = Element.fill
                }
            ]
        , actions = []
        }


responsiveHeaderSkeleton : Env -> Element msg
responsiveHeaderSkeleton env =
    if UiCommon.isSmall env.device then
        Skeleton.icon env.theme

    else
        Skeleton.elLine env.theme { size = Typography.sizePageTitle, width = Element.px 180 }
