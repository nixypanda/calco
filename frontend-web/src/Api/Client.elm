module Api.Client exposing
    ( ApiError(..)
    , Message(..)
    , delete
    , displayError
    , failure
    , get
    , getWithTimeout
    , isConflict
    , isMissingComponents
    , isUnauthorized
    , messageText
    , post
    , postEmpty
    , postMultipartTracked
    , postNoBody
    , put
    )

import Dict
import Http
import I18n
import Json.Decode as Decode exposing (Decoder)
import Json.Encode as Encode
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)


type ApiError
    = BadUrl
    | Timeout
    | NetworkError
    | BadStatus Int String String
    | RateLimited (Maybe Int)
    | BadBody


get : String -> Decoder value -> (Result ApiError value -> msg) -> Cmd msg
get path decoder toMsg =
    request "GET" path Http.emptyBody decoder toMsg


{-| A GET with a bounded `Http` timeout. Only callers that own a pending UI
state need this; the default requests keep `timeout = Nothing`.
-}
getWithTimeout : Int -> String -> Decoder value -> (Result ApiError value -> msg) -> Cmd msg
getWithTimeout timeoutMillis path decoder toMsg =
    requestWith { timeoutMillis = Just timeoutMillis, tracker = Nothing }
        "GET"
        path
        Http.emptyBody
        decoder
        toMsg


post : String -> Encode.Value -> Decoder value -> (Result ApiError value -> msg) -> Cmd msg
post path body decoder toMsg =
    request "POST" path (Http.jsonBody body) decoder toMsg


{-| A POST that `Http.cancel` can stop, for a reply the user may not wait for.
-}
postMultipartTracked :
    { tracker : String, timeoutMillis : Int }
    -> String
    -> List Http.Part
    -> Decoder value
    -> (Result ApiError value -> msg)
    -> Cmd msg
postMultipartTracked config path parts decoder toMsg =
    requestWith { timeoutMillis = Just config.timeoutMillis, tracker = Just config.tracker }
        "POST"
        path
        (Http.multipartBody parts)
        decoder
        toMsg


postEmpty : String -> Encode.Value -> (Result ApiError () -> msg) -> Cmd msg
postEmpty path body toMsg =
    request "POST" path (Http.jsonBody body) (Decode.succeed ()) toMsg


postNoBody : String -> (Result ApiError () -> msg) -> Cmd msg
postNoBody path toMsg =
    request "POST" path Http.emptyBody (Decode.succeed ()) toMsg


put : String -> Encode.Value -> Decoder value -> (Result ApiError value -> msg) -> Cmd msg
put path body decoder toMsg =
    request "PUT" path (Http.jsonBody body) decoder toMsg


delete : String -> (Result ApiError () -> msg) -> Cmd msg
delete path toMsg =
    request "DELETE" path Http.emptyBody (Decode.succeed ()) toMsg


request :
    String
    -> String
    -> Http.Body
    -> Decoder value
    -> (Result ApiError value -> msg)
    -> Cmd msg
request method path body decoder toMsg =
    requestWith { timeoutMillis = Nothing, tracker = Nothing } method path body decoder toMsg


requestWith :
    { timeoutMillis : Maybe Int, tracker : Maybe String }
    -> String
    -> String
    -> Http.Body
    -> Decoder value
    -> (Result ApiError value -> msg)
    -> Cmd msg
requestWith config method path body decoder toMsg =
    Http.request
        { method = method
        , headers = []
        , url = path
        , body = body
        , expect = expectJson decoder toMsg
        , -- elm/http measures the timeout in milliseconds.
          timeout = Maybe.map toFloat config.timeoutMillis
        , tracker = config.tracker
        }


expectJson : Decoder value -> (Result ApiError value -> msg) -> Http.Expect msg
expectJson decoder toMsg =
    Http.expectStringResponse toMsg <|
        \response ->
            case response of
                Http.BadUrl_ _ ->
                    Err BadUrl

                Http.Timeout_ ->
                    Err Timeout

                Http.NetworkError_ ->
                    Err NetworkError

                Http.BadStatus_ metadata body ->
                    if metadata.statusCode == 429 then
                        Err
                            (RateLimited
                                (metadata.headers
                                    |> Dict.get "retry-after"
                                    |> Maybe.andThen String.toInt
                                )
                            )

                    else
                        Err (decodeBackendError metadata.statusCode body)

                Http.GoodStatus_ _ body ->
                    if String.isEmpty body then
                        Decode.decodeString decoder "null" |> Result.mapError (always BadBody)

                    else
                        Decode.decodeString decoder body |> Result.mapError (always BadBody)


