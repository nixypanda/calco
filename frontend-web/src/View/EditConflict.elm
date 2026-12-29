module View.EditConflict exposing (reloadButton)

import Api.Client as Client
import Element exposing (Element)
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Env exposing (Env)


{-| Offered only when the item changed elsewhere, because reloading drops the draft
the failed save kept.
-}
reloadButton : Env -> Maybe Client.ApiError -> msg -> Element msg
reloadButton env error onReload =
    if Maybe.map Client.isConflict error |> Maybe.withDefault False then
        Button.textButton env.device
            env.theme
            { tone = Button.Ghost
            , width = Button.FullWidth
            , label = I18n.t env.language TidCommonReload
            , onPress = onReload
            , submitState = Nothing
            , submittingLabel = Nothing
            , trailing = Nothing
            }

    else
        Element.none
