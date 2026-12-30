module View.EditConflict exposing (reloadButton)

import Element exposing (Element)
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Env exposing (Env)


{-| Offered only when the item changed elsewhere, because reloading drops the draft
the failed save kept.
-}
reloadButton : Env -> Bool -> msg -> Element msg
reloadButton env conflict onReload =
    if conflict then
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