decodeBackendError : Int -> String -> ApiError
decodeBackendError status body =
    case Decode.decodeString backendErrorDecoder body of
        Ok ( code, message ) ->
            BadStatus status code message

        Err _ ->
            BadStatus status "unknown" body


backendErrorDecoder : Decoder ( String, String )
backendErrorDecoder =
    Decode.map2 Tuple.pair
        (Decode.at [ "error", "code" ] Decode.string)
        (Decode.at [ "error", "message" ] Decode.string)


isUnauthorized : ApiError -> Bool
isUnauthorized error =
    case error of
        BadStatus 401 _ _ ->
            True

        _ ->
            False


{-| An edit refused because the item changed after it was read. The web app sends no
idempotency keys, the other source of this code.
-}
isConflict : ApiError -> Bool
isConflict error =
    case error of
        BadStatus 409 "conflict" _ ->
            True

        _ ->
            False


{-| A meal can't be read on its own once one of its foods is deleted.
-}
isMissingComponents : ApiError -> Bool
isMissingComponents error =
    case error of
        BadStatus 404 "missing_components" _ ->
            True

        _ ->
            False


{-| For a slot that shows either a request failure or a sentence the page wrote
itself. The failure stays structured so the view can render it in the user's
language.
-}
type Message
    = FromApi ApiError
    | Literal String


messageText : Language -> Message -> String
messageText language message =
    case message of
        FromApi error ->
            displayError language error

        Literal text ->
            text


displayError : Language -> ApiError -> String
displayError language error =
    case error of
        BadUrl ->
            I18n.t language TidApiErrorBadUrl

        Timeout ->
            I18n.t language TidApiErrorTimeout

        NetworkError ->
            I18n.t language TidApiErrorNetwork

        BadStatus _ code message ->
            if String.isEmpty code || code == "unknown" || String.trim message == "" then
                I18n.t language TidApiErrorServer

            else if isConflict error then
                I18n.t language TidApiErrorConflict

            else if isMissingComponents error then
                I18n.t language TidApiErrorMissingComponents

            else
                -- Auth sends its code as the message, so those are worded here. Other
                -- backend messages are rendered verbatim until their codes are stable.
                authErrorText language code |> Maybe.withDefault message

        RateLimited maybeSeconds ->
            case maybeSeconds of
                Just seconds ->
                    I18n.t language (TidApiErrorRateLimitedSeconds (String.fromInt seconds))

                Nothing ->
                    I18n.t language TidApiErrorRateLimited

        BadBody ->
            I18n.t language TidApiErrorBadBody


authErrorText : Language -> String -> Maybe String
authErrorText language code =
    case code of
        "invalid_credentials" ->
            Just (I18n.t language TidApiErrorInvalidCredentials)

        "invalid_password" ->
            Just (I18n.t language TidApiErrorInvalidPassword)

        "invalid_username" ->
            Just (I18n.t language TidApiErrorInvalidUsername)

        "identity_disabled" ->
            Just (I18n.t language TidApiErrorIdentityDisabled)

        "admin_already_exists" ->
            Just (I18n.t language TidApiErrorAdminAlreadyExists)

        "cannot_disable_admin" ->
            Just (I18n.t language TidApiErrorCannotDisableAdmin)

        "username_taken" ->
            Just (I18n.t language TidApiErrorUsernameTaken)

        "api_key_limit_reached" ->
            Just (I18n.t language TidApiErrorApiKeyLimitReached)

        "api_key_not_found" ->
            Just (I18n.t language TidApiErrorApiKeyNotFound)

        "invalid_api_key_name" ->
            Just (I18n.t language TidApiErrorInvalidApiKeyName)

        "invalid_api_key_scope" ->
            Just (I18n.t language TidApiErrorInvalidApiKeyScope)

        "invalid_api_key_expiry" ->
            Just (I18n.t language TidApiErrorInvalidApiKeyExpiry)

        "insufficient_scope" ->
            Just (I18n.t language TidApiErrorInsufficientScope)

        _ ->
            Nothing


failure :
    { noOp : outMsg, sessionExpired : outMsg, applyError : ApiError -> model -> model }
    -> ApiError
    -> model
    -> ( model, Cmd msg, outMsg )
failure config error model =
    let
        updatedModel : model
        updatedModel =
            config.applyError error model
    in
    ( updatedModel
    , Cmd.none
    , if isUnauthorized error then
        config.sessionExpired

      else
        config.noOp
    )
