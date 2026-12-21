module Page.NotFound exposing (Model, Msg, OutMsg(..), init, update, view)

{-| The signed-in 404 pane: a full-page state with a way back to the diary.
-}

import Data.Route exposing (Route(..))
import Element exposing (Element)
import Lib.Date exposing (LocalDate)
import Translations.Ids exposing (TranslationId(..))
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Ringo as Ringo



-- MODEL


type alias Model =
    { today : Maybe LocalDate }


type OutMsg
    = Navigate Route


init : Maybe LocalDate -> Model
init today =
    { today = today }



-- UPDATE


type Msg
    = BackToDiaryClicked


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        BackToDiaryClicked ->
            ( model, Cmd.none, Navigate (DiaryDay model.today Nothing) )



-- VIEW


view : Env -> Model -> Element Msg
view env _ =
    Element.el
        [ Element.width Element.fill
        , Element.height Element.fill
        ]
        (Feedback.statePanel env.theme
            env.language
            { pose = Ringo.NotFound
            , title = TidRingoTitleNotFound
            , body = TidRingoBodyNotFound
            , action =
                Just
                    { label = TidNotFoundBackToDiary
                    , onPress = BackToDiaryClicked
                    }
            }
        )
