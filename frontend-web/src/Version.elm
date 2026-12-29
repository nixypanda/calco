module Version exposing
    ( Model
    , Msg(..)
    , OutMsg(..)
    , init
    , subscriptions
    , update
    )

import Browser.Events
import Http
import Json.Decode as Decode
import Task
import Time


type alias Model =
    { currentVersion : Maybe String, updateAvailable : Bool }


type Msg
    = GotVersionCheck (Result Http.Error String)
    | GotVersionCheckTime Time.Posix
    | CheckForUpdate
    | ReloadPageRequested
    | NoOp


type OutMsg
    = NoOutMsg
    | ReloadPage


init : ( Model, Cmd Msg )
init =
    ( { currentVersion = Nothing, updateAvailable = False }
    , Task.perform GotVersionCheckTime Time.now
    )


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        GotVersionCheck result ->
            case result of
                Ok version ->
                    let
                        isNew : Bool
                        isNew =
                            case model.currentVersion of
                                Nothing ->
                                    False

                                Just current ->
                                    current /= version
                    in
                    ( { model
                        | currentVersion = Just version
                        , updateAvailable = isNew && model.currentVersion /= Nothing
                      }
                    , Cmd.none
                    , NoOutMsg
                    )

                Err _ ->
                    ( model, Cmd.none, NoOutMsg )

        GotVersionCheckTime posix ->
            ( model, fetchVersion (Time.posixToMillis posix), NoOutMsg )

        CheckForUpdate ->
            ( model, Task.perform GotVersionCheckTime Time.now, NoOutMsg )

        ReloadPageRequested ->
            ( model, Cmd.none, ReloadPage )

        NoOp ->
            ( model, Cmd.none, NoOutMsg )


subscriptions : Sub Msg
subscriptions =
    Browser.Events.onVisibilityChange
        (\visibility ->
            case visibility of
                Browser.Events.Visible ->
                    CheckForUpdate

                Browser.Events.Hidden ->
                    NoOp
        )


fetchVersion : Int -> Cmd Msg
fetchVersion timestamp =
    Http.get
        { url = "/version.json?v=" ++ String.fromInt timestamp
        , expect = Http.expectJson GotVersionCheck versionDecoder
        }


versionDecoder : Decode.Decoder String
versionDecoder =
    Decode.field "version" Decode.string
