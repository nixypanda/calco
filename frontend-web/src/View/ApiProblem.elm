module View.ApiProblem exposing (pose, title)

{-| The Ringo pose and title for a failed API request.

The mapping is decided by the error's status, never by a backend message, so a
401 with an empty code or a 404 with a server-supplied message still reads as
the same state.

-}

import Api.Client as Client exposing (ApiError)
import I18n
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
import Ui.Ringo as Ringo exposing (Pose)


{-| Every `ApiError` constructor is listed: a new one must decide its pose
instead of silently falling into a catch-all.
-}
pose : ApiError -> Pose
pose error =
    case error of
        Client.NetworkError ->
            Ringo.Unreachable

        Client.Timeout ->
            Ringo.Unreachable

        Client.BadUrl ->
            Ringo.ServerError

        Client.BadBody ->
            Ringo.ServerError

        Client.BadStatus status _ _ ->
            poseForStatus status

        Client.RateLimited _ ->
            Ringo.RateLimited


poseForStatus : Int -> Pose
poseForStatus status =
    case status of
        401 ->
            Ringo.SignedOut

        403 ->
            Ringo.Forbidden

        404 ->
            Ringo.NotFound

        429 ->
            Ringo.RateLimited

        503 ->
            Ringo.Maintenance

        _ ->
            Ringo.ServerError


{-| The title follows the pose, so every error that shares a pose shares its
copy.
-}
title : Language -> ApiError -> String
title language error =
    I18n.t language (poseTitle (pose error))


poseTitle : Pose -> TranslationId
poseTitle pose_ =
    case pose_ of
        Ringo.Unreachable ->
            TidRingoTitleUnreachable

        Ringo.SignedOut ->
            TidRingoTitleSignedOut

        Ringo.Forbidden ->
            TidRingoTitleForbidden

        Ringo.NotFound ->
            TidRingoTitleNotFound

        Ringo.RateLimited ->
            TidRingoTitleRateLimited

        Ringo.Maintenance ->
            TidRingoTitleMaintenance

        Ringo.ServerError ->
            TidRingoTitleServerError

        -- `pose` never produces these; the mapping stays total and keeps the
        -- server-error copy for anything that is not an error state.
        Ringo.Idle ->
            TidRingoTitleServerError

        Ringo.Loading ->
            TidRingoTitleServerError

        Ringo.Offline ->
            TidRingoTitleUnreachable

        Ringo.Empty ->
            TidRingoTitleServerError

        Ringo.Celebrate ->
            TidRingoTitleServerError

        Ringo.Stuffed ->
            TidRingoTitleServerError

        Ringo.Hungry ->
            TidRingoTitleServerError

        Ringo.Eating ->
            TidRingoTitleServerError

        Ringo.Strong ->
            TidRingoTitleServerError
