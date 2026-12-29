module View.Product exposing
    ( foodHeader
    , foodHeaderElement
    , macroDotGhost
    )

import Core.Macro exposing (Macro)
import Element exposing (Element)
import Ui.Chip as Chip
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Page as UiPage
import Ui.Surface as Surface
import Ui.Typography as Typography
import View.Nutrients


{-| The food identity as its own titled section, for pages where it stands alone.
-}
foodHeader :
    Env
    -> { name : String, dominant : Maybe Macro, brand : Maybe String, tags : List String }
    -> Element msg
foodHeader env food =
    Surface.section env.theme
        { header = Just (foodHeaderElement env food [ food.brand ])
        , body =
            if List.isEmpty food.tags then
                []

            else
                [ Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
                    [ macroDotGhost, Chip.chips env.theme food.tags ]
                ]
        , footer = Nothing
        }


{-| The food name, macros, and brand/meta row, without a surface. Pages that
merge the header into a larger panel use this as the panel header.
-}
foodHeaderElement :
    Env
    -> { food | name : String, dominant : Maybe Macro }
    -> List (Maybe String)
    -> Element msg
foodHeaderElement env food meta =
    UiPage.pageHeader env.theme
        { leading = Just (View.Nutrients.macroDot env food.dominant)
        , title = Typography.truncatedHeader env.theme food.name
        , subtitle =
            Just (UiPage.SubtitleMeta { items = List.filterMap identity meta, separator = " ⋅ " })
        , actions = []
        }


macroDotGhost : Element msg
macroDotGhost =
    Element.el [ Element.width (Element.px 4), Element.height (Element.px 24) ] Element.none
