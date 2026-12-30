module Page.CustomFood.List exposing (view)

import Action exposing (Action(..))
import Core.LibraryItemView exposing (LibraryItemView)
import Core.LibraryListEvent as LibraryListEvent exposing (LibraryListEvent)
import Core.LibraryListView exposing (LibraryListView)
import Core.Status as Status
import Data.Route as Route
import Element exposing (Element)
import I18n
import Lib.Text as Text
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Chip as Chip
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Typography as Typography
import View.Nutrients as Nutrients
import View.Problem as Problem


view : Env -> LibraryListView -> Element (Action LibraryListEvent)
view env page =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ UiPage.titledHeader env
            { back =
                Just
                    { title = I18n.t env.language TidNavBack
                    , onPress = Open Route.Library
                    }
            , title = I18n.t env.language TidTitleMyFoods
            , actions = []
            }
        , case page.status of
            Status.Failed problem ->
                Problem.retry env problem

            Status.Loading ->
                Skeleton.busy
                    { label = I18n.t env.language TidCommonLoading }
                    [ skeletonView env ]

            Status.Ready ->
                listView env page.rows
        ]


listView : Env -> List LibraryItemView -> Element (Action LibraryListEvent)
listView env rows =
    Surface.section env.theme
        { header = Just (createButton env)
        , body =
            if List.isEmpty rows then
                [ Feedback.emptyState env.theme (I18n.t env.language TidCustomFoodListEmpty) ]

            else
                List.intersperse (Surface.hairline env.theme) (List.map (foodRow env) rows)
        , footer = Nothing
        }


createButton : Env -> Element (Action LibraryListEvent)
createButton env =
    Button.textButton env.device
        env.theme
        { tone = Button.Primary
        , width = Button.FullWidth
        , label = I18n.t env.language TidTitleCreateFood
        , onPress = Send LibraryListEvent.Create
        , submitState = Nothing
        , submittingLabel = Nothing
        , trailing = Nothing
        }


foodRow : Env -> LibraryItemView -> Element (Action LibraryListEvent)
foodRow env food =
    Surface.listRow
        { onSelect = Send (LibraryListEvent.Open food.id)
        , leading = [ Nutrients.macroDot env food.dominant ]
        , title = Typography.wrappedListItemTitle env.theme food.name
        , subtitle =
            [ Typography.mutedBodyParagraph env.theme (Text.dotSeparated [ food.brand, food.kcal ])
            , Chip.chips env.theme food.tags
            ]
        , trailing = []
        }


{-| The page body below `contentView`'s column. The caller owns the single
`Skeleton.busy` wrapper so the page view and `Page.bootstrapView` cannot nest
status regions.
-}
skeletonView : Env -> Element msg
skeletonView env =
    Surface.section env.theme
        { header =
            Just
                (Element.row
                    [ Element.width Element.fill
                    , Element.spacing DesignTokens.space12
                    ]
                    [ Element.el [ Element.width Element.fill ]
                        (Skeleton.button env.theme)
                    , Element.el [ Element.width Element.fill ]
                        (Skeleton.button env.theme)
                    ]
                )
        , body =
            List.intersperse (Surface.hairline env.theme)
                (List.map (\_ -> foodRowSkeleton env) (List.range 1 3))
        , footer = Nothing
        }


foodRowSkeleton : Env -> Element msg
foodRowSkeleton env =
    Skeleton.row
        { leading = [ Skeleton.dot env.theme ]
        , -- The loaded title is a single-line 16px paragraph; its measured line
          -- box is 17px in this app.
          title =
            Skeleton.elLine env.theme
                { size = Skeleton.lineBox Typography.sizeBody
                , width = Element.fill
                }
        , subtitle =
            [ Skeleton.elLine env.theme
                { size = Skeleton.lineBox Typography.sizeBody
                , width = Element.fill
                }
            , Skeleton.categoryChipRow env.theme { count = 3 }
            ]
        , trailing = []
        }
