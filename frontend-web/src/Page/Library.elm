module Page.Library exposing (view)

import Action exposing (Action(..))
import Data.Route exposing (Route(..))
import Element exposing (Element)
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Env exposing (Env)
import Ui.Icon as Icon exposing (Icon)
import Ui.Page as UiPage
import Ui.Surface as Surface
import Ui.Typography as Typography


view : Env -> Element (Action event)
view env =
    UiPage.pageContainer
        [ UiPage.titledHeader env
            { back = Nothing
            , title = I18n.t env.language TidTitleLibrary
            , actions = []
            }
        , Surface.section env.theme
            { header =
                Just
                    (Typography.sectionTitle env.theme
                        (I18n.t env.language TidLibraryBrowseTitle)
                    )
            , body =
                [ libraryRow env
                    { icon = Icon.Box
                    , title = I18n.t env.language TidTitleMyFoods
                    , description = I18n.t env.language TidLibraryFoodsDescription
                    , onPress = Open CustomFoodList
                    }
                , Surface.hairline env.theme
                , libraryRow env
                    { icon = Icon.Utensils
                    , title = I18n.t env.language TidTitleMyMeals
                    , description = I18n.t env.language TidLibraryMealsDescription
                    , onPress = Open MealList
                    }
                ]
            , footer = Nothing
            }
        ]


libraryRow :
    Env
    -> { icon : Icon, title : String, description : String, onPress : Action event }
    -> Element (Action event)
libraryRow env config =
    Surface.listRow
        { onSelect = config.onPress
        , leading =
            [ Icon.view
                { icon = config.icon
                , size = 20
                , color = env.theme.muted
                }
            ]
        , title = Typography.wrappedListItemTitle env.theme config.title
        , subtitle = [ Typography.mutedBodyParagraph env.theme config.description ]
        , trailing =
            [ Icon.view
                { icon = Icon.ChevronRight
                , size = 20
                , color = env.theme.muted
                }
            ]
        }
