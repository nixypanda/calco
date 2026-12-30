module Page.NotFound exposing (view)

{-| The signed-in 404 pane: a full-page state with a way back to the diary.
-}

import Action exposing (Action(..))
import Data.Route exposing (Route(..))
import Element exposing (Element)
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Ringo as Ringo


view : Env -> Element (Action event)
view env =
    Element.el
        [ Element.width Element.fill
        , Element.height Element.fill
        ]
        (Feedback.statePanel env.theme
            env.language
            { pose = Ringo.NotFound
            , title = I18n.t env.language TidRingoTitleNotFound
            , body = I18n.t env.language TidRingoBodyNotFound
            , action =
                Just
                    { label = TidNotFoundBackToDiary
                    , onPress = Open (DiaryDay Nothing Nothing)
                    }
            }
        )
